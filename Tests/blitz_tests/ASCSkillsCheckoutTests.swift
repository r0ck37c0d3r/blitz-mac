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

    let dir = try checkout.withCheckout { $0 }
    #expect(dir.lastPathComponent == remote.first)
    #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent(".git").path))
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
    try checkout.withCheckout { _ in }

    // With the remote gone, only a run that skips the fetch can succeed.
    try FileManager.default.removeItem(at: remote.remote)
    #expect(throws: Never.self) { try checkout.withCheckout { _ in } }
}

@Test func ascSkillsCheckoutFailsCleanlyForUnknownOrInvalidCommits() throws {
    let remote = try LocalRemote()
    defer { try? FileManager.default.removeItem(at: remote.directory) }

    let unknown = remote.checkout(String(repeating: "0", count: 39) + "1")
    #expect(throws: ASCSkillsCheckout.CheckoutError.self) { try unknown.withCheckout { _ in } }
    #expect(!unknown.isInstalled())
    let leftovers = ((try? FileManager.default.contentsOfDirectory(atPath: unknown.root.path)) ?? []).filter { $0 != ".lock" }
    #expect(leftovers.isEmpty)

    let invalid = remote.checkout("main")
    #expect(throws: ASCSkillsCheckout.CheckoutError.invalidCommit("main")) { try invalid.withCheckout { _ in } }
}

@Test func ascSkillsCheckoutKeepsOtherPinsUsedInTheLastTwoWeeks() throws {
    let remote = try LocalRemote()
    defer { try? FileManager.default.removeItem(at: remote.directory) }
    let fm = FileManager.default
    let older = remote.checkout(remote.first)
    try older.withCheckout { _ in }
    let unrelated = remote.directory.appendingPathComponent("asc-skills/notes.txt")
    try "keep".write(to: unrelated, atomically: true, encoding: .utf8)
    // A pin another Blitz app uses: recent marker, kept.
    let newer = remote.checkout(remote.second)
    try newer.withCheckout { _ in }
    #expect(Set(try fm.contentsOfDirectory(atPath: newer.root.path)) == [remote.first, remote.second, "notes.txt", ".lock"])
    #expect(fm.fileExists(atPath: newer.skillsDirectory.appendingPathComponent("two/SKILL.md").path))

    // Unused for longer than the retention: deleted at the next fetch.
    let marker = older.checkoutDirectory.appendingPathComponent(ASCSkillsCheckout.lastUsedMarker)
    let stale = Date().addingTimeInterval(-ASCSkillsCheckout.retention - 60)
    try fm.setAttributes([.modificationDate: stale], ofItemAtPath: marker.path)
    // A checkout from a Blitz without markers counts by its folder date.
    let unmarked = newer.root.appendingPathComponent(String(repeating: "a", count: 40))
    try fm.createDirectory(at: unmarked, withIntermediateDirectories: false)
    try fm.setAttributes([.modificationDate: stale], ofItemAtPath: unmarked.path)
    let recentUnmarked = newer.root.appendingPathComponent(String(repeating: "b", count: 40))
    try fm.createDirectory(at: recentUnmarked, withIntermediateDirectories: false)
    try fm.removeItem(at: newer.checkoutDirectory)
    try newer.withCheckout { _ in }

    #expect(Set(try fm.contentsOfDirectory(atPath: newer.root.path))
        == [remote.second, String(repeating: "b", count: 40), "notes.txt", ".lock"])
}

@Test func ascSkillsCheckoutIgnoresGitVariablesOfTheEnvironment() throws {
    let remote = try LocalRemote()
    defer { try? FileManager.default.removeItem(at: remote.directory) }
    // Another repository, at its first commit, that GIT_DIR points at.
    let other = remote.directory.appendingPathComponent("other")
    try LocalRemote.git(["clone", "--quiet", remote.remote.path, other.path], in: remote.directory)
    try LocalRemote.git(["checkout", "--quiet", "--detach", remote.first], in: other)
    var checkout = remote.checkout(remote.second)
    checkout.baseEnvironment = [
        "PATH": "/usr/bin:/bin",
        "GIT_DIR": other.appendingPathComponent(".git").path,
        "GIT_WORK_TREE": other.path,
        "GIT_INDEX_FILE": other.appendingPathComponent(".git/index").path,
    ]

    try checkout.withCheckout { _ in }

    #expect(checkout.isInstalled())
    #expect(try LocalRemote.git(["rev-parse", "HEAD"], in: other) == remote.first)
    #expect(try LocalRemote.git(["status", "--porcelain"], in: other).isEmpty)
    let env = ASCSkillsCheckout.gitEnvironment(from: ["GIT_DIR": "/x", "GIT_SSH_COMMAND": "ssh", "HOME": "/h"])
    #expect(env == ["HOME": "/h", "GIT_TERMINAL_PROMPT": "0", "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null"])
}

@Test func ascSkillsCheckoutDoesNotRetryAFailedFetchForFiveMinutes() throws {
    let remote = try LocalRemote()
    defer { try? FileManager.default.removeItem(at: remote.directory) }
    let missing = remote.directory.appendingPathComponent("later.git")
    let checkout = ASCSkillsCheckout(
        root: remote.directory.appendingPathComponent("asc-skills"), remote: missing.path, commit: remote.first)

    #expect { try checkout.withCheckout { _ in } } throws: { error in
        if case .git = error as? ASCSkillsCheckout.CheckoutError { return true } else { return false }
    }
    // The remote is reachable now, but the failure is remembered.
    try FileManager.default.copyItem(at: remote.remote, to: missing)
    #expect { try checkout.withCheckout { _ in } } throws: { error in
        if case .recentFailure = error as? ASCSkillsCheckout.CheckoutError { return true } else { return false }
    }
    #expect(!checkout.isInstalled())

    ASCSkillsCheckout.resetFailureBackoff()
    #expect(throws: Never.self) { try checkout.withCheckout { _ in } }
    #expect(checkout.isInstalled())
}

@Test func ascSkillsCheckoutConcurrentEnsureCallsAllSucceedWithOneCheckout() async throws {
    let remote = try LocalRemote()
    defer { try? FileManager.default.removeItem(at: remote.directory) }
    let checkout = remote.checkout(remote.first)

    // Each task also reads the skills folder inside withCheckout, as the project
    // writer does, so a call that replaced the checkout mid-copy would show up.
    let results = await withTaskGroup(of: Bool.self) { group in
        for _ in 0..<8 {
            group.addTask {
                await Task.detached {
                    let text = try? checkout.withCheckout { dir in
                        try String(contentsOf: dir.appendingPathComponent("skills/one/SKILL.md"), encoding: .utf8)
                    }
                    return text == "first"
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

    try remote.checkout(remote.first).withCheckout { _ in }

    #expect(fm.fileExists(atPath: recent.path))
    #expect(!fm.fileExists(atPath: stale.path))
}

@Test func pinnedSkillsCommitIsAFullSHA() {
    #expect(ASCSkillsCheckout.isFullSHA(ASCCLIRelease.pinnedSkillsCommit))
    #expect(ASCSkillsCheckout.pinned.remote == BlitzPaths.ascSkillsRepo)
}
