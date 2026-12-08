import Foundation

/// One shared checkout per user of the App Store Connect CLI skills repository
/// at a pinned commit: `~/.blitz/asc-skills/<sha>/`. Projects copy skills from it,
/// through `withCheckout`, which holds a shared lock while they copy.
///
/// The commit is fetched once (`git init`, `git fetch --depth 1 <remote> <sha>`,
/// checkout of `FETCH_HEAD`) into a staging folder, checked (`.git` present,
/// `git rev-parse HEAD` = the commit), then renamed into place, so a half-finished
/// fetch is never used. When the checkout exists, no network is used. git runs
/// without the user's `GIT_*` variables and global or system config, and is killed
/// after `gitTimeout`. A failed fetch is not retried for `failureBackoff`.
///
/// The release and dev apps share `~/.blitz` and can pin different commits, so a
/// checkout of another commit is deleted only when its `last-used` marker is older
/// than `retention`. Locking is a `flock` on `<root>/.lock`: shared while a caller
/// reads a checkout, exclusive to fetch or delete.
struct ASCSkillsCheckout: Sendable {
    var root: URL
    var remote: String
    var commit: String
    /// The environment git's is built from (`GIT_*` removed); nil = this process's.
    var baseEnvironment: [String: String]? = nil

    static let pinned = ASCSkillsCheckout(
        root: BlitzPaths.ascSkills,
        remote: BlitzPaths.ascSkillsRepo,
        commit: ASCCLIRelease.pinnedSkillsCommit
    )

    /// Remote URLs older Blitz versions cloned into `<project>/.claude/asc-skills`.
    static let legacyRemoteURLs: Set<String> = [
        "https://github.com/rorkai/app-store-connect-cli-skills.git",
        "https://github.com/rorkai/app-store-connect-cli-skills",
    ]

    static let gitTimeout: TimeInterval = 120
    static let failureBackoff: TimeInterval = 5 * 60
    static let retention: TimeInterval = 14 * 24 * 60 * 60
    static let lastUsedMarker = ".blitz-last-used"

    enum CheckoutError: Error, LocalizedError, Equatable {
        case invalidCommit(String)
        case git(String)
        case wrongHead(expected: String, actual: String)
        case timedOut(String)
        case recentFailure(String)

        var errorDescription: String? {
            switch self {
            case .invalidCommit(let commit): return "not a full commit SHA: \(commit)"
            case .git(let message): return message
            case .wrongHead(let expected, let actual): return "checked out \(actual), expected \(expected)"
            case .timedOut(let command): return "git \(command) did not finish in \(Int(ASCSkillsCheckout.gitTimeout)) s"
            case .recentFailure(let message): return "not retried yet after a failed fetch: \(message)"
            }
        }
    }

    var checkoutDirectory: URL { root.appendingPathComponent(commit) }

    /// The `skills` folder of the pinned checkout.
    var skillsDirectory: URL { checkoutDirectory.appendingPathComponent("skills") }

    static func isFullSHA(_ value: String) -> Bool {
        value.count == 40 && value.allSatisfy { $0.isHexDigit && !$0.isUppercase }
    }

    /// True when the pinned checkout is present and at the pinned commit. No network.
    func isInstalled() -> Bool {
        guard Self.isFullSHA(commit),
              FileManager.default.fileExists(atPath: checkoutDirectory.appendingPathComponent(".git").path)
        else { return false }
        return (try? git(["rev-parse", "HEAD"], in: checkoutDirectory, deadline: .now() + Self.gitTimeout))?
            .trimmingCharacters(in: .whitespacesAndNewlines) == commit
    }

    /// Staging folders younger than this are left alone by the cleanup, in case an
    /// older Blitz (which takes no lock) is fetching into one.
    static let staleStagingAge: TimeInterval = 60 * 60

    /// Failed fetches by root, remote and commit, kept in memory.
    private static let failures = LockedValue<[String: (date: Date, message: String)]>([:])
    private var failureKey: String { "\(root.standardizedFileURL.path)\n\(remote)\n\(commit)" }

