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

    let homeDirectory: URL
    let blitzRoot: URL
    let fileManager: FileManager
    private let authBridge: ASCAuthBridge
    private let loginShellPathProvider: () -> String?
    private let environment: [String: String]

    init(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        blitzRoot: URL = BlitzPaths.root,
        fileManager: FileManager = .default,
        environment: [String: String]? = nil,
        loginShellPathProvider: @escaping () -> String? = {
            ShellIntegrationService.defaultLoginShellPath()
        }
    ) {
        self.homeDirectory = homeDirectory
        self.blitzRoot = blitzRoot
        self.fileManager = fileManager
        // The app's environment only describes the real home: a service pointed at
        // another folder (tests) must never follow ZDOTDIR out of it.
        self.environment = environment ?? (
            homeDirectory.standardizedFileURL == FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL
                ? ProcessInfo.processInfo.environment
                : [:]
        )
        self.authBridge = ASCAuthBridge(blitzRoot: blitzRoot, fileManager: fileManager)
        self.loginShellPathProvider = loginShellPathProvider
    }

    var shellKind: ShellKind {
        Self.detectShellKind(loginShellPathProvider())
    }

    var isSupported: Bool {
        targetRCFile != nil
    }

    /// zsh reads `$ZDOTDIR/.zshrc` when the app's environment sets `ZDOTDIR`
    /// (a Finder launch usually does not), else `~/.zshrc`.
    private var zshDirectory: URL {
        if let zdotdir = environment["ZDOTDIR"], !zdotdir.isEmpty {
            return URL(fileURLWithPath: zdotdir, isDirectory: true)
        }
        return homeDirectory
    }

    /// Terminal.app and iTerm start login shells. Login bash reads the first of
    /// `~/.bash_profile`, `~/.bash_login`, `~/.profile` that exists, not `~/.bashrc`.
    private var bashLoginFiles: [URL] {
        [".bash_profile", ".bash_login", ".profile"].map { homeDirectory.appendingPathComponent($0) }
    }

    var targetRCFile: URL? {
        switch shellKind {
        case .zsh:
            return zshDirectory.appendingPathComponent(".zshrc")
        case .bash:
            // lstat-based, so a dangling link counts as existing (and then fails to resolve).
            return bashLoginFiles.first(where: { Self.entryExists($0) }) ?? bashLoginFiles[0]
        case .unsupported:
            return nil
        }
    }

    var targetRCFileLabel: String {
        guard let targetRCFile else { return "unsupported shell" }
        let home = homeDirectory.standardizedFileURL.path
        let path = targetRCFile.standardizedFileURL.path
        if path.hasPrefix(home + "/") {
            return "~/" + path.dropFirst(home.count + 1)
        }
        return path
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

        try forEachCollectingFirstError(managedRCFiles.filter { $0 != targetRCFile }) {
            try removeManagedBlock(from: $0)
        }
    }

    private func uninstall() throws {
        try forEachCollectingFirstError(managedRCFiles) { try removeManagedBlock(from: $0) }

        try? fileManager.removeItem(at: initScriptURL)

        let shellDirectory = initScriptURL.deletingLastPathComponent()
        if let contents = try? fileManager.contentsOfDirectory(atPath: shellDirectory.path), contents.isEmpty {
            try? fileManager.removeItem(at: shellDirectory)
        }
    }

    /// Runs `body` for every file, so one refused file does not stop the others,
    /// then throws the first error.
    private func forEachCollectingFirstError(_ files: [URL], _ body: (URL) throws -> Void) throws {
        var firstError: Error?
        for file in files {
            do { try body(file) } catch { if firstError == nil { firstError = error } }
        }
        if let firstError { throw firstError }
    }

    /// Every file Blitz writes, or older versions wrote, its block into.
    private var managedRCFiles: [URL] {
        var files = [zshDirectory.appendingPathComponent(".zshrc")]
        files.append(homeDirectory.appendingPathComponent(".zshrc"))
        files.append(contentsOf: bashLoginFiles)
        files.append(homeDirectory.appendingPathComponent(".bashrc"))
        var seen = Set<String>()
        return files.filter { seen.insert($0.standardizedFileURL.path).inserted }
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

    /// Adds Blitz's block to `rcFile`, or leaves the file alone when it already holds it.
    /// See `ShellRCBlocks` for what counts as a block and when the file is refused.
    private func upsertManagedBlock(in rcFile: URL) throws {
        let target = try resolvedRCFile(rcFile)
        let existing = try readBytes(target)
        let updated: [UInt8]?
        do {
            updated = try ShellRCBlocks.installing(into: existing)
        } catch let problem as ShellRCBlocks.Problem {
            throw ShellIntegrationError.strayMarkers(path: rcFile.path, problem: problem)
        }
        guard let updated else { return }
        try replaceContents(of: target, givenAs: rcFile, with: updated)
    }

    private func removeManagedBlock(from rcFile: URL) throws {
        guard Self.entryExists(rcFile) else { return }
        let target = try resolvedRCFile(rcFile)
        let existing = try readBytes(target)
        let updated: [UInt8]?
        do {
            updated = try ShellRCBlocks.uninstalling(from: existing)
        } catch let problem as ShellRCBlocks.Problem {
            throw ShellIntegrationError.strayMarkers(path: rcFile.path, problem: problem)
        }
        guard let updated else { return }
        try replaceContents(of: target, givenAs: rcFile, with: updated)
    }

    /// The file's bytes, or none when it does not exist. A file that exists but
    /// cannot be read is an error, never treated as empty.
    private func readBytes(_ target: URL) throws -> [UInt8] {
        guard Self.entryExists(target) else { return [] }
        return [UInt8](try Data(contentsOf: target))
    }

    /// Checks every precondition before the backup, so a refusal leaves no backup:
    /// a file the user made read-only is a deliberate lock and is never replaced.
    private func replaceContents(of target: URL, givenAs rcFile: URL, with bytes: [UInt8]) throws {
        if Self.entryExists(target), access(target.path, W_OK) != 0 {
            throw ShellIntegrationError.notWritable(path: target.path)
        }
        let targetFolder = target.deletingLastPathComponent()
        guard access(targetFolder.path, W_OK | X_OK) == 0 else {
            throw ShellIntegrationError.folderNotWritable(path: targetFolder.path)
        }
        // Backed up beside the rc file as given (beside a link, not in the dotfiles
        // repo it points into); if the backup fails, nothing is written.
        if Self.entryExists(rcFile) {
            let backupFolder = rcFile.deletingLastPathComponent()
            guard access(backupFolder.path, W_OK | X_OK) == 0 else {
                throw ShellIntegrationError.folderNotWritable(path: backupFolder.path)
            }
            try UserFileBackup.backUp(rcFile, fileManager: fileManager)
        }
        try writeAtomically(Data(bytes), to: target)
    }

    /// Resolves symbolic links (as in a dotfiles repo) with realpath semantics, so
    /// the write edits the file they name instead of replacing the link. A file that
    /// does not exist yet is returned as given; a link loop or a link to nothing is
    /// an error, and nothing is written.
    func resolvedRCFile(_ url: URL) throws -> URL {
        guard Self.entryExists(url) else { return url }
        guard let resolved = realpath(url.path, nil) else {
            throw ShellIntegrationError.unresolvedLink(path: url.path)
        }
        defer { free(resolved) }
        return URL(fileURLWithPath: String(cString: resolved))
    }

    /// True when anything (including a dangling link) is at `url`.
    private static func entryExists(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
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

/// Pure byte-level parsing and editing of Blitz's block in a shell rc file.
///
/// - A marker counts only when it is a whole line (a trailing `\r` is allowed).
/// - A block runs from a start line to the nearest end line with no other start
///   between, and its body lines must equal one of `knownBodies` (each line compared
///   without its trailing `\r`). Blitz has written one body since the integration
///   was added (commit ce3fdb4), so the set is exact.
/// - Anything else (orphan start or end, a second start before the end, another
///   body) is a `Problem`: the caller changes nothing.
/// - Removing a block deletes whole lines, from the first byte of the start line
///   through the terminator of the end line, plus the one empty line Blitz writes
///   before a block that follows other lines. No other byte is touched, so CRLF
///   files stay CRLF and non-UTF-8 bytes are kept.
enum ShellRCBlocks {
    static let startMarker = "# >>> Blitz shell integration >>>"
    static let endMarker = "# <<< Blitz shell integration <<<"

    /// The body Blitz writes now; must stay in `knownBodies`.
    static let currentBody = [
        #"if [ -f "$HOME/.blitz/shell/init.sh" ]; then"#,
        #"  . "$HOME/.blitz/shell/init.sh""#,
        "fi",
    ]

    /// Every body any Blitz version wrote between the markers.
    static let knownBodies: [[String]] = [currentBody]

    enum Problem: Error, Equatable {
        case orphanStart(line: Int)
        case orphanEnd(line: Int)
        case nestedStart(line: Int)
        case unknownBody(line: Int)

        var line: Int {
            switch self {
            case .orphanStart(let line), .orphanEnd(let line), .nestedStart(let line), .unknownBody(let line):
                return line
            }
        }
    }

    struct Line {
        let start: Int
        /// End of the text, before `\n` and one trailing `\r`.
        let contentEnd: Int
        /// End including the terminator.
        let end: Int
    }

    static func lines(_ bytes: [UInt8]) -> [Line] {
        var result: [Line] = []
        var lineStart = 0
        func add(_ end: Int, terminatorLength: Int) {
            var contentEnd = end - terminatorLength
            if contentEnd > lineStart, bytes[contentEnd - 1] == 0x0D { contentEnd -= 1 }
            result.append(Line(start: lineStart, contentEnd: contentEnd, end: end))
            lineStart = end
        }
        for index in bytes.indices where bytes[index] == 0x0A {
            add(index + 1, terminatorLength: 1)
        }
        if lineStart < bytes.count { add(bytes.count, terminatorLength: 0) }
        return result
    }

    /// Byte ranges of Blitz's blocks, each covering whole lines.
    static func blockRanges(in bytes: [UInt8]) throws -> [Range<Int>] {
        try blocks(in: bytes).map(\.range)
    }

    static func blocks(in bytes: [UInt8]) throws -> [(range: Range<Int>, body: [[UInt8]])] {
        let start = Array(startMarker.utf8)
        let end = Array(endMarker.utf8)
        let known = knownBodies.map { $0.map { Array($0.utf8) } }
        let all = lines(bytes)
        func text(_ line: Line) -> ArraySlice<UInt8> { bytes[line.start..<line.contentEnd] }

        var found: [(range: Range<Int>, body: [[UInt8]])] = []
        var openStart: Int?
        for (index, line) in all.enumerated() {
            let content = text(line)
            if content.elementsEqual(start) {
                if openStart != nil { throw Problem.nestedStart(line: index + 1) }
                openStart = index
            } else if content.elementsEqual(end) {
                guard let first = openStart else { throw Problem.orphanEnd(line: index + 1) }
                let body = all[(first + 1)..<index].map { Array(text($0)) }
                guard known.contains(body) else { throw Problem.unknownBody(line: first + 1) }
                found.append((all[first].start..<line.end, body))
                openStart = nil
            }
        }
        if let openStart { throw Problem.orphanStart(line: openStart + 1) }
        return found
    }

    /// The line terminator the file uses (from its first line), `\n` if it has none.
    static func lineEnding(of bytes: [UInt8]) -> [UInt8] {
        guard let newline = bytes.firstIndex(of: 0x0A) else { return [0x0A] }
        return newline > 0 && bytes[newline - 1] == 0x0D ? [0x0D, 0x0A] : [0x0A]
    }

    static func block(lineEnding eol: [UInt8]) -> [UInt8] {
        ([startMarker] + currentBody + [endMarker]).flatMap { Array($0.utf8) + eol }
    }

    static func removing(_ ranges: [Range<Int>], from bytes: [UInt8]) -> [UInt8] {
        var contents = bytes
        for range in ranges.reversed() {
            var lower = range.lowerBound
            // Blitz writes one empty line between the user's last line and its block.
            if lower >= 2, contents[lower - 1] == 0x0A {
                if contents[lower - 2] == 0x0A {
                    lower -= 1
                } else if lower >= 3, contents[lower - 2] == 0x0D, contents[lower - 3] == 0x0A {
                    lower -= 2
                }
            }
            contents.removeSubrange(lower..<range.upperBound)
        }
        return contents
    }

    /// The new contents with Blitz's block, or nil when the file already has it.
    /// Existing bytes are kept as a prefix: a missing final newline is added, then
    /// one empty line and the block.
    static func installing(into bytes: [UInt8]) throws -> [UInt8]? {
        let found = try blocks(in: bytes)
        let eol = lineEnding(of: bytes)
        if let first = found.first {
            let isCurrent = first.body == currentBody.map { Array($0.utf8) }
            if found.count == 1 && isCurrent { return nil }
            // Keep the first block (brought up to date in place), drop the others.
            var contents = removing(found.dropFirst().map(\.range), from: bytes)
            if !isCurrent {
                contents.replaceSubrange(first.range, with: block(lineEnding: eol))
            }
            return contents
        }
        if bytes.isEmpty { return block(lineEnding: eol) }
        var contents = bytes
        if contents.last != 0x0A { contents += eol }
        return contents + eol + block(lineEnding: eol)
    }

    /// The contents without Blitz's blocks, or nil when there are none.
    static func uninstalling(from bytes: [UInt8]) throws -> [UInt8]? {
        let ranges = try blockRanges(in: bytes)
        return ranges.isEmpty ? nil : removing(ranges, from: bytes)
    }
}

enum ShellIntegrationError: LocalizedError {
    case unsupportedShell(String)
    case strayMarkers(path: String, problem: ShellRCBlocks.Problem)
    case notWritable(path: String)
    case folderNotWritable(path: String)
    case unresolvedLink(path: String)

    var errorDescription: String? {
        switch self {
        case .unsupportedShell(let shellName):
            return "Automatic shell integration only supports zsh and bash. Detected \(shellName)."
        case .strayMarkers(let path, let problem):
            let detail: String
            switch problem {
            case .orphanStart:
                detail = "a Blitz start marker without an end marker"
            case .orphanEnd:
                detail = "a Blitz end marker without a start marker"
            case .nestedStart:
                detail = "a second Blitz start marker before the end marker"
            case .unknownBody:
                detail = "a Blitz block with lines Blitz did not write"
            }
            return "Blitz did not change \(path): line \(problem.line) has \(detail). "
                + "Remove the lines \"\(ShellRCBlocks.startMarker)\" and \"\(ShellRCBlocks.endMarker)\" "
                + "(and any Blitz lines between them) by hand, then turn shell integration on again."
        case .notWritable(let path):
            return "Blitz did not change \(path) because the file is read-only."
        case .folderNotWritable(let path):
            return "Blitz did not change the shell startup file because it cannot write to \(path)."
        case .unresolvedLink(let path):
            return "Blitz did not change \(path) because it is a symbolic link that does not lead to a file."
        }
    }
}
