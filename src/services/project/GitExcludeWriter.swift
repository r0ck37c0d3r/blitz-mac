import Foundation

/// Adds files Blitz writes into a project to the repository's exclude file
/// (`git rev-parse --git-path info/exclude`), so they do not show up as untracked changes.
///
/// Two kinds of entries:
/// - files Blitz owns outright, always: the rules file, `.codex/rules/blitz.rules`, the
///   reviewer agent, marker-managed skill folders, and the `*.blitz-backup-*` pattern;
/// - config files (`.mcp.json`, `opencode.json`, `.codex/config.toml`,
///   `.claude/settings.local.json`) only at the moment Blitz creates them
///   (`addCreatedFiles`). A config file the user wrote, which Blitz only merged its
///   entries into, is never excluded, so it stays visible in `git status`.
///
/// Works for worktrees, submodules and projects in a subfolder of a repository
/// (entries are anchored at the repository's top level). Git runs with a clean
/// environment (no inherited `GIT_*`), no prompts and a timeout; it is not run at all
/// when the developer tools are missing (`/usr/bin/git` would ask to install them).
/// A path is added only when it exists, nothing at or below it is tracked, and git
/// does not ignore it already. Entries go under one comment line and are never added twice.
enum GitExcludeWriter {
    static let header = "# Files Blitz writes for coding agents"
    /// Backups `UserFileBackup` writes beside a file Blitz changed.
    static let backupPattern = "*.blitz-backup-*"
    /// Config files excluded only when Blitz created them.
    static let configFiles = [".mcp.json", "opencode.json", ".codex/config.toml", ".claude/settings.local.json"]

    private static let lock = NSLock()

    /// Paths Blitz owns outright, relative to the project root; folders end with `/`.
    static func blitzPaths(projectDir: URL, fileManager fm: FileManager = .default) -> [String] {
        var paths = [
            ".codex/rules/blitz.rules",
            ".claude/rules/blitz.md",
            ".claude/\(ReviewerAgentInstaller.folderName)/",
            ".claude/agents/reviewer.md",
        ]
        for root in [".claude/skills", ".agents/skills"] {
            let dir = projectDir.appendingPathComponent(root)
            guard !ProjectPathGuard.isSymlink(dir, fm),
                  let names = try? fm.contentsOfDirectory(atPath: dir.path) else { continue }
            for name in names.sorted() where !name.hasPrefix(".")
                && SkillInstaller.isBlitzManaged(dir.appendingPathComponent(name), fileManager: fm) {
                paths.append("\(root)/\(name)/")
            }
        }
        return paths.filter { ProjectPathGuard.lexists(projectDir.appendingPathComponent($0), fm) }
    }

    /// Adds Blitz-owned paths and the backup pattern. Returns the entries added.
    @discardableResult
    static func update(projectDir: URL, fileManager fm: FileManager = .default) -> [String] {
        add(blitzPaths(projectDir: projectDir, fileManager: fm), backupPattern: true, projectDir: projectDir, fileManager: fm)
    }

    /// Adds config files Blitz has just created (paths relative to the project root).
    @discardableResult
    static func addCreatedFiles(_ paths: [String], projectDir: URL, fileManager fm: FileManager = .default) -> [String] {
        let existing = paths.filter { ProjectPathGuard.lexists(projectDir.appendingPathComponent($0), fm) }
        return add(existing, backupPattern: true, projectDir: projectDir, fileManager: fm)
    }