    /// Forgets failed fetches, so the next call fetches again (tests).
    static func resetFailureBackoff() { failures.withLock { $0.removeAll() } }

    /// Runs `body` with the checkout folder, fetching the pinned commit first when it
    /// is missing. The checkout cannot be replaced or deleted while `body` runs (a
    /// shared `flock` on `<root>/.lock` is held), so copy from it inside `body` only.
    /// Blocks; call off the main thread.
    func withCheckout<T>(fileManager fm: FileManager = .default, _ body: (URL) throws -> T) throws -> T {
        guard Self.isFullSHA(commit) else { throw CheckoutError.invalidCommit(commit) }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let lockURL = root.appendingPathComponent(".lock")
        let lockFD = try Self.lockFile(lockURL, LOCK_SH)
        defer { flock(lockFD, LOCK_UN); close(lockFD) }

        if !isInstalled() {
            if let failure = Self.failures.withLock({ $0[failureKey] }),
               Date().timeIntervalSince(failure.date) < Self.failureBackoff {
                throw CheckoutError.recentFailure(failure.message)
            }
            // Exclusive to fetch, then back to shared before `body`. The shared lock is
            // dropped first: two holders that both ask to upgrade while keeping it
            // wait on each other forever. So the installed check is repeated.
            flock(lockFD, LOCK_UN)
            try Self.relock(lockFD, LOCK_EX, lockURL)
            if !isInstalled() {
                do {
                    try fetch(fileManager: fm)
                    Self.failures.withLock { $0[failureKey] = nil }
                } catch {
                    let message = error.localizedDescription
                    Self.failures.withLock { $0[failureKey] = (Date(), message) }
                    throw error
                }
            }
            touchLastUsed(fileManager: fm)
            removeOtherCheckouts(fileManager: fm)
            try Self.relock(lockFD, LOCK_SH, lockURL)
        }
        touchLastUsed(fileManager: fm)
        return try body(checkoutDirectory)
    }

    /// Fetches into a staging folder and renames it into place. Caller holds the
    /// exclusive lock.
    private func fetch(fileManager fm: FileManager) throws {
        let deadline = DispatchTime.now() + Self.gitTimeout
        let staging = root.appendingPathComponent(".staging-\(commit)-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: staging) }
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)

        try git(["init", "--quiet"], in: staging, deadline: deadline)
        try git([
            "-c", "http.lowSpeedLimit=1000", "-c", "http.lowSpeedTime=30",
            "fetch", "--quiet", "--depth", "1", remote, commit,
        ], in: staging, deadline: deadline)
        try git(["checkout", "--quiet", "--detach", "FETCH_HEAD"], in: staging, deadline: deadline)
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: staging.appendingPathComponent(".git").path, isDirectory: &isDirectory),
              isDirectory.boolValue
        else { throw CheckoutError.git("git init did not create \(staging.lastPathComponent)/.git") }
        let head = try git(["rev-parse", "HEAD"], in: staging, deadline: deadline)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard head == commit else { throw CheckoutError.wrongHead(expected: commit, actual: head) }

