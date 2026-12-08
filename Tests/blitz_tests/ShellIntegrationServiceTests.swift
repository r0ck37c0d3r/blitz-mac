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
