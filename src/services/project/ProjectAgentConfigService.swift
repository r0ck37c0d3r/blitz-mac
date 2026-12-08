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
        // ~/.blitz/mcps is Blitz's own folder: no backups there.
        Self.writeJSON(settings, to: settingsFile, backUp: false)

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
        Self.writeOwnedFile(Data(claudeMdContent.utf8), to: claudeMd)

        let skillDirectories = ProjectSkillRoot.allCases.map {
            mcpsDir.appendingPathComponent($0.rawValue).appendingPathComponent("skills")
        }

        DispatchQueue.global(qos: .utility).async {
            if let bundledSkillsDir = Self.bundledProjectSkillsDirectory() {
                SkillInstaller.installAll(
                    from: bundledSkillsDir,
                    into: skillDirectories,
                    base: mcpsDir,
                    sourceLabel: "blitz",
                    fileManager: fm
                )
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
    /// Existing files are merged: only Blitz's own entries change, the rest is kept.
    /// A JSON file that exists but does not parse to an object is left unchanged.
    /// An existing file is backed up beside itself (`UserFileBackup`) before it changes.
    func ensureMCPConfig(
        in directory: URL,
        whitelistBlitzMCP: Bool = true,
        allowASCCLICalls: Bool = false,
        includeProjectDocFallback: Bool = true
    ) {
        let mcpFile = directory.appendingPathComponent(".mcp.json")
        let helperPath = BlitzPaths.mcpHelper.path
        let blitzMacosEntry: [String: Any] = ["command": helperPath]

        if ProjectPathGuard.isSafeToWrite(mcpFile, under: directory),
           var root = Self.jsonObjectToMerge(at: mcpFile) {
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
        let rootKeys: [(key: String, value: String)] = includeProjectDocFallback
            ? [
                ("project_doc_fallback_filenames", "[\"\(Self.rulesRelativePath)\"]"),
                ("project_doc_max_bytes", "65536"),
            ]
            : []
        let serverTable = [
            "[mcp_servers.blitz_macos]",
            "command = \"\(Self.escapeTOMLString(helperPath))\"",
            "cwd = \"\(Self.escapeTOMLString(directory.path))\"",
            "enabled_tools = [\(codexMacEnabledToolsToml)]",
        ]
        if ProjectPathGuard.isSafeToWrite(codexConfig, under: directory) {
            Self.updateCodexConfig(at: codexConfig, rootKeys: rootKeys, serverTable: serverTable)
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
            Self.writeOwnedFile(Data(rules.utf8), to: codexBlitzRulesFile)
        } else if FileManager.default.fileExists(atPath: codexBlitzRulesFile.path) {
            try? FileManager.default.removeItem(at: codexBlitzRulesFile)
        }

        let opencodeConfig = directory.appendingPathComponent("opencode.json")
        // opencode accepts comments (JSONC); such a file does not parse and is left unchanged.
        guard ProjectPathGuard.isSafeToWrite(opencodeConfig, under: directory),
              var opencodeRoot = Self.jsonObjectToMerge(at: opencodeConfig) else { return }
        if opencodeRoot["$schema"] == nil {
            opencodeRoot["$schema"] = "https://opencode.ai/config.json"
        }
        // opencode reads the Blitz rules file through `instructions` (Claude Code reads
        // `.claude/rules/` itself; Codex through `project_doc_fallback_filenames`).
        if includeProjectDocFallback {
            if opencodeRoot["instructions"] == nil {
                opencodeRoot["instructions"] = [Self.rulesRelativePath]
            } else if var instructions = opencodeRoot["instructions"] as? [String],
                      !instructions.contains(Self.rulesRelativePath) {
                instructions.append(Self.rulesRelativePath)
                opencodeRoot["instructions"] = instructions
            }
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
            var settings: [String: Any]?
            if ProjectPathGuard.lexists(settingsFile, fm) {
                settings = Self.jsonObjectToMerge(at: settingsFile).map { existing in Self.mergedClaudeSettings(
                    existing,
                    whitelistBlitzMCP: whitelistBlitzMCP,
                    allowASCCLICalls: allowASCCLICalls
                ) }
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
            if let settings { Self.writeJSON(settings, to: settingsFile) }
        }

        // Blitz no longer creates CLAUDE.md; one it created unchanged is removed.
        ShippedClaudeMd.removeIfShipped(projectDir: projectDir, fileManager: fm)

        let rulesDir = claudeDir.appendingPathComponent("rules")
        let blitzRules = rulesDir.appendingPathComponent("blitz.md")
        if ProjectPathGuard.isSafeToWrite(blitzRules, under: projectDir) {
            try? fm.createDirectory(at: rulesDir, withIntermediateDirectories: true)
            Self.writeOwnedFile(Data(Self.blitzRulesContent().utf8), to: blitzRules)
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

    /// Installs agent skills into `<project>/.claude/skills` and `<project>/.agents/skills`
    /// with `SkillInstaller` (folders with these names are Blitz-owned; other skills are untouched):
    /// the skills bundled with Blitz, then, in the background, the skills from the pinned
    /// asc skills checkout (fetched once per user) except names Blitz bundles.
    /// Afterwards the project's `.git/info/exclude` gets the files Blitz wrote (`GitExcludeWriter`).
    func ensureProjectSkills(projectDir: URL) {
        let fm = FileManager.default
        let skillDirectories = projectSkillDirectories(projectDir: projectDir)
        let bundledSkillsDir = Self.bundledProjectSkillsDirectory()
        var bundledNames = SkillInstaller.bundledSkillNames
        if let bundledSkillsDir {
            bundledNames.formUnion((try? fm.contentsOfDirectory(atPath: bundledSkillsDir.path)) ?? [])
            SkillInstaller.installAll(
                from: bundledSkillsDir,
                into: skillDirectories,
                base: projectDir,
                sourceLabel: "blitz",
                fileManager: fm
            )
        }

        Self.removeLegacyASCSkillsClone(projectDir: projectDir, fileManager: fm)

        let checkout = ascSkillsCheckout
        DispatchQueue.global(qos: .utility).async {
            do {
                try checkout.ensure()
                SkillInstaller.installAll(
                    from: checkout.skillsDirectory,
                    into: skillDirectories,
                    base: projectDir,
                    sourceLabel: "asc-skills@\(checkout.commit)",
                    skipNames: bundledNames,
                    fileManager: fm
                )
            } catch {
                print("[ProjectAgentConfigService] asc skills \(checkout.commit) unavailable (\(error.localizedDescription)); keeping the project's current skills")
            }
            GitExcludeWriter.update(projectDir: projectDir, fileManager: fm)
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

    static let rulesRelativePath = ".claude/rules/blitz.md"

    /// The object to merge Blitz's entries into: `[:]` when the file is absent, its
    /// contents when it parses to a JSON object, nil (logged; do not write) otherwise.
    static func jsonObjectToMerge(at url: URL, fileManager fm: FileManager = .default) -> [String: Any]? {
        guard ProjectPathGuard.lexists(url, fm) else { return [:] }
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            print("[ProjectAgentConfigService] \(url.path) is not a JSON object (comments or a syntax error?); leaving it unchanged")
            return nil
        }
        return object
    }

    /// Writes `object` unless the file already holds the same JSON. An existing file is
    /// backed up first (when `backUp`); if the backup fails, nothing is written.
    private static func writeJSON(_ object: [String: Any], to url: URL, backUp: Bool = true) {
        guard let data = try? JSONSerialization.data(
            withJSONObject: object,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        ) else { return }
        if let old = try? Data(contentsOf: url) {
            if old == data { return }
            if let oldObject = try? JSONSerialization.jsonObject(with: old) as? NSDictionary,
               oldObject.isEqual(to: object) { return }
        }
        writeReplacing(data, to: url, backUp: backUp)
    }

    /// Edits `.codex/config.toml` through `CodexConfigEditor`; writes only on a change.
    private static func updateCodexConfig(at url: URL, rootKeys: [(key: String, value: String)], serverTable: [String]) {
        var existing: String?
        if ProjectPathGuard.lexists(url) {
            guard ProjectPathGuard.isRegularFile(url),
                  let text = try? String(contentsOf: url, encoding: .utf8) else {
                print("[ProjectAgentConfigService] \(url.path) is not a readable UTF-8 file; leaving it unchanged")
                return
            }
            existing = text
        }
        let edited = CodexConfigEditor.edit(existing, rootKeys: rootKeys, serverTable: serverTable)
        guard edited != existing else { return }
        writeReplacing(Data(edited.utf8), to: url, backUp: true)
    }

    /// Writes a file Blitz owns outright; skipped when the content is unchanged.
    private static func writeOwnedFile(_ data: Data, to url: URL) {
        if (try? Data(contentsOf: url)) == data { return }
        writeReplacing(data, to: url, backUp: false)
    }

    private static func writeReplacing(_ data: Data, to url: URL, backUp: Bool) {
        let fm = FileManager.default
        if backUp, ProjectPathGuard.lexists(url, fm) {
            do {
                try UserFileBackup.backUp(url, fileManager: fm)
            } catch {
                print("[ProjectAgentConfigService] Could not back up \(url.path) (\(error)); leaving it unchanged")
                return
            }
        }
        do {
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
        } catch {
            print("[ProjectAgentConfigService] Failed to write \(url.path): \(error)")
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

    private static func ensureAllowPermission(_ permission: String, in allowList: inout [String]) {
        guard !allowList.contains(permission) else { return }
        allowList.append(permission)
    }

    private static func blitzRulesContent() -> String {
        guard let url = Bundle.appResources.url(forResource: "blitz-rules", withExtension: "md"),
              let content = try? String(contentsOf: url, encoding: .utf8) else {
            return "# Blitz MCP Integration\n"
        }
        return content
    }
}
