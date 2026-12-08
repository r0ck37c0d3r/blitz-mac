import Foundation

/// One shared checkout per user of the App Store Connect CLI skills repository
/// at a pinned commit: `~/.blitz/asc-skills/<sha>/`. Projects copy skills from it.
///
/// The commit is fetched once (`git init`, `git fetch --depth 1 <remote> <sha>`,
/// checkout of `FETCH_HEAD`) into a staging folder, checked with
/// `git rev-parse HEAD`, then renamed into place, so a half-finished fetch is
/// never used. When the checkout exists, no network is used. Installing a new
/// pin removes checkouts of other commits under `root`.
struct ASCSkillsCheckout: Sendable {
    var root: URL
    var remote: String
    var commit: String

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

    enum CheckoutError: Error, LocalizedError, Equatable {
        case invalidCommit(String)
        case git(String)
        case wrongHead(expected: String, actual: String)

        var errorDescription: String? {
            switch self {
            case .invalidCommit(let commit): return "not a full commit SHA: \(commit)"
            case .git(let message): return message
            case .wrongHead(let expected, let actual): return "checked out \(actual), expected \(expected)"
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
        return (try? Self.git(["rev-parse", "HEAD"], in: checkoutDirectory))?
            .trimmingCharacters(in: .whitespacesAndNewlines) == commit
    }

    /// Returns the checkout folder, fetching the pinned commit first when it is missing.
    /// Blocks; call off the main thread.
    @discardableResult
    func ensure(fileManager fm: FileManager = .default) throws -> URL {
        guard Self.isFullSHA(commit) else { throw CheckoutError.invalidCommit(commit) }
        if isInstalled() { return checkoutDirectory }

        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let staging = root.appendingPathComponent(".staging-\(commit)-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: staging) }
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)

        try Self.git(["init", "--quiet"], in: staging)
        try Self.git([
            "-c", "http.lowSpeedLimit=1000", "-c", "http.lowSpeedTime=30",
            "fetch", "--quiet", "--depth", "1", remote, commit,
        ], in: staging)
        try Self.git(["checkout", "--quiet", "--detach", "FETCH_HEAD"], in: staging)
        let head = try Self.git(["rev-parse", "HEAD"], in: staging)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard head == commit else { throw CheckoutError.wrongHead(expected: commit, actual: head) }

        if ProjectPathGuard.lexists(checkoutDirectory, fm) {
            try fm.removeItem(at: checkoutDirectory)
        }
        try fm.moveItem(at: staging, to: checkoutDirectory)
        removeOtherCheckouts(fileManager: fm)
        return checkoutDirectory
    }

    /// Deletes checkouts of other commits and leftover staging folders under `root`.
    /// Only names that are a full SHA, or a staging name built from one, are touched.
    private func removeOtherCheckouts(fileManager fm: FileManager) {
        guard let names = try? fm.contentsOfDirectory(atPath: root.path) else { return }
        for name in names where name != commit {
            let isOldCheckout = Self.isFullSHA(name)
            let isStaging = name.hasPrefix(".staging-") && Self.isFullSHA(String(name.dropFirst(9).prefix(40)))
            guard isOldCheckout || isStaging else { continue }
            try? fm.removeItem(at: root.appendingPathComponent(name))
        }
    }

    @discardableResult
    private static func git(_ arguments: [String], in directory: URL) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", directory.path] + arguments
        var environment = ProcessInfo.processInfo.environment
        environment["GIT_TERMINAL_PROMPT"] = "0"
        process.environment = environment
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            throw CheckoutError.git("git \(arguments.first ?? ""): \(error.localizedDescription)")
        }
        // Output is small (a SHA or an error line), so reading after exit cannot fill a pipe.
        process.waitUntilExit()
        let out = String(data: stdout.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        guard process.terminationStatus == 0 else {
            let err = String(data: stderr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            let message = err.trimmingCharacters(in: .whitespacesAndNewlines)
            throw CheckoutError.git("git \(arguments.first(where: { !$0.hasPrefix("-") && !$0.contains("=") }) ?? "") failed: \(message)")
        }
        return out
    }
}
