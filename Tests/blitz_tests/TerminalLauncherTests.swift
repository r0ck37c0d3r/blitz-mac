import Foundation
import Testing
@testable import Blitz

@Test func agentStartupProcessUsesGuardedShellWrapper() {
    let startup = TerminalManager.agentStartupProcess(
        agent: .codex,
        prompt: "inspect this",
        skipPermissions: true
    )

    #expect(startup.executable == "/bin/sh")
    #expect(startup.execName == "/bin/sh")
    #expect(startup.args.count == 2)
    #expect(startup.args.first == "-c")

    let script = startup.args[1]
    #expect(script.contains("cleanup() {"))
    #expect(script.contains("trap cleanup EXIT HUP INT TERM"))
    #expect(script.contains("trap '' HUP INT TERM"))
    #expect(script.contains("kill -HUP 0 >/dev/null 2>&1 || true"))
    #expect(script.contains("kill -TERM 0 >/dev/null 2>&1 || true"))
    #expect(script.contains("/usr/bin/python3 - <<'PY' &"))
    #expect(script.contains("parent_pid = os.getppid()"))
    #expect(script.contains("leader = os.getpgrp()"))
    #expect(script.contains("os.tcsetpgrp(0, leader)"))
    #expect(script.contains("'codex' '--dangerously-bypass-approvals-and-sandbox' 'inspect this'"))
}

// MARK: - External-terminal agent command

/// A Blitz root in a temp directory, with a space and a quote in its path to exercise quoting.
private func makeTempBlitzRoot() throws -> (dir: URL, bridge: ASCAuthBridge) {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("blitz-launcher-\(UUID().uuidString)")
    let root = dir.appendingPathComponent("blitz root 'q'", isDirectory: true)
    try FileManager.default.createDirectory(
        at: root.appendingPathComponent("projects/my 'project'"),
        withIntermediateDirectories: true
    )
    return (dir, ASCAuthBridge(blitzRoot: root, bundledASCDPathProvider: { nil }))
}

private func shellQuoted(_ value: String) -> String {
    "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

@Test func agentCommandForBlitzProjectSetsPathOnlyOnAgentInvocation() throws {
    let (dir, bridge) = try makeTempBlitzRoot()
    defer { try? FileManager.default.removeItem(at: dir) }
    let project = bridge.blitzRoot.appendingPathComponent("projects/my 'project'").path

    let command = TerminalLauncher.buildAgentCommand(
        projectPath: project,
        agent: .claudeCode,
        prompt: "fix it",
        skipPermissions: true,
        authBridge: bridge
    )

    #expect(!command.contains("export"))
    #expect(command == "cd \(shellQuoted(project)) && "
        + "PATH=\(shellQuoted(bridge.binDirectory.path)):\"$PATH\" "
        + "claude --dangerously-skip-permissions 'fix it'")
}

@Test func agentCommandOutsideBlitzProjectsAddsNoVariables() throws {
    let (dir, bridge) = try makeTempBlitzRoot()
    defer { try? FileManager.default.removeItem(at: dir) }

    #expect(TerminalLauncher.buildAgentCommand(
        projectPath: "/tmp/some project",
        agent: .claudeCode,
        authBridge: bridge
    ) == "cd '/tmp/some project' && claude")
    #expect(TerminalLauncher.buildAgentCommand(
        projectPath: nil,
        agent: .codex,
        authBridge: bridge
    ) == "codex")
}

/// Runs the generated command line in real bash and zsh with a stub agent:
/// the agent must see the Blitz bin directory first on PATH, and the shell's
/// PATH must be unchanged after the agent returns.
@Test(arguments: ["/bin/bash", "/bin/zsh"])
func agentCommandLeavesShellPathUnchanged(shell: String) throws {
    let fm = FileManager.default
    let (dir, bridge) = try makeTempBlitzRoot()
    defer { try? fm.removeItem(at: dir) }
    let stubBin = dir.appendingPathComponent("stub bin")
    try fm.createDirectory(at: stubBin, withIntermediateDirectories: true)
    let projectDir = bridge.blitzRoot.appendingPathComponent("projects/my 'project'")

    let stub = stubBin.appendingPathComponent("claude")
    try """
    #!/bin/sh
    printf 'agent-path:%s\\n' "$PATH"
    printf 'agent-pwd:%s\\n' "$PWD"
    printf 'agent-args:%s|' "$@"; echo
    """.write(to: stub, atomically: true, encoding: .utf8)
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)

    let command = TerminalLauncher.buildAgentCommand(
        projectPath: projectDir.path,
        agent: .claudeCode,
        prompt: "say \"hi\" it's me",
        authBridge: bridge
    )
    #expect(!command.contains("export"))

    let script = "PATH=\(shellQuoted(stubBin.path)):\"$PATH\"\n"
        + "printf 'before-path:%s\\n' \"$PATH\"\n"
        + "\(command)\n"
        + "printf 'after-path:%s\\n' \"$PATH\"\n"

    let process = Process()
    process.executableURL = URL(fileURLWithPath: shell)
    process.arguments = ["-f", "-c", script]
    let pipe = Pipe()
    process.standardOutput = pipe
    try process.run()
    process.waitUntilExit()
    let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)

    func value(_ key: String) -> String? {
        output.split(separator: "\n").first { $0.hasPrefix("\(key):") }
            .map { String($0.dropFirst(key.count + 1)) }
    }

    #expect(process.terminationStatus == 0, "\(shell): \(output)")
    let before = try #require(value("before-path"))
    #expect(value("agent-path") == "\(bridge.binDirectory.path):\(before)")
    #expect(value("after-path") == before)
    #expect(value("agent-pwd") == projectDir.path)
    #expect(output.contains("agent-args:say \"hi\" it's me|"))
}
