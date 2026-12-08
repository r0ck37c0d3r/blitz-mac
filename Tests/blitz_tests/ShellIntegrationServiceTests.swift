import Foundation
import Testing
@testable import Blitz

@Test func testShellIntegrationInstallsAndRemovesManagedZshBlock() throws {
    let fileManager = FileManager.default
    let home = fileManager.temporaryDirectory
        .appendingPathComponent("shell-integration-home-\(UUID().uuidString)", isDirectory: true)
    let blitzRoot = home.appendingPathComponent(".blitz", isDirectory: true)

    try fileManager.createDirectory(at: home, withIntermediateDirectories: true)
    defer { try? fileManager.removeItem(at: home) }

    let shellService = ShellIntegrationService(
        homeDirectory: home,
        blitzRoot: blitzRoot,
        fileManager: fileManager,
        loginShellPathProvider: { "/bin/zsh" }
    )

    try shellService.sync(enabled: true)

    let zshrc = home.appendingPathComponent(".zshrc")
    let zshrcContents = try String(contentsOf: zshrc, encoding: .utf8)
    #expect(zshrcContents.contains("Blitz shell integration"))
    #expect(zshrcContents.contains(". \"$HOME/.blitz/shell/init.sh\""))

    let initScript = try String(contentsOf: shellService.initScriptURL, encoding: .utf8)
    #expect(initScript.contains("BLITZ_BIN"))
    #expect(initScript.contains(".blitz/bin"))
    #expect(FileManager.default.isExecutableFile(atPath: blitzRoot.appendingPathComponent("bin/asc").path))

    try shellService.sync(enabled: false)

    let cleanedZshrc = try String(contentsOf: zshrc, encoding: .utf8)
    #expect(!cleanedZshrc.contains("Blitz shell integration"))
    #expect(!fileManager.fileExists(atPath: shellService.initScriptURL.path))
}

private func makeShellHome() throws -> (home: URL, service: ShellIntegrationService) {
    let home = FileManager.default.temporaryDirectory
        .appendingPathComponent("shell-integration-home-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    let service = ShellIntegrationService(
        homeDirectory: home,
        blitzRoot: home.appendingPathComponent(".blitz", isDirectory: true),
        loginShellPathProvider: { "/bin/zsh" }
    )
    return (home, service)
}

@Test func testShellIntegrationWritesThroughSymlinkedRCFileAndKeepsItsMode() throws {
    let fm = FileManager.default
    let (home, service) = try makeShellHome()
    defer { try? fm.removeItem(at: home) }
    let dotfiles = home.appendingPathComponent("dotfiles", isDirectory: true)
    try fm.createDirectory(at: dotfiles, withIntermediateDirectories: true)
    let target = dotfiles.appendingPathComponent("zshrc")
    try "export FOO=1\n".write(to: target, atomically: true, encoding: .utf8)
    try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
    let link = home.appendingPathComponent(".zshrc")
    try fm.createSymbolicLink(atPath: link.path, withDestinationPath: "dotfiles/zshrc")

    try service.sync(enabled: true)

    #expect(try fm.destinationOfSymbolicLink(atPath: link.path) == "dotfiles/zshrc")
    let contents = try String(contentsOf: target, encoding: .utf8)
    #expect(contents.hasPrefix("export FOO=1\n"))
    #expect(contents.contains("Blitz shell integration"))
    let mode = try fm.attributesOfItem(atPath: target.path)[.posixPermissions] as? NSNumber
    #expect(mode?.intValue == 0o600)

    try service.sync(enabled: false)
    #expect(try fm.destinationOfSymbolicLink(atPath: link.path) == "dotfiles/zshrc")
    #expect(try String(contentsOf: target, encoding: .utf8) == "export FOO=1\n")
}

