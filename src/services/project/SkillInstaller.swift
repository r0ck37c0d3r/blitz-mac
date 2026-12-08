import CryptoKit
import Darwin
import Foundation

/// Installs agent skill folders (`<root>/<name>/SKILL.md`, ...) and keeps them current.
///
/// Every skill name Blitz installs is Blitz-owned: the folder with that name is replaced
/// when Blitz's version changes, local edits included. Folders with other names are
/// never touched. Each folder Blitz writes carries `.blitz-skill.json` with a hash of the
/// files it wrote and a source label. On each run:
/// - marker hash equals the source hash and every source file is there: nothing is written;
/// - no marker (older versions wrote skills without one), content equals the source:
///   the marker is added (adopted);
/// - otherwise (marker hash differs, a file is missing, or no marker and the content
///   differs): replaced;
/// - not a folder, or an unmarked folder that contains a symbolic link: left alone.
/// A replacement is copied to a hidden sibling (`.<name>.blitz-<UUID>`) first and swapped
/// in with one rename; siblings a crash left behind are swept after 10 minutes.
/// `installAll` also removes marked folders of the same source (label up to `@`) that the
/// source no longer ships, so each destination must get each label family from one source.
/// Nothing is written through a symbolic link below `base`.
enum SkillInstaller {
    static let markerName = ".blitz-skill.json"
    /// Skills shipped in `src/resources/skills`; asc skills with these names are not installed.
    static let bundledSkillNames: Set<String> = [
        "asc-app-create-ui", "asc-iap-attach", "asc-privacy-nutrition-labels", "asc-team-key-create",
    ]
    /// The user's global skill folders (`~/.claude/skills`, `~/.agents/skills`).
    static var userGlobalSkillRoots: [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [home.appendingPathComponent(".claude/skills"), home.appendingPathComponent(".agents/skills")]
    }
    /// Leftover swap siblings younger than this are left alone (an install may be running).
    static let leftoverMinimumAge: TimeInterval = 600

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
    /// With `userSkillRoots`, a skill (other than `bundledSkillNames`) whose name the user
    /// has in one of those folders (see `userSkillNames`) is not installed, and a copy
    /// Blitz installed earlier is removed so it does not shadow the user's own.
    /// Marked folders whose marker source has this source's label family but whose name
    /// is not in `sourceRoot` are removed; an unreadable or empty `sourceRoot` changes nothing.
    static func installAll(
        from sourceRoot: URL,
        into destinations: [URL],
        base: URL,
        sourceLabel: String,
        skipNames: Set<String> = [],
        userSkillRoots: [URL]? = nil,
        fileManager fm: FileManager = .default
    ) {
        guard let entries = try? fm.contentsOfDirectory(at: sourceRoot, includingPropertiesForKeys: [.isDirectoryKey]) else { return }
        let shipped = entries.filter { url in
            var isDir: ObjCBool = false
            return !url.lastPathComponent.hasPrefix(".")
                && fm.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
        }
        guard !shipped.isEmpty else { return }
        let shippedNames = Set(shipped.map(\.lastPathComponent))
        let yielded = userSkillRoots.map { userSkillNames(in: $0, fileManager: fm) }?
            .subtracting(bundledSkillNames).subtracting(skipNames) ?? []
        let skills = shipped.filter { !skipNames.contains($0.lastPathComponent) && !yielded.contains($0.lastPathComponent) }

        for destination in destinations {
            guard ProjectPathGuard.isSafeToWrite(destination.appendingPathComponent("x"), under: base, fileManager: fm) else { continue }
            try? fm.createDirectory(at: destination, withIntermediateDirectories: true)
            sweepLeftovers(in: destination, fileManager: fm)
            for skill in skills {
                install(skill: skill, into: destination, base: base, sourceLabel: sourceLabel, fileManager: fm)
            }
            for name in yielded.intersection(shippedNames) {
                removeIfMarked(destination.appendingPathComponent(name), base: base, fm, reason: "the user has their own")
            }
            removeRetired(in: destination, shippedNames: shippedNames, sourceLabel: sourceLabel, base: base, fm)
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
        guard let sourceFiles = ReviewerAgentInstaller.sourceFiles(in: source, fileManager: fm),
              let sourceHash = contentHash(of: source, fileManager: fm) else { return .failed }

        if ProjectPathGuard.lexists(dest, fm) {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: dest.path, isDirectory: &isDir), isDir.boolValue else {
                print("[SkillInstaller] \(dest.path) is not a folder; leaving it alone")
                return .skippedNotAFolder
            }
            if let marker = readMarker(in: dest, fm) {
                if marker.hash == sourceHash,
                   sourceFiles.allSatisfy({ ProjectPathGuard.isRegularFile(dest.appendingPathComponent($0), fm) }) {
                    return .upToDate
                }
            } else if containsSymlink(dest, fm) {
                print("[SkillInstaller] \(dest.path) contains a symbolic link; leaving it alone")
                return .skippedSymlink
            } else if contentHash(of: dest, fileManager: fm) == sourceHash {
                return writeMarker(Marker(hash: sourceHash, source: sourceLabel), in: dest, fm) ? .adopted : .failed
            }
        }

        // Copy to a hidden sibling, then swap it in with one rename.
        let temp = swapSibling(for: name, in: destinationRoot)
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
                // No exchange (e.g. the volume lacks it): move the old folder aside, move the
                // new one in, and put the old one back if that fails. Either stays in place.
                let aside = swapSibling(for: name, in: destinationRoot)
                guard rename(dest.path, aside.path) == 0 else { throw posixError(dest) }
                guard rename(temp.path, dest.path) == 0 else {
                    let error = posixError(dest)
                    rename(aside.path, dest.path)
                    throw error
                }
                try? fm.removeItem(at: aside)
                return .installed
            }
            guard rename(temp.path, dest.path) == 0 else { throw posixError(dest) }
            return .installed
        } catch {
            try? fm.removeItem(at: temp)
            print("[SkillInstaller] Failed to install \(name) into \(destinationRoot.path): \(error)")
            return .failed
        }
    }

    /// Names of the skills in `roots` that Blitz did not install: entries that are
    /// symbolic links (never followed) or folders without a valid Blitz marker.
    /// Hidden entries and plain files are not skills. Missing roots are skipped.
    static func userSkillNames(in roots: [URL] = userGlobalSkillRoots, fileManager fm: FileManager = .default) -> Set<String> {
        var names: Set<String> = []
        for root in roots {
            for name in (try? fm.contentsOfDirectory(atPath: root.path)) ?? [] where !name.hasPrefix(".") {
                let entry = root.appendingPathComponent(name)
                if ProjectPathGuard.isSymlink(entry, fm) {
                    names.insert(name)
                } else if isRealDirectory(entry), readMarker(in: entry, fm) == nil {
                    names.insert(name)
                }
            }
        }
        return names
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

    /// True for a name `swapSibling` produces: `.` + skill name + `.blitz-` + an uppercase UUID.
    static func isSwapSiblingName(_ name: String) -> Bool {
        let marker = ".blitz-"
        guard name.hasPrefix("."), let range = name.range(of: marker, options: .backwards),
              range.lowerBound > name.index(after: name.startIndex) else { return false }
        let uuid = String(name[range.upperBound...])
        return uuid.count == 36 && UUID(uuidString: uuid)?.uuidString == uuid
    }

    /// Removes swap siblings (`isSwapSiblingName`, real folders only) in `root` whose
    /// inode last changed more than `leftoverMinimumAge` ago.
    static func sweepLeftovers(in root: URL, now: Date = Date(), fileManager fm: FileManager = .default) {
        for name in (try? fm.contentsOfDirectory(atPath: root.path)) ?? [] where isSwapSiblingName(name) {
            let url = root.appendingPathComponent(name)
            var info = stat()
            guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else { continue }
            // ctime, not mtime: a copy keeps the source's mtime, but ctime is always set by the system.
            let changed = Date(timeIntervalSince1970: TimeInterval(info.st_ctimespec.tv_sec))
            guard now.timeIntervalSince(changed) > leftoverMinimumAge else { continue }
            try? fm.removeItem(at: url)
        }
    }

    private static func swapSibling(for name: String, in root: URL) -> URL {
        root.appendingPathComponent(".\(name).blitz-\(UUID().uuidString)")
    }

    /// Removes the marked folders in `destination` whose marker source belongs to this
    /// source's label family and whose name the source no longer ships.
    private static func removeRetired(in destination: URL, shippedNames: Set<String>, sourceLabel: String, base: URL, _ fm: FileManager) {
        let family = labelFamily(sourceLabel)
        for name in (try? fm.contentsOfDirectory(atPath: destination.path)) ?? []
        where !name.hasPrefix(".") && !shippedNames.contains(name) {
            let folder = destination.appendingPathComponent(name)
            guard let marker = readMarker(in: folder, fm), labelFamily(marker.source) == family else { continue }
            removeIfMarked(folder, base: base, fm, reason: "no longer shipped by \(family)")
        }
    }

    private static func removeIfMarked(_ folder: URL, base: URL, _ fm: FileManager, reason: String) {
        guard ProjectPathGuard.isSafeToWrite(folder, under: base, fileManager: fm),
              readMarker(in: folder, fm) != nil else { return }
        print("[SkillInstaller] Removing \(folder.path): \(reason)")
        try? fm.removeItem(at: folder)
    }

    private static func labelFamily(_ label: String) -> String {
        String(label.prefix { $0 != "@" })
    }

    /// The marker of a real (not linked) folder, when it is a regular file that decodes.
    private static func readMarker(in folder: URL, _ fm: FileManager) -> Marker? {
        guard isRealDirectory(folder) else { return nil }
        let url = folder.appendingPathComponent(markerName)
        guard ProjectPathGuard.isRegularFile(url, fm), let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Marker.self, from: data)
    }

    private static func isRealDirectory(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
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

    private static func posixError(_ url: URL) -> Error {
        CocoaError(.fileWriteUnknown, userInfo: [
            NSFilePathErrorKey: url.path,
            NSUnderlyingErrorKey: POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO),
        ])
    }
}
