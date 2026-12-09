import Foundation
import Testing
@testable import Blitz

// MARK: - Simulators Blitz booted

private func sim(_ udid: String, booted: Bool) -> SimulatorInfo {
    SimulatorInfo(udid: udid, name: udid, state: booted ? "Booted" : "Shutdown", deviceTypeIdentifier: nil, lastBootedAt: nil)
}

@Test func bootLedgerRecordsOnlyDevicesBlitzBooted() {
    var ledger = SimulatorBootLedger()
    ledger.recordBoot(udid: "A", didBoot: true)
    ledger.recordBoot(udid: "B", didBoot: false) // already booted by the user
    #expect(ledger.didBoot("A"))
    #expect(!ledger.didBoot("B"))

    ledger.recordShutdown(udid: "A")
    #expect(!ledger.didBoot("A"))
    #expect(ledger.udidsToShutDownAtQuit(simulators: [sim("A", booted: true), sim("B", booted: true)]).isEmpty)
}

@Test func bootLedgerShutsDownAtQuitOnlyWhatIsStillBooted() {
    var ledger = SimulatorBootLedger()
    ledger.recordBoot(udid: "C", didBoot: true)
    ledger.recordBoot(udid: "A", didBoot: true)
    ledger.recordBoot(udid: "GONE", didBoot: true)
    ledger.recordBoot(udid: "USER", didBoot: false)

    let list = [sim("A", booted: true), sim("C", booted: false), sim("USER", booted: true)]
    // C stopped since; GONE is not in the last list, so it is shut down to be safe;
    // USER was booted by someone else.
    #expect(ledger.udidsToShutDownAtQuit(simulators: list) == ["A", "GONE"])
}

// MARK: - get_tab_state names

@Test func tabStateResolvesKnownNamesAndAliases() {
    for tab in AppTab.allCases {
        #expect(MCPExecutor.resolveTabStateTab(tab.rawValue) == tab)
    }
    #expect(MCPExecutor.resolveTabStateTab("overview") == .app)
    #expect(MCPExecutor.resolveTabStateTab("ascOverview") == .app)
    #expect(MCPExecutor.resolveTabStateTab("storeListing") == .appInformation)
    #expect(MCPExecutor.resolveTabStateTab("nonsense") == nil)
    #expect(MCPExecutor.resolveTabStateTab("") == nil)
    #expect(MCPExecutor.tabStateNames.contains("overview"))
}

// MARK: - Error flagging

private func textResult(_ text: String) -> [String: Any] {
    ["content": [["type": "text", "text": text]]]
}

@Test func errorTextIsFlaggedAsToolError() {
    #expect(MCPExecutor.flaggingErrorText(textResult("Error: no app"))["isError"] as? Bool == true)
    #expect(MCPExecutor.flaggingErrorText(textResult("Error creating IAP: 409"))["isError"] as? Bool == true)
    #expect(MCPExecutor.flaggingErrorText(textResult("Saved."))["isError"] == nil)
    #expect(MCPExecutor.flaggingErrorText(textResult("Errors: none"))["isError"] == nil)
    #expect(MCPExecutor.flaggingErrorText(textResult("No Error: here"))["isError"] == nil)
    #expect(MCPExecutor.flaggingErrorText(["content": [["type": "image", "data": "Error: x"]]])["isError"] == nil)

    // An explicit isError is kept, false included.
    var explicit = textResult("Error: but reported as success")
    explicit["isError"] = false
    #expect(MCPExecutor.flaggingErrorText(explicit)["isError"] as? Bool == false)

    let error = MCPExecutor.toolError("Error: x")
    #expect(error["isError"] as? Bool == true)
    #expect(((error["content"] as? [[String: Any]])?.first?["text"] as? String) == "Error: x")
}

// MARK: - asc_fill_form length limits

@Test func fillFormRejectsFieldsOverAppleLimits() {
    let subtitle = String(repeating: "s", count: 41)
    let error = MCPExecutor.fieldLengthError(tab: "appInformation", fields: ["subtitle": subtitle, "name": "Ok"])
    #expect(error?.hasPrefix("Error:") == true)
    #expect(error?.contains("subtitle is 41 characters, the limit is 30") == true)
    #expect(error?.contains("name") == false)

    // The legacy tab names and the title alias are checked too.
    #expect(MCPExecutor.fieldLengthError(tab: "storeListing", fields: ["title": String(repeating: "t", count: 31)])?.contains("title is 31 characters, the limit is 30") == true)

    let atLimit: [String: String] = [
        "name": String(repeating: "n", count: 30),
        "subtitle": String(repeating: "s", count: 30),
        "keywords": String(repeating: "k", count: 100),
        "promotionalText": String(repeating: "p", count: 170),
        "description": String(repeating: "d", count: 4000),
        "whatsNew": String(repeating: "w", count: 4000),
    ]
    #expect(MCPExecutor.fieldLengthError(tab: "appInformation", fields: atLimit) == nil)
    for (field, value) in atLimit {
        let over = MCPExecutor.fieldLengthError(tab: "appInformation", fields: [field: value + "x"])
        #expect(over?.contains("\(field) is \(value.count + 1) characters") == true)
    }

    // Characters, not UTF-16 units or bytes: 30 flags fit a 30-character name.
    #expect(MCPExecutor.fieldLengthError(tab: "appInformation", fields: ["name": String(repeating: "🇩🇪", count: 30)]) == nil)
    // Other tabs have no such limits.
    #expect(MCPExecutor.fieldLengthError(tab: "review.contact", fields: ["notes": String(repeating: "x", count: 5000)]) == nil)
}

