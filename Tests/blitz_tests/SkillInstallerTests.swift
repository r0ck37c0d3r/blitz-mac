import Foundation
import Testing
@testable import Blitz

private func skillTempDir(_ name: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(name)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

@discardableResult
private func addSkill(_ root: URL, _ name: String, _ text: String = "v1") throws -> URL {
    let dir = root.appendingPathComponent(name)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try text.write(to: dir.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
    return dir
}

private func readSkill(_ dir: URL) throws -> String {
    try String(contentsOf: dir.appendingPathComponent("SKILL.md"), encoding: .utf8)
}

private func names(_ dir: URL) throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
}

@Test func skillInstallerSweepsOnlyOldSwapLeftovers() throws {
    let fm = FileManager.default
    let base = try skillTempDir("skills-sweep")
    let outside = try skillTempDir("skills-sweep-outside")
    defer {
        try? fm.removeItem(at: base)
        try? fm.removeItem(at: outside)
    }
    let root = base.appendingPathComponent("skills")
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    let uuid = UUID().uuidString
    let leftover = ".asc-release-flow.blitz-\(uuid)"
    try addSkill(root, leftover)
    let keep = [
        ".asc-release-flow.blitz-not-a-uuid",
        ".asc-release-flow.blitz-\(UUID().uuidString.lowercased())", // not the uuidString form
        ".blitz-\(UUID().uuidString)",
        ".my-hidden",
        "asc-release-flow.blitz-\(UUID().uuidString)",
    ]
    for name in keep { try addSkill(root, name) }
    let fileLeftover = ".a.blitz-\(UUID().uuidString)"
    try "x".write(to: root.appendingPathComponent(fileLeftover), atomically: true, encoding: .utf8)
    let linkLeftover = ".b.blitz-\(UUID().uuidString)"
    try addSkill(outside, "target")
    try fm.createSymbolicLink(at: root.appendingPathComponent(linkLeftover),
                              withDestinationURL: outside.appendingPathComponent("target"))

    #expect(SkillInstaller.isSwapSiblingName(leftover))
    for name in keep { #expect(!SkillInstaller.isSwapSiblingName(name)) }

    // Too young: kept (an install may be running).
    SkillInstaller.sweepLeftovers(in: root)
    #expect(fm.fileExists(atPath: root.appendingPathComponent(leftover).path))

    SkillInstaller.sweepLeftovers(in: root, now: Date().addingTimeInterval(SkillInstaller.leftoverMinimumAge + 60))
    let remaining = try names(root)
    #expect(remaining == (keep + [fileLeftover, linkLeftover]).sorted())
    #expect(try readSkill(outside.appendingPathComponent("target")) == "v1")
}

@Test func skillInstallerRepairsAMarkedFolderWithMissingFiles() throws {
    let fm = FileManager.default
    let base = try skillTempDir("skills-repair")
    defer { try? fm.removeItem(at: base) }
    let skill = try addSkill(base.appendingPathComponent("src"), "asc-release-flow")
    let project = base.appendingPathComponent("project")
    let dest = project.appendingPathComponent(".claude/skills")
    #expect(SkillInstaller.install(skill: skill, into: dest, base: project, sourceLabel: "t") == .installed)
    let installed = dest.appendingPathComponent("asc-release-flow")
    try fm.removeItem(at: installed.appendingPathComponent("SKILL.md"))

    #expect(SkillInstaller.install(skill: skill, into: dest, base: project, sourceLabel: "t") == .installed)
    #expect(try readSkill(installed) == "v1")
    #expect(SkillInstaller.install(skill: skill, into: dest, base: project, sourceLabel: "t") == .upToDate)
    #expect(try names(dest) == ["asc-release-flow"])
}

@Test func skillInstallerRemovesRetiredSkillsOfTheSameSourceOnly() throws {
    let fm = FileManager.default
    let base = try skillTempDir("skills-retired")
    let outside = try skillTempDir("skills-retired-outside")
    defer {
        try? fm.removeItem(at: base)
        try? fm.removeItem(at: outside)
    }
    let source = base.appendingPathComponent("checkout")
    let project = base.appendingPathComponent("project")
    let dest = project.appendingPathComponent(".claude/skills")
    try addSkill(source, "asc-keep")
    let gone = try addSkill(source, "asc-gone")
    SkillInstaller.installAll(from: source, into: [dest], base: project, sourceLabel: "asc-skills@aaa")
    // A Blitz skill from another source, the user's own skill, and a link to a marked
    // folder elsewhere (never followed).
    let otherSource = try addSkill(base.appendingPathComponent("bundled"), "blitz-only")
    SkillInstaller.install(skill: otherSource, into: dest, base: project, sourceLabel: "blitz")
    try addSkill(dest, "my-skill", "mine")
    let store = outside.appendingPathComponent("store")
    SkillInstaller.install(skill: try addSkill(outside, "src-linked"), into: store, base: outside, sourceLabel: "asc-skills@aaa")
    let linkedTarget = store.appendingPathComponent("src-linked")
    try fm.createSymbolicLink(at: dest.appendingPathComponent("asc-linked"), withDestinationURL: linkedTarget)
    #expect(SkillInstaller.isBlitzManaged(linkedTarget))

    try fm.removeItem(at: gone)

    // A missing or empty source (a failed fetch) never counts as "ships nothing".
    SkillInstaller.installAll(from: base.appendingPathComponent("missing"), into: [dest], base: project, sourceLabel: "asc-skills@bbb")
    let empty = base.appendingPathComponent("empty")
    try fm.createDirectory(at: empty, withIntermediateDirectories: true)
    SkillInstaller.installAll(from: empty, into: [dest], base: project, sourceLabel: "asc-skills@bbb")
    #expect(try names(dest) == ["asc-gone", "asc-keep", "asc-linked", "blitz-only", "my-skill"])

    SkillInstaller.installAll(from: source, into: [dest], base: project, sourceLabel: "asc-skills@bbb")
    #expect(try names(dest) == ["asc-keep", "asc-linked", "blitz-only", "my-skill"])
    #expect(try readSkill(dest.appendingPathComponent("my-skill")) == "mine")
    #expect(try readSkill(linkedTarget) == "v1")
    #expect(SkillInstaller.isBlitzManaged(linkedTarget))
}

@Test func skillInstallerListsUserSkillNamesWithoutFollowingLinks() throws {
    let fm = FileManager.default
    let base = try skillTempDir("skills-user-names")
    defer { try? fm.removeItem(at: base) }
    let claude = base.appendingPathComponent(".claude/skills")
    let agents = base.appendingPathComponent(".agents/skills")
    try addSkill(agents, "asc-mine")
    try addSkill(agents, "plain-folder")
    try fm.createDirectory(at: claude, withIntermediateDirectories: true)
    try fm.createSymbolicLink(at: claude.appendingPathComponent("asc-mine"), withDestinationURL: agents.appendingPathComponent("asc-mine"))
    try fm.createSymbolicLink(at: claude.appendingPathComponent("dangling"), withDestinationURL: base.appendingPathComponent("nowhere"))
    let bundled = try addSkill(base.appendingPathComponent("src"), "blitz-installed")
    SkillInstaller.install(skill: bundled, into: claude, base: claude, sourceLabel: "blitz")
    try addSkill(claude, ".hidden")
    try "x".write(to: claude.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
    // A folder with a marker that does not decode is not Blitz's.
    let broken = try addSkill(claude, "broken-marker")
    try "not json".write(to: broken.appendingPathComponent(SkillInstaller.markerName), atomically: true, encoding: .utf8)

    let found = SkillInstaller.userSkillNames(in: [claude, agents, base.appendingPathComponent("missing")])
    #expect(found == ["asc-mine", "plain-folder", "dangling", "broken-marker"])
    #expect(try names(agents.appendingPathComponent("asc-mine")) == ["SKILL.md"])
}

@Test func skillInstallerYieldsCheckoutSkillsToTheUsersOwn() throws {
    let fm = FileManager.default
    let base = try skillTempDir("skills-yield")
    defer { try? fm.removeItem(at: base) }
    let home = base.appendingPathComponent("home")
    let userClaude = home.appendingPathComponent(".claude/skills")
    let userAgents = home.appendingPathComponent(".agents/skills")
    let userPack = try addSkill(userAgents, "asc-shared", "user version")
    try fm.createDirectory(at: userClaude, withIntermediateDirectories: true)
    try fm.createSymbolicLink(at: userClaude.appendingPathComponent("asc-shared"), withDestinationURL: userPack)
    try addSkill(userClaude, "asc-iap-attach", "user bundled-name copy")

    let checkout = base.appendingPathComponent("checkout")
    try addSkill(checkout, "asc-shared", "checkout version")
    try addSkill(checkout, "asc-other", "checkout version")
    try addSkill(checkout, "asc-iap-attach", "checkout version")
    let project = base.appendingPathComponent("project")
    let dest = project.appendingPathComponent(".claude/skills")
    // An earlier Blitz installed asc-shared into the project.
    SkillInstaller.installAll(from: checkout, into: [dest], base: project, sourceLabel: "asc-skills@aaa")
    #expect(SkillInstaller.isBlitzManaged(dest.appendingPathComponent("asc-shared")))
    let roots = [userClaude, userAgents]

    SkillInstaller.installAll(from: checkout, into: [dest], base: project, sourceLabel: "asc-skills@bbb",
                              userSkillRoots: roots)
    #expect(try names(dest) == ["asc-iap-attach", "asc-other"])
    // Bundled names are not affected by the rule.
    #expect(try readSkill(dest.appendingPathComponent("asc-iap-attach")) == "checkout version")
    // The user's skills are untouched.
    #expect(try readSkill(userPack) == "user version")
    #expect(try names(userPack) == ["SKILL.md"])
    #expect(try fm.destinationOfSymbolicLink(atPath: userClaude.appendingPathComponent("asc-shared").path) == userPack.path)
    #expect(try readSkill(userClaude.appendingPathComponent("asc-iap-attach")) == "user bundled-name copy")

    // An unmarked project folder with that name (the user's) is never removed.
    try addSkill(dest, "asc-shared", "project's own")
    SkillInstaller.installAll(from: checkout, into: [dest], base: project, sourceLabel: "asc-skills@bbb",
                              userSkillRoots: roots)
    #expect(try readSkill(dest.appendingPathComponent("asc-shared")) == "project's own")
}
