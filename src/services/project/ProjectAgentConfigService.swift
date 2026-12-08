import Foundation

/// Writes Blitz-owned agent config and installs Blitz-managed helper content.
struct ProjectAgentConfigService {
    let baseDirectory: URL

    private enum ProjectSkillRoot: String, CaseIterable {
        case claude = ".claude"
        case agents = ".agents"
    }

    /// Where project skills from the asc skills repository come from.
    var ascSkillsCheckout: ASCSkillsCheckout = .pinned

    /// Server names older Blitz versions wrote into agent configs. Removed from
    /// existing files; nothing else in those files is touched.
    static let retiredServerNames = ["blitz-iphone", "blitz-ios"]

    func ensureGlobalMCPConfigs(whitelistBlitzMCP: Bool = true, allowASCCLICalls: Bool = false) {
        let fm = FileManager.default
        let mcpsDir = BlitzPaths.mcps

        try? fm.createDirectory(at: mcpsDir, withIntermediateDirectories: true)

        ensureMCPConfig(
            in: mcpsDir,
            whitelistBlitzMCP: whitelistBlitzMCP,
            allowASCCLICalls: allowASCCLICalls,
            includeProjectDocFallback: false
        )

        let claudeDir = mcpsDir.appendingPathComponent(".claude")
        let settingsFile = claudeDir.appendingPathComponent("settings.local.json")
        try? fm.createDirectory(at: claudeDir, withIntermediateDirectories: true)
        var allowList: [String] = [
            "mcp__blitz-macos__asc_set_credentials",
            "mcp__blitz-macos__asc_web_auth",
            "Bash(python3:*)",
        ]
        if whitelistBlitzMCP {
            allowList = Self.allBlitzMCPToolPermissions()
        }
        if allowASCCLICalls {
            Self.ensureAllowPermission("Bash(asc:*)", in: &allowList)
        }
        let settings: [String: Any] = [
            "enabledMcpjsonServers": ["blitz-macos"],
            "permissions": ["allow": allowList]
        ]
        if let data = try? JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: settingsFile)
        }

        let claudeMd = mcpsDir.appendingPathComponent("CLAUDE.md")
        let claudeMdContent = """
        # Blitz — Global Agent Context

        This directory is used by Blitz to run agent sessions outside of a project context
        (e.g. App Store Connect API key setup during onboarding).

        ## Available MCP Tools

        The `blitz-macos` MCP server is connected. Key tools for ASC setup:

        - `asc_web_auth` — Opens the Apple ID login window in Blitz to authenticate a web session.
          Call this first if you get a 401 from iris APIs or if no web session exists.
        - `asc_set_credentials` — Pre-fills the ASC credential form in Blitz with issuer ID
          and a path to the .p8 private key file. `keyId` is optional and can be derived from an
          Apple-named file like `AuthKey_<KEYID>.p8`. The user must confirm in the UI.
          Parameters: `issuerId` (string), `privateKeyPath` (string, absolute path to .p8 file),
          `keyId` (optional string).
        """
        try? claudeMdContent.write(to: claudeMd, atomically: true, encoding: .utf8)

        let skillDirectories = ProjectSkillRoot.allCases.map {
            mcpsDir.appendingPathComponent($0.rawValue).appendingPathComponent("skills")
        }

        DispatchQueue.global(qos: .utility).async {
            for skillsDir in skillDirectories {
                try? fm.createDirectory(at: skillsDir, withIntermediateDirectories: true)
            }

            if let bundledSkillsDir = Self.bundledProjectSkillsDirectory() {
                Self.syncSkillDirectories(from: bundledSkillsDir, into: skillDirectories, using: fm)
            }
        }
    }

    func ensureAllProjectMCPConfigs(whitelistBlitzMCP: Bool = true, allowASCCLICalls: Bool = false) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: baseDirectory, includingPropertiesForKeys: [.isDirectoryKey]) else {
            return
        }

        for entry in entries {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: entry.path, isDirectory: &isDir), isDir.boolValue else { continue }
            ensureMCPConfig(
                in: entry,
                whitelistBlitzMCP: whitelistBlitzMCP,
                allowASCCLICalls: allowASCCLICalls,
                includeProjectDocFallback: true
            )
        }
    }

    func ensureMCPConfig(
        projectId: String,
        whitelistBlitzMCP: Bool = true,
        allowASCCLICalls: Bool = false
    ) {
        let projectDir = baseDirectory.appendingPathComponent(projectId)
        ensureMCPConfig(
            in: projectDir,
            whitelistBlitzMCP: whitelistBlitzMCP,
            allowASCCLICalls: allowASCCLICalls,
            includeProjectDocFallback: true
        )
    }

    /// Writes `.mcp.json`, `.codex/config.toml`, and `opencode.json` into `directory`.
    func ensureMCPConfig(
        in directory: URL,
        whitelistBlitzMCP: Bool = true,
        allowASCCLICalls: Bool = false,
        includeProjectDocFallback: Bool = true
    ) {
        let mcpFile = directory.appendingPathComponent(".mcp.json")
        let helperPath = BlitzPaths.mcpHelper.path
        let blitzMacosEntry: [String: Any] = ["command": helperPath]

        if ProjectPathGuard.isSafeToWrite(mcpFile, under: directory) {
            var root: [String: Any] = [:]
            if let data = try? Data(contentsOf: mcpFile),
               let existing = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                root = existing
            }
            var servers = root["mcpServers"] as? [String: Any] ?? [:]
            servers["blitz-macos"] = blitzMacosEntry
            for name in Self.retiredServerNames { servers.removeValue(forKey: name) }
            root["mcpServers"] = servers
            Self.writeJSON(root, to: mcpFile)
        }

        let codexDir = directory.appendingPathComponent(".codex")
        let codexConfig = codexDir.appendingPathComponent("config.toml")
        let codexMacEnabledTools = whitelistBlitzMCP ? Self.blitzMacosToolNames() : Self.minimalBlitzMacosToolNames()
        let codexMacEnabledToolsToml = codexMacEnabledTools
            .map { "\"\(Self.escapeTOMLString($0))\"" }
            .joined(separator: ", ")
        let codexProjectDocFallbackLine = includeProjectDocFallback
            ? "project_doc_fallback_filenames = [\".claude/rules/blitz.md\"]"
            : ""
        let codexProjectDocMaxBytesLine = includeProjectDocFallback ? "project_doc_max_bytes = 65536" : ""
        // Blitz owns this file and rewrites it whole, which also drops the
        // retired blitz-iphone server tables.
        let toml = """
        \(codexProjectDocFallbackLine)
        \(codexProjectDocMaxBytesLine)

        [mcp_servers.blitz_macos]
        command = "\(Self.escapeTOMLString(helperPath))"
        cwd = "\(Self.escapeTOMLString(directory.path))"
        enabled_tools = [\(codexMacEnabledToolsToml)]
        """
        if ProjectPathGuard.isSafeToWrite(codexConfig, under: directory) {
            do {
                try FileManager.default.createDirectory(at: codexDir, withIntermediateDirectories: true)
                try toml.write(to: codexConfig, atomically: true, encoding: .utf8)
            } catch {
                print("[ProjectAgentConfigService] Failed to write .codex/config.toml: \(error)")
            }
        }

        let codexRulesDir = codexDir.appendingPathComponent("rules")
        let codexBlitzRulesFile = codexRulesDir.appendingPathComponent("blitz.rules")
        if !ProjectPathGuard.isSafeToWrite(codexBlitzRulesFile, under: directory) {
            // Skipped; the guard logged why.
        } else if allowASCCLICalls {
            let ascPath = BlitzPaths.bin.appendingPathComponent("asc").path
            let rules = """
            # Managed by Blitz. Allows ASC CLI commands without approval prompts.
            prefix_rule(pattern=["asc"], decision="allow")
            prefix_rule(pattern=["\(Self.escapeStarlarkString(ascPath))"], decision="allow")
            """
            do {
                try FileManager.default.createDirectory(at: codexRulesDir, withIntermediateDirectories: true)
                try rules.write(to: codexBlitzRulesFile, atomically: true, encoding: .utf8)
            } catch {
                print("[ProjectAgentConfigService] Failed to write .codex/rules/blitz.rules: \(error)")
            }
        } else if FileManager.default.fileExists(atPath: codexBlitzRulesFile.path) {
            try? FileManager.default.removeItem(at: codexBlitzRulesFile)
        }

        let opencodeConfig = directory.appendingPathComponent("opencode.json")
        guard ProjectPathGuard.isSafeToWrite(opencodeConfig, under: directory) else { return }
        var opencodeRoot: [String: Any] = [:]
        if let data = try? Data(contentsOf: opencodeConfig),
           let existing = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            opencodeRoot = existing
        }
        if opencodeRoot["$schema"] == nil {
            opencodeRoot["$schema"] = "https://opencode.ai/config.json"
        }

        var opencodeMcp = opencodeRoot["mcp"] as? [String: Any] ?? [:]
        opencodeMcp["blitz-macos"] = [
            "type": "local",
            "command": [helperPath],
            "enabled": true,
        ]
        for name in Self.retiredServerNames { opencodeMcp.removeValue(forKey: name) }
        opencodeRoot["mcp"] = opencodeMcp

        var opencodePermission: [String: Any] = [:]
        if let existingPermission = opencodeRoot["permission"] as? [String: Any] {
            opencodePermission = existingPermission
        } else if let existingPermissionString = opencodeRoot["permission"] as? String {
            opencodePermission["*"] = existingPermissionString
        }

        for key in opencodePermission.keys where Self.retiredServerNames.contains(where: { key.hasPrefix("\($0)_") }) {
            opencodePermission.removeValue(forKey: key)
        }

        let opencodeMCPPermissionKeys = Self.allOpenCodeBlitzMCPPermissionKeys()
        if whitelistBlitzMCP {
            for key in opencodeMCPPermissionKeys {
                opencodePermission[key] = "allow"
            }
        } else {
            for key in opencodeMCPPermissionKeys {
                opencodePermission[key] = "ask"
            }
            opencodePermission["blitz-macos_asc_set_credentials"] = "allow"
            opencodePermission["blitz-macos_asc_web_auth"] = "allow"
        }

        var opencodeBash: [String: Any] = [:]
        if let existingBash = opencodePermission["bash"] as? [String: Any] {
            opencodeBash = existingBash
        } else if let existingBashString = opencodePermission["bash"] as? String {
            opencodeBash["*"] = existingBashString
        }
        let ascPath = BlitzPaths.bin.appendingPathComponent("asc").path
        let ascPatterns = [
            "asc",
            "asc *",
            ascPath,
            "\(ascPath) *",
        ]
        if allowASCCLICalls {
            for pattern in ascPatterns {
                opencodeBash[pattern] = "allow"
            }
        } else {
            for pattern in ascPatterns {
                opencodeBash.removeValue(forKey: pattern)
            }
        }
        if opencodeBash.isEmpty {
            opencodePermission.removeValue(forKey: "bash")
        } else {
            opencodePermission["bash"] = opencodeBash
        }
        opencodeRoot["permission"] = opencodePermission

        Self.writeJSON(opencodeRoot, to: opencodeConfig)
    }

    func ensureClaudeFiles(
        projectId: String,
        projectType: ProjectType,
        whitelistBlitzMCP: Bool = true,
        allowASCCLICalls: Bool = false
    ) {
        let fm = FileManager.default
        let projectDir = baseDirectory.appendingPathComponent(projectId)
        let claudeDir = projectDir.appendingPathComponent(".claude")

        let settingsFile = claudeDir.appendingPathComponent("settings.local.json")
        if ProjectPathGuard.isSafeToWrite(settingsFile, under: projectDir) {
            try? fm.createDirectory(at: claudeDir, withIntermediateDirectories: true)
            var settings: [String: Any]
            if let data = try? Data(contentsOf: settingsFile),
               let existing = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                settings = Self.mergedClaudeSettings(
                    existing,
                    whitelistBlitzMCP: whitelistBlitzMCP,
                    allowASCCLICalls: allowASCCLICalls
                )
            } else {
                var defaultAllow: [String] = [
                    "Bash(curl:*)",
                    "Bash(xcrun simctl terminate:*)",
                    "Bash(xcrun simctl launch:*)",
                    "mcp__blitz-macos__app_get_state",
                ]
                if whitelistBlitzMCP {
                    defaultAllow = Self.allBlitzMCPToolPermissions() + [
                        "Bash(curl:*)",
                        "Bash(xcrun simctl terminate:*)",
                        "Bash(xcrun simctl launch:*)",
                    ]
                }
                if allowASCCLICalls {
                    Self.ensureAllowPermission("Bash(asc:*)", in: &defaultAllow)
                }
                settings = [
                    "permissions": ["allow": defaultAllow],
                    "enabledMcpjsonServers": ["blitz-macos"],
                ]
            }
            Self.writeJSON(settings, to: settingsFile)
        }

        let claudeMdFile = projectDir.appendingPathComponent("CLAUDE.md")
        if !ProjectPathGuard.lexists(claudeMdFile, fm),
           ProjectPathGuard.isSafeToWrite(claudeMdFile, under: projectDir) {
            try? Self.claudeMdContent(projectType: projectType)
                .write(to: claudeMdFile, atomically: true, encoding: .utf8)
        }

        let rulesDir = claudeDir.appendingPathComponent("rules")
        let blitzRules = rulesDir.appendingPathComponent("blitz.md")
        if ProjectPathGuard.isSafeToWrite(blitzRules, under: projectDir) {
            try? fm.createDirectory(at: rulesDir, withIntermediateDirectories: true)
            try? Self.blitzRulesContent().write(to: blitzRules, atomically: true, encoding: .utf8)
        }

        ensureReviewerAgent(projectDir: projectDir)
        ensureProjectSkills(projectDir: projectDir)
    }

    /// Updates an existing `.claude/settings.local.json`: keeps everything the
    /// user added, removes retired server names and their `mcp__<name>__` tool
    /// permissions, and adds the `blitz-macos` server and (when whitelisted) its tools.
    static func mergedClaudeSettings(
        _ existing: [String: Any],
        whitelistBlitzMCP: Bool,
        allowASCCLICalls: Bool
    ) -> [String: Any] {
        var settings = existing
        var servers = (existing["enabledMcpjsonServers"] as? [String]) ?? []
        servers.removeAll { retiredServerNames.contains($0) }
        if !servers.contains("blitz-macos") { servers.insert("blitz-macos", at: 0) }
        settings["enabledMcpjsonServers"] = servers

        if var perms = existing["permissions"] as? [String: Any],
           var allow = perms["allow"] as? [String] {
            allow.removeAll { entry in
                retiredServerNames.contains { entry.hasPrefix("mcp__\($0)__") }
            }
            if whitelistBlitzMCP {
                for tool in allBlitzMCPToolPermissions() where !allow.contains(tool) {
                    allow.append(tool)
                }
            }
            if allowASCCLICalls {
                ensureAllowPermission("Bash(asc:*)", in: &allow)
            } else {
                allow.removeAll { $0 == "Bash(asc:*)" }
            }
            perms["allow"] = allow
            settings["permissions"] = perms
        }
        return settings
    }

    /// Writes the bundled App Store review agent into the project (no git, no network).
    func ensureReviewerAgent(projectDir: URL) {
        ReviewerAgentInstaller.install(projectDir: projectDir)
    }

    /// Copies agent skills into `<project>/.claude/skills` and `<project>/.agents/skills`:
    /// skills from the pinned asc skills checkout (fetched once per user, in the
    /// background), then the skills bundled with Blitz, which win on a name clash.
    /// When the checkout cannot be fetched, the skills a project already has stay.
    func ensureProjectSkills(projectDir: URL) {
        let fm = FileManager.default
        let skillDirectories = projectSkillDirectories(projectDir: projectDir)
            .filter { ProjectPathGuard.isSafeToWrite($0, under: projectDir) }

        for skillsDir in skillDirectories {
            try? fm.createDirectory(at: skillsDir, withIntermediateDirectories: true)
        }

        if let bundledSkillsDir = Self.bundledProjectSkillsDirectory() {
            Self.syncSkillDirectories(from: bundledSkillsDir, into: skillDirectories, base: projectDir, using: fm)
        }

        Self.removeLegacyASCSkillsClone(projectDir: projectDir, fileManager: fm)

        guard !skillDirectories.isEmpty else { return }
        let checkout = ascSkillsCheckout
        DispatchQueue.global(qos: .utility).async {
            do {
                try checkout.ensure()
                Self.syncSkillDirectories(from: checkout.skillsDirectory, into: skillDirectories, base: projectDir, using: fm)
            } catch {
                print("[ProjectAgentConfigService] asc skills \(checkout.commit) unavailable (\(error.localizedDescription)); keeping the project's current skills")
            }

            if let bundledSkillsDir = Self.bundledProjectSkillsDirectory() {
                Self.syncSkillDirectories(from: bundledSkillsDir, into: skillDirectories, base: projectDir, using: fm)
            }
        }
    }

    /// Older Blitz versions kept a `git clone` of the asc skills repo in
    /// `<project>/.claude/asc-skills`. Removes it when its `.git/config` names
    /// only that remote; any other folder there is left alone.
    @discardableResult
    static func removeLegacyASCSkillsClone(projectDir: URL, fileManager fm: FileManager = .default) -> Bool {
        let repoDir = projectDir.appendingPathComponent(".claude/asc-skills")
        guard ProjectPathGuard.lexists(repoDir, fm),
              ProjectPathGuard.isSafeToWrite(repoDir, under: projectDir, fileManager: fm),
              ProjectPathGuard.isCloneOf(
                ASCSkillsCheckout.legacyRemoteURLs,
                gitDir: repoDir.appendingPathComponent(".git"),
                fileManager: fm
              )
        else { return false }
        return (try? fm.removeItem(at: repoDir)) != nil
    }

    private func projectSkillDirectories(projectDir: URL) -> [URL] {
        ProjectSkillRoot.allCases.map {
            projectDir
                .appendingPathComponent($0.rawValue)
                .appendingPathComponent("skills")
        }
    }

    static func allBlitzMCPToolPermissions() -> [String] {
        blitzMacosToolNames().map { "mcp__blitz-macos__\($0)" }
    }

    private static func blitzMacosToolNames() -> [String] {
        MCPRegistry.allToolNames()
    }

    private static func minimalBlitzMacosToolNames() -> [String] {
        ["asc_set_credentials", "asc_web_auth"]
    }

    private static func allOpenCodeBlitzMCPPermissionKeys() -> [String] {
        blitzMacosToolNames().map { "blitz-macos_\($0)" }
    }

    private static func writeJSON(_ object: [String: Any], to url: URL) {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]) else {
            return
        }
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            print("[ProjectAgentConfigService] Failed to write \(url.lastPathComponent): \(error)")
        }
    }

    private static func escapeTOMLString(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    private static func escapeStarlarkString(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    private static func bundledProjectSkillsDirectory() -> URL? {
        let fm = FileManager.default

        if let bundleSkills = Bundle.main.resourceURL?.appendingPathComponent("claude-skills"),
           fm.fileExists(atPath: bundleSkills.path) {
            return bundleSkills
        }

        #if DEBUG
        let repoSkills = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("resources/skills")
        if fm.fileExists(atPath: repoSkills.path) {
            return repoSkills
        }
        #endif

        return nil
    }

    /// Replaces each skill folder from `sourceSkillsDir` in every destination.
    /// With a `base`, a destination is skipped when a folder between `base` and
    /// it is a symbolic link (checked again here because this runs later, in the background).
    private static func syncSkillDirectories(from sourceSkillsDir: URL, into destinations: [URL], base: URL? = nil, using fm: FileManager) {
        guard let skillDirs = try? fm.contentsOfDirectory(
            at: sourceSkillsDir,
            includingPropertiesForKeys: [.isDirectoryKey]
        ) else { return }

        for destination in destinations {
            if let base, !ProjectPathGuard.isSafeToWrite(destination, under: base, fileManager: fm) { continue }
            for srcSkillDir in skillDirs {
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: srcSkillDir.path, isDirectory: &isDir),
                      isDir.boolValue else { continue }

                let destSkillDir = destination.appendingPathComponent(srcSkillDir.lastPathComponent)
                // removeItem deletes a link itself, never what it points to.
                if ProjectPathGuard.lexists(destSkillDir, fm) {
                    try? fm.removeItem(at: destSkillDir)
                }
                try? fm.copyItem(at: srcSkillDir, to: destSkillDir)
            }
        }
    }

    private static func ensureAllowPermission(_ permission: String, in allowList: inout [String]) {
        guard !allowList.contains(permission) else { return }
        allowList.append(permission)
    }

    private static func claudeMdContent(projectType: ProjectType) -> String {
        guard let templateURL = Bundle.appResources.url(forResource: "CLAUDE.md", withExtension: "template"),
              var template = try? String(contentsOf: templateURL, encoding: .utf8) else {
            return "# Blitz AI Agent Guide\n"
        }

        let header: String
        switch projectType {
        case .swift:
            header = "Swift Project — Blitz AI Agent Guide"
        case .reactNative:
            header = "React Native Project — Blitz AI Agent Guide"
        case .flutter:
            header = "Flutter Project — Blitz AI Agent Guide"
        }
        template = template.replacingOccurrences(of: "{{PROJECT_TYPE_HEADER}}", with: header)

        return template
    }

    private static func blitzRulesContent() -> String {
        guard let url = Bundle.appResources.url(forResource: "blitz-rules", withExtension: "md"),
              let content = try? String(contentsOf: url, encoding: .utf8) else {
            return "# Blitz MCP Integration\n"
        }
        return content
    }
}
