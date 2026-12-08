import Foundation
import Testing
@testable import Blitz

private func makeTempDirectory(_ name: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(name)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url.resolvingSymlinksInPath()
}

private func readJSON(_ url: URL) throws -> [String: Any] {
    try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
}

private func writeJSON(_ object: [String: Any], to url: URL) throws {
    try JSONSerialization.data(withJSONObject: object).write(to: url)
}

/// A checkout that fails at once without network or disk writes (invalid SHA).
private let offlineSkills = ASCSkillsCheckout(
    root: FileManager.default.temporaryDirectory.appendingPathComponent("blitz-unused-asc-skills"),
    remote: "/nonexistent",
    commit: "not-a-sha"
)

@Test func ensureMCPConfigWritesOnlyBlitzMacos() throws {
    let dir = try makeTempDirectory("blitz-agent-config")
    defer { try? FileManager.default.removeItem(at: dir) }

    ProjectAgentConfigService(baseDirectory: dir).ensureMCPConfig(in: dir)

    let servers = try #require(try readJSON(dir.appendingPathComponent(".mcp.json"))["mcpServers"] as? [String: Any])
    #expect(Set(servers.keys) == ["blitz-macos"])

    let toml = try String(contentsOf: dir.appendingPathComponent(".codex/config.toml"), encoding: .utf8)
    #expect(toml.contains("[mcp_servers.blitz_macos]"))
    #expect(toml.contains("\"device_tap\""))
    #expect(!toml.contains("blitz-iphone"))
    #expect(!toml.contains("teenybase"))

    let opencode = try readJSON(dir.appendingPathComponent("opencode.json"))
    let mcp = try #require(opencode["mcp"] as? [String: Any])
    #expect(Set(mcp.keys) == ["blitz-macos"])
    let permission = try #require(opencode["permission"] as? [String: Any])
    #expect(permission["blitz-macos_device_describe_screen"] as? String == "allow")
}

@Test func ensureMCPConfigRemovesRetiredServersAndKeepsUserEntries() throws {
    let dir = try makeTempDirectory("blitz-agent-config-stale")
    defer { try? FileManager.default.removeItem(at: dir) }

    try writeJSON([
        "mcpServers": [
            "blitz-iphone": ["command": "/old/launcher"],
            "blitz-ios": ["command": "/older"],
            "my-server": ["command": "/usr/local/bin/mine"],
        ],
        "userKey": 1,
    ], to: dir.appendingPathComponent(".mcp.json"))
    try writeJSON([
        "$schema": "https://opencode.ai/config.json",
        "mcp": [
            "blitz-iphone": ["type": "local", "command": ["/old"]],
            "my-server": ["type": "local", "command": ["/mine"]],
        ],
        "permission": [
            "blitz-iphone_scan_ui": "allow",
            "blitz-iphone_device_action": "allow",
            "my-server_tool": "allow",
            "edit": "ask",
        ],
        "theme": "dark",
    ], to: dir.appendingPathComponent("opencode.json"))

    ProjectAgentConfigService(baseDirectory: dir).ensureMCPConfig(in: dir)

    let mcpRoot = try readJSON(dir.appendingPathComponent(".mcp.json"))
    let servers = try #require(mcpRoot["mcpServers"] as? [String: Any])
    #expect(Set(servers.keys) == ["blitz-macos", "my-server"])
    #expect(mcpRoot["userKey"] as? Int == 1)

    let opencode = try readJSON(dir.appendingPathComponent("opencode.json"))
    #expect(opencode["theme"] as? String == "dark")
    let mcp = try #require(opencode["mcp"] as? [String: Any])
    #expect(Set(mcp.keys) == ["blitz-macos", "my-server"])
    let permission = try #require(opencode["permission"] as? [String: Any])
    #expect(permission.keys.filter { $0.hasPrefix("blitz-iphone_") }.isEmpty)
    #expect(permission["my-server_tool"] as? String == "allow")
    #expect(permission["edit"] as? String == "ask")
}

