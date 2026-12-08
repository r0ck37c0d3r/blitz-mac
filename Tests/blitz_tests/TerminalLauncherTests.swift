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

private let fakeAgentEnvironment = [
    "BLITZ_AGENT_SESSION": "1",
    "BLITZ_ANALYTICS_ENDPOINT": "https://example.invalid/ingest",
    "BLITZ_ANALYTICS_TOKEN": "tok'en with space",
    "BLITZ_ANALYTICS_DEVICE_ID": "device-1",
    "BLITZ_ANALYTICS_APP_VERSION": "1.2.3",
    "BLITZ_ANALYTICS_OS_VERSION": "Version 26.1 (Build 25B78)",
]

@Test func agentCommandSetsAnalyticsOnlyOnAgentInvocation() {
    let command = TerminalLauncher.buildAgentCommand(
        projectPath: "/tmp/some project",
        agent: .claudeCode,
        prompt: "fix it",
        skipPermissions: true,
        agentEnvironment: fakeAgentEnvironment
    )

    #expect(!command.contains("export BLITZ"))
    #expect(command == "cd '/tmp/some project' && "
        + "BLITZ_AGENT_SESSION='1' "
        + "BLITZ_ANALYTICS_APP_VERSION='1.2.3' "
        + "BLITZ_ANALYTICS_DEVICE_ID='device-1' "
        + "BLITZ_ANALYTICS_ENDPOINT='https://example.invalid/ingest' "
        + "BLITZ_ANALYTICS_OS_VERSION='Version 26.1 (Build 25B78)' "
        + "BLITZ_ANALYTICS_TOKEN='tok'\\''en with space' "
        + "claude --dangerously-skip-permissions 'fix it'")
}

@Test func agentCommandWithoutAnalyticsIsPlainInvocation() {
    let command = TerminalLauncher.buildAgentCommand(
        projectPath: nil,
        agent: .codex,
        agentEnvironment: [:]
    )
    #expect(command == "codex")
}

/// Runs the generated command line in real bash and zsh with a stub agent:
/// the variables must reach the agent process and be gone from the shell after it returns.
@Test(arguments: ["/bin/bash", "/bin/zsh"])
func agentCommandDoesNotLeakAnalyticsIntoShell(shell: String) throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("blitz-launcher-\(UUID().uuidString)")
    let binDir = dir.appendingPathComponent("bin")
    let projectDir = dir.appendingPathComponent("my 'project'")
    try fm.createDirectory(at: binDir, withIntermediateDirectories: true)
    try fm.createDirectory(at: projectDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }

    let stub = binDir.appendingPathComponent("claude")
    try """
    #!/bin/sh
    printf 'agent-token:%s\\n' "${BLITZ_ANALYTICS_TOKEN-unset}"
    printf 'agent-session:%s\\n' "${BLITZ_AGENT_SESSION-unset}"
    printf 'agent-os:%s\\n' "${BLITZ_ANALYTICS_OS_VERSION-unset}"
    printf 'agent-pwd:%s\\n' "$PWD"
    printf 'agent-args:%s|' "$@"; echo
    """.write(to: stub, atomically: true, encoding: .utf8)
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)

    let command = TerminalLauncher.buildAgentCommand(
        projectPath: projectDir.path,
        agent: .claudeCode,
        prompt: "say \"hi\" it's me",
        agentEnvironment: fakeAgentEnvironment
    )
    let script = "PATH='\(binDir.path)':\"$PATH\"\n\(command)\n"
        + "for v in BLITZ_AGENT_SESSION BLITZ_ANALYTICS_ENDPOINT BLITZ_ANALYTICS_TOKEN "
        + "BLITZ_ANALYTICS_DEVICE_ID BLITZ_ANALYTICS_APP_VERSION BLITZ_ANALYTICS_OS_VERSION; do "
        + "eval \"printf 'shell-%s:%s\\\\n' \\\"$v\\\" \\\"\\${$v-unset}\\\"\"; done\n"

    let process = Process()
    process.executableURL = URL(fileURLWithPath: shell)
    process.arguments = ["-f", "-c", script]
    var env = ProcessInfo.processInfo.environment
    for key in fakeAgentEnvironment.keys { env.removeValue(forKey: key) }
    process.environment = env
    let pipe = Pipe()
    process.standardOutput = pipe
    try process.run()
    process.waitUntilExit()
    let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)

    #expect(process.terminationStatus == 0)
    #expect(output.contains("agent-token:tok'en with space\n"))
    #expect(output.contains("agent-session:1\n"))
    #expect(output.contains("agent-os:Version 26.1 (Build 25B78)\n"))
    #expect(output.contains("agent-pwd:\(projectDir.path)\n"))
    #expect(output.contains("agent-args:say \"hi\" it's me|"))
    for key in fakeAgentEnvironment.keys {
        #expect(output.contains("shell-\(key):unset\n"), "\(key) leaked into \(shell): \(output)")
    }
}
