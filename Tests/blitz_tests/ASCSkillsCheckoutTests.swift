import Foundation
import Testing
@testable import Blitz

/// A bare repo with two commits, standing in for the GitHub remote.
private struct LocalRemote {
    let directory: URL
    let remote: URL
    let first: String
    let second: String

    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("blitz-asc-skills-\(UUID().uuidString)", isDirectory: true)
        let work = directory.appendingPathComponent("work")
        remote = directory.appendingPathComponent("remote.git")
        try FileManager.default.createDirectory(at: work.appendingPathComponent("skills/one"), withIntermediateDirectories: true)
        try Self.git(["init", "--quiet", "-b", "main"], in: work)
        try "first".write(to: work.appendingPathComponent("skills/one/SKILL.md"), atomically: true, encoding: .utf8)
        try Self.git(["add", "."], in: work)
        try Self.git(["-c", "user.name=t", "-c", "user.email=t@t", "commit", "--quiet", "-m", "1"], in: work)
        first = try Self.git(["rev-parse", "HEAD"], in: work)
        try FileManager.default.createDirectory(at: work.appendingPathComponent("skills/two"), withIntermediateDirectories: true)
        try "second".write(to: work.appendingPathComponent("skills/two/SKILL.md"), atomically: true, encoding: .utf8)
        try Self.git(["add", "."], in: work)
        try Self.git(["-c", "user.name=t", "-c", "user.email=t@t", "commit", "--quiet", "-m", "2"], in: work)
        second = try Self.git(["rev-parse", "HEAD"], in: work)
        try Self.git(["clone", "--quiet", "--bare", work.path, remote.path], in: directory)
    }

    func checkout(_ commit: String) -> ASCSkillsCheckout {
        ASCSkillsCheckout(root: directory.appendingPathComponent("asc-skills"), remote: remote.path, commit: commit)
    }

    @discardableResult
    static func git(_ args: [String], in dir: URL) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = ["-C", dir.path] + args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        let text = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        guard p.terminationStatus == 0 else { throw ASCSkillsCheckout.CheckoutError.git("test git \(args) failed") }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

@Test func ascSkillsCheckoutFetchesThePinnedCommitNotTheNewestOne() throws {
    let remote = try LocalRemote()
    defer { try? FileManager.default.removeItem(at: remote.directory) }
    let checkout = remote.checkout(remote.first)

    let dir = try checkout.ensure()
    #expect(dir.lastPathComponent == remote.first)
    #expect(checkout.isInstalled())
    let fm = FileManager.default
    #expect(fm.fileExists(atPath: checkout.skillsDirectory.appendingPathComponent("one/SKILL.md").path))
    #expect(!fm.fileExists(atPath: checkout.skillsDirectory.appendingPathComponent("two").path))
    // No staging folder is left behind.
    #expect(Set(try fm.contentsOfDirectory(atPath: checkout.root.path)) == [remote.first, ".lock"])
}

@Test func ascSkillsCheckoutSecondRunDoesNotFetch() throws {
    let remote = try LocalRemote()
    defer { try? FileManager.default.removeItem(at: remote.directory) }
    let checkout = remote.checkout(remote.first)
    try checkout.ensure()

    // With the remote gone, only a run that skips the fetch can succeed.
    try FileManager.default.removeItem(at: remote.remote)
    #expect(throws: Never.self) { try checkout.ensure() }
}

@Test func ascSkillsCheckoutFailsCleanlyForUnknownOrInvalidCommits() throws {
    let remote = try LocalRemote()
    defer { try? FileManager.default.removeItem(at: remote.directory) }

    let unknown = remote.checkout(String(repeating: "0", count: 39) + "1")
    #expect(throws: ASCSkillsCheckout.CheckoutError.self) { try unknown.ensure() }
    #expect(!unknown.isInstalled())
    let leftovers = ((try? FileManager.default.contentsOfDirectory(atPath: unknown.root.path)) ?? []).filter { $0 != ".lock" }
    #expect(leftovers.isEmpty)

    let invalid = remote.checkout("main")
    #expect(throws: ASCSkillsCheckout.CheckoutError.invalidCommit("main")) { try invalid.ensure() }
}

@Test func ascSkillsCheckoutRemovesTheOldPinWhenANewOneIsInstalled() throws {
    let remote = try LocalRemote()
    defer { try? FileManager.default.removeItem(at: remote.directory) }
    try remote.checkout(remote.first).ensure()
    let unrelated = remote.directory.appendingPathComponent("asc-skills/notes.txt")
    try "keep".write(to: unrelated, atomically: true, encoding: .utf8)

    let newer = remote.checkout(remote.second)
    try newer.ensure()

    let names = Set(try FileManager.default.contentsOfDirectory(atPath: newer.root.path))
    #expect(names == [remote.second, "notes.txt", ".lock"])
    #expect(FileManager.default.fileExists(atPath: newer.skillsDirectory.appendingPathComponent("two/SKILL.md").path))
}

@Test func ascSkillsCheckoutConcurrentEnsureCallsAllSucceedWithOneCheckout() async throws {
    let remote = try LocalRemote()
    defer { try? FileManager.default.removeItem(at: remote.directory) }
    let checkout = remote.checkout(remote.first)

    // Each task also reads the skills folder right after ensure(), as the project
    // writer does, so a call that replaced the checkout mid-copy would show up.
    let results = await withTaskGroup(of: Bool.self) { group in
        for _ in 0..<8 {
            group.addTask {
                await Task.detached {
                    guard let dir = try? checkout.ensure() else { return false }
                    let skill = dir.appendingPathComponent("skills/one/SKILL.md")
                    return (try? String(contentsOf: skill, encoding: .utf8)) == "first"
                }.value
            }
        }
        var all: [Bool] = []
        for await result in group { all.append(result) }
        return all
    }

    #expect(results.count == 8)
    #expect(results.allSatisfy { $0 })
    #expect(checkout.isInstalled())
    let names = Set(try FileManager.default.contentsOfDirectory(atPath: checkout.root.path))
    #expect(names == [remote.first, ".lock"])
}

@Test func ascSkillsCheckoutKeepsRecentStagingFoldersAndRemovesStaleOnes() throws {
    let remote = try LocalRemote()
    defer { try? FileManager.default.removeItem(at: remote.directory) }
    let fm = FileManager.default
    let root = remote.directory.appendingPathComponent("asc-skills")
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    let recent = root.appendingPathComponent(".staging-\(remote.second)-recent")
    let stale = root.appendingPathComponent(".staging-\(remote.second)-stale")
    try fm.createDirectory(at: recent, withIntermediateDirectories: false)
    try fm.createDirectory(at: stale, withIntermediateDirectories: false)
    let old = Date().addingTimeInterval(-ASCSkillsCheckout.staleStagingAge - 60)
    try fm.setAttributes([.modificationDate: old], ofItemAtPath: stale.path)

    try remote.checkout(remote.first).ensure()

    #expect(fm.fileExists(atPath: recent.path))
    #expect(!fm.fileExists(atPath: stale.path))
}

@Test func pinnedSkillsCommitIsAFullSHA() {
    #expect(ASCSkillsCheckout.isFullSHA(ASCCLIRelease.pinnedSkillsCommit))
    #expect(ASCSkillsCheckout.pinned.remote == BlitzPaths.ascSkillsRepo)
}
