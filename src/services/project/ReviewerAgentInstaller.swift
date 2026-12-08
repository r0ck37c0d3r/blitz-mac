import CryptoKit
import Foundation

/// Installs the App Store review agent that ships inside the app into a project's
/// `.claude/app-store-review-agent/`, and links `.claude/agents/reviewer.md` to it.
///
/// No git and no network: the files come from `src/vendor/app-store-review-agent`
/// (bundled as `Blitz_Blitz.bundle/app-store-review-agent`). Blitz manages the folder:
/// when the bundled copy changes, files are overwritten, including local edits.
/// Projects opened by older Blitz versions hold a shallow `git clone` of the upstream
/// repository there; its `.git` directory is removed after checking the remote URL.
/// Nothing is written or deleted through a symbolic link: a project may ship `.claude`
/// or folders inside it as links that point outside the project.
enum ReviewerAgentInstaller {
    static let folderName = "app-store-review-agent"
    static let symlinkDestination = "../\(folderName)/agents/reviewer.md"
    /// Records which bundled version is installed and which files it wrote.
    static let markerName = ".blitz-bundle.json"

    /// Remote URLs older Blitz versions cloned from. A `.git` with any other remote is not ours.
    static let legacyRemoteURLs: Set<String> = [
        "https://github.com/blitzdotdev/app-store-review-agent.git",
        "https://github.com/blitzdotdev/app-store-review-agent",
    ]
    /// Upstream files a legacy clone has that the bundled copy does not ship.
    static let legacyOnlyPaths = ["install.sh", "SKILL.md", ".claude-plugin"]

    enum Outcome: Equatable {
        case installed
        case upToDate
        /// The folder is a git checkout of some other remote; left untouched.
        case skippedForeignCheckout
        /// `.claude`, the install folder or a folder inside it is a symbolic link; left untouched.
        case skippedSymlink
        case noBundledSource
        case failed
    }

    private struct Marker: Codable {
        var hash: String
        var files: [String]
    }

    static func bundledSource() -> URL? {
        Bundle.appResources.url(forResource: folderName, withExtension: nil)
    }

    @discardableResult
    static func install(projectDir: URL, source: URL? = bundledSource(), fileManager fm: FileManager = .default) -> Outcome {
        let claudeDir = projectDir.appendingPathComponent(".claude")
        let outcome = installFiles(claudeDir: claudeDir, source: source, fileManager: fm)
        let agentFile = claudeDir.appendingPathComponent(folderName).appendingPathComponent("agents/reviewer.md")
        if outcome != .skippedSymlink, isRegularFile(agentFile, fm) {
            ensureSymlink(claudeDir: claudeDir, fileManager: fm)
        }
        return outcome
    }

    private static func installFiles(claudeDir: URL, source: URL?, fileManager fm: FileManager) -> Outcome {
        let installDir = claudeDir.appendingPathComponent(folderName)

        guard let source, let files = sourceFiles(in: source, fileManager: fm), !files.isEmpty else {
            return .noBundledSource
        }
        if isSymlink(claudeDir, fm) || isSymlink(installDir, fm) {
            print("[ReviewerAgentInstaller] \(installDir.path) or its parent is a symbolic link; leaving it alone")
            return .skippedSymlink
        }

        let gitDir = installDir.appendingPathComponent(".git")
        var convertingLegacyClone = false
        if lexists(gitDir, fm) {
            guard isLegacyClone(gitDir: gitDir, fileManager: fm) else {
                print("[ReviewerAgentInstaller] \(installDir.path) is a git checkout of another remote; leaving it alone")
                return .skippedForeignCheckout
            }
            convertingLegacyClone = true
        }

        var contents: [String: Data] = [:]
        var hasher = SHA256()
        for path in files {
            guard let data = try? Data(contentsOf: source.appendingPathComponent(path)) else { continue }
            contents[path] = data
            hasher.update(data: Data(path.utf8))
            hasher.update(data: Data([0]))
            hasher.update(data: data)
        }
        let hash = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        let markerURL = installDir.appendingPathComponent(markerName)
        let previous = (try? Data(contentsOf: markerURL)).flatMap { try? JSONDecoder().decode(Marker.self, from: $0) }

        // Every folder a write or delete below would go through must be a real folder.
        let touched = Set(files + legacyOnlyPaths + (previous?.files ?? []).filter(isSafeRelativePath))
        if let link = touched.lazy.compactMap({ symlinkedFolder(in: $0, under: installDir, fm) }).first {
            print("[ReviewerAgentInstaller] \(link.path) is a symbolic link; leaving \(installDir.path) alone")
            return .skippedSymlink
        }

        if !convertingLegacyClone, previous?.hash == hash,
           files.allSatisfy({ isRegularFile(installDir.appendingPathComponent($0), fm) }) {
            return .upToDate
        }

        if convertingLegacyClone {
            try? fm.removeItem(at: gitDir)
            for path in legacyOnlyPaths {
                let url = installDir.appendingPathComponent(path)
                if lexists(url, fm) { try? fm.removeItem(at: url) }
            }
        }

        for path in files {
            guard let data = contents[path] else { continue }
            let target = installDir.appendingPathComponent(path)
            if isRegularFile(target, fm), (try? Data(contentsOf: target)) == data { continue }
            try? fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            if lexists(target, fm) { try? fm.removeItem(at: target) }
            do {
                try data.write(to: target, options: .atomic)
            } catch {
                print("[ReviewerAgentInstaller] Failed to write \(path): \(error)")
                return .failed
            }
        }

        // Remove files an earlier bundled version wrote that this one no longer ships.
        let current = Set(files)
        for path in previous?.files ?? [] where !current.contains(path) && isSafeRelativePath(path) {
            try? fm.removeItem(at: installDir.appendingPathComponent(path))
        }

        if let data = try? JSONEncoder().encode(Marker(hash: hash, files: files)) {
            try? data.write(to: markerURL, options: .atomic)
        }
        return .installed
    }