@Test func testShellIntegrationSkipsWriteWhenBlockIsAlreadyPresent() throws {
    let fm = FileManager.default
    let (home, service) = try makeShellHome()
    defer { try? fm.removeItem(at: home) }
    let zshrc = home.appendingPathComponent(".zshrc")
    try "alias ll='ls -l'\n".write(to: zshrc, atomically: true, encoding: .utf8)

    try service.sync(enabled: true)
    let first = try fm.attributesOfItem(atPath: zshrc.path)[.systemFileNumber] as? NSNumber
    let firstContents = try Data(contentsOf: zshrc)
    try service.sync(enabled: true)
    let second = try fm.attributesOfItem(atPath: zshrc.path)[.systemFileNumber] as? NSNumber

    // An atomic rewrite would give the file a new inode.
    #expect(first != nil && first == second)
    #expect(try Data(contentsOf: zshrc) == firstContents)
}

@Test func testShellIntegrationKeepsNonUTF8BytesInRCFile() throws {
    let fm = FileManager.default
    let (home, service) = try makeShellHome()
    defer { try? fm.removeItem(at: home) }
    let zshrc = home.appendingPathComponent(".zshrc")
    let original = Data("# caf".utf8) + Data([0xE9]) + Data("\nexport A=1\n".utf8)
    try original.write(to: zshrc)

    try service.sync(enabled: true)
    let installed = try Data(contentsOf: zshrc)
    #expect(installed.starts(with: Data("# caf".utf8) + Data([0xE9]) + Data("\nexport A=1".utf8)))
    #expect(installed.range(of: Data("Blitz shell integration".utf8)) != nil)

    try service.sync(enabled: false)
    #expect(try Data(contentsOf: zshrc) == original)
}

@Test func testShellIntegrationFailsWithoutWritingWhenRCFileIsUnreadable() throws {
    let fm = FileManager.default
    let (home, service) = try makeShellHome()
    defer { try? fm.removeItem(at: home) }
    let zshrc = home.appendingPathComponent(".zshrc")
    try "export KEEP=1\n".write(to: zshrc, atomically: true, encoding: .utf8)
    try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: zshrc.path)
    defer { try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: zshrc.path) }

    #expect(throws: (any Error).self) { try service.sync(enabled: true) }

    try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: zshrc.path)
    #expect(try String(contentsOf: zshrc, encoding: .utf8) == "export KEEP=1\n")
}

@Test func testShellIntegrationBacksUpRCFileBeforeChangingIt() throws {
    let fm = FileManager.default
    let (home, service) = try makeShellHome()
    defer { try? fm.removeItem(at: home) }
    let zshrc = home.appendingPathComponent(".zshrc")
    try "export ORIGINAL=1\n".write(to: zshrc, atomically: true, encoding: .utf8)

    try service.sync(enabled: true)
    let afterInstall = UserFileBackup.backups(of: zshrc)
    #expect(afterInstall.count == 1)
    #expect(afterInstall.first?.deletingLastPathComponent().standardizedFileURL == home.standardizedFileURL)
    #expect(try String(contentsOf: afterInstall[0], encoding: .utf8) == "export ORIGINAL=1\n")

    // Nothing changes on the second run, so no new backup.
    try service.sync(enabled: true)
    #expect(UserFileBackup.backups(of: zshrc) == afterInstall)
}

@Test func testShellIntegrationBacksUpSymlinkedRCFileBesideTheLink() throws {
    let fm = FileManager.default
    let (home, service) = try makeShellHome()
    defer { try? fm.removeItem(at: home) }
    let dotfiles = home.appendingPathComponent("dotfiles", isDirectory: true)
    try fm.createDirectory(at: dotfiles, withIntermediateDirectories: true)
    let target = dotfiles.appendingPathComponent("zshrc")
    try "export FROM_REPO=1\n".write(to: target, atomically: true, encoding: .utf8)
    let link = home.appendingPathComponent(".zshrc")
    try fm.createSymbolicLink(atPath: link.path, withDestinationPath: "dotfiles/zshrc")

    try service.sync(enabled: true)

    let backups = UserFileBackup.backups(of: link)
    #expect(backups.count == 1)
    #expect(try String(contentsOf: backups[0], encoding: .utf8) == "export FROM_REPO=1\n")
    #expect(UserFileBackup.backups(of: target).isEmpty)
}

