import Foundation
import Testing
@testable import Blitz

private func makeTempDirectory(_ name: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(name)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url.resolvingSymlinksInPath()
}

private func backups(in dir: URL) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
        .filter { $0.contains(UserFileBackup.suffixMarker) }
}

private let table = [
    "[mcp_servers.blitz_macos]",
    "command = \"/h/blitz-macos-mcp\"",
    "cwd = \"/p\"",
    "enabled_tools = [\"a\"]",
]
private let rootKeys = CodexConfigEditor.RootSettings(docFallbackPath: ".claude/rules/blitz.md", docMaxBytes: 65536)

// MARK: - Codex config

@Test func codexEditorCreatesFileInOldLayout() {
    let result = CodexConfigEditor.edit(nil, root: rootKeys, serverTable: table)
    #expect(result == """
    project_doc_fallback_filenames = [".claude/rules/blitz.md"]
    project_doc_max_bytes = 65536

    [mcp_servers.blitz_macos]
    command = "/h/blitz-macos-mcp"
    cwd = "/p"
    enabled_tools = ["a"]

    """)
    #expect(CodexConfigEditor.edit(result, root: rootKeys, serverTable: table) == result)
}

@Test func codexEditorKeepsUserSettingsAndRemovesRetiredTables() {
    let existing = """
    # my settings
    model = "o3"
    project_doc_max_bytes = 1000
    approval_policy = "never"

    [mcp_servers."blitz-iphone"]
    command = "/old"
    args = [
      "x",
    ]

    [mcp_servers."blitz-iphone".env]
    A = "1"

    # my server
    [mcp_servers.mine]
    command = "/mine"
    prompt = \"\"\"
    [not a table]
    \"\"\"

    [mcp_servers.blitz_macos]
    command = "/stale"
    enabled_tools = [
      "old",
    ]

    [profiles.fast]
    model = "o4-mini"
    """
    let result = CodexConfigEditor.edit(existing, root: rootKeys, serverTable: table)
    #expect(result == """
    # my settings
    model = "o3"
    project_doc_max_bytes = 65536
    approval_policy = "never"
    project_doc_fallback_filenames = [".claude/rules/blitz.md"]

    # my server
    [mcp_servers.mine]
    command = "/mine"
    prompt = \"\"\"
    [not a table]
    \"\"\"

    [mcp_servers.blitz_macos]
    command = "/h/blitz-macos-mcp"
    enabled_tools = ["a"]
    cwd = "/p"

    [profiles.fast]
    model = "o4-mini"
    """)
    #expect(CodexConfigEditor.edit(result, root: rootKeys, serverTable: table) == result)
}

@Test func codexEditorAppendsTableAndLeavesRootKeysWithoutRootSettings() {
    let existing = "project_doc_max_bytes = 5\nmodel = \"o3\"\n"
    let result = CodexConfigEditor.edit(existing, root: .none, serverTable: table)
    #expect(result == existing + "\n" + table.joined(separator: "\n") + "\n")
}

@Test func ensureMCPConfigEditsCodexConfigInPlaceAndBacksUp() throws {
    let dir = try makeTempDirectory("blitz-codex-merge")
    defer { try? FileManager.default.removeItem(at: dir) }
    let codexDir = dir.appendingPathComponent(".codex")
    try FileManager.default.createDirectory(at: codexDir, withIntermediateDirectories: true)
    let config = codexDir.appendingPathComponent("config.toml")
    try "model = \"o3\"\n\n[profiles.x]\nmodel = \"y\"\n".write(to: config, atomically: true, encoding: .utf8)

    let service = ProjectAgentConfigService(baseDirectory: dir)
    service.ensureMCPConfig(in: dir)
    let toml = try String(contentsOf: config, encoding: .utf8)
    #expect(toml.hasPrefix("model = \"o3\"\nproject_doc_fallback_filenames"))
    #expect(toml.contains("[profiles.x]\nmodel = \"y\"\n"))
    #expect(toml.contains("[mcp_servers.blitz_macos]"))
    #expect(backups(in: codexDir).count == 1)

    // A second run changes nothing and takes no new backup.
    service.ensureMCPConfig(in: dir)
    #expect(try String(contentsOf: config, encoding: .utf8) == toml)
    #expect(backups(in: codexDir).count == 1)
}

// MARK: - JSON configs

@Test func unparseableJSONConfigsAreLeftUnchanged() throws {
    let base = try makeTempDirectory("blitz-bad-json")
    defer { try? FileManager.default.removeItem(at: base) }
    let project = base.appendingPathComponent("p1")
    let claudeDir = project.appendingPathComponent(".claude")
    try FileManager.default.createDirectory(at: claudeDir, withIntermediateDirectories: true)
    let jsonc = "{\n  // my theme\n  \"theme\": \"dark\"\n}\n"
    let broken = "{ \"mcpServers\": { \n"
    let settingsText = "[1, 2]"
    try jsonc.write(to: project.appendingPathComponent("opencode.json"), atomically: true, encoding: .utf8)
    try broken.write(to: project.appendingPathComponent(".mcp.json"), atomically: true, encoding: .utf8)
    try settingsText.write(to: claudeDir.appendingPathComponent("settings.local.json"), atomically: true, encoding: .utf8)

    var service = ProjectAgentConfigService(baseDirectory: base)
    service.ascSkillsCheckout = ASCSkillsCheckout(root: base.appendingPathComponent("unused"), remote: "/nonexistent", commit: "not-a-sha")
    service.ensureMCPConfig(projectId: "p1")
    service.ensureClaudeFiles(projectId: "p1", projectType: .swift)

    #expect(try String(contentsOf: project.appendingPathComponent("opencode.json"), encoding: .utf8) == jsonc)
    #expect(try String(contentsOf: project.appendingPathComponent(".mcp.json"), encoding: .utf8) == broken)
    #expect(try String(contentsOf: claudeDir.appendingPathComponent("settings.local.json"), encoding: .utf8) == settingsText)
    #expect(backups(in: project).isEmpty)
}

@Test func jsonConfigsAreBackedUpOnlyWhenTheyChange() throws {
    let dir = try makeTempDirectory("blitz-json-backup")
    defer { try? FileManager.default.removeItem(at: dir) }
    let mcp = dir.appendingPathComponent(".mcp.json")
    try #"{"mcpServers":{"mine":{"command":"/x"}}}"#.write(to: mcp, atomically: true, encoding: .utf8)

    let service = ProjectAgentConfigService(baseDirectory: dir)
    service.ensureMCPConfig(in: dir)
    let text = try String(contentsOf: mcp, encoding: .utf8)
    #expect(text.contains("\"/x\""))
    #expect(!text.contains("\\/"))  // slashes are not escaped
    #expect(UserFileBackup.backups(of: mcp).count == 1)

    let opencode = try JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("opencode.json"))) as? [String: Any]
    #expect(opencode?["instructions"] as? [String] == [".claude/rules/blitz.md"])

    let modified = try FileManager.default.attributesOfItem(atPath: mcp.path)[.modificationDate] as? Date
    service.ensureMCPConfig(in: dir)
    #expect(try FileManager.default.attributesOfItem(atPath: mcp.path)[.modificationDate] as? Date == modified)
    #expect(UserFileBackup.backups(of: mcp).count == 1)
    // opencode.json was created by Blitz (no earlier file), so it has no backup.
    #expect(UserFileBackup.backups(of: dir.appendingPathComponent("opencode.json")).isEmpty)
}

// MARK: - CLAUDE.md

@Test func shippedClaudeMdIsRemovedAndUserClaudeMdKept() throws {
    let fm = FileManager.default
    let shipped = try makeTempDirectory("blitz-claude-md-shipped")
    defer { try? fm.removeItem(at: shipped) }
    // The text older versions wrote when the template was missing; one of the shipped hashes.
    try Data("# Blitz AI Agent Guide\n".utf8).write(to: shipped.appendingPathComponent("CLAUDE.md"))
    #expect(ShippedClaudeMd.removeIfShipped(projectDir: shipped))
    #expect(!fm.fileExists(atPath: shipped.appendingPathComponent("CLAUDE.md").path))
    #expect(backups(in: shipped).count == 1)

    let edited = try makeTempDirectory("blitz-claude-md-user")
    defer { try? fm.removeItem(at: edited) }
    try Data("# Blitz AI Agent Guide\nMy notes\n".utf8).write(to: edited.appendingPathComponent("CLAUDE.md"))
    #expect(!ShippedClaudeMd.removeIfShipped(projectDir: edited))
    #expect(fm.fileExists(atPath: edited.appendingPathComponent("CLAUDE.md").path))
    #expect(ShippedClaudeMd.hashes.count > 40)
}

// MARK: - Skills

private func makeSkill(_ root: URL, _ name: String, _ text: String) throws -> URL {
    let dir = root.appendingPathComponent(name)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try text.write(to: dir.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
    return dir
}

@Test func skillInstallerOwnsItsSkillNamesAndLeavesOthersAlone() throws {
    let fm = FileManager.default
    let base = try makeTempDirectory("blitz-skills")
    defer { try? fm.removeItem(at: base) }
    let source = base.appendingPathComponent("src")
    let dest = base.appendingPathComponent("project/.claude/skills")
    let project = base.appendingPathComponent("project")
    try fm.createDirectory(at: dest, withIntermediateDirectories: true)

    let skill = try makeSkill(source, "asc-release-flow", "v1")
    func install() -> SkillInstaller.Outcome {
        SkillInstaller.install(skill: skill, into: dest, base: project, sourceLabel: "test")
    }
    let installed = dest.appendingPathComponent("asc-release-flow")
    func text() throws -> String {
        try String(contentsOf: installed.appendingPathComponent("SKILL.md"), encoding: .utf8)
    }

    // An unmarked folder with a name Blitz installs (e.g. a stale copy from an older Blitz) is replaced.
    _ = try makeSkill(dest, "asc-release-flow", "old copy")
    #expect(install() == .installed)
    #expect(try text() == "v1")
    #expect(SkillInstaller.isBlitzManaged(installed))
    #expect(install() == .upToDate)

    // An unmarked folder equal to the source is adopted.
    try fm.removeItem(at: installed.appendingPathComponent(SkillInstaller.markerName))
    #expect(install() == .adopted)
    #expect(SkillInstaller.isBlitzManaged(installed))
    #expect(install() == .upToDate)

    // A marked folder is replaced when the source changes, with no temporary siblings left.
    try "v2".write(to: skill.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
    #expect(install() == .installed)
    #expect(try text() == "v2")
    #expect(try fm.contentsOfDirectory(atPath: dest.path) == ["asc-release-flow"])

    // A skill whose name Blitz does not install is never touched.
    let mine = try makeSkill(dest, "my-skill", "mine")
    SkillInstaller.installAll(from: source, into: [dest], base: project, sourceLabel: "test")
    #expect(try String(contentsOf: mine.appendingPathComponent("SKILL.md"), encoding: .utf8) == "mine")
    #expect(!SkillInstaller.isBlitzManaged(mine))
    #expect(try fm.contentsOfDirectory(atPath: mine.path) == ["SKILL.md"])

    // A file where a skill folder should be is left alone.
    try fm.removeItem(at: installed)
    try "file".write(to: installed, atomically: true, encoding: .utf8)
    #expect(install() == .skippedNotAFolder)
    #expect(try String(contentsOf: installed, encoding: .utf8) == "file")
}

@Test func skillInstallerLeavesUnmarkedFoldersWithLinksAlone() throws {
    let fm = FileManager.default
    let base = try makeTempDirectory("blitz-skills-inner-link")
    defer { try? fm.removeItem(at: base) }
    let skill = try makeSkill(base.appendingPathComponent("src"), "asc-iap-attach", "v1")
    let project = base.appendingPathComponent("project")
    let dest = project.appendingPathComponent(".claude/skills")
    let existing = try makeSkill(dest, "asc-iap-attach", "old")
    try fm.createSymbolicLink(at: existing.appendingPathComponent("link"), withDestinationURL: base)

    #expect(SkillInstaller.install(skill: skill, into: dest, base: project, sourceLabel: "t") == .skippedSymlink)
    #expect(try String(contentsOf: existing.appendingPathComponent("SKILL.md"), encoding: .utf8) == "old")
}

@Test func skillInstallerDoesNotWriteThroughLinks() throws {
    let fm = FileManager.default
    let base = try makeTempDirectory("blitz-skills-link")
    let outside = try makeTempDirectory("blitz-skills-outside")
    defer {
        try? fm.removeItem(at: base)
        try? fm.removeItem(at: outside)
    }
    let skill = try makeSkill(base.appendingPathComponent("src"), "asc-iap-attach", "v1")
    let project = base.appendingPathComponent("project")
    let dest = project.appendingPathComponent(".claude/skills")
    try fm.createDirectory(at: dest, withIntermediateDirectories: true)
    try fm.createSymbolicLink(at: dest.appendingPathComponent("asc-iap-attach"), withDestinationURL: outside)

    let outcome = SkillInstaller.install(skill: skill, into: dest, base: project, sourceLabel: "t")
    #expect(outcome == .skippedSymlink)
    #expect(try fm.contentsOfDirectory(atPath: outside.path).isEmpty)
}

// MARK: - git exclude

private func git(_ args: [String], in dir: URL) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    process.arguments = ["-C", dir.path] + args
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
}

@Test func gitExcludeListsBlitzFilesExceptTrackedOnes() throws {
    let fm = FileManager.default
    let project = try makeTempDirectory("blitz-git-exclude")
    defer { try? fm.removeItem(at: project) }
    try git(["init", "-q"], in: project)
    try "{}".write(to: project.appendingPathComponent(".mcp.json"), atomically: true, encoding: .utf8)
    try "{}".write(to: project.appendingPathComponent("opencode.json"), atomically: true, encoding: .utf8)
    try git(["add", "opencode.json"], in: project)
    let skill = try makeSkill(project.appendingPathComponent("src"), "asc-iap-attach", "v1")
    SkillInstaller.install(skill: skill, into: project.appendingPathComponent(".claude/skills"), base: project,
                           sourceLabel: "t")
    _ = try makeSkill(project.appendingPathComponent(".claude/skills"), "my-skill", "mine")

    // Config files are not Blitz-owned: `update` leaves them out (see addCreatedFiles).
    let added = GitExcludeWriter.update(projectDir: project)
    #expect(added == [GitExcludeWriter.backupPattern, "/.claude/skills/asc-iap-attach/"])
    let exclude = try String(contentsOf: project.appendingPathComponent(".git/info/exclude"), encoding: .utf8)
    #expect(exclude.contains(GitExcludeWriter.header + "\n" + GitExcludeWriter.backupPattern + "\n/.claude/skills/asc-iap-attach/\n"))
    #expect(!exclude.contains("/.mcp.json"))
    #expect(GitExcludeWriter.update(projectDir: project).isEmpty)
    // A config file Blitz created is added; a tracked one never is.
    #expect(GitExcludeWriter.addCreatedFiles([".mcp.json", "opencode.json"], projectDir: project) == ["/.mcp.json"])

    // A `.git` file that points nowhere is not a repository.
    let worktree = try makeTempDirectory("blitz-git-worktree")
    defer { try? fm.removeItem(at: worktree) }
    try "gitdir: /elsewhere\n".write(to: worktree.appendingPathComponent(".git"), atomically: true, encoding: .utf8)
    try "{}".write(to: worktree.appendingPathComponent(".mcp.json"), atomically: true, encoding: .utf8)
    #expect(GitExcludeWriter.update(projectDir: worktree).isEmpty)
}

@Test func gitExcludeLeavesAnUnreadableExcludeFileUnchanged() throws {
    let fm = FileManager.default
    let project = try makeTempDirectory("blitz-git-exclude-binary")
    defer { try? fm.removeItem(at: project) }
    try git(["init", "-q"], in: project)
    try "{}".write(to: project.appendingPathComponent(".mcp.json"), atomically: true, encoding: .utf8)
    let exclude = project.appendingPathComponent(".git/info/exclude")
    try fm.createDirectory(at: exclude.deletingLastPathComponent(), withIntermediateDirectories: true)
    let invalidUTF8 = Data([0x2F, 0x61, 0x0A, 0xFF, 0xFE, 0x0A])
    try invalidUTF8.write(to: exclude)

    #expect(GitExcludeWriter.update(projectDir: project).isEmpty)
    #expect(try Data(contentsOf: exclude) == invalidUTF8)
}