    /// Relative paths of the regular, non-hidden files under `source`, sorted.
    static func sourceFiles(in source: URL, fileManager fm: FileManager) -> [String]? {
        let root = source.resolvingSymlinksInPath().standardizedFileURL
        guard let enumerator = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return nil }
        let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        var paths: [String] = []
        for case let url as URL in enumerator {
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { continue }
            let path = url.standardizedFileURL.path
            guard path.hasPrefix(prefix) else { continue }
            paths.append(String(path.dropFirst(prefix.count)))
        }
        return paths.sorted()
    }

    /// True when `.git` is a directory whose config names only the old upstream remote.
    static func isLegacyClone(gitDir: URL, fileManager fm: FileManager) -> Bool {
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
        return !urls.isEmpty && urls.allSatisfy { legacyRemoteURLs.contains($0) }
    }

    /// Creates `.claude/agents/reviewer.md` when missing or a dangling link. A file or a
    /// working link the user put there is kept. Does nothing when `.claude` or
    /// `.claude/agents` is a symbolic link.
    static func ensureSymlink(claudeDir: URL, fileManager fm: FileManager) {
        let agentsDir = claudeDir.appendingPathComponent("agents")
        let link = agentsDir.appendingPathComponent("reviewer.md")
        guard !isSymlink(claudeDir, fm), !isSymlink(agentsDir, fm) else {
            print("[ReviewerAgentInstaller] \(agentsDir.path) or its parent is a symbolic link; not linking reviewer.md")
            return
        }
        if lexists(link, fm) {
            guard isSymlink(link, fm), !fm.fileExists(atPath: link.path) else { return }
            try? fm.removeItem(at: link)
        }
        try? fm.createDirectory(at: agentsDir, withIntermediateDirectories: true)
        try? fm.createSymbolicLink(atPath: link.path, withDestinationPath: symlinkDestination)
    }

    /// The first existing folder between `base` and `relativePath`'s file that is a symbolic link.
    private static func symlinkedFolder(in relativePath: String, under base: URL, _ fm: FileManager) -> URL? {
        var url = base
        for component in relativePath.split(separator: "/").dropLast() {
            url = url.appendingPathComponent(String(component))
            if isSymlink(url, fm) { return url }
        }
        return nil
    }

    private static func isSafeRelativePath(_ path: String) -> Bool {
        !path.isEmpty && !path.hasPrefix("/") && !path.split(separator: "/").contains("..")
    }

    private static func lexists(_ url: URL, _ fm: FileManager) -> Bool {
        (try? fm.attributesOfItem(atPath: url.path)) != nil
    }

    private static func isSymlink(_ url: URL, _ fm: FileManager) -> Bool {
        (try? fm.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType) == .typeSymbolicLink
    }

    private static func isRegularFile(_ url: URL, _ fm: FileManager) -> Bool {
        (try? fm.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType) == .typeRegular
    }
}