@Test func testShellIntegrationDoesNotWriteWhenBackupFails() throws {
    let fm = FileManager.default
    let (home, service) = try makeShellHome()
    defer { try? fm.removeItem(at: home) }
    let zshrc = home.appendingPathComponent(".zshrc")
    try "export ORIGINAL=1\n".write(to: zshrc, atomically: true, encoding: .utf8)
    // The Blitz folder exists, but a read-only home folder stops the backup beside the rc file.
    try fm.createDirectory(at: home.appendingPathComponent(".blitz"), withIntermediateDirectories: true)
    try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: home.path)
    defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: home.path) }

    #expect(throws: (any Error).self) { try service.sync(enabled: true) }
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: home.path)
    #expect(try String(contentsOf: zshrc, encoding: .utf8) == "export ORIGINAL=1\n")
}

// MARK: - Block parsing (pure, over bytes)

private let blockLF = ShellRCBlocks.block(lineEnding: [0x0A])
private let blockCRLF = ShellRCBlocks.block(lineEnding: [0x0D, 0x0A])
private func b(_ s: String) -> [UInt8] { Array(s.utf8) }

private struct StrayCase {
    let name: String
    let bytes: [UInt8]
    let problem: ShellRCBlocks.Problem
}

private let strayCases: [StrayCase] = [
    StrayCase(name: "orphan start",
              bytes: b("export A=1\n\(ShellRCBlocks.startMarker)\nexport MINE=1\n"),
              problem: .orphanStart(line: 2)),
    StrayCase(name: "orphan end",
              bytes: b("export A=1\n\(ShellRCBlocks.endMarker)\nexport B=2\n"),
              problem: .orphanEnd(line: 2)),
    StrayCase(name: "orphan start before a whole block",
              bytes: b("\(ShellRCBlocks.startMarker)\nexport MINE=1\n") + blockLF,
              problem: .nestedStart(line: 3)),
    StrayCase(name: "unknown body",
              bytes: b("\(ShellRCBlocks.startMarker)\nexport MINE=1\n\(ShellRCBlocks.endMarker)\n"),
              problem: .unknownBody(line: 1)),
    StrayCase(name: "block plus a later orphan end",
              bytes: blockLF + b("export B=2\n\(ShellRCBlocks.endMarker)\n"),
              problem: .orphanEnd(line: 7)),
]

@Test func testShellRCBlocksRefusesStrayMarkers() throws {
    for item in strayCases {
        #expect(throws: item.problem, "\(item.name) install") { try ShellRCBlocks.installing(into: item.bytes) }
        #expect(throws: item.problem, "\(item.name) uninstall") { try ShellRCBlocks.uninstalling(from: item.bytes) }
    }
}

@Test func testShellRCBlocksIgnoresMarkerTextInsideALine() throws {
    let user = b("echo '\(ShellRCBlocks.startMarker)' # doc\nexport A=1\necho \"\(ShellRCBlocks.endMarker)\"\n")
    #expect(try ShellRCBlocks.uninstalling(from: user) == nil)
    let installed = try #require(try ShellRCBlocks.installing(into: user))
    #expect(Array(installed.prefix(user.count)) == user)
    #expect(try ShellRCBlocks.uninstalling(from: installed) == user)
}

private struct RoundTripCase {
    let name: String
    /// The user's file before Blitz.
    let before: [UInt8]
    /// The file with Blitz's block as some version (or a hand edit) left it.
    let withBlock: [UInt8]
    /// The file after uninstall.
    let after: [UInt8]
}

private let nonUTF8: [UInt8] = [0xE9, 0xFF, 0x80]

