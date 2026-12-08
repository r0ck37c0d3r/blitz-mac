import Foundation
import Testing
@testable import Blitz

// Tests for the editors that change user config files: CodexConfigEditor (TOML),
// JSONTextEditor, the generated rules file marker, ASC permission removal and
// GitExcludeWriter outside a plain repository root.

private func tempDir(_ name: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(name)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url.resolvingSymlinksInPath()
}

private let serverTable = [
    "[mcp_servers.blitz_macos]",
    "command = \"/h/blitz-macos-mcp\"",
    "cwd = \"/p\"",
    "enabled_tools = [\"a\", \"b\"]",
]
private let rootSettings = CodexConfigEditor.RootSettings(docFallbackPath: ".claude/rules/blitz.md", docMaxBytes: 65536)

// MARK: - Codex: crash shapes

@Test func codexEditorHandlesOwnedHeaderWithoutKeys() throws {
    // Each used to crash with an inverted range.
    let commentsOnly = "[mcp_servers.blitz_macos]\n# command = \"/x\"\n\n[other]\na = 1\n"
    let r1 = try #require(CodexConfigEditor.edit(commentsOnly, root: .none, serverTable: serverTable))
    #expect(r1 == "[mcp_servers.blitz_macos]\ncommand = \"/h/blitz-macos-mcp\"\ncwd = \"/p\"\nenabled_tools = [\"a\", \"b\"]\n# command = \"/x\"\n\n[other]\na = 1\n")

    let subtableNext = "model = \"o3\"\n\n[mcp_servers.blitz_macos]\n\n[mcp_servers.blitz_macos.env]\nFOO = \"1\"\n"
    let r2 = try #require(CodexConfigEditor.edit(subtableNext, root: .none, serverTable: serverTable))
    #expect(r2 == "model = \"o3\"\n\n[mcp_servers.blitz_macos]\ncommand = \"/h/blitz-macos-mcp\"\ncwd = \"/p\"\nenabled_tools = [\"a\", \"b\"]\n\n[mcp_servers.blitz_macos.env]\nFOO = \"1\"\n")

    let lastLine = "model = \"o3\"\n[mcp_servers.blitz_macos]"
    let r3 = try #require(CodexConfigEditor.edit(lastLine, root: .none, serverTable: serverTable))
    #expect(r3 == "model = \"o3\"\n" + serverTable.joined(separator: "\n") + "\n")
}

