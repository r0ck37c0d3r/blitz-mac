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

    /// Return a running shell for the given UDID, starting one if needed
    private func ensureShell(udid: String) throws -> IDBShellSession {
        if let shell = shells[udid], shell.isRunning {
            return shell
        }
        // Forget shells that have exited (timed out, simulator shut down).
        shells = shells.filter { $0.value.isRunning }

        var args: [String] = []
        if let companionPath = Self.companionPath {
            args.append(contentsOf: ["--companion-path", companionPath])
        }
        args.append(contentsOf: ["shell", "--no-prompt", "--udid", udid])

        let session = try IDBShellSession(executable: Self.idbPath, arguments: args)
        shells[udid] = session
        return session
    }

    /// Send a command through the persistent shell and wait for idb's answer.
    /// Throws if idb reports failure, the shell exits, or no answer arrives in time.
    private func runInShell(udid: String, command: String, extraTimeout: Double = 0) async throws {
        let session = try ensureShell(udid: udid)
        try await session.send(command, timeout: Self.baseTimeout + extraTimeout)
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

    /// Tap at coordinates
    func tap(udid: String, x: Double, y: Double, duration: Double? = nil) async throws {
        var cmd = "ui tap \(Int(x)) \(Int(y))"
        if let duration {
            cmd += " --duration \(duration)"
        }
        cmd += " --json"
        try await runInShell(udid: udid, command: cmd, extraTimeout: duration ?? 0)
    }

    /// Swipe between points
    func swipe(udid: String, fromX: Double, fromY: Double, toX: Double, toY: Double, duration: Double? = nil, delta: Int? = nil) async throws {
        var cmd = "ui swipe \(Int(fromX)) \(Int(fromY)) \(Int(toX)) \(Int(toY))"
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
