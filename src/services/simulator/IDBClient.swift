import Foundation

/// Talks to idb (iOS Development Bridge). Gestures, keys and text go through
/// one persistent `idb shell` per simulator for low latency; the accessibility
/// tree comes from a one-shot `idb ui describe-all`.
actor IDBClient {
    /// One shell per simulator udid. The actor is re-entrant across `await`, so
    /// commands for different simulators can be in flight at once; each keeps
    /// its own shell instead of replacing a shared one mid-command.
    private var shells: [String: IDBShellSession] = [:]

    init() {}

    /// Resolve the idb binary path — prefer ~/.blitz/python/bin/idb
    private static func resolveIdbPath() -> String {
        if FileManager.default.fileExists(atPath: BlitzPaths.idbPath.path) {
            return BlitzPaths.idbPath.path
        }
        for path in ["/opt/homebrew/bin/idb", "/usr/local/bin/idb"] {
            if FileManager.default.fileExists(atPath: path) { return path }
        }
        return "/opt/homebrew/bin/idb"
    }

    /// Resolve idb_companion path
    private static func resolveCompanionPath() -> String? {
        if FileManager.default.fileExists(atPath: BlitzPaths.idbCompanionPath.path) {
            return BlitzPaths.idbCompanionPath.path
        }
        // Check homebrew
        if FileManager.default.fileExists(atPath: "/opt/homebrew/bin/idb_companion") {
            return "/opt/homebrew/bin/idb_companion"
        }
        return nil
    }

    private static let idbPath = resolveIdbPath()
    private static let companionPath = resolveCompanionPath()

    /// Seconds to wait for a shell command's answer, on top of any gesture duration.
    private static let baseTimeout: Double = 15
    /// Seconds a one-shot idb command (describe-all) may take before it is stopped.
    static let directTimeout: TimeInterval = 25

    /// Return a running shell for the given UDID, starting one if needed.
    /// `reused` is true when the shell was started for an earlier command.
    private func ensureShell(udid: String) throws -> (session: IDBShellSession, reused: Bool) {
        if let shell = shells[udid], shell.isUsable {
            return (shell, true)
        }
        // Forget shells that have exited or were poisoned by a timeout.
        shells = shells.filter { $0.value.isUsable }

        var args: [String] = []
        if let companionPath = Self.companionPath {
            args.append(contentsOf: ["--companion-path", companionPath])
        }
        args.append(contentsOf: ["shell", "--no-prompt", "--udid", udid])

        let session = try IDBShellSession(executable: Self.idbPath, arguments: args)
        shells[udid] = session
        return (session, false)
    }

    /// Send a command through the persistent shell and wait for idb's answer.
    /// Throws if idb reports failure, the shell exits, or no answer arrives in time.
    /// A reused shell that turns out to be dead (the simulator rebooted since it
    /// started) is replaced and the command sent once more; a fresh shell's
    /// failure is reported as is.
    /// Returns what the command printed.
    @discardableResult
    private func runInShell(udid: String, command: String, extraTimeout: Double = 0, timeout: Double? = nil) async throws -> String {
        let timeout = timeout ?? (Self.baseTimeout + extraTimeout)
        let (session, reused) = try ensureShell(udid: udid)
        do {
            return try await session.send(command, timeout: timeout)
        } catch {
            guard Self.shouldRetryOnFreshShell(after: error, sessionWasReused: reused) else { throw error }
            if shells[udid] === session { shells[udid] = nil }
            let (fresh, _) = try ensureShell(udid: udid)
            return try await fresh.send(command, timeout: timeout)
        }
    }

    /// Whether a shell command that failed with `error` should be sent again on a
    /// new shell: only when the shell was reused and had exited or been poisoned
    /// (never after idb answered with a failure or the command timed out).
    static func shouldRetryOnFreshShell(after error: Error, sessionWasReused: Bool) -> Bool {
        guard sessionWasReused, let failure = error as? IDBShellSession.Failure else { return false }
        switch failure {
        case .shellExited, .unusable, .writeFailed: return true
        case .commandFailed, .timedOut: return false
        }
    }

    /// Run a direct idb command (not through shell) and return output
    private func runDirect(_ arguments: [String]) async throws -> String {
        var args: [String] = []
        if let companionPath = Self.companionPath {
            args.append(contentsOf: ["--companion-path", companionPath])
        }
        args.append(contentsOf: arguments)
        return try await ProcessRunner.run(Self.idbPath, arguments: args, timeout: Self.directTimeout)
    }

    // MARK: - Device Actions (via persistent shell for speed)

    /// idb's shell takes whole points: the nearest one (not truncated).
    static func wholePoint(_ value: Double) -> Double {
        value.rounded()
    }

    private static func arg(_ value: Double) -> String {
        String(Int(wholePoint(value)))
    }

    /// Tap at coordinates (rounded to whole points)
    func tap(udid: String, x: Double, y: Double, duration: Double? = nil) async throws {
        var cmd = "ui tap \(Self.arg(x)) \(Self.arg(y))"
        if let duration {
            cmd += " --duration \(duration)"
        }
        cmd += " --json"
        try await runInShell(udid: udid, command: cmd, extraTimeout: duration ?? 0)
    }

    /// Swipe between points
    func swipe(udid: String, fromX: Double, fromY: Double, toX: Double, toY: Double, duration: Double? = nil, delta: Int? = nil) async throws {
        var cmd = "ui swipe \(Self.arg(fromX)) \(Self.arg(fromY)) \(Self.arg(toX)) \(Self.arg(toY))"
        if let duration {
            cmd += " --duration \(duration)"
        }
        if let delta {
            cmd += " --delta \(delta)"
        }
        cmd += " --json"
        try await runInShell(udid: udid, command: cmd, extraTimeout: duration ?? 0)
    }

    /// Type text. Newlines become Return presses and tabs Tab presses; see
    /// `IDBTextInput`. Throws before sending anything if a character cannot be typed.
    func inputText(udid: String, text: String) async throws {
        for command in try IDBTextInput.commands(for: text) {
            try await runInShell(udid: udid, command: command.line, extraTimeout: command.expectedSeconds)
        }
    }

    /// Press a button (HOME, LOCK, etc.)
    func pressButton(udid: String, button: String) async throws {
        try await runInShell(udid: udid, command: "ui button \(button) --json")
    }

    /// Press a key by HID keycode
    func pressKey(udid: String, keycode: Int, duration: Double? = nil) async throws {
        var cmd = "ui key \(keycode)"
        if let duration {
            cmd += " --duration \(duration)"
        }
        cmd += " --json"
        try await runInShell(udid: udid, command: cmd, extraTimeout: duration ?? 0)
    }

    /// Seconds one hit test may take. idb itself gives up after 5 s.
    static let hitTestTimeout: Double = 8

    /// The accessibility element at a point: what a tap there would reach.
    /// Through the shell: about 20 ms, against 150 ms and a Python start for a
    /// one-shot `idb`, and a screen needs one per element.
    func describePoint(udid: String, x: Double, y: Double) async throws -> String {
        try await runInShell(udid: udid, command: "ui describe-point --json \(Self.arg(x)) \(Self.arg(y))", timeout: Self.hitTestTimeout)
    }

    // MARK: - Direct commands (less latency-sensitive)

    /// Describe the full UI hierarchy
    func describeAll(udid: String) async throws -> String {
        try await runDirect(["ui", "describe-all", "--json", "--udid", udid])
    }
}