private let roundTripCases: [RoundTripCase] = [
    RoundTripCase(name: "single-newline neighbours",
                  before: b("export A=1\nexport B=2\n"),
                  withBlock: b("export A=1\n") + blockLF + b("export B=2\n"),
                  after: b("export A=1\nexport B=2\n")),
    RoundTripCase(name: "CRLF neighbours, no final newline",
                  before: b("a\r\nb"),
                  withBlock: b("a\r\n") + blockCRLF + b("b"),
                  after: b("a\r\nb")),
    RoundTripCase(name: "CRLF with Blitz's blank line",
                  before: b("a\r\n"),
                  withBlock: b("a\r\n\r\n") + blockCRLF,
                  after: b("a\r\n")),
    RoundTripCase(name: "block at file start",
                  before: b("export B=2\n"),
                  withBlock: blockLF + b("export B=2\n"),
                  after: b("export B=2\n")),
    RoundTripCase(name: "blank line at file start is the user's",
                  before: b("\nexport B=2\n"),
                  withBlock: b("\n") + blockLF + b("export B=2\n"),
                  after: b("\nexport B=2\n")),
    RoundTripCase(name: "block at file end with Blitz's blank line",
                  before: b("export A=1\n"),
                  withBlock: b("export A=1\n\n") + blockLF,
                  after: b("export A=1\n")),
    RoundTripCase(name: "block is the whole file",
                  before: [],
                  withBlock: blockLF,
                  after: []),
    RoundTripCase(name: "end marker without final newline",
                  before: b("export A=1\n"),
                  withBlock: b("export A=1\n\n") + blockLF.dropLast(),
                  after: b("export A=1\n")),
    RoundTripCase(name: "two blocks",
                  before: b("a\n\nb\n"),
                  withBlock: b("a\n\n") + blockLF + b("\nb\n\n") + blockLF,
                  after: b("a\n\nb\n")),
    RoundTripCase(name: "non-UTF-8 bytes around the block",
                  before: b("# caf") + nonUTF8 + b("\n") + nonUTF8 + b("\n"),
                  withBlock: b("# caf") + nonUTF8 + b("\n") + blockLF + nonUTF8 + b("\n"),
                  after: b("# caf") + nonUTF8 + b("\n") + nonUTF8 + b("\n")),
    RoundTripCase(name: "block with CRLF body in an LF file",
                  before: b("a\n"),
                  withBlock: b("a\n") + blockCRLF,
                  after: b("a\n")),
]

@Test func testShellRCBlocksUninstallKeepsUserBytesExactly() throws {
    for item in roundTripCases {
        #expect(try ShellRCBlocks.uninstalling(from: item.withBlock) == item.after, "\(item.name)")
    }
}

@Test func testShellRCBlocksInstallAppendsAfterUserBytesAndRoundTrips() throws {
    let inputs: [(String, [UInt8], [UInt8])] = [
        ("LF", b("export A=1\n"), b("export A=1\n")),
        ("no final newline", b("export A=1"), b("export A=1\n")),
        ("CRLF", b("a\r\nb\r\n"), b("a\r\nb\r\n")),
        ("trailing blank lines", b("a\n\n\n"), b("a\n\n\n")),
        ("empty", [], []),
        ("non-UTF-8", b("x") + nonUTF8 + b("\n"), b("x") + nonUTF8 + b("\n")),
    ]
    for (name, before, afterUninstall) in inputs {
        let installed = try #require(try ShellRCBlocks.installing(into: before), "\(name)")
        #expect(Array(installed.prefix(before.count)) == before, "\(name) keeps the user's bytes as a prefix")
        #expect(try ShellRCBlocks.installing(into: installed) == nil, "\(name) second run changes nothing")
        #expect(try ShellRCBlocks.uninstalling(from: installed) == afterUninstall, "\(name) uninstall")
        if before.contains(0x0D) {
            #expect(!installed.enumerated().contains { $0.element == 0x0A && ($0.offset == 0 || installed[$0.offset - 1] != 0x0D) },
                    "\(name) stays CRLF")
        }
    }
}

@Test func testShellRCBlocksInstallKeepsOneOfTwoBlocks() throws {
    let file = b("a\n\n") + blockLF + b("\nb\n\n") + blockLF
    let fixed = try #require(try ShellRCBlocks.installing(into: file))
    #expect(fixed == b("a\n\n") + blockLF + b("\nb\n"))
    #expect(try ShellRCBlocks.installing(into: fixed) == nil)
}

// MARK: - Service behaviour on disk

