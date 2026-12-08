import Darwin
import Foundation

struct ShellIntegrationService {
    enum ShellKind: Equatable {
        case zsh
        case bash
        case unsupported(String?)

        var displayName: String {
            switch self {
            case .zsh:
                return "zsh"
            case .bash:
                return "bash"
            case .unsupported(let path):
                let shellName = URL(fileURLWithPath: path ?? "").lastPathComponent
                return shellName.isEmpty ? "unknown shell" : shellName
            }
        }
    }

    private static let startMarker = "# >>> Blitz shell integration >>>"
    private static let endMarker = "# <<< Blitz shell integration <<<"

    let homeDirectory: URL
    let blitzRoot: URL
    let fileManager: FileManager
    private let authBridge: ASCAuthBridge
    private let loginShellPathProvider: () -> String?

    init(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        blitzRoot: URL = BlitzPaths.root,
        fileManager: FileManager = .default,
        loginShellPathProvider: @escaping () -> String? = {
            ShellIntegrationService.defaultLoginShellPath()
        }
    ) {
        self.homeDirectory = homeDirectory
        self.blitzRoot = blitzRoot
        self.fileManager = fileManager
        self.authBridge = ASCAuthBridge(blitzRoot: blitzRoot, fileManager: fileManager)
        self.loginShellPathProvider = loginShellPathProvider
    }

    var shellKind: ShellKind {
        Self.detectShellKind(loginShellPathProvider())
    }

    var isSupported: Bool {
        targetRCFile != nil
    }

    var targetRCFile: URL? {
        switch shellKind {
        case .zsh:
            return homeDirectory.appendingPathComponent(".zshrc")
        case .bash:
            return homeDirectory.appendingPathComponent(".bashrc")
        case .unsupported:
            return nil
        }
    }

    var targetRCFileLabel: String {
        guard let targetRCFile else { return "unsupported shell" }
        return "~/" + targetRCFile.lastPathComponent
    }

    var initScriptURL: URL {
        blitzRoot.appendingPathComponent("shell/init.sh")
    }

    func sync(enabled: Bool) throws {
        if enabled {
            try install()
        } else {
            try uninstall()
        }
    }

    private func install() throws {
        guard let targetRCFile else {
            throw ShellIntegrationError.unsupportedShell(shellKind.displayName)
        }

        try authBridge.installCLIShims()
        try writeInitScript()
        try upsertManagedBlock(in: targetRCFile)

        for extraRCFile in managedRCFiles where extraRCFile != targetRCFile {
            try removeManagedBlock(from: extraRCFile)
        }
    }

    private func uninstall() throws {
        for rcFile in managedRCFiles {
            try removeManagedBlock(from: rcFile)
        }

        try? fileManager.removeItem(at: initScriptURL)

        let shellDirectory = initScriptURL.deletingLastPathComponent()
        if let contents = try? fileManager.contentsOfDirectory(atPath: shellDirectory.path), contents.isEmpty {
            try? fileManager.removeItem(at: shellDirectory)
        }
    }

    private var managedRCFiles: [URL] {
        [
            homeDirectory.appendingPathComponent(".zshrc"),
            homeDirectory.appendingPathComponent(".bashrc"),
        ]
    }

    private func writeInitScript() throws {
        let shellDirectory = initScriptURL.deletingLastPathComponent()
        try fileManager.createDirectory(
            at: shellDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try? fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: shellDirectory.path)

        let binDirectory = blitzRoot.appendingPathComponent("bin").path
        let script = """
        #!/bin/sh
        BLITZ_BIN=\(shellQuote(binDirectory))

        case ":${PATH}:" in
            *":${BLITZ_BIN}:"*) ;;
            *) export PATH="${BLITZ_BIN}:$PATH" ;;
        esac
        """

        try script.write(to: initScriptURL, atomically: true, encoding: .utf8)
        try? fileManager.setAttributes([.posixPermissions: 0o644], ofItemAtPath: initScriptURL.path)
    }

    /// Adds the managed block to `rcFile`, or leaves the file alone when it already
    /// holds exactly one block identical to ours. A file that exists but cannot be
    /// read is an error, never treated as empty. The file is edited as bytes, so a
    /// non-UTF-8 byte elsewhere in it is kept as is.
    private func upsertManagedBlock(in rcFile: URL) throws {
        let target = resolvedRCFile(rcFile)
        let existing: [UInt8]
        if fileManager.fileExists(atPath: target.path) {
            existing = [UInt8](try Data(contentsOf: target))
        } else {
            existing = []
        }

        let block = Array(managedBlock().utf8)
        let blocks = Self.managedBlockRanges(in: existing)
        if blocks.count == 1, Array(existing[blocks[0]]) == block {
            return
        }

        var stripped = Self.removingManagedBlocks(from: existing)
        while let last = stripped.last, Self.isASCIIWhitespace(last) {
            stripped.removeLast()
        }
        let newContents = stripped.isEmpty
            ? block + [0x0A]
            : stripped + Array("\n\n".utf8) + block + [0x0A]
        // Backed up beside the rc file as given (beside a link, not in the dotfiles
        // repo it points into); if the backup fails, nothing is written.
        try UserFileBackup.backUp(rcFile, fileManager: fileManager)
        try writeAtomically(Data(newContents), to: target)
    }

