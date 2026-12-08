import CoreGraphics
import Foundation
import Testing
@testable import Blitz

// MARK: - Fixtures

private let describeFixture = """
WARNING: some idb notice
[
  {"type": "Application", "AXLabel": "Demo", "frame": {"x": 0, "y": 0, "width": 393, "height": 852}, "enabled": true},
  {"type": "Button", "AXLabel": "Sign In", "AXUniqueId": "signInButton", "frame": {"x": 100, "y": 400, "width": 193, "height": 44}, "enabled": true},
  {"type": "Button", "AXLabel": "Sign In", "AXUniqueId": "signInButton", "frame": {"x": 100, "y": 400, "width": 193, "height": 44}, "enabled": true},
  {"type": "TextField", "AXLabel": "Email", "AXValue": "a@b.c", "frame": {"x": 20, "y": 200, "width": 353, "height": 40}, "enabled": true},
  {"type": "Other", "AXLabel": null, "frame": {"x": 0, "y": 0, "width": 393, "height": 852}},
  {"type": "StaticText", "AXLabel": "Terms", "frame": {"x": 20, "y": 1200, "width": 100, "height": 20}},
  {"type": "StaticText", "AXLabel": "Welcome", "AXFrame": "{{20, 100}, {200, 30}}"},
  {"type": "Button", "AXLabel": "Delete", "frame": {"x": 20, "y": 600, "width": 80, "height": 40}, "enabled": false}
]
"""

private let listAppsFixture = """
{
    "com.apple.Preferences" =     {
        ApplicationType = System;
        CFBundleDisplayName = Settings;
        CFBundleIdentifier = "com.apple.Preferences";
    };
    "com.example.demo" =     {
        ApplicationType = User;
        CFBundleDisplayName = Demo;
        CFBundleIdentifier = "com.example.demo";
    };
}
"""

private actor FakeBackend: DeviceToolBackend {
    var calls: [String] = []
    var failOn: String?
    var describeOutput = describeFixture

    func setFailOn(_ name: String?) { failOn = name }

    private func record(_ call: String) throws {
        calls.append(call)
        if let failOn, call.hasPrefix(failOn) {
            throw ProcessRunner.ProcessError(command: "idb", exitCode: 1, stderr: "SimulatorKit is required for HID interactions")
        }
    }

    func tap(udid: String, x: Double, y: Double, duration: Double?) async throws {
        try record("tap \(Int(x)) \(Int(y))" + (duration.map { " \($0)" } ?? ""))
    }
    func swipe(udid: String, fromX: Double, fromY: Double, toX: Double, toY: Double, duration: Double) async throws {
        try record("swipe \(Int(fromX)) \(Int(fromY)) \(Int(toX)) \(Int(toY)) \(duration)")
    }
    func typeText(udid: String, text: String) async throws { try record("text \(text)") }
    func pressButton(udid: String, button: DeviceButton) async throws { try record("button \(button.idbButton.rawValue)") }
    func pressKey(udid: String, keycode: Int) async throws { try record("key \(keycode)") }
    func describeAll(udid: String) async throws -> String {
        try record("describe")
        return describeOutput
    }
    func launchApp(udid: String, bundleId: String, relaunch: Bool) async throws -> String {
        try record("launch \(bundleId) \(relaunch)")
        return "\(bundleId): 4242\n"
    }
    func terminateApp(udid: String, bundleId: String) async throws { try record("terminate \(bundleId)") }
    func listApps(udid: String) async throws -> String {
        try record("listapps")
        return listAppsFixture
    }
    func screenshot(udid: String, to path: String) async throws { try record("screenshot") }
}

private actor GestureLog {
    var events: [GestureVisualizationEvent] = []
    func append(_ event: GestureVisualizationEvent) { events.append(event) }
}

private let target = DeviceTarget(udid: "6A1F0C2E-3B4D-4E5F-8A9B-0C1D2E3F4A5B", screenPoints: CGSize(width: 393, height: 852))