@Test func codexEditorKeepsUserChoicesInOwnedKeys() throws {
    let existing = """
    project_doc_fallback_filenames = ["AGENTS.md", "CLAUDE.md"]  # mine
    project_doc_max_bytes = 200000

    [mcp_servers.blitz_macos]  # blitz
    command = "/stale"  # keep me
    cwd = "/p"
    enabled_tools = ["a", "b"]
    startup_timeout_sec = 30
    enabled = false

    """
    let result = try #require(CodexConfigEditor.edit(existing, root: rootSettings, serverTable: serverTable))
    #expect(result == """
    project_doc_fallback_filenames = ["AGENTS.md", "CLAUDE.md", ".claude/rules/blitz.md"]  # mine
    project_doc_max_bytes = 200000

    [mcp_servers.blitz_macos]  # blitz
    command = "/h/blitz-macos-mcp"  # keep me
    cwd = "/p"
    enabled_tools = ["a", "b"]
    startup_timeout_sec = 30
    enabled = false

    """)
    // Lower max bytes are raised; values it cannot read are left.
    #expect(CodexConfigEditor.edit("project_doc_max_bytes = 1_000\n", root: rootSettings, serverTable: serverTable)?
        .hasPrefix("project_doc_max_bytes = 65536\nproject_doc_fallback_filenames") == true)
    #expect(CodexConfigEditor.edit("project_doc_max_bytes = 0x10\n", root: rootSettings, serverTable: serverTable)?
        .hasPrefix("project_doc_max_bytes = 0x10\n") == true)
}

@Test func codexEditorDeclinesWhatItCannotEditSafely() {
    let declined = [
        "x = [ # open\n  1,\n",
        "s = \"\"\"\nnever closed\n[mcp_servers.blitz_macos]\n",
        "mcp_servers.blitz_macos.command = \"/x\"\nmodel = \"o3\"\n",
        "[mcp_servers]\nblitz_macos = { command = \"/x\" }\n",
        "mcp_servers = { other = { command = \"/x\" } }\n",
        "[mcp_servers.blitz_macos]\ncommand = \"/a\"\n[mcp_servers.blitz_macos]\ncwd = \"/b\"\n",
        "[[mcp_servers]]\nname = \"x\"\n",
    ]
    for text in declined {
        #expect(CodexConfigEditor.edit(text, root: rootSettings, serverTable: serverTable) == nil, "\(text)")
    }
}

@Test func codexConfigWriterLeavesDeclinedFilesAlone() throws {
    let dir = try tempDir("blitz-codex-declined")
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("config.toml")
    let text = "x = [\n  1,\n"
    try text.write(to: file, atomically: true, encoding: .utf8)
    for _ in 0..<3 {
        #expect(ProjectAgentConfigService.updateCodexConfig(at: file, root: rootSettings, serverTable: serverTable) == .skipped)
    }
    #expect(try String(contentsOf: file, encoding: .utf8) == text)
    #expect(UserFileBackup.backups(of: file).isEmpty)
}

@Test func codexEditorUsesTheFilesLineEndings() throws {
    let existing = "model = \"o3\"\r\n\r\n[mcp_servers.blitz_macos]\r\ncommand = \"/stale\"\r\n\r\n[x]\r\na = 1"
    let result = try #require(CodexConfigEditor.edit(existing, root: rootSettings, serverTable: serverTable))
    #expect(result == "model = \"o3\"\r\nproject_doc_fallback_filenames = [\".claude/rules/blitz.md\"]\r\nproject_doc_max_bytes = 65536\r\n\r\n[mcp_servers.blitz_macos]\r\ncommand = \"/h/blitz-macos-mcp\"\r\ncwd = \"/p\"\r\nenabled_tools = [\"a\", \"b\"]\r\n\r\n[x]\r\na = 1")
    let appended = try #require(CodexConfigEditor.edit("a = 1\r\nb = 2", root: .none, serverTable: serverTable))
    #expect(appended == "a = 1\r\nb = 2\r\n\r\n" + serverTable.joined(separator: "\r\n") + "\r\n")
}

// MARK: - Codex: corpus property test

private struct CodexCase {
    let name: String
    let text: String
    var declines = false
}

/// Lines Blitz may change or drop: values containing "stale"/"retired", retired
/// table headers, and Blitz's root keys.
private func isOwnedLine(_ line: String) -> Bool {
    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.contains("stale") || trimmed.contains("retired") || trimmed.contains("blitz-iphone")
        || trimmed.contains("blitz-ios") || trimmed.hasPrefix("project_doc_")
}

private func comparableLines(_ text: String) -> [String] {
    let body = text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
    return CodexConfigEditor.splitLines(body).map { $0.unicodeScalars.last == "\r" ? String($0.dropLast()) : $0 }
}

private let codexCorpus: [CodexCase] = [
    CodexCase(name: "owned header, comment only", text: "[mcp_servers.blitz_macos]\n# command = \"/x\"\n\n[other]\na = 1\n"),
    CodexCase(name: "owned header, subtable next", text: "model = \"o3\"\n\n[mcp_servers.blitz_macos]\n\n[mcp_servers.blitz_macos.env]\nFOO = \"1\"\n"),
    CodexCase(name: "owned header last line", text: "model = \"o3\"\n[mcp_servers.blitz_macos]"),
    CodexCase(name: "stale owned table", text: "model = \"o3\"\n\n[mcp_servers.blitz_macos]\ncommand = \"/stale\"\nenabled_tools = [ \"stale\",\n  \"stale2\" ]\n\n[profiles.x]\nmodel = \"y\"\n"),
    CodexCase(name: "BOM", text: "\u{FEFF}[profiles.x]\nmodel = \"y\"\n"),
    CodexCase(name: "BOM with root keys", text: "\u{FEFF}model = \"o3\"\n"),
    CodexCase(name: "root dotted key", text: "mcp_servers.blitz_macos.command = \"/x\"\nmodel = \"o3\"\n", declines: true),
    CodexCase(name: "inline under mcp_servers", text: "[mcp_servers]\nblitz_macos = { command = \"/x\" }\n", declines: true),
    CodexCase(name: "dotted under mcp_servers", text: "[mcp_servers]\nblitz_macos.command = \"/x\"\n", declines: true),
    CodexCase(name: "root inline mcp_servers", text: "mcp_servers = { a = { command = \"/x\" } }\n", declines: true),
    CodexCase(name: "array of mcp_servers", text: "[[mcp_servers]]\nname = \"x\"\n", declines: true),
    CodexCase(name: "user choices", text: "project_doc_fallback_filenames = [\"AGENTS.md\", \"CLAUDE.md\"]\nproject_doc_max_bytes = 200000\n\n[mcp_servers.blitz_macos]\ncommand = \"/stale\"\ncwd = \"/stale\"\nenabled_tools = [\"stale\"]\nstartup_timeout_sec = 30\nenabled = false\n"),
    CodexCase(name: "retired, array tables, multi-line literal", text: "a = 1\n\n\n\n[mcp_servers.\"blitz-ios\"]\ncommand=\"retired\"\n\n\n\n[[arr.of.tables]]\nv = [\n  [1,2],\n  [3]\n]\ns = '''\n[mcp_servers.blitz_macos]\n'''\n"),
    CodexCase(name: "comments and hashes in strings", text: "# about foo\n[foo]\nproject_doc_max_bytes = 5\nx = \"a # b\" # [c]\ny = { a = [1, 2] }\n"),
    CodexCase(name: "escapes and quote runs", text: "a = \"x\\\\\"\nb = \"\"\"q\"\"\"\"\n[t]\nc = 1"),
    CodexCase(name: "spaced quoted owned header with comment", text: "  [ mcp_servers . \"blitz_macos\" ]   # mine\ncommand = \"/stale\"\n# trailing note\n"),
    CodexCase(name: "unterminated array", text: "x = [ # open\n  1,\n", declines: true),
    CodexCase(name: "unterminated multi-line string", text: "s = \"\"\"\nopen\n[mcp_servers.blitz_macos]\ncommand = \"/x\"\n", declines: true),
    CodexCase(name: "duplicate owned tables", text: "[mcp_servers.blitz_macos]\ncommand = \"/a\"\n\n[mcp_servers.blitz_macos]\ncwd = \"/b\"\n", declines: true),
    CodexCase(name: "CRLF", text: "model = \"o3\"\r\n\r\n[mcp_servers.blitz_macos]\r\ncommand = \"/stale\"\r\n\r\n[x]\r\na = 1\r\n"),
    CodexCase(name: "CRLF no final newline", text: "a = 1\r\nb = 2"),
    CodexCase(name: "lone CR blank lines", text: "a = 1\n\r\n\r\n[x]\nb = 2\n"),
    CodexCase(name: "root keys after a table", text: "[foo]\nproject_doc_max_bytes = 1\nproject_doc_fallback_filenames = [\"X.md\"]\n"),
    CodexCase(name: "multi-line fallback", text: "project_doc_fallback_filenames = [\n  \"AGENTS.md\",\n]\n"),
    CodexCase(name: "fallback already listed", text: "project_doc_fallback_filenames = ['.claude/rules/blitz.md']\n"),
    CodexCase(name: "fallback trailing comma", text: "project_doc_fallback_filenames = [\"AGENTS.md\",]\n"),
    CodexCase(name: "fallback empty", text: "project_doc_fallback_filenames = []\n"),
    CodexCase(name: "fallback not strings", text: "project_doc_fallback_filenames = \"AGENTS.md\"\n"),
    CodexCase(name: "max bytes underscores", text: "project_doc_max_bytes = 1_000_000\n"),
    CodexCase(name: "max bytes hex", text: "project_doc_max_bytes = 0x10\n"),
    CodexCase(name: "owned subtable and dotted keys", text: "[mcp_servers.blitz_macos]\ncommand = \"/stale\"\nenv.X = \"1\"\n\n[mcp_servers.blitz_macos.tools]\nfoo = true\n"),
    CodexCase(name: "quoted table names", text: "[mcp_servers.\"my server\"]\ncommand = \"/mine\"\n['quoted'.\"x.y\"]\nz = 1\n"),
    CodexCase(name: "no trailing newline", text: "model = \"o3\""),
    CodexCase(name: "comments only", text: "# just a note\n# another\n"),
    CodexCase(name: "whitespace only", text: "\n\n"),
    CodexCase(name: "header-like lines in a basic multi-line string", text: "[mcp_servers.mine]\ncommand = \"/mine\"\nprompt = \"\"\"\n[mcp_servers.blitz_macos]\ncommand = \"/not-a-key\"\n\"\"\"\n"),
    CodexCase(name: "retired table with env subtable", text: "[mcp_servers.\"blitz-iphone\"]\ncommand = \"/retired\"\n\n[mcp_servers.\"blitz-iphone\".env]\nA = \"retired\"\n\n# keep\n[profiles.x]\nmodel = \"y\"\n"),
    CodexCase(name: "duplicate owned key", text: "[mcp_servers.blitz_macos]\ncommand = \"/stale\"\ncommand = \"/stale2\"\n"),
]

private let pythonHasTomllib: Bool = {
    guard FileManager.default.isExecutableFile(atPath: "/usr/bin/python3") else { return false }
    return runPython(["-c", "import tomllib"]) == true
}()

private func runPython(_ arguments: [String]) -> Bool? {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    process.arguments = ["-I"] + arguments
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    guard (try? process.run()) != nil else { return nil }
    process.waitUntilExit()
    return process.terminationStatus == 0
}

private func tomlParses(_ text: String, in dir: URL) -> Bool {
    let file = dir.appendingPathComponent("\(UUID().uuidString).toml")
    try? Data(text.utf8).write(to: file)
    return runPython(["-c", "import sys, tomllib; tomllib.load(open(sys.argv[1], 'rb'))", file.path]) == true
}

@Test func codexEditorCorpusProperties() throws {
    #expect(codexCorpus.count >= 25)
    let dir = try tempDir("blitz-codex-corpus")
    defer { try? FileManager.default.removeItem(at: dir) }
    for entry in codexCorpus {
        for root in [rootSettings, CodexConfigEditor.RootSettings.none] {
            guard let once = CodexConfigEditor.edit(entry.text, root: root, serverTable: serverTable) else {
                #expect(entry.declines, "\(entry.name): declined unexpectedly")
                continue
            }
            #expect(!entry.declines, "\(entry.name): should decline")
            #expect(CodexConfigEditor.edit(once, root: root, serverTable: serverTable) == once, "\(entry.name): not idempotent")
            let check = CodexConfigEditor.inspect(once)
            #expect(!check.openAtEnd && check.ownedHeaders == 1, "\(entry.name): \(check)")
            // Every line Blitz does not own is still there, in order, unchanged. Removing a
            // retired table may merge the blank lines around it, so blanks are not counted there.
            let output = comparableLines(once)
            let hasRetiredTable = entry.text.contains("blitz-iphone") || entry.text.contains("blitz-ios")
            var position = 0
            for line in comparableLines(entry.text) where !isOwnedLine(line)
                && !(hasRetiredTable && line.trimmingCharacters(in: .whitespaces).isEmpty) {
                guard let found = output[position...].firstIndex(of: line) else {
                    Issue.record("\(entry.name): lost line \(line.debugDescription)")
                    break
                }
                position = found + 1
            }
            if entry.text.hasPrefix("\u{FEFF}") { #expect(once.hasPrefix("\u{FEFF}"), "\(entry.name): BOM") }
            if pythonHasTomllib, tomlParses(entry.text, in: dir) {
                #expect(tomlParses(once, in: dir), "\(entry.name): output is not valid TOML")
            }
        }
    }
}

// MARK: - JSON text editor

/// Runs the editor and checks the result parses to `target`.
private func jsonEdit(_ text: String, _ target: [String: Any]) throws -> String {
    let result = try #require(JSONTextEditor.render(original: text, target: target))
    let parsed = try #require(try JSONSerialization.jsonObject(with: Data(result.utf8)) as? NSDictionary)
    #expect(parsed.isEqual(to: target), "\(result)")
    return result
}

private func parse(_ text: String) throws -> [String: Any] {
    try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
}

@Test func jsonEditorKeepsNumbersOrderAndIndentation() throws {
    let text = "{\n  \"z\": 0.7,\n  \"a\": 3.0,\n  \"mcpServers\": {\n    \"mine\": { \"command\": \"/x\" }\n  }\n}\n"
    var target = try parse(text)
    target["mcpServers"] = ["mine": ["command": "/x"], "blitz-macos": ["command": "/h"]]
    #expect(try jsonEdit(text, target) == "{\n  \"z\": 0.7,\n  \"a\": 3.0,\n  \"mcpServers\": {\n    \"mine\": { \"command\": \"/x\" },\n    \"blitz-macos\": {\n      \"command\": \"/h\"\n    }\n  }\n}\n")

    let four = "{\n    \"b\": 1,\n    \"a\": 2\n}"
    var t4 = try parse(four)
    t4["mcp"] = ["x": true]
    #expect(try jsonEdit(four, t4) == "{\n    \"b\": 1,\n    \"a\": 2,\n    \"mcp\": {\n        \"x\": true\n    }\n}")

    let tabs = "{\n\t\"b\": [\n\t\t\"one\"\n\t]\n}\n"
    var tt = try parse(tabs)
    tt["b"] = ["one", "two"]
    #expect(try jsonEdit(tabs, tt) == "{\n\t\"b\": [\n\t\t\"one\",\n\t\t\"two\"\n\t]\n}\n")
}

@Test func jsonEditorCreatesNestedObjectsAndEditsArrays() throws {
    let text = "{\n  \"theme\": \"dark\"\n}"
    var target = try parse(text)
    target["permissions"] = ["allow": ["Bash(asc:*)"]]
    #expect(try jsonEdit(text, target) == "{\n  \"theme\": \"dark\",\n  \"permissions\": {\n    \"allow\": [\n      \"Bash(asc:*)\"\n    ]\n  }\n}")

    // Remove a retired entry, insert at the front, append at the end; other elements keep their bytes.
    let list = "{\"servers\": [\"blitz-iphone\", \"mine\" ,\"other\"], \"allow\": [\"x\"]}"
    let edited = try jsonEdit(list, ["servers": ["blitz-macos", "mine", "other"], "allow": ["x", "y"]])
    #expect(edited == "{\"servers\": [\"blitz-macos\", \"mine\" ,\"other\"], \"allow\": [\"x\", \"y\"]}")

    let empty = "{\n  \"allow\": []\n}\n"
    #expect(try jsonEdit(empty, ["allow": ["a"]]) == "{\n  \"allow\": [\n    \"a\"\n  ]\n}\n")
    #expect(try jsonEdit("{}", ["a": 1]) == "{\"a\": 1}")
}

@Test func jsonEditorKeepsDuplicatesEscapesAndLineEndings() throws {
    // JSONSerialization reads the first of two equal keys; the second is kept as it is.
    let dup = "{\"a\": 1, \"a\": 2, \"m\": {}}"
    #expect(try jsonEdit(dup, ["a": 1, "m": ["k": "v"]]) == "{\"a\": 1, \"a\": 2, \"m\": {\"k\": \"v\"}}")

    let escapes = "{\n  \"name\": \"caf\\u00e9 \\\"q\\\" \\/ \u{2603}\",\n  \"n\": 1e3\n}"
    var target = try parse(escapes)
    target["added"] = "/path/ü"
    #expect(try jsonEdit(escapes, target) == "{\n  \"name\": \"caf\\u00e9 \\\"q\\\" \\/ \u{2603}\",\n  \"n\": 1e3,\n  \"added\": \"/path/ü\"\n}")

    let crlf = "{\r\n  \"a\": 1\r\n}\r\n"
    #expect(try jsonEdit(crlf, ["a": 1, "b": [1]]) == "{\r\n  \"a\": 1,\r\n  \"b\": [\r\n    1\r\n  ]\r\n}\r\n")

    // A changed scalar is replaced in place; a removed key takes its separator with it.
    let scalar = "{\n  \"keep\": 0.10,\n  \"x\": \"old\",\n  \"gone\": true\n}"
    #expect(try jsonEdit(scalar, ["keep": 0.1, "x": "new"]) == "{\n  \"keep\": 0.10,\n  \"x\": \"new\"\n}")
}

@Test func writeJSONEditsInPlaceAndSkipsUnchanged() throws {
    let dir = try tempDir("blitz-json-text")
    defer { try? FileManager.default.removeItem(at: dir) }
    let mcp = dir.appendingPathComponent(".mcp.json")
    let original = "{\n    \"zeta\": 0.7,\n    \"mcpServers\": {\n        \"mine\": {\"command\": \"/x\", \"timeout\": 3.0}\n    },\n    \"alpha\": true\n}"
    try original.write(to: mcp, atomically: true, encoding: .utf8)

    ProjectAgentConfigService(baseDirectory: dir).ensureMCPConfig(in: dir)
    let text = try String(contentsOf: mcp, encoding: .utf8)
    #expect(text == "{\n    \"zeta\": 0.7,\n    \"mcpServers\": {\n        \"mine\": {\"command\": \"/x\", \"timeout\": 3.0},\n        \"blitz-macos\": {\n            \"command\": \"\(BlitzPaths.mcpHelper.path)\"\n        }\n    },\n    \"alpha\": true\n}")
    #expect(UserFileBackup.backups(of: mcp).count == 1)

    ProjectAgentConfigService(baseDirectory: dir).ensureMCPConfig(in: dir)
    #expect(try String(contentsOf: mcp, encoding: .utf8) == text)
    #expect(UserFileBackup.backups(of: mcp).count == 1)

    // Whitespace only counts as {}.
    let blank = dir.appendingPathComponent("blank.json")
    try "  \n".write(to: blank, atomically: true, encoding: .utf8)
    #expect(ProjectAgentConfigService.writeJSON(["a": 1], to: blank) == .updated)
    #expect(try parse(String(contentsOf: blank, encoding: .utf8))["a"] as? Int == 1)
    #expect(ProjectAgentConfigService.writeJSON(["a": 1], to: dir.appendingPathComponent("new.json")) == .created)
}

// MARK: - ASC CLI permissions

@Test func projectOpenKeepsASCPermissionsAndTheToggleRemovesThem() throws {
    let base = try tempDir("blitz-asc-perms")
    defer { try? FileManager.default.removeItem(at: base) }
    let project = base.appendingPathComponent("p1")
    let claudeDir = project.appendingPathComponent(".claude")
    try FileManager.default.createDirectory(at: claudeDir, withIntermediateDirectories: true)
    let settings = claudeDir.appendingPathComponent("settings.local.json")
    try "{\n  \"permissions\": {\n    \"allow\": [\n      \"Bash(asc:*)\",\n      \"Bash(ls:*)\"\n    ]\n  }\n}\n"
        .write(to: settings, atomically: true, encoding: .utf8)
    let opencode = project.appendingPathComponent("opencode.json")
    try "{\n  \"permission\": {\n    \"bash\": {\n      \"asc *\": \"allow\",\n      \"ls\": \"allow\"\n    }\n  }\n}\n"
        .write(to: opencode, atomically: true, encoding: .utf8)

    var service = ProjectAgentConfigService(baseDirectory: base)
    service.ascSkillsCheckout = ASCSkillsCheckout(root: base.appendingPathComponent("unused"), remote: "/nonexistent", commit: "not-a-sha")
    service.ensureMCPConfig(projectId: "p1", allowASCCLICalls: false)
    service.ensureClaudeFiles(projectId: "p1", projectType: .swift, allowASCCLICalls: false)

    let allow = try #require((try parse(String(contentsOf: settings, encoding: .utf8))["permissions"] as? [String: Any])?["allow"] as? [String])
    #expect(allow.contains("Bash(asc:*)"))
    let bash = try #require(((try parse(String(contentsOf: opencode, encoding: .utf8))["permission"] as? [String: Any])?["bash"]) as? [String: Any])
    #expect(bash["asc *"] as? String == "allow")

    let settingsBackups = UserFileBackup.backups(of: settings).count
    service.removeASCCLIPermissionsFromAllProjects()
    let after = try #require((try parse(String(contentsOf: settings, encoding: .utf8))["permissions"] as? [String: Any])?["allow"] as? [String])
    #expect(!after.contains("Bash(asc:*)") && after.contains("Bash(ls:*)"))
    let bashAfter = try #require(((try parse(String(contentsOf: opencode, encoding: .utf8))["permission"] as? [String: Any])?["bash"]) as? [String: Any])
    #expect(bashAfter["asc *"] == nil && bashAfter["ls"] as? String == "allow")
    // Project open backed the file up this second already; UserFileBackup keeps that one.
    #expect(UserFileBackup.backups(of: settings).count >= max(1, settingsBackups))
}

// MARK: - Generated rules file

@Test func generatedRulesFileIsBackedUpOnlyWhenEdited() throws {
    let dir = try tempDir("blitz-rules-marker")
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("blitz.md")
    let current = GeneratedRulesFile.content(for: "# Blitz\nnew text\n")
    #expect(current.hasPrefix(GeneratedRulesFile.markerPrefix))
    #expect(GeneratedRulesFile.isPristine(current))

    // Equal: nothing happens.
    try current.write(to: file, atomically: true, encoding: .utf8)
    let modified = try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date
    ProjectAgentConfigService.writeGeneratedRules(current, to: file)
    #expect(try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date == modified)

    // Older, unedited Blitz text: overwritten without a backup.
    try GeneratedRulesFile.content(for: "# Blitz\nold text\n").write(to: file, atomically: true, encoding: .utf8)
    ProjectAgentConfigService.writeGeneratedRules(current, to: file)
    #expect(try String(contentsOf: file, encoding: .utf8) == current)
    #expect(UserFileBackup.backups(of: file).isEmpty)

    // Marker present but the body was edited: backed up, then overwritten.
    try (GeneratedRulesFile.content(for: "# Blitz\nold text\n") + "My own rule\n").write(to: file, atomically: true, encoding: .utf8)
    ProjectAgentConfigService.writeGeneratedRules(current, to: file)
    #expect(try String(contentsOf: file, encoding: .utf8) == current)
    #expect(UserFileBackup.backups(of: file).count == 1)

    // No marker (older versions): backed up, then overwritten. (Another file: one backup per second per file.)
    let older = dir.appendingPathComponent("older.md")
    try "# Blitz MCP Integration\nrepo rules\n".write(to: older, atomically: true, encoding: .utf8)
    ProjectAgentConfigService.writeGeneratedRules(current, to: older)
    #expect(try String(contentsOf: older, encoding: .utf8) == current)
    let backups = UserFileBackup.backups(of: older)
    #expect(try backups.map { try String(contentsOf: $0, encoding: .utf8) }.contains("# Blitz MCP Integration\nrepo rules\n"))

    // Front matter stays on top; the marker follows it.
    let withFrontMatter = GeneratedRulesFile.content(for: "---\npaths: [\"*.swift\"]\n---\n# Rules\n")
    #expect(withFrontMatter.hasPrefix("---\npaths: [\"*.swift\"]\n---\n" + GeneratedRulesFile.markerPrefix))
    #expect(GeneratedRulesFile.isPristine(withFrontMatter))
}

// MARK: - git exclude beyond a plain repository root

@discardableResult
private func runGit(_ args: [String], in dir: URL) throws -> Int32 {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    process.arguments = ["-C", dir.path, "-c", "user.name=t", "-c", "user.email=t", "-c", "commit.gpgsign=false"] + args
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    return process.terminationStatus
}

@Test func gitExcludeWorksInSubfoldersAndWorktrees() throws {
    guard GitExcludeWriter.developerToolsAvailable else { return }
    let fm = FileManager.default
    let repo = try tempDir("blitz-git-sub")
    defer { try? fm.removeItem(at: repo) }
    try runGit(["init", "-q"], in: repo)
    let app = repo.appendingPathComponent("apps/my app")
    try fm.createDirectory(at: app.appendingPathComponent(".claude/rules"), withIntermediateDirectories: true)
    try "x".write(to: app.appendingPathComponent(".claude/rules/blitz.md"), atomically: true, encoding: .utf8)
    try "{}".write(to: app.appendingPathComponent(".mcp.json"), atomically: true, encoding: .utf8)

    #expect(GitExcludeWriter.update(projectDir: app) == [GitExcludeWriter.backupPattern, "/apps/my app/.claude/rules/blitz.md"])
    let exclude = try String(contentsOf: repo.appendingPathComponent(".git/info/exclude"), encoding: .utf8)
    #expect(!exclude.contains(".mcp.json"))

    // A worktree shares the main repository's exclude file.
    try runGit(["commit", "-q", "--allow-empty", "-m", "init"], in: repo)
    let worktree = repo.deletingLastPathComponent().appendingPathComponent("blitz-wt-\(UUID().uuidString)")
    defer { try? fm.removeItem(at: worktree) }
    #expect(try runGit(["worktree", "add", "-q", worktree.path], in: repo) == 0)
    try fm.createDirectory(at: worktree.appendingPathComponent(".codex/rules"), withIntermediateDirectories: true)
    try "x".write(to: worktree.appendingPathComponent(".codex/rules/blitz.rules"), atomically: true, encoding: .utf8)
    #expect(GitExcludeWriter.update(projectDir: worktree) == ["/.codex/rules/blitz.rules"])
    let shared = try String(contentsOf: repo.appendingPathComponent(".git/info/exclude"), encoding: .utf8)
    #expect(shared.contains("/.codex/rules/blitz.rules"))
}