@Test func claudeSettingsMergeRemovesRetiredEntriesOnly() throws {
    let existing: [String: Any] = [
        "enabledMcpjsonServers": ["blitz-iphone", "user-server", "blitz-macos"],
        "permissions": [
            "allow": [
                "mcp__blitz-iphone__scan_ui",
                "mcp__blitz-iphone__device_action",
                "mcp__blitz-ios__old",
                "mcp__other__tool",
                "Bash(npm:*)",
            ],
            "deny": ["Bash(rm:*)"],
        ],
        "model": "opus",
    ]
    let merged = ProjectAgentConfigService.mergedClaudeSettings(existing, whitelistBlitzMCP: false, allowASCCLICalls: false)
    #expect(merged["enabledMcpjsonServers"] as? [String] == ["user-server", "blitz-macos"])
    let perms = try #require(merged["permissions"] as? [String: Any])
    #expect(perms["allow"] as? [String] == ["mcp__other__tool", "Bash(npm:*)"])
    #expect(perms["deny"] as? [String] == ["Bash(rm:*)"])
    #expect(merged["model"] as? String == "opus")

    let whitelisted = ProjectAgentConfigService.mergedClaudeSettings(existing, whitelistBlitzMCP: true, allowASCCLICalls: true)
    let allow = try #require((whitelisted["permissions"] as? [String: Any])?["allow"] as? [String])
    #expect(allow.contains("mcp__blitz-macos__device_tap"))
    #expect(allow.contains("Bash(asc:*)"))
    #expect(!allow.contains { $0.hasPrefix("mcp__blitz-iphone__") })
}

@Test func ensureClaudeFilesUpdatesExistingSettingsFile() throws {
    let base = try makeTempDirectory("blitz-claude-files")
    defer { try? FileManager.default.removeItem(at: base) }
    let claudeDir = base.appendingPathComponent("p1/.claude")
    try FileManager.default.createDirectory(at: claudeDir, withIntermediateDirectories: true)
    try writeJSON([
        "enabledMcpjsonServers": ["blitz-macos", "blitz-iphone"],
        "permissions": ["allow": ["mcp__blitz-iphone__get_screenshot", "Bash(make:*)"]],
    ], to: claudeDir.appendingPathComponent("settings.local.json"))

    var service = ProjectAgentConfigService(baseDirectory: base)
    service.ascSkillsCheckout = offlineSkills
    service.ensureClaudeFiles(projectId: "p1", projectType: .swift, whitelistBlitzMCP: true)

    let settings = try readJSON(claudeDir.appendingPathComponent("settings.local.json"))
    #expect(settings["enabledMcpjsonServers"] as? [String] == ["blitz-macos"])
    let allow = try #require((settings["permissions"] as? [String: Any])?["allow"] as? [String])
    #expect(allow.contains("Bash(make:*)"))
    #expect(allow.contains("mcp__blitz-macos__device_run_actions"))
    #expect(!allow.contains("mcp__blitz-iphone__get_screenshot"))
    #expect(FileManager.default.fileExists(atPath: claudeDir.appendingPathComponent("rules/blitz.md").path))
}

@Test func projectWritersDoNotWriteThroughSymlinkedFolders() throws {
    let base = try makeTempDirectory("blitz-symlink-project")
    let outside = try makeTempDirectory("blitz-symlink-outside")
    defer {
        try? FileManager.default.removeItem(at: base)
        try? FileManager.default.removeItem(at: outside)
    }
    let fm = FileManager.default
    let project = base.appendingPathComponent("p1")
    try fm.createDirectory(at: project, withIntermediateDirectories: true)
    try fm.createSymbolicLink(at: project.appendingPathComponent(".claude"), withDestinationURL: outside)
    try fm.createSymbolicLink(at: project.appendingPathComponent(".codex"), withDestinationURL: outside)
    try fm.createDirectory(at: outside.appendingPathComponent("agents-target"), withIntermediateDirectories: true)
    try fm.createSymbolicLink(
        at: project.appendingPathComponent(".agents"),
        withDestinationURL: outside.appendingPathComponent("agents-target")
    )

    var service = ProjectAgentConfigService(baseDirectory: base)
    service.ascSkillsCheckout = offlineSkills
    service.ensureMCPConfig(projectId: "p1")
    service.ensureClaudeFiles(projectId: "p1", projectType: .swift)

    #expect(try fm.contentsOfDirectory(atPath: outside.path) == ["agents-target"])
    #expect(try fm.contentsOfDirectory(atPath: outside.appendingPathComponent("agents-target").path).isEmpty)
    // Files directly in the project folder are still written.
    #expect(fm.fileExists(atPath: project.appendingPathComponent(".mcp.json").path))
    #expect(fm.fileExists(atPath: project.appendingPathComponent("opencode.json").path))
    // Blitz no longer creates CLAUDE.md.
    #expect(!fm.fileExists(atPath: project.appendingPathComponent("CLAUDE.md").path))
}