private func zshrcService(_ home: URL, env: [String: String] = [:], shell: String = "/bin/zsh") -> ShellIntegrationService {
    ShellIntegrationService(
        homeDirectory: home,
        blitzRoot: home.appendingPathComponent(".blitz", isDirectory: true),
        environment: env,
        loginShellPathProvider: { shell }
    )
}

@Test func testShellIntegrationRefusesStrayMarkersWithoutWritingOrAppending() throws {
    let fm = FileManager.default
    let (home, _) = try makeShellHome()
    defer { try? fm.removeItem(at: home) }
    let service = zshrcService(home)
    let zshrc = home.appendingPathComponent(".zshrc")
    for item in strayCases {
        try Data(item.bytes).write(to: zshrc)
        do {
            try service.sync(enabled: true)
            Issue.record("\(item.name): install did not throw")
        } catch {
            #expect(error.localizedDescription.contains(zshrc.path), "\(item.name)")
            #expect(error.localizedDescription.contains("by hand"), "\(item.name)")
        }
        #expect(try Data(contentsOf: zshrc) == Data(item.bytes), "\(item.name) install")
        #expect(throws: (any Error).self) { try service.sync(enabled: false) }
        #expect(try Data(contentsOf: zshrc) == Data(item.bytes), "\(item.name) uninstall")
        #expect(UserFileBackup.backups(of: zshrc).isEmpty, "\(item.name) leaves no backup")
    }
}

@Test func testShellIntegrationUninstallOnDiskKeepsUserBytes() throws {
    let fm = FileManager.default
    let (home, _) = try makeShellHome()
    defer { try? fm.removeItem(at: home) }
    let service = zshrcService(home)
    let zshrc = home.appendingPathComponent(".zshrc")
    for item in roundTripCases where !item.withBlock.isEmpty {
        try Data(item.withBlock).write(to: zshrc)
        try service.sync(enabled: false)
        #expect(try Data(contentsOf: zshrc) == Data(item.after), "\(item.name)")
    }
}

@Test func testShellIntegrationRefusesReadOnlyRCFileAndLeavesNoBackup() throws {
    let fm = FileManager.default
    let (home, _) = try makeShellHome()
    defer { try? fm.removeItem(at: home) }
    let service = zshrcService(home)
    let zshrc = home.appendingPathComponent(".zshrc")
    try "export LOCKED=1\n".write(to: zshrc, atomically: true, encoding: .utf8)
    try fm.setAttributes([.posixPermissions: 0o444], ofItemAtPath: zshrc.path)
    defer { try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: zshrc.path) }

    #expect(throws: ShellIntegrationError.self) { try service.sync(enabled: true) }
    #expect(try String(contentsOf: zshrc, encoding: .utf8) == "export LOCKED=1\n")
    #expect(UserFileBackup.backups(of: zshrc).isEmpty)
    let mode = try fm.attributesOfItem(atPath: zshrc.path)[.posixPermissions] as? NSNumber
    #expect(mode?.intValue == 0o444)

    // Uninstall of a locked file holding Blitz's block is refused too.
    try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: zshrc.path)
    let locked = Data("export LOCKED=1\n\n".utf8) + Data(blockLF)
    try locked.write(to: zshrc)
    try fm.setAttributes([.posixPermissions: 0o444], ofItemAtPath: zshrc.path)
    #expect(throws: ShellIntegrationError.self) { try service.sync(enabled: false) }
    #expect(try Data(contentsOf: zshrc) == locked)
    #expect(UserFileBackup.backups(of: zshrc).isEmpty)
}

@Test func testShellIntegrationRefusesSymlinkLoopAndDanglingLink() throws {
    let fm = FileManager.default
    let (home, _) = try makeShellHome()
    defer { try? fm.removeItem(at: home) }
    let service = zshrcService(home)
    let zshrc = home.appendingPathComponent(".zshrc")

    try fm.createSymbolicLink(atPath: zshrc.path, withDestinationPath: ".zshrc-loop")
    try fm.createSymbolicLink(atPath: home.appendingPathComponent(".zshrc-loop").path, withDestinationPath: ".zshrc")
    #expect(throws: ShellIntegrationError.self) { try service.sync(enabled: true) }
    #expect(try fm.destinationOfSymbolicLink(atPath: zshrc.path) == ".zshrc-loop")

    try fm.removeItem(at: zshrc)
    try fm.createSymbolicLink(atPath: zshrc.path, withDestinationPath: "dotfiles/missing")
    #expect(throws: ShellIntegrationError.self) { try service.sync(enabled: true) }
    #expect(try fm.destinationOfSymbolicLink(atPath: zshrc.path) == "dotfiles/missing")
    #expect(!fm.fileExists(atPath: home.appendingPathComponent("dotfiles").path))
}

