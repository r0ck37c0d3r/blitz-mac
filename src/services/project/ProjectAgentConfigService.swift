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
            includeProjectDocFallback: false,
            isBlitzFolder: true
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
    /// An existing file is backed up beside itself (`UserFileBackup`) before it changes,
    /// except in `isBlitzFolder` (`~/.blitz/mcps`, Blitz's own folder: no backups, no git).
    /// Project open only adds permissions; `removeASCCLIPermissions` takes Blitz's asc
    /// entries out when the user turns the setting off.
    func ensureMCPConfig(
        in directory: URL,
        whitelistBlitzMCP: Bool = true,
        allowASCCLICalls: Bool = false,
        includeProjectDocFallback: Bool = true,
        isBlitzFolder: Bool = false
    ) {
        let backUp = !isBlitzFolder
        var created: [String] = []  // config files this run created, for .git/info/exclude
        defer {
            if !isBlitzFolder, !created.isEmpty {
                let paths = created
                DispatchQueue.global(qos: .utility).async {
                    GitExcludeWriter.addCreatedFiles(paths, projectDir: directory)
                }
            }
        }

        let mcpFile = directory.appendingPathComponent(".mcp.json")
        let helperPath = BlitzPaths.mcpHelper.path
        let blitzMacosEntry: [String: Any] = ["command": helperPath]

        if ProjectPathGuard.isSafeToWrite(mcpFile, under: directory),
           var root = Self.jsonObjectToMerge(at: mcpFile) {
            var servers = root["mcpServers"] as? [String: Any] ?? [:]
            servers["blitz-macos"] = blitzMacosEntry
            for name in Self.retiredServerNames { servers.removeValue(forKey: name) }
            root["mcpServers"] = servers
            if Self.writeJSON(root, to: mcpFile, backUp: backUp) == .created { created.append(".mcp.json") }
        }

        let codexDir = directory.appendingPathComponent(".codex")
        let codexConfig = codexDir.appendingPathComponent("config.toml")
        let codexMacEnabledTools = whitelistBlitzMCP ? Self.blitzMacosToolNames() : Self.minimalBlitzMacosToolNames()
        let codexMacEnabledToolsToml = codexMacEnabledTools
            .map { "\"\(Self.escapeTOMLString($0))\"" }
            .joined(separator: ", ")
        let rootSettings = includeProjectDocFallback
            ? CodexConfigEditor.RootSettings(docFallbackPath: Self.rulesRelativePath, docMaxBytes: 65536)
            : .none
        let serverTable = [
            "[mcp_servers.blitz_macos]",
            "command = \"\(Self.escapeTOMLString(helperPath))\"",
            "cwd = \"\(Self.escapeTOMLString(directory.path))\"",
            "enabled_tools = [\(codexMacEnabledToolsToml)]",
        ]
        if ProjectPathGuard.isSafeToWrite(codexConfig, under: directory) {
            if Self.updateCodexConfig(at: codexConfig, root: rootSettings, serverTable: serverTable, backUp: backUp) == .created {
                created.append(".codex/config.toml")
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

        // Only adds; turning the setting off removes them once (`removeASCCLIPermissions`).
        if allowASCCLICalls {
            var opencodeBash: [String: Any] = [:]
            if let existingBash = opencodePermission["bash"] as? [String: Any] {
                opencodeBash = existingBash
            } else if let existingBashString = opencodePermission["bash"] as? String {
                opencodeBash["*"] = existingBashString
            }
            for pattern in Self.openCodeASCPatterns() {
                opencodeBash[pattern] = "allow"
            }
            opencodePermission["bash"] = opencodeBash
        }
        opencodeRoot["permission"] = opencodePermission

        if Self.writeJSON(opencodeRoot, to: opencodeConfig, backUp: backUp) == .created { created.append("opencode.json") }
    }

    /// The asc patterns Blitz adds to opencode's `permission.bash` when ASC CLI calls are allowed.
    private static func openCodeASCPatterns() -> [String] {
        let ascPath = BlitzPaths.bin.appendingPathComponent("asc").path
        return ["asc", "asc *", ascPath, "\(ascPath) *"]
    }

    /// Takes out the ASC CLI permissions Blitz adds when "Allow all ASC CLI calls" is on:
    /// `Bash(asc:*)` in `.claude/settings.local.json` and the asc patterns in opencode's
    /// `permission.bash`. Called once, when the user turns that setting off; project
    /// open never removes permissions. Existing files are backed up before they change.
    func removeASCCLIPermissionsFromAllProjects() {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: baseDirectory, includingPropertiesForKeys: [.isDirectoryKey]) else {
            return
        }
        for entry in entries {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: entry.path, isDirectory: &isDir), isDir.boolValue else { continue }
            Self.removeASCCLIPermissions(projectDir: entry)
        }
    }

    static func removeASCCLIPermissions(projectDir: URL, fileManager fm: FileManager = .default) {
        let settingsFile = projectDir.appendingPathComponent(".claude/settings.local.json")
        if ProjectPathGuard.lexists(settingsFile, fm),
           ProjectPathGuard.isSafeToWrite(settingsFile, under: projectDir, fileManager: fm),
           var settings = jsonObjectToMerge(at: settingsFile, fileManager: fm),
           var perms = settings["permissions"] as? [String: Any],
           var allow = perms["allow"] as? [String], allow.contains("Bash(asc:*)") {
            allow.removeAll { $0 == "Bash(asc:*)" }
            perms["allow"] = allow
            settings["permissions"] = perms
            writeJSON(settings, to: settingsFile)
        }

        let opencodeConfig = projectDir.appendingPathComponent("opencode.json")
        if ProjectPathGuard.lexists(opencodeConfig, fm),
           ProjectPathGuard.isSafeToWrite(opencodeConfig, under: projectDir, fileManager: fm),
           var root = jsonObjectToMerge(at: opencodeConfig, fileManager: fm),
           var permission = root["permission"] as? [String: Any],
           var bash = permission["bash"] as? [String: Any] {
            let patterns = openCodeASCPatterns()
            guard bash.keys.contains(where: patterns.contains) else { return }
            for pattern in patterns { bash.removeValue(forKey: pattern) }
            if bash.isEmpty {
                permission.removeValue(forKey: "bash")
            } else {
                permission["bash"] = bash
            }
            root["permission"] = permission
            writeJSON(root, to: opencodeConfig)
        }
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
            if let settings, Self.writeJSON(settings, to: settingsFile) == .created {
                DispatchQueue.global(qos: .utility).async {
                    GitExcludeWriter.addCreatedFiles([".claude/settings.local.json"], projectDir: projectDir)
                }
            }
        }

        // Blitz no longer creates CLAUDE.md; one it created unchanged is removed.
        ShippedClaudeMd.removeIfShipped(projectDir: projectDir, fileManager: fm)

        let rulesDir = claudeDir.appendingPathComponent("rules")
        let blitzRules = rulesDir.appendingPathComponent("blitz.md")
        if ProjectPathGuard.isSafeToWrite(blitzRules, under: projectDir) {
            try? fm.createDirectory(at: rulesDir, withIntermediateDirectories: true)
            Self.writeGeneratedRules(GeneratedRulesFile.content(for: Self.blitzRulesContent()), to: blitzRules)
        }

        ensureReviewerAgent(projectDir: projectDir)
        ensureProjectSkills(projectDir: projectDir)
    }

    /// Updates an existing `.claude/settings.local.json`: keeps everything the
    /// user added, removes retired server names and their `mcp__<name>__` tool
    /// permissions, and adds the `blitz-macos` server and (when whitelisted) its tools
    /// and `Bash(asc:*)` (when allowed).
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
            // Only adds: `Bash(asc:*)` may be the user's own "don't ask again" grant.
            if allowASCCLICalls {
                ensureAllowPermission("Bash(asc:*)", in: &allow)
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
                // Copies while holding the checkout's shared lock, so another Blitz
                // cannot replace or delete the checkout mid-copy.
                try checkout.withCheckout { checkoutDir in
                    SkillInstaller.installAll(
                        from: checkoutDir.appendingPathComponent("skills"),
                        into: skillDirectories,
                        base: projectDir,
                        sourceLabel: "asc-skills@\(checkout.commit)",
                        skipNames: bundledNames,
                        userSkillRoots: SkillInstaller.userGlobalSkillRoots,
                        fileManager: fm
                    )
                }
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

    /// The object to merge Blitz's entries into: `[:]` when the file is absent or holds only
    /// whitespace, its contents when it parses to a JSON object, nil (logged; do not write) otherwise.
    static func jsonObjectToMerge(at url: URL, fileManager fm: FileManager = .default) -> [String: Any]? {
        guard ProjectPathGuard.lexists(url, fm) else { return [:] }
        if let data = try? Data(contentsOf: url), let text = String(data: data, encoding: .utf8),
           text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return [:]
        }
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            print("[ProjectAgentConfigService] \(url.path) is not a JSON object (comments or a syntax error?); leaving it unchanged")
            return nil
        }
        return object
    }

    enum WriteResult: Equatable {
        case unchanged, created, updated, skipped
    }

    /// Writes `object` unless the file already holds the same JSON. A file Blitz creates
    /// (or one holding only whitespace) is serialized whole; an existing one is changed by
    /// `JSONTextEditor`, which rewrites only the values that differ, and the result is
    /// written only when it parses to exactly `object`. An existing file is backed up first
    /// (when `backUp`); if the backup fails, nothing is written.
    @discardableResult
    static func writeJSON(_ object: [String: Any], to url: URL, backUp: Bool = true) -> WriteResult {
        let fm = FileManager.default
        let exists = ProjectPathGuard.lexists(url, fm)
        var data: Data?
        if exists {
            guard let old = try? Data(contentsOf: url) else {
                print("[ProjectAgentConfigService] Could not read \(url.path); leaving it unchanged")
                return .skipped
            }
            if let oldObject = try? JSONSerialization.jsonObject(with: old) as? NSDictionary,
               oldObject.isEqual(to: object) { return .unchanged }
            guard let oldText = String(data: old, encoding: .utf8) else {
                print("[ProjectAgentConfigService] \(url.path) is not UTF-8; leaving it unchanged")
                return .skipped
            }
            if !oldText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                guard let edited = JSONTextEditor.render(original: oldText, target: object),
                      let editedObject = try? JSONSerialization.jsonObject(with: Data(edited.utf8)) as? NSDictionary,
                      editedObject.isEqual(to: object) else {
                    print("[ProjectAgentConfigService] Could not edit \(url.path) without touching other entries; leaving it unchanged")
                    return .skipped
                }
                if edited == oldText { return .unchanged }
                data = Data(edited.utf8)
            }
        }
        if data == nil {
            data = try? JSONSerialization.data(
                withJSONObject: object,
                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            )
        }
        guard let data else { return .skipped }
        guard writeReplacing(data, to: url, backUp: backUp) else { return .skipped }
        return exists ? .updated : .created
    }

    /// Edits `.codex/config.toml` through `CodexConfigEditor`; writes only on a change, and
    /// only when the result is certain to be sound: no value left open at the end, the edit
    /// applied again changes nothing, and exactly one `[mcp_servers.blitz_macos]` header
    /// outside any value. Otherwise the file is left unchanged (logged, no backup).
    @discardableResult
    static func updateCodexConfig(
        at url: URL,
        root: CodexConfigEditor.RootSettings,
        serverTable: [String],
        backUp: Bool = true
    ) -> WriteResult {
        var existing: String?
        if ProjectPathGuard.lexists(url) {
            guard ProjectPathGuard.isRegularFile(url),
                  let text = try? String(contentsOf: url, encoding: .utf8) else {
                print("[ProjectAgentConfigService] \(url.path) is not a readable UTF-8 file; leaving it unchanged")
                return .skipped
            }
            existing = text
        }
        let edited: String
        switch CodexConfigEditor.apply(existing, root: root, serverTable: serverTable) {
        case .declined(let reason):
            print("[ProjectAgentConfigService] Not editing \(url.path): \(reason)")
            return .skipped
        case .edited(let text):
            edited = text
        }
        guard edited != existing else { return .unchanged }
        let check = CodexConfigEditor.inspect(edited)
        guard !check.openAtEnd, check.ownedHeaders == 1,
              CodexConfigEditor.apply(edited, root: root, serverTable: serverTable) == .edited(edited) else {
            print("[ProjectAgentConfigService] Not editing \(url.path): the edited file did not check out; leaving it unchanged")
            return .skipped
        }
        guard writeReplacing(Data(edited.utf8), to: url, backUp: backUp) else { return .skipped }
        return existing == nil ? .created : .updated
    }

    /// Writes a file Blitz owns outright; skipped when the content is unchanged.
    private static func writeOwnedFile(_ data: Data, to url: URL) {
        if (try? Data(contentsOf: url)) == data { return }
        writeReplacing(data, to: url, backUp: false)
    }

    /// Writes the generated rules file (`GeneratedRulesFile`): nothing when it is current;
    /// a silent overwrite when the file is Blitz's own unedited text (marker hash matches);
    /// otherwise (no marker, or edited) a backup first.
    static func writeGeneratedRules(_ content: String, to url: URL) {
        let data = Data(content.utf8)
        guard let old = try? Data(contentsOf: url) else {
            writeReplacing(data, to: url, backUp: false)
            return
        }
        if old == data { return }
        let pristine = String(data: old, encoding: .utf8).map(GeneratedRulesFile.isPristine) ?? false
        writeReplacing(data, to: url, backUp: !pristine)
    }

    @discardableResult
    private static func writeReplacing(_ data: Data, to url: URL, backUp: Bool) -> Bool {
        let fm = FileManager.default
        if backUp, ProjectPathGuard.lexists(url, fm) {
            do {
                try UserFileBackup.backUp(url, fileManager: fm)
            } catch {
                print("[ProjectAgentConfigService] Could not back up \(url.path) (\(error)); leaving it unchanged")
                return false
            }
        }
        do {
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            print("[ProjectAgentConfigService] Failed to write \(url.path): \(error)")
            return false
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
