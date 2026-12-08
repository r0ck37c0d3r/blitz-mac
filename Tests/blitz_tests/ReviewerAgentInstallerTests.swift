import Foundation
import Testing
@testable import Blitz

private let vendoredSource = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .appendingPathComponent("src/vendor/app-store-review-agent")

private func makeProject() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("blitz-reviewer-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func installDir(_ project: URL) -> URL {
    project.appendingPathComponent(".claude/app-store-review-agent")
}

private func reviewerLink(_ project: URL) -> URL {
    project.appendingPathComponent(".claude/agents/reviewer.md")
}

@Test func reviewerAgentFreshInstallWritesBundledFilesAndSymlink() throws {
    let project = try makeProject()
    defer { try? FileManager.default.removeItem(at: project) }

    #expect(ReviewerAgentInstaller.install(projectDir: project, source: vendoredSource) == .installed)

    let fm = FileManager.default
    let files = try #require(ReviewerAgentInstaller.sourceFiles(in: vendoredSource, fileManager: fm))
    #expect(files.contains("agents/reviewer.md"))
    #expect(files.contains("LICENSE"))
    #expect(files.contains("references/guidelines/by-app-type/all_apps.md"))
    for path in files {
        let installed = try Data(contentsOf: installDir(project).appendingPathComponent(path))
        #expect(installed == (try Data(contentsOf: vendoredSource.appendingPathComponent(path))))
    }

    let link = reviewerLink(project)
    #expect(try fm.destinationOfSymbolicLink(atPath: link.path) == "../app-store-review-agent/agents/reviewer.md")
    let agent = try String(contentsOf: link, encoding: .utf8)
    #expect(agent.contains("name: reviewer"))
}

@Test func reviewerAgentReinstallIsIdempotentAndRestoresAfterBundleChange() throws {
    let project = try makeProject()
    defer { try? FileManager.default.removeItem(at: project) }
    let fm = FileManager.default

    // A copy of the vendored files stands in for the bundle so it can change.
    let source = project.appendingPathComponent("bundle-source")
    try fm.copyItem(at: vendoredSource, to: source)

    #expect(ReviewerAgentInstaller.install(projectDir: project, source: source) == .installed)
    let agentFile = installDir(project).appendingPathComponent("agents/reviewer.md")
    let firstModified = try fm.attributesOfItem(atPath: agentFile.path)[.modificationDate] as? Date

    #expect(ReviewerAgentInstaller.install(projectDir: project, source: source) == .upToDate)
    #expect(try fm.attributesOfItem(atPath: agentFile.path)[.modificationDate] as? Date == firstModified)

    // A new bundled version: one file changes, one is dropped, one is added.
    try "changed".write(to: source.appendingPathComponent("agents/reviewer.md"), atomically: true, encoding: .utf8)
    try fm.removeItem(at: source.appendingPathComponent("references/guidelines/by-app-type/vpn.md"))
    try "new".write(to: source.appendingPathComponent("references/new.md"), atomically: true, encoding: .utf8)

    #expect(ReviewerAgentInstaller.install(projectDir: project, source: source) == .installed)
    #expect(try String(contentsOf: agentFile, encoding: .utf8) == "changed")
    #expect(!fm.fileExists(atPath: installDir(project).appendingPathComponent("references/guidelines/by-app-type/vpn.md").path))
    #expect(fm.fileExists(atPath: installDir(project).appendingPathComponent("references/new.md").path))
    #expect(ReviewerAgentInstaller.install(projectDir: project, source: source) == .upToDate)
}