private func makeRunner(_ backend: FakeBackend, _ log: GestureLog) -> DeviceToolRunner {
    var runner = DeviceToolRunner(backend: backend, recordGesture: { await log.append($0) })
    runner.sleep = { _ in }
    return runner
}

private func text(of result: [String: Any]) -> String {
    ((result["content"] as? [[String: Any]]) ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
}

private func isError(_ result: [String: Any]) -> Bool { result["isError"] as? Bool == true }

// MARK: - Registry and approval

@Test func registryAdvertisesDeviceToolsWithSchemas() throws {
    let tools = MCPRegistry.allTools()
    for name in DeviceToolRunner.toolNames {
        let tool = try #require(tools.first { $0["name"] as? String == name }, "missing \(name)")
        let schema = try #require(tool["inputSchema"] as? [String: Any])
        #expect(schema["type"] as? String == "object")
        let properties = try #require(schema["properties"] as? [String: Any])
        #expect(properties["udid"] != nil, "\(name) has no udid")
        #expect(!((tool["description"] as? String) ?? "").isEmpty)
    }
    let swipe = try #require(tools.first { $0["name"] as? String == "device_swipe" })
    #expect((swipe["inputSchema"] as? [String: Any])?["required"] as? [String] == ["fromX", "fromY", "toX", "toY"])
    let batch = try #require(tools.first { $0["name"] as? String == "device_run_actions" })
    let items = try #require((((batch["inputSchema"] as? [String: Any])?["properties"] as? [String: Any])?["actions"] as? [String: Any])?["items"] as? [String: Any])
    let actionEnum = try #require(((items["properties"] as? [String: Any])?["action"] as? [String: Any])?["enum"] as? [String])
    #expect(actionEnum == DeviceStep.actionNames)
    // Every tool name is unique.
    let names = MCPRegistry.allToolNames()
    #expect(Set(names).count == names.count)
}

@Test func deviceToolsNeverAskForApproval() {
    for name in DeviceToolRunner.toolNames {
        #expect(MCPRegistry.category(for: name) == .deviceInteraction)
        let request = ApprovalRequest(id: "1", toolName: name, description: "", parameters: [:], category: MCPRegistry.category(for: name))
        #expect(!request.requiresApproval(permissionToggles: [:]))
    }
    let fill = ApprovalRequest(id: "2", toolName: "asc_fill_form", description: "", parameters: [:], category: MCPRegistry.category(for: "asc_fill_form"))
    #expect(fill.requiresApproval(permissionToggles: [:]))
}

@Test func deviceToolsAreInTheGeneratedAllowLists() {
    let permissions = ProjectAgentConfigService.allBlitzMCPToolPermissions()
    for name in DeviceToolRunner.toolNames {
        #expect(permissions.contains("mcp__blitz-macos__\(name)"))
    }
}

@Test func simulatorUDIDsAreUUIDs() {
    #expect(MCPExecutor.isSimulatorUDID("6A1F0C2E-3B4D-4E5F-8A9B-0C1D2E3F4A5B"))
    #expect(!MCPExecutor.isSimulatorUDID("00008110-001A2B3C4D5E801E"))
}

@Test func serverVersionFallsBackWithoutABundleVersion() throws {
    let bundle = try #require(Bundle(path: FileManager.default.temporaryDirectory.path))
    #expect(MCPServerService.serverVersion(bundle: bundle) == "0.0.0")
    #expect(MCPServerService.instructions.contains("device_describe_screen"))
}

// MARK: - Argument parsing

@Test func deviceStepParsing() throws {
    #expect(try DeviceStep.parse(action: "tap", ["x": 10, "y": 20.5]) == .tap(.point(x: 10, y: 20.5), duration: nil))
    #expect(try DeviceStep.parse(action: "tap", ["label": "Sign In", "duration": 1]) == .tap(.label("Sign In"), duration: 1))
    #expect(try DeviceStep.parse(action: "tap", ["identifier": "signInButton"]) == .tap(.identifier("signInButton"), duration: nil))
    #expect(throws: DeviceStep.ParseError.self) { try DeviceStep.parse(action: "tap", ["x": 1, "y": 2, "label": "A"]) }
    #expect(throws: DeviceStep.ParseError.self) { try DeviceStep.parse(action: "tap", ["x": 1]) }
    #expect(throws: DeviceStep.ParseError.self) { try DeviceStep.parse(action: "tap", ["x": -5, "y": 2]) }
    #expect(throws: DeviceStep.ParseError.self) { try DeviceStep.parse(action: "tap", ["x": true, "y": 2]) }

    #expect(try DeviceStep.parse(action: "swipe", ["fromX": 200, "fromY": 700, "toX": 200, "toY": 200])
            == .swipe(fromX: 200, fromY: 700, toX: 200, toY: 200, duration: 0.3))
    #expect(throws: DeviceStep.ParseError.self) {
        try DeviceStep.parse(action: "swipe", ["fromX": 1, "fromY": 1, "toX": 2, "toY": 2, "duration": 60])
    }

    #expect(try DeviceStep.parse(action: "type_text", ["text": "hello"]) == .typeText("hello"))
    #expect(try DeviceStep.parse(action: "press_button", ["button": "HOME"]) == .pressButton(.home))
    #expect(throws: DeviceStep.ParseError.self) { try DeviceStep.parse(action: "press_button", ["button": "volume_up"]) }
    #expect(try DeviceStep.parse(action: "press_key", ["key": "return"]) == .pressKey(keycode: 40, name: "return"))
    #expect(try DeviceStep.parse(action: "press_key", ["keycode": 42]) == .pressKey(keycode: 42, name: "keycode 42"))
    #expect(try DeviceStep.parse(action: "launch_app", ["bundleId": "com.apple.Preferences", "relaunch": true])
            == .launchApp(bundleId: "com.apple.Preferences", relaunch: true))
    #expect(throws: DeviceStep.ParseError.self) { try DeviceStep.parse(action: "launch_app", ["bundleId": "com.x; rm -rf"]) }
    #expect(try DeviceStep.parse(action: "wait", ["seconds": 2]) == .wait(seconds: 2))
    #expect(throws: DeviceStep.ParseError.self) { try DeviceStep.parse(action: "wait", ["seconds": 31]) }
    #expect(throws: DeviceStep.ParseError.self) { try DeviceStep.parse(action: "describe", [:]) }
}