// MARK: - get_rejection_feedback

@Test func noRejectionFeedbackMessageSendsAgentToConsentWhenSessionMissing() {
    for (allowed, signedIn) in [(false, false), (false, true), (true, false)] {
        let message = MCPExecutor.noRejectionFeedbackMessage(version: "1.2", webSessionAllowed: allowed, signedIn: signedIn)
        #expect(message.contains("asc_web_auth"))
        #expect(message.contains("If they decline, tell them and stop."))
        #expect(!message.contains("Overview tab"))
    }
    let none = MCPExecutor.noRejectionFeedbackMessage(version: "1.2", webSessionAllowed: true, signedIn: true)
    #expect(!none.contains("asc_web_auth"))
    #expect(none.contains("1.2"))
}

// MARK: - device_type_text

@Test func typeTextToolDescriptionWarnsAboutFocus() {
    let tool = MCPRegistry.allTools().first { $0["name"] as? String == "device_type_text" }
    let description = tool?["description"] as? String ?? ""
    #expect(description.contains(DeviceToolRunner.typingFocusNote))
}

// MARK: - Second field-test round

private func sim(_ udid: String, _ state: String) -> SimulatorInfo {
    SimulatorInfo(udid: udid, name: "iPhone 17e", state: state, deviceTypeIdentifier: nil, lastBootedAt: nil)
}

@Test func deviceToolsRefuseUnknownAndShutDownSimulators() {
    let sims = [sim("A", "Booted"), sim("B", "Shutdown")]
    #expect(MCPExecutor.deviceTargetProblem(udid: "A", simulators: sims) == nil)
    let unknown = MCPExecutor.deviceTargetProblem(udid: "C", simulators: sims)
    #expect(unknown?.hasPrefix("Error: no simulator has the udid C") == true)
    #expect(unknown?.contains("simulator_list_devices") == true)
    let shutDown = MCPExecutor.deviceTargetProblem(udid: "B", simulators: sims)
    #expect(shutDown?.contains("is not booted (state: Shutdown)") == true)
    #expect(shutDown?.contains("simulator_select_device") == true)
    // simctl gave no list: do not block the call.
    #expect(MCPExecutor.deviceTargetProblem(udid: "C", simulators: []) == nil)
}

@Test func bootLedgerForgetsSimulatorsSomeoneElseShutDown() {
    var ledger = SimulatorBootLedger()
    ledger.recordBoot(udid: "A", didBoot: true)
    ledger.recordBoot(udid: "B", didBoot: true)
    ledger.forgetStopped(simulators: [sim("A", "Shutdown"), sim("B", "Booted")])
    // A was shut down elsewhere; if the user boots it again it is theirs.
    #expect(ledger.udidsToShutDownAtQuit(simulators: [sim("A", "Booted"), sim("B", "Booted")]) == ["B"])
}

@Test func describeAfterWaitsLongerAfterAHardwareButton() {
    #expect(DeviceToolRunner.settleSeconds(after: .pressButton(.lock)) == 1.5)
    #expect(DeviceToolRunner.settleSeconds(after: .typeText("a")) == 0.5)
    #expect(DeviceToolRunner.settleSeconds(after: nil) == 0.5)
}

// MARK: - Third field-test round

@Test func quitLeavesASimulatorSomeoneElseBootedAgain() {
    var ledger = SimulatorBootLedger()
    ledger.recordBoot(udid: "SAME", didBoot: true, bootPID: 100)
    ledger.recordBoot(udid: "REBOOTED", didBoot: true, bootPID: 200)
    ledger.recordBoot(udid: "STOPPED", didBoot: true, bootPID: 300)
    ledger.recordBoot(udid: "NOPID", didBoot: true, bootPID: nil)
    // The cached list is stale: it still shows every device as booted.
    let list = ["SAME", "REBOOTED", "STOPPED", "NOPID"].map { sim($0, booted: true) }
    let current: [String: Int32] = ["SAME": 100, "REBOOTED": 201]
    #expect(ledger.udidsToShutDownAtQuit(simulators: list, currentBootPID: { current[$0] }) == ["NOPID", "SAME"])
}

@Test func replacedSelectionMessageNamesBothSimulators() {
    let message = MCPExecutor.replacedSelectionMessage(
        old: sim("OLD", "Shutdown"), oldUDID: "OLD", new: sim("NEW", "Booted"), newUDID: "NEW")
    #expect(message.hasPrefix("Error: the selected simulator iPhone 17e (OLD) is no longer booted"))
    #expect(message.contains("(NEW)"))
    #expect(message.contains("Nothing was done"))
}

@MainActor @Test func explicitSelectionClearsTheReplacedSelection() {
    let manager = SimulatorManager()
    #expect(manager.takeReplacedSelection() == nil)
    manager.select(udid: "A")
    #expect(manager.bootedDeviceId == "A")
    #expect(manager.takeReplacedSelection() == nil)
}

@Test func projectOpenSaysWhenAppStoreConnectIsStillLoading() {
    #expect(MCPExecutor.projectOpenedMessage(projectId: "p", ascReady: true, stillLoading: false) == "Opened project: p")
    #expect(MCPExecutor.projectOpenedMessage(projectId: "p", ascReady: false, stillLoading: false) == "Opened project: p")
    #expect(MCPExecutor.projectOpenedMessage(projectId: "p", ascReady: false, stillLoading: true).contains("still loading"))
}