    private func removeManagedBlock(from rcFile: URL) throws {
        let target = resolvedRCFile(rcFile)
        guard fileManager.fileExists(atPath: target.path) else { return }

        let existing = [UInt8](try Data(contentsOf: target))
        guard !Self.managedBlockRanges(in: existing).isEmpty else { return }

        var stripped = Self.removingManagedBlocks(from: existing)
        while let last = stripped.last, Self.isASCIIWhitespace(last) {
            stripped.removeLast()
        }
        if !stripped.isEmpty { stripped.append(0x0A) }
        try UserFileBackup.backUp(rcFile, fileManager: fileManager)
        try writeAtomically(Data(stripped), to: target)
    }

    /// Follows symbolic links (as in a dotfiles repo) to the file they name, so the
    /// write edits that file instead of replacing the link with a regular file.
    func resolvedRCFile(_ url: URL) -> URL {
        var current = url
        for _ in 0..<32 {
            guard let destination = try? fileManager.destinationOfSymbolicLink(atPath: current.path) else {
                return current
            }
            current = destination.hasPrefix("/")
                ? URL(fileURLWithPath: destination)
                : current.deletingLastPathComponent().appendingPathComponent(destination)
            current = current.standardizedFileURL
        }
        return current
    }

    /// Writes through a temporary file in the same folder and renames it over
    /// `target`, keeping the permission bits `target` had (0644 for a new file).
    private func writeAtomically(_ data: Data, to target: URL) throws {
        let mode = (try? fileManager.attributesOfItem(atPath: target.path)[.posixPermissions] as? NSNumber)?
            .uint16Value ?? 0o644
        let temporary = target.deletingLastPathComponent()
            .appendingPathComponent(".\(target.lastPathComponent).blitz-\(UUID().uuidString)")
        do {
            try data.write(to: temporary, options: .withoutOverwriting)
            try fileManager.setAttributes([.posixPermissions: NSNumber(value: mode)], ofItemAtPath: temporary.path)
            guard rename(temporary.path, target.path) == 0 else {
                throw CocoaError(.fileWriteUnknown, userInfo: [
                    NSFilePathErrorKey: target.path,
                    NSUnderlyingErrorKey: POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO),
                ])
            }
        } catch {
            try? fileManager.removeItem(at: temporary)
            throw error
        }
    }

    private func managedBlock() -> String {
        """
        \(Self.startMarker)
        if [ -f "$HOME/.blitz/shell/init.sh" ]; then
          . "$HOME/.blitz/shell/init.sh"
        fi
        \(Self.endMarker)
        """
    }

    private static func isASCIIWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
    }

    private static func firstRange(of needle: [UInt8], in haystack: [UInt8], from start: Int) -> Range<Int>? {
        guard !needle.isEmpty, haystack.count >= needle.count, start <= haystack.count - needle.count else {
            return nil
        }
        var index = start
        while index <= haystack.count - needle.count {
            if haystack[index] == needle[0], Array(haystack[index..<(index + needle.count)]) == needle {
                return index..<(index + needle.count)
            }
            index += 1
        }
        return nil
    }

    /// Byte ranges of each managed block, from the start marker to the end marker.
    static func managedBlockRanges(in bytes: [UInt8]) -> [Range<Int>] {
        let start = Array(startMarker.utf8)
        let end = Array(endMarker.utf8)
        var ranges: [Range<Int>] = []
        var cursor = 0
        while let startRange = firstRange(of: start, in: bytes, from: cursor),
              let endRange = firstRange(of: end, in: bytes, from: startRange.upperBound) {
            ranges.append(startRange.lowerBound..<endRange.upperBound)
            cursor = endRange.upperBound
        }
        return ranges
    }

    /// Removes each managed block with the newline before and after it, and folds
    /// the blank lines left at each cut to one. Bytes elsewhere are not touched.
    static func removingManagedBlocks(from bytes: [UInt8]) -> [UInt8] {
        var contents = bytes
        for range in managedBlockRanges(in: bytes).reversed() {
            var lower = range.lowerBound
            var upper = range.upperBound
            if lower > 0, contents[lower - 1] == 0x0A { lower -= 1 }
            if upper < contents.count, contents[upper] == 0x0A { upper += 1 }
            contents.removeSubrange(lower..<upper)
            // Fold runs of 3+ newlines at the cut into 2.
            var runStart = lower
            while runStart > 0, contents[runStart - 1] == 0x0A { runStart -= 1 }
            var runEnd = lower
            while runEnd < contents.count, contents[runEnd] == 0x0A { runEnd += 1 }
            if runEnd - runStart > 2 {
                contents.removeSubrange((runStart + 2)..<runEnd)
            }
        }
        return contents
    }

    private func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func detectShellKind(_ shellPath: String?) -> ShellKind {
        let shellName = URL(fileURLWithPath: shellPath ?? "").lastPathComponent
        switch shellName {
        case "zsh":
            return .zsh
        case "bash":
            return .bash
        default:
            return .unsupported(shellPath)
        }
    }

    private static func defaultLoginShellPath() -> String? {
        guard let entry = getpwuid(getuid()) else { return nil }
        let shellPath = String(cString: entry.pointee.pw_shell)
        return shellPath.isEmpty ? nil : shellPath
    }
}

enum ShellIntegrationError: LocalizedError {
    case unsupportedShell(String)

    var errorDescription: String? {
        switch self {
        case .unsupportedShell(let shellName):
            return "Automatic shell integration only supports zsh and bash. Detected \(shellName)."
        }
    }
}