// MARK: - Accessibility summary

@Test func accessibilitySummaryFiltersAndFormats() throws {
    let elements = try AccessibilityElement.parseList(describeFixture)
    #expect(elements.count == 8)

    let text = AccessibilitySummary.render(elements)
    let lines = text.split(separator: "\n").map(String.init)
    #expect(lines[0].hasPrefix("Screen 393x852 points."))
    #expect(lines.contains("Button \"Sign In\" id=signInButton at (196.5, 422) frame 100,400 193x44"))
    #expect(lines.contains("TextField \"Email\" value=\"a@b.c\" at (196.5, 220) frame 20,200 353x40"))
    #expect(lines.contains("StaticText \"Welcome\" at (120, 115) frame 20,100 200x30"))
    #expect(lines.contains { $0.hasPrefix("Button \"Delete\"") && $0.hasSuffix("disabled") })
    #expect(lines.filter { $0.contains("Sign In") }.count == 1, "duplicates are dropped")
    #expect(!text.contains("Terms"), "off-screen elements are dropped")
    #expect(!text.contains("Other"), "unlabeled containers are dropped")
    #expect(!text.contains("Application"))

    let interactive = AccessibilitySummary.render(elements, interactiveOnly: true)
    #expect(!interactive.contains("Welcome"))
    #expect(interactive.contains("Email"))

    let queried = AccessibilitySummary.render(elements, query: "email")
    #expect(queried.contains("Email"))
    #expect(!queried.contains("Sign In"))

    let offScreen = AccessibilitySummary.render(elements, query: "terms")
    #expect(offScreen.contains("off-screen element(s) do. Scroll"))
}

