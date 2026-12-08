import Foundation

/// Adds the files Blitz writes into a project to the repository's `.git/info/exclude`,
/// so they do not show up as untracked changes.
///
/// Only when `<project>/.git` is a real directory (a worktree's `.git` file, a
/// symbolic link or a repository higher up are skipped). A path is added only when
/// it exists, nothing at or below it is tracked, and git does not ignore it already.
/// Entries go under one comment line and are never added twice.
enum GitExcludeWriter {
    static let header = "# Files Blitz writes for coding agents"
    /// Backups `UserFileBackup` writes beside a file Blitz changed.
    static let backupPattern = "*.blitz-backup-*"

    /// Paths relative to the project root; folders end with `/`.
    static func blitzPaths(projectDir: URL, fileManager fm: FileManager = .default) -> [String] {
        var paths = [
            ".mcp.json",
            "opencode.json",
            ".codex/config.toml",
            ".codex/rules/blitz.rules",
            ".claude/settings.local.json",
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

    /// Returns the entries added (`/`-anchored), or an empty list.
    @discardableResult
    static func update(projectDir: URL, fileManager fm: FileManager = .default) -> [String] {
        let gitDir = projectDir.appendingPathComponent(".git")
        var isDir: ObjCBool = false
        guard !ProjectPathGuard.isSymlink(gitDir, fm),
              fm.fileExists(atPath: gitDir.path, isDirectory: &isDir), isDir.boolValue else { return [] }
        let excludeFile = gitDir.appendingPathComponent("info/exclude")
        guard ProjectPathGuard.isSafeToWrite(excludeFile, under: projectDir, fileManager: fm) else { return [] }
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
        var candidates = blitzPaths(projectDir: projectDir, fileManager: fm)
            .filter { !existingLines.contains("/" + $0) }
        let patterns = existingLines.contains(backupPattern) ? [] : [backupPattern]
        guard !candidates.isEmpty || !patterns.isEmpty else { return [] }
        candidates = filterUntrackedUnignored(candidates, projectDir: projectDir)
        let entries = patterns + candidates.map { "/" + $0 }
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

    /// The candidates nothing is tracked at or below and git does not already ignore.
    private static func filterUntrackedUnignored(_ paths: [String], projectDir: URL) -> [String] {
        guard !paths.isEmpty else { return [] }
        var candidates = paths
        // Tracked: anything at or below the path is in the index.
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
        guard !candidates.isEmpty else { return [] }

        return candidates
    }

    /// Runs git synchronously; nil when it cannot run or exits with another status.
    private static func git(_ arguments: [String], in directory: URL, okStatuses: Set<Int32> = [0]) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", directory.path] + arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return nil
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard okStatuses.contains(process.terminationStatus) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
