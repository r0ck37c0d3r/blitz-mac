import Darwin
import Foundation
import Testing
@testable import Blitz

/// Every test here finishes in a few seconds and checks that the processes it
/// started are gone (or kills the ones it left running on purpose).
@Suite(.timeLimit(.minutes(1)))
struct ProcessRunnerTimeoutTests {
    /// Waits up to `seconds` for `pid` to disappear. A killed orphan is reaped
    /// by launchd shortly after it dies.
    private func isGone(_ pid: pid_t, within seconds: TimeInterval = 2) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if kill(pid, 0) != 0 && errno == ESRCH { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return false
    }

    /// Lines of `output` that are pids.
    private func pids(in output: String) -> [pid_t] {
        output.split(separator: "\n").compactMap { pid_t($0.trimmingCharacters(in: .whitespaces)) }
    }

    @Test func stopsACommandPastItsTimeout() async throws {
        let start = Date()
        do {
            _ = try await ProcessRunner.run("sleep", arguments: ["10"], timeout: 0.5)
            Issue.record("expected a timeout")
        } catch let error as ProcessRunner.TimeoutError {
            #expect(error.seconds == 0.5)
            #expect(error.localizedDescription.contains("did not finish within"))
        }
        #expect(Date().timeIntervalSince(start) < 3)
    }

    @Test func withoutTimeoutReturnsOutput() async throws {
        #expect(try await ProcessRunner.run("echo", arguments: ["hi"]) == "hi\n")
        #expect(try await ProcessRunner.run("echo", arguments: ["hi"], timeout: 10) == "hi\n")
    }

    /// The shell and its child ignore SIGTERM: only the SIGKILL to the whole
    /// process group stops them. The output written before the timeout comes back.
    @Test func killsAProcessGroupThatIgnoresSIGTERM() async throws {
        let start = Date()
        let result = try await ProcessRunner.capture(
            "/bin/sh",
            arguments: ["-c", "trap '' TERM; echo $$; sleep 30 & echo $!; wait"],
            timeout: 0.5
        )
        let elapsed = Date().timeIntervalSince(start)
        #expect(result.timedOut)
        let started = pids(in: result.stdout)
        #expect(started.count == 2, "output: \(result.stdout)")
        #expect(elapsed >= 0.5 + ProcessRunner.killGrace - 0.1)
        #expect(elapsed < 0.5 + ProcessRunner.killGrace + 2)
        for pid in started {
            #expect(await isGone(pid), "pid \(pid) survived")
        }
    }

    /// The command exits at once but a background child keeps the pipes open:
    /// the result comes back after the drain grace, with the output, not timed out.
    @Test func returnsWhenAGrandchildKeepsThePipesOpen() async throws {
        for timeout in [nil, 5.0] as [TimeInterval?] {
            let start = Date()
            let result = try await ProcessRunner.capture(
                "/bin/sh",
                arguments: ["-c", "sleep 30 & echo $!"],
                timeout: timeout
            )
            let elapsed = Date().timeIntervalSince(start)
            let leftover = pids(in: result.stdout)
            for pid in leftover { kill(pid, SIGKILL) }
            #expect(result.exitCode == 0)
            #expect(!result.timedOut)
            #expect(leftover.count == 1, "output: \(result.stdout)")
            #expect(elapsed < ProcessRunner.drainGrace + 1.5)
            for pid in leftover {
                #expect(await isGone(pid))
            }
        }
    }

    /// The deadline passes after the command exited but before the drain
    /// grace ended: that is not a timeout.
    @Test func aCommandThatExitedBeforeItsDeadlineIsNotTimedOut() async throws {
        let result = try await ProcessRunner.capture(
            "/bin/sh",
            arguments: ["-c", "sleep 30 & echo $!"],
            timeout: 0.1
        )
        for pid in pids(in: result.stdout) { kill(pid, SIGKILL) }
        #expect(!result.timedOut)
        #expect(result.exitCode == 0)
    }