@Test func accessibilityTargetLookup() throws {
    let elements = try AccessibilityElement.parseList(describeFixture)
    let byLabel = try #require(AccessibilitySummary.findTarget(.label("sign in"), in: elements, fallbackScreen: nil))
    #expect(byLabel.element.center == CGPoint(x: 196.5, y: 422))
    #expect(byLabel.matchCount == 2)
    let byID = try #require(AccessibilitySummary.findTarget(.identifier("signInButton"), in: elements, fallbackScreen: nil))
    #expect(byID.element.type == "Button")
    #expect(AccessibilitySummary.findTarget(.label("Nope"), in: elements, fallbackScreen: nil) == nil)
    #expect(throws: DeviceStep.ParseError.self) { try AccessibilityElement.parseList("idb: error") }
}

@Test func installedAppListParsesSimctlOutput() throws {
    let apps = try InstalledApp.parseList(listAppsFixture)
    #expect(apps == [
        InstalledApp(bundleId: "com.example.demo", name: "Demo", isSystem: false),
        InstalledApp(bundleId: "com.apple.Preferences", name: "Settings", isSystem: true),
    ])
    #expect(InstalledApp.render(apps).hasPrefix("User apps (1):\n  Demo — com.example.demo"))
}

// MARK: - Runner

@Test func tapRecordsAnOverlayEventAndCallsTheBackend() async throws {
    let backend = FakeBackend()
    let log = GestureLog()
    let result = await makeRunner(backend, log).run(tool: "device_tap", arguments: ["x": 120, "y": 240], target: target)

    #expect(!isError(result))
    #expect(text(of: result) == "Tapped (120, 240)")
    #expect(await backend.calls == ["tap 120 240"])
    let events = await log.events
    #expect(events.count == 1)
    let event = try #require(events.first)
    #expect(event.kind == .tap)
    #expect(event.x == 120 && event.y == 240)
    #expect(event.referenceWidth == 393 && event.referenceHeight == 852)
    #expect(event.target.deviceId == target.udid)
    #expect(event.validateForLiveRendering())
}

@Test func swipeRecordsAnOverlayEvent() async throws {
    let backend = FakeBackend()
    let log = GestureLog()
    let result = await makeRunner(backend, log).run(
        tool: "device_swipe", arguments: ["fromX": 200, "fromY": 700, "toX": 200, "toY": 200, "duration": 0.5], target: target
    )
    #expect(!isError(result))
    #expect(await backend.calls == ["swipe 200 700 200 200 0.5"])
    let event = try #require(await log.events.first)
    #expect(event.kind == .swipe && event.x2 == 200 && event.y2 == 200 && event.durationMs == 500)
}

@MainActor
@Test func overlayModelKeepsValidEventsPerDevice() {
    let model = GestureOverlayModel()
    let tap = GestureVisualizationEvent.tap(deviceId: "SIM-1", x: 1, y: 2, durationMs: nil, reference: CGSize(width: 393, height: 852))
    model.record(tap)
    model.record(tap)
    model.record(.tap(deviceId: "SIM-1", x: 1, y: 2, durationMs: nil, reference: .zero))
    #expect(model.events(for: "SIM-1").count == 1)
    #expect(model.events(for: "SIM-2").isEmpty)
}

@Test func tapByLabelUsesTheElementCentre() async {
    let backend = FakeBackend()
    let result = await makeRunner(backend, GestureLog()).run(tool: "device_tap", arguments: ["label": "Email"], target: target)
    #expect(!isError(result))
    #expect(await backend.calls == ["describe", "tap 196 220"])
    #expect(text(of: result).hasPrefix("Tapped (196.5, 220) on TextField \"Email\""))

    let missing = await makeRunner(backend, GestureLog()).run(tool: "device_tap", arguments: ["label": "Nope"], target: target)
    #expect(isError(missing))
    #expect(text(of: missing).contains("device_describe_screen"))
}