@Test func testShellIntegrationBashUsesLoginFileAndUninstallCleansAll() throws {
    let fm = FileManager.default
    let (home, _) = try makeShellHome()
    defer { try? fm.removeItem(at: home) }
    let service = zshrcService(home, shell: "/bin/bash")

    // None exists: ~/.bash_profile is created.
    #expect(service.targetRCFileLabel == "~/.bash_profile")
    try service.sync(enabled: true)
    let bashProfile = home.appendingPathComponent(".bash_profile")
    #expect(try Data(contentsOf: bashProfile) == Data(blockLF))
    try fm.removeItem(at: bashProfile)

    // ~/.profile exists: the block goes there, not into a new ~/.bash_profile.
    let profile = home.appendingPathComponent(".profile")
    try "export P=1\n".write(to: profile, atomically: true, encoding: .utf8)
    // An older version wrote to ~/.bashrc.
    let bashrc = home.appendingPathComponent(".bashrc")
    let oldBashrc = Data("alias x=y\n\n".utf8) + Data(blockLF)
    try oldBashrc.write(to: bashrc)

    #expect(service.targetRCFileLabel == "~/.profile")
    try service.sync(enabled: true)
    #expect(!fm.fileExists(atPath: bashProfile.path))
    #expect(try Data(contentsOf: profile) == Data("export P=1\n\n".utf8) + Data(blockLF))
    #expect(try String(contentsOf: bashrc, encoding: .utf8) == "alias x=y\n")

    try oldBashrc.write(to: bashrc)
    try service.sync(enabled: false)
    #expect(try String(contentsOf: profile, encoding: .utf8) == "export P=1\n")
    #expect(try String(contentsOf: bashrc, encoding: .utf8) == "alias x=y\n")
}

@Test func testShellIntegrationHonoursZDOTDIR() throws {
    let fm = FileManager.default
    let (home, _) = try makeShellHome()
    defer { try? fm.removeItem(at: home) }
    let zdot = home.appendingPathComponent("zdot", isDirectory: true)
    try fm.createDirectory(at: zdot, withIntermediateDirectories: true)
    let service = zshrcService(home, env: ["ZDOTDIR": zdot.path])

    #expect(service.targetRCFileLabel == "~/zdot/.zshrc")
    try service.sync(enabled: true)
    #expect(try Data(contentsOf: zdot.appendingPathComponent(".zshrc")) == Data(blockLF))
    #expect(!fm.fileExists(atPath: home.appendingPathComponent(".zshrc").path))
    try service.sync(enabled: false)
    #expect(try Data(contentsOf: zdot.appendingPathComponent(".zshrc")).isEmpty)
}

@Test func testShellIntegrationSecondRunWritesNothingAndMakesNoBackup() throws {
    let fm = FileManager.default
    let (home, _) = try makeShellHome()
    defer { try? fm.removeItem(at: home) }
    let service = zshrcService(home)
    let zshrc = home.appendingPathComponent(".zshrc")
    try Data(b("a\r\n")).write(to: zshrc)
    try service.sync(enabled: true)
    let backups = UserFileBackup.backups(of: zshrc)
    let inode = try fm.attributesOfItem(atPath: zshrc.path)[.systemFileNumber] as? NSNumber
    try service.sync(enabled: true)
    #expect(UserFileBackup.backups(of: zshrc) == backups)
    #expect(try fm.attributesOfItem(atPath: zshrc.path)[.systemFileNumber] as? NSNumber == inode)
    #expect(try Data(contentsOf: zshrc) == Data(b("a\r\n\r\n") + blockCRLF))
}
