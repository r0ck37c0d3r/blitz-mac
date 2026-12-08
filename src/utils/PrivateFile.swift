import Darwin
import Foundation

/// Files that hold credential material: owner-only files (0600) in owner-only
/// directories (0700), created that way so no other user can read them at any point.
enum PrivateFile {
    static let fileMode: mode_t = 0o600
    static let directoryMode: mode_t = 0o700

    /// Creates `url` (and missing parents) as 0700. With `tightenExisting`, an
    /// existing directory is set to 0700 too; pass false for shared roots such
    /// as `~/.blitz`, where only the files inside are private.
    static func ensureDirectory(_ url: URL, tightenExisting: Bool = true) throws {
        let fm = FileManager.default
        try fm.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: Int(directoryMode)]
        )
        if tightenExisting {
            try fm.setAttributes([.posixPermissions: Int(directoryMode)], ofItemAtPath: url.path)
        }
    }

    /// Atomically replaces `url` with `data`. The temporary file is created
    /// with mode 0600 before any byte is written, then renamed into place.
    static func write(_ data: Data, to url: URL) throws {
        let tempURL = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        let fd = open(tempURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, fileMode)
        guard fd >= 0 else { throw posixError(path: tempURL.path) }
        var renamed = false
        defer {
            if !renamed { unlink(tempURL.path) }
        }

        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        // The umask can only remove bits from 0600; fchmod makes the mode exact.
        guard fchmod(fd, fileMode) == 0 else { throw posixError(path: tempURL.path) }
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try handle.close()

        guard rename(tempURL.path, url.path) == 0 else { throw posixError(path: url.path) }
        renamed = true
    }

    /// Creates `url` empty with mode 0600, truncating an existing file and
    /// setting its mode. For files that an external tool fills in afterwards
    /// (it reuses the file, so the content never lands in a wider-mode file).
    static func createEmpty(at url: URL) throws {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, fileMode)
        guard fd >= 0 else { throw posixError(path: url.path) }
        defer { close(fd) }
        guard fchmod(fd, fileMode) == 0 else { throw posixError(path: url.path) }
    }

    /// Sets an existing file to 0600, or an existing directory to 0700, when
    /// group or others have any access. Missing paths are ignored.
    static func tighten(_ url: URL) {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return }
        let type = info.st_mode & S_IFMT
        let target: mode_t
        switch type {
        case S_IFREG: target = fileMode
        case S_IFDIR: target = directoryMode
        default: return
        }
        if info.st_mode & 0o077 != 0 {
            chmod(url.path, target)
        }
    }

    private static func posixError(path: String) -> Error {
        let code = errno
        return NSError(
            domain: NSPOSIXErrorDomain,
            code: Int(code),
            userInfo: [
                NSFilePathErrorKey: path,
                NSLocalizedDescriptionKey: "\(path): \(String(cString: strerror(code)))",
            ]
        )
    }
}