@Test func backendFailuresComeBackAsToolErrorsWithTheMessage() async {
    let backend = FakeBackend()
    await backend.setFailOn("tap")
    let result = await makeRunner(backend, GestureLog()).run(tool: "device_tap", arguments: ["x": 1, "y": 1], target: target)
    #expect(isError(result))
    #expect(text(of: result).contains("SimulatorKit is required for HID interactions"))
}

@Test func batchRunsInOrderAndDescribesAfter() async {
    let backend = FakeBackend()
    let result = await makeRunner(backend, GestureLog()).run(tool: "device_run_actions", arguments: [
        "actions": [
            ["action": "launch_app", "bundleId": "com.example.demo"],
            ["action": "wait", "seconds": 1],
            ["action": "tap", "x": 50, "y": 60],
            ["action": "type_text", "text": "hi"],
            ["action": "press_key", "key": "return"],
        ],
        "describeAfter": true,
    ], target: target)
    #expect(!isError(result))
    #expect(await backend.calls == ["launch com.example.demo false", "tap 50 60", "text hi", "key 40", "describe"])
    let output = text(of: result)
    #expect(output.contains("1. Launched com.example.demo (pid 4242)"))
    #expect(output.contains("5. Pressed return"))
    #expect(output.contains("Screen 393x852 points."))
}

@Test func batchStopsAtTheFirstFailure() async {
    let backend = FakeBackend()
    await backend.setFailOn("text")
    let result = await makeRunner(backend, GestureLog()).run(tool: "device_run_actions", arguments: [
        "actions": [
            ["action": "tap", "x": 1, "y": 1],
            ["action": "type_text", "text": "x"],
            ["action": "press_button", "button": "home"],
        ],
    ], target: target)
    #expect(isError(result))
    #expect(await backend.calls == ["tap 1 1", "text x"])
    #expect(text(of: result).contains("2. type_text failed"))
    #expect(text(of: result).contains("Actions 1-1 completed"))
}

@Test func batchIsValidatedBeforeAnythingRuns() async {
    let backend = FakeBackend()
    let runner = makeRunner(backend, GestureLog())

    let invalid = await runner.run(tool: "device_run_actions", arguments: [
        "actions": [["action": "tap", "x": 1, "y": 1], ["action": "fly"]],
    ], target: target)
    #expect(isError(invalid))
    #expect(text(of: invalid).hasPrefix("Action 2:"))

    let tooLong = await runner.run(tool: "device_run_actions", arguments: [
        "actions": (0..<3).map { _ in ["action": "wait", "seconds": 25] as [String: Any] },
    ], target: target)
    #expect(isError(tooLong))

    let tooMany = await runner.run(tool: "device_run_actions", arguments: [
        "actions": (0...DeviceBatchLimits.maxSteps).map { _ in ["action": "press_button", "button": "home"] as [String: Any] },
    ], target: target)
    #expect(isError(tooMany))
    #expect(await backend.calls.isEmpty)
}

@Test func batchLimitsStayBelowTheHelperTimeout() {
    #expect(DeviceBatchLimits.deadlineSeconds + DeviceBatchLimits.maxExpectedSeconds < 300)
}

@Test func listAppsAndTerminate() async {
    let backend = FakeBackend()
    let runner = makeRunner(backend, GestureLog())
    let apps = await runner.run(tool: "device_list_apps", arguments: [:], target: target)
    #expect(text(of: apps).contains("Demo — com.example.demo"))
    let terminate = await runner.run(tool: "device_terminate_app", arguments: ["bundleId": "com.example.demo"], target: target)
    #expect(text(of: terminate) == "Terminated com.example.demo")
}