/// Builds the `idb shell` command lines that type a string.
///
/// idb's shell splits each line with Python `shlex.split` (POSIX mode) and
/// parses it with argparse; `idb ui text` then maps every character through
/// its US keyboard table (`idb/common/hid.py` `KEY_MAP`), which holds printable
/// ASCII and `\n` only. A character outside that table raises a plain Python
/// exception that ends the shell, so such text is rejected up front. A line
/// cannot carry a newline, so newlines are sent as Return (`ui key 40`) and
/// tabs as Tab (`ui key 43`) between text segments. The text is single-quoted
/// (nothing is special inside single quotes) and placed after `--`, so text
/// starting with `-` is not read as an option.
enum IDBTextInput {
    struct Command: Equatable {
        let line: String
        /// Seconds idb takes to type it (about 0.1 s per character).
        let expectedSeconds: Double
    }

    struct UnsupportedCharacter: Error, LocalizedError, Equatable {
        let character: Character

        var errorDescription: String? {
            let scalars = character.unicodeScalars.map { String(format: "U+%04X", $0.value) }.joined(separator: " ")
            return "Cannot type \"\(character)\" (\(scalars)): the simulator keyboard input supports printable ASCII characters, newline and tab only. Nothing was typed."
        }
    }

    static let returnKey = 40
    static let tabKey = 43
    static let secondsPerCharacter = 0.1

    static func commands(for text: String) throws -> [Command] {
        var commands: [Command] = []
        var segment = ""

        func flush() {
            guard !segment.isEmpty else { return }
            commands.append(Command(
                line: "ui text --json -- \(quote(segment))",
                expectedSeconds: Double(segment.count) * secondsPerCharacter
            ))
            segment = ""
        }

        for character in text {
            switch character {
            case "\n", "\r\n", "\r":
                flush()
                commands.append(Command(line: "ui key \(returnKey) --json", expectedSeconds: 0))
            case "\t":
                flush()
                commands.append(Command(line: "ui key \(tabKey) --json", expectedSeconds: 0))
            default:
                guard character.unicodeScalars.allSatisfy({ (0x20...0x7E).contains($0.value) }) else {
                    throw UnsupportedCharacter(character: character)
                }
                segment.append(character)
            }
        }
        flush()
        return commands
    }

    /// POSIX shell single-quoting, as Python's `shlex.quote` does it.
    static func quote(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