    private static func add(_ paths: [String], backupPattern addPattern: Bool, projectDir: URL, fileManager fm: FileManager) -> [String] {
        guard developerToolsAvailable,
              let repo = repository(for: projectDir) else { return [] }
        lock.lock()
        defer { lock.unlock() }

        let excludeFile = repo.excludeFile
        guard !ProjectPathGuard.isSymlink(excludeFile.deletingLastPathComponent(), fm) else { return [] }
        if ProjectPathGuard.lexists(excludeFile, fm), !ProjectPathGuard.isRegularFile(excludeFile, fm) { return [] }

        // "" only when the file is absent; an unreadable file is left unchanged.
        var existing = ""
        if ProjectPathGuard.lexists(excludeFile, fm) {
            guard let text = try? String(contentsOf: excludeFile, encoding: .utf8) else {
                print("[GitExcludeWriter] \(excludeFile.path) is not readable as UTF-8; leaving it unchanged")
                return []
            }
            existing = text
        }
        let existingLines = Set(existing.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) })
        var candidates = paths.filter { !existingLines.contains("/" + repo.prefix + $0) }
        let patterns = addPattern && !existingLines.contains(backupPattern) ? [backupPattern] : []
        guard !candidates.isEmpty || !patterns.isEmpty else { return [] }
        candidates = filterUntrackedUnignored(candidates, projectDir: projectDir)
        let entries = patterns + candidates.map { "/" + repo.prefix + $0 }
        guard !entries.isEmpty else { return [] }
        var lines = existing.isEmpty ? [] : existing.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        if let headerIndex = lines.firstIndex(of: header) {
            var insertAt = headerIndex + 1
            while insertAt < lines.count, !lines[insertAt].trimmingCharacters(in: .whitespaces).isEmpty,
                  !lines[insertAt].hasPrefix("#") { insertAt += 1 }
            lines.insert(contentsOf: entries, at: insertAt)
        } else {
            if let last = lines.last, !last.trimmingCharacters(in: .whitespaces).isEmpty { lines.append("") }
            lines.append(header)
            lines.append(contentsOf: entries)
        }
        do {
            try fm.createDirectory(at: excludeFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            try (lines.joined(separator: "\n") + "\n").write(to: excludeFile, atomically: true, encoding: .utf8)
        } catch {
            print("[GitExcludeWriter] Failed to update \(excludeFile.path): \(error)")
            return []
        }
        return entries
    }

    /// The exclude file and the project's path from the repository's top level
    /// (`""` at the top, else ending with `/`); nil outside a repository.
    static func repository(for projectDir: URL) -> (excludeFile: URL, prefix: String)? {
        guard let output = git(["rev-parse", "--show-prefix", "--git-path", "info/exclude"], in: projectDir) else { return nil }
        let lines = output.components(separatedBy: "\n")
        guard lines.count >= 2, !lines[1].isEmpty else { return nil }
        let prefix = lines[0]
        let path = lines[1]
        let excludeFile = path.hasPrefix("/")
            ? URL(fileURLWithPath: path)
            : projectDir.appendingPathComponent(path)
        return (excludeFile.standardizedFileURL, prefix)
    }

    /// The candidates nothing is tracked at or below and git does not already ignore.
    private static func filterUntrackedUnignored(_ paths: [String], projectDir: URL) -> [String] {
        guard !paths.isEmpty else { return [] }
        var candidates = paths
        // Tracked: anything at or below the path is in the index (paths relative to the project).
        guard let tracked = git(["ls-files", "-z", "--"] + candidates, in: projectDir) else { return [] }
        let trackedFiles = tracked.split(separator: "\0").map(String.init)
        candidates.removeAll { path in
            trackedFiles.contains { $0 == path || (path.hasSuffix("/") && $0.hasPrefix(path)) }
        }
        guard !candidates.isEmpty else { return [] }
        // Already ignored (exit status 1 with no output means none are).
        let ignored = git(["check-ignore", "-z", "--"] + candidates, in: projectDir, okStatuses: [0, 1]) ?? ""
        let ignoredPaths = Set(ignored.split(separator: "\0").map { String($0).trimmingCharacters(in: CharacterSet(charactersIn: "/")) })
        candidates.removeAll { ignoredPaths.contains($0.trimmingCharacters(in: CharacterSet(charactersIn: "/"))) }
        return candidates
    }

    /// False when `xcode-select -p` fails: there are no developer tools, and running
    /// `/usr/bin/git` would open the Command Line Tools install dialog.
    static let developerToolsAvailable: Bool = run("/usr/bin/xcode-select", ["-p"]) != nil

    private static func git(_ arguments: [String], in directory: URL, okStatuses: Set<Int32> = [0]) -> String? {
        run("/usr/bin/git", ["-C", directory.path] + arguments, okStatuses: okStatuses)
    }

    /// Runs a tool synchronously with no inherited `GIT_*` variables, no terminal prompts
    /// and a timeout; nil when it cannot run, times out or exits with another status.
    private static func run(_ executable: String, _ arguments: [String], okStatuses: Set<Int32> = [0],
                            timeout: TimeInterval = 15) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
        environment["GIT_TERMINAL_PROMPT"] = "0"
        process.environment = environment
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do {
            try process.run()
        } catch {
            return nil
        }
        let collected = Collected()
        let readDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            collected.data = output.fileHandleForReading.readDataToEndOfFile()
            readDone.signal()
        }
        if exited.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            _ = exited.wait(timeout: .now() + 2)
            print("[GitExcludeWriter] \(executable) \(arguments.joined(separator: " ")) timed out")
            return nil
        }
        guard readDone.wait(timeout: .now() + 2) == .success,
              okStatuses.contains(process.terminationStatus) else { return nil }
        return String(data: collected.data, encoding: .utf8)
    }

    private final class Collected: @unchecked Sendable {
        var data = Data()
    }
}
