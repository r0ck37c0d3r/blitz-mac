import Foundation

/// Checks Blitz runs before it writes or deletes inside a project folder.
///
/// A cloned project can ship `.claude`, `.codex`, `.agents` or folders inside
/// them as symbolic links that point outside the project. Writing through such
/// a link changes files elsewhere on disk, so project writers skip the write
/// when any path component below the project folder is a symbolic link.
/// The project folder itself may be a link (imported projects are).
enum ProjectPathGuard {
    /// The first path component below `base`, down to and including `target`,
    /// that is a symbolic link. `nil` when there is none or `target` is not
    /// inside `base`.
    static func symlinkedComponent(of target: URL, under base: URL, fileManager fm: FileManager = .default) -> URL? {
        let basePath = base.standardizedFileURL.path
        let targetPath = target.standardizedFileURL.path
        let prefix = basePath.hasSuffix("/") ? basePath : basePath + "/"
        guard targetPath.hasPrefix(prefix) else { return nil }
        var url = base.standardizedFileURL
        for component in targetPath.dropFirst(prefix.count).split(separator: "/") {
            url = url.appendingPathComponent(String(component))
            if isSymlink(url, fm) { return url }
        }
        return nil
    }

    /// True when nothing between `base` and `target` (inclusive) is a symbolic
    /// link, and `target` is inside `base`. Logs one line when it refuses.
    static func isSafeToWrite(_ target: URL, under base: URL, fileManager fm: FileManager = .default) -> Bool {
        let basePath = base.standardizedFileURL.path
        let targetPath = target.standardizedFileURL.path
        guard targetPath.hasPrefix(basePath.hasSuffix("/") ? basePath : basePath + "/") else {
            print("[ProjectPathGuard] \(targetPath) is outside \(basePath); not writing")
            return false
        }
        if let link = symlinkedComponent(of: target, under: base, fileManager: fm) {
            print("[ProjectPathGuard] \(link.path) is a symbolic link; not writing \(targetPath)")
            return false
        }
        return true
    }

    /// True when `url` itself (not what it points to) exists.
    static func lexists(_ url: URL, _ fm: FileManager = .default) -> Bool {
        (try? fm.attributesOfItem(atPath: url.path)) != nil
    }

    static func isSymlink(_ url: URL, _ fm: FileManager = .default) -> Bool {
        (try? fm.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType) == .typeSymbolicLink
    }

    static func isRegularFile(_ url: URL, _ fm: FileManager = .default) -> Bool {
        (try? fm.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType) == .typeRegular
    }

    /// True when `gitDir` is a real directory whose `config` names at least one
    /// remote URL and only URLs from `remotes`.
    static func isCloneOf(_ remotes: Set<String>, gitDir: URL, fileManager fm: FileManager = .default) -> Bool {
        var isDir: ObjCBool = false
        guard !isSymlink(gitDir, fm),
              fm.fileExists(atPath: gitDir.path, isDirectory: &isDir), isDir.boolValue,
              let config = try? String(contentsOf: gitDir.appendingPathComponent("config"), encoding: .utf8)
        else { return false }
        let urls = config.split(whereSeparator: \.isNewline).compactMap { line -> String? in
            let parts = line.split(separator: "=", maxSplits: 1)
            guard parts.count == 2,
                  parts[0].trimmingCharacters(in: .whitespaces) == "url" else { return nil }
            return parts[1].trimmingCharacters(in: .whitespaces)
        }
        return !urls.isEmpty && urls.allSatisfy { remotes.contains($0) }
    }
}
