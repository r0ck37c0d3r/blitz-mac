import CryptoKit
import Darwin
import Foundation

/// Installs agent skill folders (`<root>/<name>/SKILL.md`, ...) and keeps them current.
///
/// Every skill name Blitz installs is Blitz-owned: the folder with that name is replaced
/// when Blitz's version changes, local edits included. Folders with other names are
/// never touched. Each folder Blitz writes carries `.blitz-skill.json` with a hash of the
/// files it wrote. On each run:
/// - marker hash equals the source hash: nothing is written;
/// - no marker (older versions wrote skills without one), content equals the source:
///   the marker is added (adopted);
/// - otherwise (marker hash differs, or no marker and the content differs): replaced;
/// - not a folder, or an unmarked folder that contains a symbolic link: left alone.
/// A replacement is copied to a hidden sibling first and swapped in with one rename.
/// Nothing is written through a symbolic link below `base`.
enum SkillInstaller {
    static let markerName = ".blitz-skill.json"
    /// Skills shipped in `src/resources/skills`; asc skills with these names are not installed.
    static let bundledSkillNames: Set<String> = [
        "asc-app-create-ui", "asc-iap-attach", "asc-privacy-nutrition-labels", "asc-team-key-create",
    ]

    enum Outcome: Equatable {
        case installed
        case upToDate
        case adopted
        case skippedNotAFolder
        case skippedSymlink
        case failed
    }

    private struct Marker: Codable {
        var hash: String
        var source: String
    }

    /// Installs every skill folder in `sourceRoot` into each destination root.
    /// Names in `skipNames` are not installed from this source.
    static func installAll(
        from sourceRoot: URL,
        into destinations: [URL],
        base: URL,
        sourceLabel: String,
        skipNames: Set<String> = [],
        fileManager fm: FileManager = .default
    ) {
        guard let entries = try? fm.contentsOfDirectory(at: sourceRoot, includingPropertiesForKeys: [.isDirectoryKey]) else { return }
        let skills = entries.filter { url in
            var isDir: ObjCBool = false
            return !url.lastPathComponent.hasPrefix(".")
                && !skipNames.contains(url.lastPathComponent)
                && fm.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
        }
        for destination in destinations {
            guard ProjectPathGuard.isSafeToWrite(destination.appendingPathComponent("x"), under: base, fileManager: fm) else { continue }
            try? fm.createDirectory(at: destination, withIntermediateDirectories: true)
            for skill in skills {
                install(skill: skill, into: destination, base: base, sourceLabel: sourceLabel, fileManager: fm)
            }
        }
    }

    @discardableResult
    static func install(
        skill source: URL,
        into destinationRoot: URL,
        base: URL,
        sourceLabel: String,
        fileManager fm: FileManager = .default
    ) -> Outcome {
        let name = source.lastPathComponent
        let dest = destinationRoot.appendingPathComponent(name)
        guard ProjectPathGuard.isSafeToWrite(dest, under: base, fileManager: fm) else { return .skippedSymlink }
        guard let sourceHash = contentHash(of: source, fileManager: fm) else { return .failed }

        if ProjectPathGuard.lexists(dest, fm) {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: dest.path, isDirectory: &isDir), isDir.boolValue else {
                print("[SkillInstaller] \(dest.path) is not a folder; leaving it alone")
                return .skippedNotAFolder
            }
            let markerURL = dest.appendingPathComponent(markerName)
            if ProjectPathGuard.isRegularFile(markerURL, fm),
               let data = try? Data(contentsOf: markerURL),
               let marker = try? JSONDecoder().decode(Marker.self, from: data) {
                if marker.hash == sourceHash { return .upToDate }
            } else if containsSymlink(dest, fm) {
                print("[SkillInstaller] \(dest.path) contains a symbolic link; leaving it alone")
                return .skippedSymlink
            } else if contentHash(of: dest, fileManager: fm) == sourceHash {
                return writeMarker(Marker(hash: sourceHash, source: sourceLabel), in: dest, fm) ? .adopted : .failed
            }
        }

        // Copy to a hidden sibling, then swap it in with one rename.
        let temp = destinationRoot.appendingPathComponent(".\(name).blitz-\(UUID().uuidString)")
        do {
            try fm.createDirectory(at: destinationRoot, withIntermediateDirectories: true)
            try fm.copyItem(at: source, to: temp)
            guard writeMarker(Marker(hash: sourceHash, source: sourceLabel), in: temp, fm) else {
                try? fm.removeItem(at: temp)
                return .failed
            }
            if ProjectPathGuard.lexists(dest, fm) {
                // Atomic exchange; `temp` then holds the old folder.
                if renamex_np(temp.path, dest.path, UInt32(RENAME_SWAP)) == 0 {
                    try? fm.removeItem(at: temp)
                    return .installed
                }
                try fm.removeItem(at: dest)
            }
            try fm.moveItem(at: temp, to: dest)
            return .installed
        } catch {
            try? fm.removeItem(at: temp)
            print("[SkillInstaller] Failed to install \(name) into \(destinationRoot.path): \(error)")
            return .failed
        }
    }

    /// SHA-256 over the sorted relative paths and contents of the regular, non-hidden
    /// files in `folder` (the marker is hidden, so it is not part of the hash).
    static func contentHash(of folder: URL, fileManager fm: FileManager = .default) -> String? {
        guard let files = ReviewerAgentInstaller.sourceFiles(in: folder, fileManager: fm), !files.isEmpty else { return nil }
        var hasher = SHA256()
        for path in files {
            guard let data = try? Data(contentsOf: folder.appendingPathComponent(path)) else { return nil }
            hasher.update(data: Data(path.utf8))
            hasher.update(data: Data([0]))
            hasher.update(data: data)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// True when `folder` holds a Blitz skill marker.
    static func isBlitzManaged(_ folder: URL, fileManager fm: FileManager = .default) -> Bool {
        ProjectPathGuard.isRegularFile(folder.appendingPathComponent(markerName), fm)
    }

    private static func writeMarker(_ marker: Marker, in folder: URL, _ fm: FileManager) -> Bool {
        let url = folder.appendingPathComponent(markerName)
        if ProjectPathGuard.lexists(url, fm), !ProjectPathGuard.isRegularFile(url, fm) { return false }
        guard let data = try? JSONEncoder().encode(marker) else { return false }
        return (try? data.write(to: url, options: .atomic)) != nil
    }

    private static func containsSymlink(_ folder: URL, _ fm: FileManager) -> Bool {
        guard let enumerator = fm.enumerator(at: folder, includingPropertiesForKeys: [.isSymbolicLinkKey]) else { return false }
        for case let url as URL in enumerator where ProjectPathGuard.isSymlink(url, fm) { return true }
        return false
    }
}