        if ProjectPathGuard.lexists(checkoutDirectory, fm) {
            try fm.removeItem(at: checkoutDirectory)
        }
        try fm.moveItem(at: staging, to: checkoutDirectory)
    }

    private func touchLastUsed(fileManager fm: FileManager) {
        let marker = checkoutDirectory.appendingPathComponent(Self.lastUsedMarker)
        if fm.fileExists(atPath: marker.path) {
            try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: marker.path)
        } else {
            fm.createFile(atPath: marker.path, contents: Data())
        }
    }

    /// When a checkout was last used: its marker's date, else (written by a Blitz
    /// without markers) the folder's.
    private static func lastUsed(_ checkout: URL, _ fm: FileManager) -> Date? {
        let marker = checkout.appendingPathComponent(lastUsedMarker)
        return (try? fm.attributesOfItem(atPath: marker.path)[.modificationDate] as? Date)
            ?? (try? fm.attributesOfItem(atPath: checkout.path)[.modificationDate] as? Date)
    }

    /// Deletes checkouts of other commits unused for `retention`, and stale staging
    /// folders, under `root`. Only names that are a full SHA, or a staging name built
    /// from one, are touched. Caller holds the exclusive lock.
    private func removeOtherCheckouts(fileManager fm: FileManager) {
        guard let names = try? fm.contentsOfDirectory(atPath: root.path) else { return }
        let now = Date()
        for name in names where name != commit {
            let url = root.appendingPathComponent(name)
            if Self.isFullSHA(name) {
                if let used = Self.lastUsed(url, fm), now.timeIntervalSince(used) >= Self.retention {
                    try? fm.removeItem(at: url)
                }
            } else if name.hasPrefix(".staging-") && Self.isFullSHA(String(name.dropFirst(9).prefix(40))) {
                let modified = (try? fm.attributesOfItem(atPath: url.path)[.modificationDate] as? Date) ?? now
                if now.timeIntervalSince(modified) >= Self.staleStagingAge {
                    try? fm.removeItem(at: url)
                }
            }
        }
    }

    /// Opens `url` (created 0600 if missing) and takes a `flock` of `operation`,
    /// waiting for other holders. Returns the descriptor to unlock and close.
    private static func lockFile(_ url: URL, _ operation: Int32) throws -> Int32 {
        let fd = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw CheckoutError.git("cannot open \(url.lastPathComponent): \(String(cString: strerror(errno)))")
        }
        do {
            try relock(fd, operation, url)
        } catch {
            close(fd)
            throw error
        }
        return fd
    }

    private static func relock(_ fd: Int32, _ operation: Int32, _ url: URL) throws {
        while flock(fd, operation) != 0 {
            guard errno == EINTR else {
                throw CheckoutError.git("cannot lock \(url.lastPathComponent): \(String(cString: strerror(errno)))")
            }
        }
    }

    /// git's environment: `base` without any `GIT_*` variable (a `GIT_DIR` would point
    /// git at another repository), no prompts, and no system or global config (a user
    /// `insteadOf` could turn the https fetch into ssh).
    static func gitEnvironment(from base: [String: String]) -> [String: String] {
        var environment = base.filter { !$0.key.hasPrefix("GIT_") }
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment["GIT_CONFIG_NOSYSTEM"] = "1"
        environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
        return environment
    }

    /// Runs git in `directory`; kills it and throws `timedOut` at `deadline`.
    @discardableResult
    private func git(_ arguments: [String], in directory: URL, deadline: DispatchTime) throws -> String {
        let name = arguments.first(where: { !$0.hasPrefix("-") && !$0.contains("=") }) ?? ""
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", directory.path] + arguments
        process.environment = Self.gitEnvironment(from: baseEnvironment ?? ProcessInfo.processInfo.environment)
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        process.standardInput = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do {
            try process.run()
        } catch {
            throw CheckoutError.git("git \(name): \(error.localizedDescription)")
        }
        // Drain both pipes while git runs, so a chatty git cannot block on a full pipe.
        let readers = DispatchGroup()
        var out = Data()
        var err = Data()
        // On threads of their own: callers may fill the shared dispatch pool while they
        // wait for the lock this fetch holds, and the readers would never be scheduled.
        readers.enter()
        Thread.detachNewThread {
            out = stdout.fileHandleForReading.readDataToEndOfFile()
            readers.leave()
        }
        readers.enter()
        Thread.detachNewThread {
            err = stderr.fileHandleForReading.readDataToEndOfFile()
            readers.leave()
        }
        if exited.wait(timeout: deadline) == .timedOut {
            process.terminate()
            if exited.wait(timeout: .now() + 2) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                exited.wait()
            }
            readers.wait()
            throw CheckoutError.timedOut(name)
        }
        readers.wait()
        guard process.terminationStatus == 0 else {
            let message = (String(data: err, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            throw CheckoutError.git("git \(name) failed: \(message)")
        }
        return String(data: out, encoding: .utf8) ?? ""
    }
}

/// A value behind an `NSLock`, for static state shared across threads.
private final class LockedValue<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func withLock<T>(_ body: (inout Value) throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body(&value)
    }
}
