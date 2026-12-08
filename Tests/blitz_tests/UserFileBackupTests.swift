import Foundation
import Testing
@testable import Blitz

private func makeBackupFixture() throws -> (dir: URL, file: URL) {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("user-file-backup-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return (dir, dir.appendingPathComponent("settings.json"))
}

private func mode(_ url: URL) throws -> Int? {
    (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue
}

@Test func userFileBackupWritesExactCopyBesideFileWithSameMode() throws {
    let fm = FileManager.default
    let (dir, file) = try makeBackupFixture()
    defer { try? fm.removeItem(at: dir) }
    let json = Data("{\"a\": 1}\n".utf8)
    try json.write(to: file)
    try fm.setAttributes([.posixPermissions: 0o640], ofItemAtPath: file.path)

    let backup = try #require(try UserFileBackup.backUp(file))

    #expect(try Data(contentsOf: backup) == json)
    #expect(backup.deletingLastPathComponent().standardizedFileURL == dir.standardizedFileURL)
    let name = backup.lastPathComponent
    #expect(name.hasPrefix("settings.json" + UserFileBackup.suffixMarker))
    #expect(name.count == "settings.json".count + UserFileBackup.suffixMarker.count + 15)
    #expect(try mode(backup) == 0o640)
}

@Test func userFileBackupReturnsNilForMissingFile() throws {
    let (dir, file) = try makeBackupFixture()
    defer { try? FileManager.default.removeItem(at: dir) }
    #expect(try UserFileBackup.backUp(file) == nil)
    #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
}

@Test func userFileBackupOfSymlinkGoesBesideTheLinkWithTargetContents() throws {
    let fm = FileManager.default
    let (dir, file) = try makeBackupFixture()
    defer { try? fm.removeItem(at: dir) }
    let elsewhere = dir.appendingPathComponent("repo", isDirectory: true)
    try fm.createDirectory(at: elsewhere, withIntermediateDirectories: true)
    let target = elsewhere.appendingPathComponent("real.json")
    try "target contents".write(to: target, atomically: true, encoding: .utf8)
    try fm.createSymbolicLink(at: file, withDestinationURL: target)

    let backup = try #require(try UserFileBackup.backUp(file))
    #expect(backup.deletingLastPathComponent().standardizedFileURL == dir.standardizedFileURL)
    #expect(try String(contentsOf: backup, encoding: .utf8) == "target contents")
    #expect((try? fm.destinationOfSymbolicLink(atPath: backup.path)) == nil)
    #expect(try fm.contentsOfDirectory(atPath: elsewhere.path) == ["real.json"])
}

@Test func userFileBackupOfSymlinkTakesTheTargetsMode() throws {
    let fm = FileManager.default
    let (dir, file) = try makeBackupFixture()
    defer { try? fm.removeItem(at: dir) }
    let target = dir.appendingPathComponent("dotfiles-zshrc")
    try "export TOKEN=x\n".write(to: target, atomically: true, encoding: .utf8)
    try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
    try fm.createSymbolicLink(at: file, withDestinationURL: target)

    let backup = try #require(try UserFileBackup.backUp(file))
    #expect(try mode(backup) == 0o600)

    // Special bits are never copied onto a backup.
    let plain = dir.appendingPathComponent("plain.sh")
    try "echo".write(to: plain, atomically: true, encoding: .utf8)
    try fm.setAttributes([.posixPermissions: 0o4750], ofItemAtPath: plain.path)
    let plainBackup = try #require(try UserFileBackup.backUp(plain))
    #expect(try mode(plainBackup) == 0o750)
}

@Test func userFileBackupPruningKeepsTheOldestAndNewestTwo() {
    let names = (1...5).map { URL(fileURLWithPath: "/x/f.blitz-backup-2020010\($0)-120000") }
    #expect(UserFileBackup.prunable(Array(names.prefix(3))).isEmpty)
    #expect(UserFileBackup.prunable(names) == [names[1], names[2]])
}

@Test func userFileBackupSkipsIdenticalContentsAndKeepsOldestPlusNewest() throws {
    let fm = FileManager.default
    let (dir, file) = try makeBackupFixture()
    defer { try? fm.removeItem(at: dir) }
    let prefix = "settings.json" + UserFileBackup.suffixMarker
    for day in 1...4 {
        try "old \(day)".write(to: dir.appendingPathComponent("\(prefix)2020010\(day)-120000"), atomically: true, encoding: .utf8)
    }
    // Names that only look similar are never touched.
    let unrelated = [
        "other.json" + UserFileBackup.suffixMarker + "20200101-120000",
        "settings.json" + UserFileBackup.suffixMarker + "notes",
        "xsettings.json" + UserFileBackup.suffixMarker + "20200101-120000",
    ]
    for name in unrelated {
        try "keep".write(to: dir.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }

    // Same contents as the newest backup: nothing new.
    try "old 4".write(to: file, atomically: true, encoding: .utf8)
    #expect(try UserFileBackup.backUp(file)?.lastPathComponent == "\(prefix)20200104-120000")
    #expect(UserFileBackup.backups(of: file).count == 4)

    try "new".write(to: file, atomically: true, encoding: .utf8)
    let fresh = try #require(try UserFileBackup.backUp(file))
    let kept = UserFileBackup.backups(of: file)
    #expect(kept.count == UserFileBackup.keepPerFile)
    #expect(kept.last == fresh)
    // The oldest (the pre-Blitz original) survives any number of later rewrites.
    #expect(kept.map(\.lastPathComponent) == ["\(prefix)20200101-120000", "\(prefix)20200104-120000", fresh.lastPathComponent])
    for name in unrelated {
        #expect(fm.fileExists(atPath: dir.appendingPathComponent(name).path))
    }
}

@Test func userFileBackupThrowsWhenTheCopyFails() throws {
    let fm = FileManager.default
    let (dir, file) = try makeBackupFixture()
    defer {
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
        try? fm.removeItem(at: dir)
    }
    try "x".write(to: file, atomically: true, encoding: .utf8)
    try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)
    #expect(throws: (any Error).self) { try UserFileBackup.backUp(file) }
}
