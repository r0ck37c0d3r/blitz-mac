import Foundation
import Testing
@testable import Blitz

@Test func processRunnerStopsACommandPastItsTimeout() async throws {
    let start = Date()
    do {
        _ = try await ProcessRunner.run("sleep", arguments: ["10"], timeout: 0.5)
        Issue.record("expected a timeout")
    } catch let error as ProcessRunner.TimeoutError {
        #expect(error.seconds == 0.5)
        #expect(error.localizedDescription.contains("did not finish within"))
    }
    #expect(Date().timeIntervalSince(start) < 5)
}

@Test func processRunnerWithoutTimeoutReturnsOutput() async throws {
    #expect(try await ProcessRunner.run("echo", arguments: ["hi"]) == "hi\n")
    #expect(try await ProcessRunner.run("echo", arguments: ["hi"], timeout: 10) == "hi\n")
}

@Test func processRunnerReturnsWhenAChildKeepsThePipesOpen() async throws {
    // The shell is stopped at the timeout, but the backgrounded sleep keeps
    // stdout open; the call must still come back shortly after the timeout.
    let start = Date()
    await #expect(throws: ProcessRunner.TimeoutError.self) {
        _ = try await ProcessRunner.run("/bin/sh", arguments: ["-c", "sleep 30 & sleep 30"], timeout: 0.5)
    }
    #expect(Date().timeIntervalSince(start) < 0.5 + ProcessRunner.killGrace + 2)
}
