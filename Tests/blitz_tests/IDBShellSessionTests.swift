import Foundation
import Testing
@testable import Blitz

/// Drives IDBShellSession against a fake `idb shell --no-prompt` that follows
/// fb-idb's protocol: SUCCESS=1, or error text on stderr then SUCCESS=0.
private func makeFakeIdbShell(ignoreSIGTERM: Bool = false) throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("blitz-idb-shell-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let script = dir.appendingPathComponent("idb")
    try """
    #!/bin/bash
    \(ignoreSIGTERM ? "trap '' TERM" : "")
    while IFS= read -r line; do
      case "$line" in
        ok*) echo "SUCCESS=1" ;;
        print*) echo '{"type":"Button"}'; echo "second line"; echo "SUCCESS=1" ;;
        noisyfail*) echo "partial"; echo "boom" >&2; echo "SUCCESS=0" ;;
        slow*) sleep 1; echo "SUCCESS=1" ;;
        fail*) echo "SimulatorKit is required for HID interactions" >&2; echo "SUCCESS=0" ;;
        die*) echo "idb ui button: error: invalid choice" >&2; exit 2 ;;
        hang*) ;;
      esac
    done
    """.write(to: script, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
    return script
}

@Test func idbShellReportsSuccess() async throws {
    let session = try IDBShellSession(executable: try makeFakeIdbShell().path, arguments: ["shell", "--no-prompt"])
    defer { session.terminate() }
    try await session.send("ok tap", timeout: 5)
    try await session.send("ok swipe", timeout: 5)
}

@Test func idbShellReportsCommandFailureWithStderr() async throws {
    let session = try IDBShellSession(executable: try makeFakeIdbShell().path, arguments: ["shell", "--no-prompt"])
    defer { session.terminate() }
    do {
        try await session.send("fail tap", timeout: 5)
        Issue.record("expected failure")
    } catch let IDBShellSession.Failure.commandFailed(command, message) {
        #expect(command == "fail tap")
        #expect(message.contains("SimulatorKit is required"))
    }
    // The shell stays usable after a reported failure.
    try await session.send("ok tap", timeout: 5)
}

@Test func idbShellReportsExit() async throws {
    let session = try IDBShellSession(executable: try makeFakeIdbShell().path, arguments: ["shell", "--no-prompt"])
    do {
        try await session.send("die", timeout: 5)
        Issue.record("expected failure")
    } catch let IDBShellSession.Failure.shellExited(_, status, message) {
        #expect(status == 2)
        #expect(message.contains("invalid choice"))
    }
    #expect(!session.isRunning)
    await #expect(throws: IDBShellSession.Failure.self) {
        try await session.send("ok tap", timeout: 5)
    }
}

@Test func idbShellTimesOut() async throws {
    let session = try IDBShellSession(executable: try makeFakeIdbShell().path, arguments: ["shell", "--no-prompt"])
    defer { session.terminate() }
    do {
        try await session.send("hang", timeout: 0.5)
        Issue.record("expected timeout")
    } catch let IDBShellSession.Failure.timedOut(command, _) {
        #expect(command == "hang")
    }
}

@Test func idbShellTimeoutStartsWhenTheCommandIsSent() async throws {
    let session = try IDBShellSession(executable: try makeFakeIdbShell().path, arguments: ["shell", "--no-prompt"])
    defer { session.terminate() }
    // The second command waits about 1 s behind the first; its 0.6 s limit
    // counts from when it is written, so it must not time out while queued.
    async let first: String = session.send("slow type", timeout: 3)
    try await Task.sleep(for: .milliseconds(100))
    try await session.send("ok tap", timeout: 0.6)
    _ = try await first
    #expect(session.isUsable)
}

@Test func idbShellIsPoisonedAtATimeout() async throws {
    // The shell ignores SIGTERM, so it is still running and its late answer
    // arrives; without the poison it would answer the next command.
    let session = try IDBShellSession(executable: try makeFakeIdbShell(ignoreSIGTERM: true).path, arguments: ["shell", "--no-prompt"])
    do {
        try await session.send("slow type", timeout: 0.3)
        Issue.record("expected timeout")
    } catch let IDBShellSession.Failure.timedOut(command, _) {
        #expect(command == "slow type")
    }
    #expect(!session.isUsable)
    do {
        try await session.send("ok tap", timeout: 3)
        Issue.record("expected the poisoned session to refuse")
    } catch let IDBShellSession.Failure.unusable(command) {
        #expect(command == "ok tap")
    }
}

@Test func idbShellReturnsWhatTheCommandPrinted() async throws {
    let session = try IDBShellSession(executable: try makeFakeIdbShell().path, arguments: ["shell", "--no-prompt"])
    defer { session.terminate() }
    #expect(try await session.send("print point", timeout: 5) == "{\"type\":\"Button\"}\nsecond line")
    #expect(try await session.send("ok tap", timeout: 5) == "")
    // Output of a failed command does not leak into the next answer.
    await #expect(throws: IDBShellSession.Failure.self) { try await session.send("noisyfail", timeout: 5) }
    #expect(try await session.send("print point", timeout: 5) == "{\"type\":\"Button\"}\nsecond line")
}
