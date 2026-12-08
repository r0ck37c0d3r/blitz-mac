import Foundation

/// Copies of user files taken before Blitz changes them, written beside the file
/// as `<file name>.blitz-backup-<yyyyMMdd-HHmmss>` (UTC). The copy is exact (no
/// header, so a JSON backup stays valid) and has the source file's permission
/// bits. The newest `keepPerFile` backups of each file are kept.
enum UserFileBackup {
    static let keepPerFile = 3

    /// Marks a backup file name: `<file name>` + `suffixMarker` + stamp.
    static let suffixMarker = ".blitz-backup-"

    private static let lock = NSLock()
    private static let stampLength = 15 // yyyyMMdd-HHmmss

    /// Backs up the current contents of `url`. For a symbolic link the backup goes
    /// beside the link and holds the target's contents. Returns the backup, or nil
    /// when `url` does not exist. No new copy is made when the newest backup has the
    /// same contents (that backup is returned), or when one was already taken this
    /// second (the earlier one, holding the older state, is kept). Throws when the
    /// copy fails; callers must not change the file then.
    @discardableResult
    static func backUp(_ url: URL, fileManager: FileManager = .default) throws -> URL? {
        let source = url.standardizedFileURL
        guard fileManager.fileExists(atPath: source.path) else { return nil }
        let contents = try Data(contentsOf: source)
        let mode = (try? fileManager.attributesOfItem(atPath: source.path)[.posixPermissions] as? NSNumber)
            .map { mode_t($0.uint16Value) } ?? 0o600

        return try lock.withLock {
            let existing = backups(of: source, fileManager: fileManager)
            if let newest = existing.last, (try? Data(contentsOf: newest)) == contents {
                return newest
            }

            let backup = source.deletingLastPathComponent()
                .appendingPathComponent(source.lastPathComponent + suffixMarker + stamp(Date()))
            if fileManager.fileExists(atPath: backup.path) {
                return backup
            }
            try write(contents, to: backup, mode: mode)

            for old in (existing + [backup]).dropLast(keepPerFile) {
                try? fileManager.removeItem(at: old)
            }
            return backup
        }
    }

    /// Backups of `url` in its directory, oldest first.
    static func backups(of url: URL, fileManager: FileManager = .default) -> [URL] {
        let source = url.standardizedFileURL
        let directory = source.deletingLastPathComponent()
        let prefix = source.lastPathComponent + suffixMarker
        let names = (try? fileManager.contentsOfDirectory(atPath: directory.path)) ?? []
        return names
            .filter { name in
                guard name.hasPrefix(prefix), name.count == prefix.count + stampLength else { return false }
                return name.dropFirst(prefix.count).allSatisfy { $0.isASCII && ($0.isNumber || $0 == "-") }
            }
            .sorted()
            .map { directory.appendingPathComponent($0) }
    }

    /// Writes `data` to a new temporary file created with `mode`, then renames it to `url`.
    private static func write(_ data: Data, to url: URL, mode: mode_t) throws {
        let temporary = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw posixError(temporary) }
        var renamed = false
        defer { if !renamed { unlink(temporary.path) } }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try handle.write(contentsOf: data)
        guard fchmod(fd, mode & 0o7777) == 0 else { throw posixError(temporary) }
        try handle.close()
        guard rename(temporary.path, url.path) == 0 else { throw posixError(url) }
        renamed = true
    }

    private static func posixError(_ url: URL) -> Error {
        CocoaError(.fileWriteUnknown, userInfo: [
            NSFilePathErrorKey: url.path,
            NSUnderlyingErrorKey: POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO),
        ])
    }

    private static func stamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: date)
    }
}