@Test func reviewerAgentConvertsLegacyClone() throws {
    let project = try makeProject()
    defer { try? FileManager.default.removeItem(at: project) }
    let fm = FileManager.default
    let dir = installDir(project)

    // What older Blitz versions left: a shallow clone of the upstream repo plus the symlink.
    try fm.createDirectory(at: dir.appendingPathComponent(".git"), withIntermediateDirectories: true)
    try """
    [core]
    \trepositoryformatversion = 0
    [remote "origin"]
    \turl = https://github.com/blitzdotdev/app-store-review-agent.git
    \tfetch = +refs/heads/main:refs/remotes/origin/main
    """.write(to: dir.appendingPathComponent(".git/config"), atomically: true, encoding: .utf8)
    try fm.createDirectory(at: dir.appendingPathComponent("agents"), withIntermediateDirectories: true)
    try "old agent".write(to: dir.appendingPathComponent("agents/reviewer.md"), atomically: true, encoding: .utf8)
    try "#!/bin/bash".write(to: dir.appendingPathComponent("install.sh"), atomically: true, encoding: .utf8)
    try fm.createDirectory(at: dir.appendingPathComponent(".claude-plugin"), withIntermediateDirectories: true)
    try "{}".write(to: dir.appendingPathComponent(".claude-plugin/plugin.json"), atomically: true, encoding: .utf8)
    try fm.createDirectory(at: project.appendingPathComponent(".claude/agents"), withIntermediateDirectories: true)
    try fm.createSymbolicLink(
        atPath: reviewerLink(project).path,
        withDestinationPath: "../app-store-review-agent/agents/reviewer.md"
    )
    // Something next to the managed folder must stay as it is.
    let neighbour = project.appendingPathComponent(".claude/settings.local.json")
    try "{}".write(to: neighbour, atomically: true, encoding: .utf8)

    #expect(ReviewerAgentInstaller.install(projectDir: project, source: vendoredSource) == .installed)

    #expect(!fm.fileExists(atPath: dir.appendingPathComponent(".git").path))
    #expect(!fm.fileExists(atPath: dir.appendingPathComponent("install.sh").path))
    #expect(!fm.fileExists(atPath: dir.appendingPathComponent(".claude-plugin").path))
    let agent = try String(contentsOf: reviewerLink(project), encoding: .utf8)
    #expect(agent == (try String(contentsOf: vendoredSource.appendingPathComponent("agents/reviewer.md"), encoding: .utf8)))
    #expect(try String(contentsOf: neighbour, encoding: .utf8) == "{}")
    #expect(ReviewerAgentInstaller.install(projectDir: project, source: vendoredSource) == .upToDate)
}

@Test func reviewerAgentLeavesCheckoutOfOtherRemoteAlone() throws {
    let project = try makeProject()
    defer { try? FileManager.default.removeItem(at: project) }
    let fm = FileManager.default
    let dir = installDir(project)

    try fm.createDirectory(at: dir.appendingPathComponent(".git"), withIntermediateDirectories: true)
    try "[remote \"origin\"]\n\turl = https://github.com/someone/fork.git\n"
        .write(to: dir.appendingPathComponent(".git/config"), atomically: true, encoding: .utf8)
    try fm.createDirectory(at: dir.appendingPathComponent("agents"), withIntermediateDirectories: true)
    try "my agent".write(to: dir.appendingPathComponent("agents/reviewer.md"), atomically: true, encoding: .utf8)

    #expect(ReviewerAgentInstaller.install(projectDir: project, source: vendoredSource) == .skippedForeignCheckout)
    #expect(fm.fileExists(atPath: dir.appendingPathComponent(".git/config").path))
    #expect(try String(contentsOf: dir.appendingPathComponent("agents/reviewer.md"), encoding: .utf8) == "my agent")
    #expect(try fm.destinationOfSymbolicLink(atPath: reviewerLink(project).path) == "../app-store-review-agent/agents/reviewer.md")
}