@Test func projectPathGuardFindsSymlinkedComponents() throws {
    let base = try makeTempDirectory("blitz-path-guard")
    defer { try? FileManager.default.removeItem(at: base) }
    let fm = FileManager.default
    try fm.createDirectory(at: base.appendingPathComponent("real/inner"), withIntermediateDirectories: true)
    try fm.createSymbolicLink(at: base.appendingPathComponent("link"), withDestinationURL: base.appendingPathComponent("real"))

    #expect(ProjectPathGuard.isSafeToWrite(base.appendingPathComponent("real/inner/file"), under: base))
    #expect(ProjectPathGuard.symlinkedComponent(of: base.appendingPathComponent("link/inner/file"), under: base)?.lastPathComponent == "link")
    #expect(!ProjectPathGuard.isSafeToWrite(base.appendingPathComponent("link/inner/file"), under: base))
    #expect(!ProjectPathGuard.isSafeToWrite(URL(fileURLWithPath: "/etc/hosts"), under: base))
}

@Test func legacyASCSkillsCloneIsRemovedOnlyForTheUpstreamRemote() throws {
    let fm = FileManager.default
    func makeClone(url: String) throws -> URL {
        let project = try makeTempDirectory("blitz-legacy-skills")
        let git = project.appendingPathComponent(".claude/asc-skills/.git")
        try fm.createDirectory(at: git, withIntermediateDirectories: true)
        try "[remote \"origin\"]\n\turl = \(url)\n".write(to: git.appendingPathComponent("config"), atomically: true, encoding: .utf8)
        return project
    }

    let upstream = try makeClone(url: "https://github.com/rorkai/app-store-connect-cli-skills.git")
    defer { try? fm.removeItem(at: upstream) }
    #expect(ProjectAgentConfigService.removeLegacyASCSkillsClone(projectDir: upstream))
    #expect(!fm.fileExists(atPath: upstream.appendingPathComponent(".claude/asc-skills").path))

    let fork = try makeClone(url: "https://github.com/someone/fork.git")
    defer { try? fm.removeItem(at: fork) }
    #expect(!ProjectAgentConfigService.removeLegacyASCSkillsClone(projectDir: fork))
    #expect(fm.fileExists(atPath: fork.appendingPathComponent(".claude/asc-skills/.git/config").path))
}

@Test func retiredFileCleanupDeletesKnownLeftovers() throws {
    let root = try makeTempDirectory("blitz-retired")
    defer { try? FileManager.default.removeItem(at: root) }
    let fm = FileManager.default
    try fm.createDirectory(at: root.appendingPathComponent("bin"), withIntermediateDirectories: true)
    try "#!/usr/bin/env python3".write(to: root.appendingPathComponent("bin/blitz-detached-mcp"), atomically: true, encoding: .utf8)
    try "keep".write(to: root.appendingPathComponent("bin/asc"), atomically: true, encoding: .utf8)
    try "".write(to: root.appendingPathComponent("gesture-events.sock"), atomically: true, encoding: .utf8)

    RetiredFileCleanup.run(root: root)

    #expect(!fm.fileExists(atPath: root.appendingPathComponent("bin/blitz-detached-mcp").path))
    #expect(!fm.fileExists(atPath: root.appendingPathComponent("gesture-events.sock").path))
    #expect(fm.fileExists(atPath: root.appendingPathComponent("bin/asc").path))
}

@Test func newClaudeSettingsPreAllowNoGeneralShellCommands() throws {
    let base = try makeTempDirectory("blitz-claude-new-settings")
    defer { try? FileManager.default.removeItem(at: base) }

    for whitelist in [true, false] {
        let id = whitelist ? "on" : "off"
        var service = ProjectAgentConfigService(baseDirectory: base)
        service.ascSkillsCheckout = offlineSkills
        service.ensureClaudeFiles(projectId: id, projectType: .swift, whitelistBlitzMCP: whitelist)

        let settings = try readJSON(base.appendingPathComponent("\(id)/.claude/settings.local.json"))
        let allow = try #require((settings["permissions"] as? [String: Any])?["allow"] as? [String])
        // curl and python3 can send any file anywhere; the agent must ask for them.
        let bash = allow.filter { $0.hasPrefix("Bash(") }
        #expect(bash == ["Bash(xcrun simctl terminate:*)", "Bash(xcrun simctl launch:*)"])
    }
}
