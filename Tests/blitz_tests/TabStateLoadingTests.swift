import Foundation
import Testing
@testable import Blitz

@Test func unloadedTabStatusNeverLooksFinal() {
    func status(timedOut: Bool = false, loading: Bool = false, error: String? = nil, credentials: Bool = true, app: Bool = true) -> String {
        MCPExecutor.unloadedTabStatus(
            timedOut: timedOut, stillLoading: loading, tabError: error,
            hasCredentials: credentials, hasApp: app, appError: nil
        )
    }
    #expect(status(error: "HTTP 500") == "Loading failed: HTTP 500")
    #expect(status(timedOut: true).hasPrefix("Still loading"))
    #expect(status(loading: true).hasPrefix("Still loading"))
    #expect(status(credentials: false).contains("not connected"))
    #expect(status(app: false).contains("no App Store Connect app"))
    #expect(status().contains("not final"))
}

@Test func waitForTaskStopsAtTheTimeoutWithoutCancelling() async {
    let slow = Task { _ = try? await Task.sleep(for: .seconds(2)) }
    let finished = await MCPExecutor.waitForTask(slow, seconds: 0.1)
    #expect(!finished)
    #expect(!slow.isCancelled)
    slow.cancel()

    let quick = Task {}
    #expect(await MCPExecutor.waitForTask(quick, seconds: 5))
}