@Test func reviewerAgentSymlinkKeepsUserFileAndReplacesDanglingLink() throws {
    let project = try makeProject()
    defer { try? FileManager.default.removeItem(at: project) }
    let fm = FileManager.default
    let agentsDir = project.appendingPathComponent(".claude/agents")
    try fm.createDirectory(at: agentsDir, withIntermediateDirectories: true)

    // A dangling link (e.g. the old clone failed) is recreated with the expected target.
    try fm.createSymbolicLink(atPath: reviewerLink(project).path, withDestinationPath: "../missing/reviewer.md")
    ReviewerAgentInstaller.install(projectDir: project, source: vendoredSource)
    #expect(try fm.destinationOfSymbolicLink(atPath: reviewerLink(project).path) == "../app-store-review-agent/agents/reviewer.md")

    // A reviewer.md the user wrote is kept.
    try fm.removeItem(at: reviewerLink(project))
    try "custom".write(to: reviewerLink(project), atomically: true, encoding: .utf8)
    ReviewerAgentInstaller.install(projectDir: project, source: vendoredSource)
    #expect(try String(contentsOf: reviewerLink(project), encoding: .utf8) == "custom")
}

@Test func reviewerAgentDoesNotWriteThroughSymlinkedInstallFolder() throws {
    let project = try makeProject()
    let outside = try makeProject()
    defer {
        try? FileManager.default.removeItem(at: project)
        try? FileManager.default.removeItem(at: outside)
    }
    let fm = FileManager.default
    try fm.createDirectory(at: project.appendingPathComponent(".claude"), withIntermediateDirectories: true)
    try fm.createSymbolicLink(at: installDir(project), withDestinationURL: outside)

    #expect(ReviewerAgentInstaller.install(projectDir: project, source: vendoredSource) == .skippedSymlink)
    #expect(try fm.contentsOfDirectory(atPath: outside.path).isEmpty)
    #expect((try? fm.attributesOfItem(atPath: reviewerLink(project).path)) == nil)
}

@Test func reviewerAgentDoesNotWriteThroughSymlinkedSubfolder() throws {
    let project = try makeProject()
    let outside = try makeProject()
    defer {
        try? FileManager.default.removeItem(at: project)
        try? FileManager.default.removeItem(at: outside)
    }
    let fm = FileManager.default
    let references = installDir(project).appendingPathComponent("references")
    try fm.createDirectory(at: installDir(project), withIntermediateDirectories: true)
    try fm.createSymbolicLink(at: references, withDestinationURL: outside)

    #expect(ReviewerAgentInstaller.install(projectDir: project, source: vendoredSource) == .skippedSymlink)
    #expect(try fm.contentsOfDirectory(atPath: outside.path).isEmpty)
    #expect(!fm.fileExists(atPath: installDir(project).appendingPathComponent("agents/reviewer.md").path))
    #expect((try? fm.attributesOfItem(atPath: reviewerLink(project).path)) == nil)

    // A symlinked .claude/agents gets no link either, even when the install succeeds.
    try fm.removeItem(at: references)
    try fm.createSymbolicLink(at: project.appendingPathComponent(".claude/agents"), withDestinationURL: outside)
    #expect(ReviewerAgentInstaller.install(projectDir: project, source: vendoredSource) == .installed)
    #expect(try fm.contentsOfDirectory(atPath: outside.path).isEmpty)
}

@Test func reviewerAgentNoSourceCreatesNoDanglingLink() throws {
    let project = try makeProject()
    defer { try? FileManager.default.removeItem(at: project) }
    let missing = project.appendingPathComponent("no-such-source")

    #expect(ReviewerAgentInstaller.install(projectDir: project, source: missing) == .noBundledSource)
    #expect((try? FileManager.default.attributesOfItem(atPath: reviewerLink(project).path)) == nil)
}

@Test func reviewerAgentRestoresDeletedFileWhenMarkerMatches() throws {
    let project = try makeProject()
    defer { try? FileManager.default.removeItem(at: project) }
    let fm = FileManager.default

    #expect(ReviewerAgentInstaller.install(projectDir: project, source: vendoredSource) == .installed)
    let checklist = installDir(project).appendingPathComponent("references/guidelines/by-app-type/kids.md")
    try fm.removeItem(at: checklist)

    #expect(ReviewerAgentInstaller.install(projectDir: project, source: vendoredSource) == .installed)
    #expect(fm.fileExists(atPath: checklist.path))
    #expect(ReviewerAgentInstaller.install(projectDir: project, source: vendoredSource) == .upToDate)
}