    @Test func aCommandFinishingJustBeforeItsDeadlineIsNotTimedOut() async throws {
        let result = try await ProcessRunner.capture(
            "/bin/sh",
            arguments: ["-c", "sleep 0.7; echo done"],
            timeout: 1
        )
        #expect(!result.timedOut)
        #expect(result.exitCode == 0)
        #expect(result.stdout == "done\n")
    }

    @Test func aBadWorkingDirectoryThrowsAtOnce() async throws {
        let start = Date()
        await #expect(throws: (any Error).self) {
            _ = try await ProcessRunner.capture(
                "echo",
                arguments: ["x"],
                currentDirectory: "/nonexistent-\(UUID().uuidString)",
                timeout: 2
            )
        }
        await #expect(throws: (any Error).self) {
            _ = try await ProcessRunner.run("echo", currentDirectory: "/nonexistent-\(UUID().uuidString)")
        }
        #expect(Date().timeIntervalSince(start) < 1)
    }

    @Test func returnsPartialOutputOnTimeout() async throws {
        let start = Date()
        let result = try await ProcessRunner.capture(
            "/bin/sh",
            arguments: ["-c", "echo partial; echo warn >&2; exec sleep 30"],
            timeout: 0.5
        )
        #expect(result.timedOut)
        #expect(result.stdout == "partial\n")
        #expect(result.stderr == "warn\n")
        #expect(Date().timeIntervalSince(start) < 0.5 + ProcessRunner.killGrace)
    }

    @Test func readsOneMegabyteOnEachPipeWithoutDeadlock() async throws {
        let size = 1024 * 1024
        let result = try await ProcessRunner.capture(
            "/bin/sh",
            arguments: ["-c", "head -c \(size) /dev/zero | tr '\\0' a; head -c \(size) /dev/zero | tr '\\0' b >&2"],
            timeout: 20
        )
        #expect(!result.timedOut)
        #expect(result.exitCode == 0)
        #expect(result.stdout.utf8.count == size)
        #expect(result.stderr.utf8.count == size)
        #expect(result.stdout.utf8.allSatisfy { $0 == UInt8(ascii: "a") })
    }

    @Test func cancellingTheTaskStopsTheCommand() async throws {
        let pidFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("blitz-pr-cancel-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: pidFile) }
        let task = Task {
            try await ProcessRunner.capture(
                "/bin/sh",
                arguments: ["-c", "echo $$ > '\(pidFile.path)'; exec sleep 30"],
                timeout: nil
            )
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        let start = Date()
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(Date().timeIntervalSince(start) < 1)
        let pid = pid_t((try? String(contentsOf: pidFile, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
        #expect(pid != nil)
        if let pid { #expect(await isGone(pid)) }
    }

    @Test func streamReportsALaunchFailure() async throws {
        let managed = ProcessRunner.stream(
            "echo",
            currentDirectory: "/nonexistent-\(UUID().uuidString)",
            onStdout: { _ in },
            onStderr: { _ in }
        )
        #expect(managed.launchError != nil)
        #expect(!managed.didLaunch)
        await managed.waitUntilExit()
    }

    @Test func managedProcessTerminateKillsAGroupThatIgnoresSIGTERM() async throws {
        let output = OutputBox()
        let managed = ProcessRunner.stream(
            "/bin/sh",
            arguments: ["-c", "trap '' TERM; echo $$; sleep 30 & echo $!; wait"],
            onStdout: { output.append($0) },
            onStderr: { _ in }
        )
        let deadline = Date().addingTimeInterval(2)
        while pids(in: output.value).count < 2, Date() < deadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let started = pids(in: output.value)
        #expect(started.count == 2)
        managed.terminate()
        await managed.waitUntilExit()
        for pid in started {
            #expect(await isGone(pid, within: ProcessRunner.killGrace + 2), "pid \(pid) survived")
        }
    }

    private final class OutputBox: @unchecked Sendable {
        private let lock = NSLock()
        private var text = ""
        func append(_ chunk: String) { lock.lock(); text += chunk; lock.unlock() }
        var value: String { lock.lock(); defer { lock.unlock() }; return text }
    }
}
