import AppKit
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
    /// Number of describe calls that fail before one succeeds.
    var describeFailures = 0
    var describeError: Error = ProcessRunner.ProcessError(command: "idb", exitCode: 1, stderr: "accessibility service did not answer within 5.0s")
    var terminateError: Error?
    /// Pixel size of the PNG `screenshot` writes.
    var screenshotPixels = CGSize(width: 1179, height: 2556)

    func setFailOn(_ name: String?) { failOn = name }
    func setDescribeOutput(_ json: String) { describeOutput = json }
    private var emptyPoints = Set<String>()
    func setEmptyPoint(_ key: String) { emptyPoints.insert(key) }
    func setDescribeFailures(_ count: Int, error: Error? = nil) {
        describeFailures = count
        if let error { describeError = error }
    }
    func setTerminateError(_ error: Error?) { terminateError = error }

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
        if describeFailures > 0 {
            describeFailures -= 1
            throw describeError
        }
        return describeOutput
    }
    /// Hit-test answers by "x,y" of the point asked; any other point fails, which counts as not covered.
    var pointOutputs: [String: String] = [:]
    func setPointOutput(x: Int, y: Int, _ json: String) { pointOutputs["\(x),\(y)"] = json }
    func describePoint(udid: String, x: Double, y: Double) async throws -> String {
        if emptyPoints.contains("\(Int(x.rounded())),\(Int(y.rounded()))") {
            throw IDBShellSession.Failure.commandFailed(command: "ui describe-point", message: "No accessibility element at (\(x), \(y)): the point may be off-screen or covered by a fullscreen dialog")
        }
        guard let output = pointOutputs["\(Int(x.rounded())),\(Int(y.rounded()))"] else {
            throw ProcessRunner.ProcessError(command: "idb", exitCode: 1, stderr: "no element")
        }
        return output
    }
    func launchApp(udid: String, bundleId: String, relaunch: Bool) async throws -> String {
        try record("launch \(bundleId) \(relaunch)")
        return "\(bundleId): 4242\n"
    }
    func terminateApp(udid: String, bundleId: String) async throws {
        try record("terminate \(bundleId)")
        if let terminateError { throw terminateError }
    }
    func listApps(udid: String) async throws -> String {
        try record("listapps")
        return listAppsFixture
    }
    func screenshot(udid: String, to path: String) async throws {
        try record("screenshot")
        try writePNG(width: Int(screenshotPixels.width), height: Int(screenshotPixels.height), to: URL(fileURLWithPath: path))
    }
}

private func writePNG(width: Int, height: Int, to url: URL) throws {
    guard let context = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { throw CocoaError(.fileWriteUnknown) }
    context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    guard let image = context.makeImage(),
          let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
        throw CocoaError(.fileWriteUnknown)
    }
    try png.write(to: url)
}

private actor GestureLog {
    var events: [GestureVisualizationEvent] = []
    func append(_ event: GestureVisualizationEvent) { events.append(event) }
}

private let target = DeviceTarget(udid: "6A1F0C2E-3B4D-4E5F-8A9B-0C1D2E3F4A5B", screenPoints: CGSize(width: 393, height: 852), name: "iPhone 16")
private let deviceLine = "Device: iPhone 16 (6A1F0C2E-3B4D-4E5F-8A9B-0C1D2E3F4A5B)"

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

@Test func lowercaseSimulatorUDIDsAreNormalizedToUppercase() {
    #expect(MCPExecutor.normalizedSimulatorUDID("6a1f0c2e-3b4d-4e5f-8a9b-0c1d2e3f4a5b") == "6A1F0C2E-3B4D-4E5F-8A9B-0C1D2E3F4A5B")
    #expect(MCPExecutor.normalizedSimulatorUDID("6A1F0C2E-3B4D-4E5F-8A9B-0C1D2E3F4A5B") == "6A1F0C2E-3B4D-4E5F-8A9B-0C1D2E3F4A5B")
    #expect(MCPExecutor.normalizedSimulatorUDID("00008110-001A2B3C4D5E801E") == nil)
}

@Test func writingToAHungUpMCPClientFailsWithEPIPEInsteadOfSIGPIPE() {
    var fds: [Int32] = [0, 0]
    #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
    MCPServerService.disableSIGPIPE(on: fds[0])
    Darwin.close(fds[1])
    let byte: UInt8 = 0x41
    let result = withUnsafePointer(to: byte) { Darwin.write(fds[0], $0, 1) }
    let code = errno
    Darwin.close(fds[0])
    // Without SO_NOSIGPIPE this write would raise SIGPIPE and end the test process.
    #expect(result == -1)
    #expect(code == EPIPE)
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
    #expect(throws: DeviceStep.ParseError.self) { try DeviceStep.parse(action: "type_text", ["text": "café"]) }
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
    guard case .found(let labelFound, let labelMatches) = AccessibilitySummary.findTarget(.label("sign in"), in: elements, fallbackScreen: nil) else {
        Issue.record("label lookup failed"); return
    }
    #expect(labelFound.first?.center == CGPoint(x: 196.5, y: 422))
    #expect(labelMatches == 2)
    guard case .found(let idFound, _) = AccessibilitySummary.findTarget(.identifier("signInButton"), in: elements, fallbackScreen: nil) else {
        Issue.record("identifier lookup failed"); return
    }
    #expect(idFound.first?.type == "Button")
    #expect(AccessibilitySummary.findTarget(.label("Nope"), in: elements, fallbackScreen: nil) == .notFound)
    #expect(AccessibilitySummary.findTarget(.label("Terms"), in: elements, fallbackScreen: nil) == .offScreen(matchCount: 1))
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
    #expect(text(of: result) == "Tapped (120, 240)\n" + deviceLine)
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
    // The centre (196.5, 220) is rounded to the whole point idb is sent, and reported as sent.
    #expect(await backend.calls == ["describe", "tap 197 220"])
    #expect(text(of: result).hasPrefix("Tapped (197, 220) on TextField \"Email\""))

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
    #expect(text(of: terminate) == "Terminated com.example.demo\n" + deviceLine)
}

// MARK: - Typing

@Test func idbTextCommandsQuoteForShlexAndSendNewlinesAsKeys() throws {
    func lines(_ text: String) throws -> [String] { try IDBTextInput.commands(for: text).map(\.line) }

    // Inside single quotes shlex keeps everything literal; a quote is closed, escaped, reopened.
    #expect(try lines(#"a'b"c\d $x"#) == [#"ui text --json -- 'a'\''b"c\d $x'"#])
    // Text starting with a dash follows `--`, so idb's argparse does not read it as an option.
    #expect(try lines("-v --json") == ["ui text --json -- '-v --json'"])
    #expect(try lines("line1\nline2\tx") == [
        "ui text --json -- 'line1'", "ui key 40 --json",
        "ui text --json -- 'line2'", "ui key 43 --json",
        "ui text --json -- 'x'",
    ])
    #expect(try lines("a\r\nb\n\n") == [
        "ui text --json -- 'a'", "ui key 40 --json", "ui text --json -- 'b'", "ui key 40 --json", "ui key 40 --json",
    ])
    #expect(try IDBTextInput.commands(for: "hello").first?.expectedSeconds == 0.5)
    #expect(throws: IDBTextInput.UnsupportedCharacter.self) { try IDBTextInput.commands(for: "ok 👍") }
    #expect(throws: IDBTextInput.UnsupportedCharacter.self) { try IDBTextInput.commands(for: "\u{7}") }
}

@Test func typeTextIsCappedLikeABatch() async {
    let backend = FakeBackend()
    let runner = makeRunner(backend, GestureLog())
    let tooLong = await runner.run(tool: "device_type_text", arguments: ["text": String(repeating: "a", count: DeviceToolRunner.maxTypedCharacters + 1)], target: target)
    #expect(isError(tooLong))
    #expect(text(of: tooLong).contains("at most \(DeviceToolRunner.maxTypedCharacters) characters"))
    #expect(await backend.calls.isEmpty)

    let atLimit = await runner.run(tool: "device_type_text", arguments: ["text": String(repeating: "a", count: DeviceToolRunner.maxTypedCharacters)], target: target)
    #expect(!isError(atLimit))
    #expect(text(of: atLimit).contains(DeviceToolRunner.typingFocusNote))
    #expect(DeviceToolRunner.maxTypedCharacters == 600)
}

// MARK: - Taps on elements

@Test func tapByLabelRefusesOffScreenElements() async {
    let backend = FakeBackend()
    let result = await makeRunner(backend, GestureLog()).run(tool: "device_tap", arguments: ["label": "Terms"], target: target)
    #expect(isError(result))
    #expect(text(of: result).contains("off screen"))
    #expect(await backend.calls == ["describe"], "nothing is tapped")
}

@Test func tapOnADisabledElementSaysSo() async {
    let backend = FakeBackend()
    let result = await makeRunner(backend, GestureLog()).run(tool: "device_tap", arguments: ["label": "Delete"], target: target)
    #expect(!isError(result))
    #expect(text(of: result).contains("(disabled"))
    #expect(await backend.calls == ["describe", "tap 60 620"])
}

// MARK: - Screenshot scale

@Test func screenshotCopyIsOnePixelPerPoint() throws {
    // @3x portrait, @3x landscape, @2x, unknown model.
    #expect(DeviceToolRunner.scaledLongSide(pixelSize: CGSize(width: 1179, height: 2556), screenPoints: CGSize(width: 393, height: 852)) == (852, true))
    #expect(DeviceToolRunner.scaledLongSide(pixelSize: CGSize(width: 2556, height: 1179), screenPoints: CGSize(width: 393, height: 852)) == (852, true))
    #expect(DeviceToolRunner.scaledLongSide(pixelSize: CGSize(width: 750, height: 1334), screenPoints: CGSize(width: 375, height: 667)) == (667, true))
    #expect(DeviceToolRunner.scaledLongSide(pixelSize: CGSize(width: 750, height: 1334), screenPoints: nil) == (1334, false))

    let url = FileManager.default.temporaryDirectory.appendingPathComponent("blitz-scale-test-\(UUID().uuidString).png")
    defer { try? FileManager.default.removeItem(at: url) }
    let context = try #require(CGContext(
        data: nil, width: 750, height: 1334, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 750, height: 1334))
    let image = try #require(context.makeImage())
    let png = try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
    try png.write(to: url)

    let scaled = try #require(DeviceToolRunner.scaledScreenshot(atPath: url.path, screenPoints: CGSize(width: 375, height: 667)))
    #expect(scaled.width == 375 && scaled.height == 667)
    #expect(scaled.onePixelPerPoint)
}

// MARK: - Selection

private func sim(_ udid: String, _ name: String, booted: Bool) -> SimulatorInfo {
    SimulatorInfo(udid: udid, name: name, state: booted ? "Booted" : "Shutdown", deviceTypeIdentifier: nil, lastBootedAt: nil)
}

@Test func selectionIsKeptWhileTheDeviceStaysBooted() {
    let list = [sim("A", "iPhone 16", booted: true), sim("B", "My Test Phone", booted: true), sim("C", "iPhone 17", booted: false)]
    // An explicit selection of a device with an unknown name stays selected.
    #expect(SimulatorManager.resolveSelection(current: "B", simulators: list) == "B")
    #expect(SimulatorManager.resolveSelection(current: "A", simulators: list) == "A")
    // No selection, or it is no longer booted (or gone): auto-pick, supported models first.
    #expect(SimulatorManager.resolveSelection(current: nil, simulators: list) == "A")
    #expect(SimulatorManager.resolveSelection(current: "C", simulators: list) == "A")
    #expect(SimulatorManager.resolveSelection(current: "Z", simulators: list) == "A")
    // Only unknown models booted: one of them is picked rather than none.
    #expect(SimulatorManager.resolveSelection(current: nil, simulators: [sim("B", "iPad Pro 13-inch (M5)", booted: true)]) == "B")
    #expect(SimulatorManager.resolveSelection(current: "A", simulators: [sim("A", "iPhone 16", booted: false)]) == nil)
}

@Test func everyDeviceToolResultNamesTheDevice() async {
    let backend = FakeBackend()
    let runner = makeRunner(backend, GestureLog())
    let describe = await runner.run(tool: "device_describe_screen", arguments: [:], target: target)
    #expect(text(of: describe).hasSuffix(deviceLine))
    await backend.setFailOn("tap")
    let failed = await runner.run(tool: "device_tap", arguments: ["x": 1, "y": 1], target: target)
    #expect(isError(failed))
    #expect(text(of: failed).hasSuffix(deviceLine))
    let unnamed = DeviceTarget(udid: target.udid, screenPoints: nil)
    let other = await runner.run(tool: "device_press_button", arguments: ["button": "home"], target: unnamed)
    #expect(text(of: other).hasSuffix("(\(target.udid))"))
}

@Test func tapCoordinatesAreRoundedNotTruncated() async {
    let backend = FakeBackend()
    let result = await makeRunner(backend, GestureLog()).run(tool: "device_tap", arguments: ["x": 120.6, "y": 240.4], target: target)
    #expect(await backend.calls == ["tap 121 240"])
    #expect(text(of: result).hasPrefix("Tapped (121, 240)"))
    #expect(IDBClient.wholePoint(196.5) == 197)
    #expect(IDBClient.wholePoint(10.49) == 10)
}

// MARK: - Model sizes

@Test func modelSizesNeedAnExactMatch() throws {
    #expect(!SimulatorConfigDatabase.nameContainsModel("iPhone 17e", "iPhone 17"))
    #expect(SimulatorConfigDatabase.nameContainsModel("RD iPhone 17 Pro Max", "iPhone 17 Pro Max"))
    #expect(SimulatorConfigDatabase.nameContainsModel("iPhone 17 (2)", "iPhone 17"))
    #expect(!SimulatorConfigDatabase.isSupported("iPhone 17e"))
    #expect(SimulatorConfigDatabase.isSupported("iPhone 17 Pro"))

    #expect(SimulatorConfigDatabase.exactConfig(name: "iPhone 17e", deviceTypeIdentifier: "com.apple.CoreSimulator.SimDeviceType.iPhone-17e") == nil)
    #expect(SimulatorConfigDatabase.exactConfig(name: "iPad Pro 13-inch (M5)", deviceTypeIdentifier: nil) == nil)
    let renamed = try #require(SimulatorConfigDatabase.exactConfig(
        name: "RD iPhone 17 Pro Max", deviceTypeIdentifier: "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro-Max"))
    #expect(renamed.widthPoints == 440 && renamed.heightPoints == 956)
    #expect(SimulatorConfigDatabase.exactConfig(name: "iPhone Air", deviceTypeIdentifier: nil)?.widthPoints == 420)
}

// MARK: - Screenshot

@Test func screenshotTakesThePointSizeFromTheAccessibilityTree() async throws {
    let backend = FakeBackend()
    var runner = makeRunner(backend, GestureLog())
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("blitz-shot-test-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    runner.screenshotDirectory = folder

    // No model size known, but the tree's Application frame is 393x852.
    let unknownModel = DeviceTarget(udid: target.udid, screenPoints: nil, name: "iPhone 17e")
    let result = await runner.run(tool: "device_screenshot", arguments: [:], target: unknownModel)
    #expect(!isError(result))
    #expect(text(of: result).contains("Image: 393x852 pixels, one pixel per iOS point"))
    #expect(text(of: result).hasSuffix("Device: iPhone 17e (\(target.udid))"))

    // Tree unavailable and no exact model: full size, and pixels are not tap points.
    await backend.setDescribeFailures(1)
    let unscaled = await runner.run(tool: "device_screenshot", arguments: [:], target: unknownModel)
    #expect(text(of: unscaled).contains("Image: 1179x2556 pixels, full resolution"))
    #expect(text(of: unscaled).contains("not tap points"))
}

@Test func oldScreenshotsAreRemoved() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("blitz-shot-age-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let old = folder.appendingPathComponent("screenshot-1.png")
    let recent = folder.appendingPathComponent("screenshot-2.png")
    let other = folder.appendingPathComponent("notes.txt")
    for file in [old, recent, other] { try Data("x".utf8).write(to: file) }
    let now = Date()
    try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-2 * 86_400)], ofItemAtPath: old.path)
    try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-2 * 86_400)], ofItemAtPath: other.path)
    DeviceToolRunner.removeOldScreenshots(in: folder, now: now)
    #expect(!FileManager.default.fileExists(atPath: old.path))
    #expect(FileManager.default.fileExists(atPath: recent.path))
    #expect(FileManager.default.fileExists(atPath: other.path))
}

// MARK: - Terminate

private let nothingToTerminate = ProcessRunner.ProcessError(
    command: "xcrun simctl terminate", exitCode: 3,
    stderr: "An error was encountered processing the command (domain=NSPOSIXErrorDomain, code=3):\nSimulator device failed to terminate com.example.demo.\nfound nothing to terminate"
)

@Test func terminatingAnAppThatIsNotRunningSucceeds() async {
    let backend = FakeBackend()
    await backend.setTerminateError(nothingToTerminate)
    let runner = makeRunner(backend, GestureLog())

    let notRunning = await runner.run(tool: "device_terminate_app", arguments: ["bundleId": "com.example.demo"], target: target)
    #expect(!isError(notRunning))
    #expect(text(of: notRunning).hasPrefix("com.example.demo was not running"))

    let notInstalled = await runner.run(tool: "device_terminate_app", arguments: ["bundleId": "com.example.missing"], target: target)
    #expect(isError(notInstalled))
    #expect(text(of: notInstalled).contains("not installed"))

    // In a batch, "not running" does not stop the actions that follow.
    let batch = await runner.run(tool: "device_run_actions", arguments: [
        "actions": [
            ["action": "terminate_app", "bundleId": "com.example.demo"],
            ["action": "launch_app", "bundleId": "com.example.demo"],
        ],
    ], target: target)
    #expect(!isError(batch))
    #expect(text(of: batch).contains("2. Launched com.example.demo"))

    await backend.setTerminateError(ProcessRunner.ProcessError(command: "xcrun simctl terminate", exitCode: 148, stderr: "Invalid device"))
    let other = await runner.run(tool: "device_terminate_app", arguments: ["bundleId": "com.example.demo"], target: target)
    #expect(isError(other))
    #expect(text(of: other).contains("Invalid device"))
}

// MARK: - Describe retry

@Test func describeIsAskedTwiceWhenTheAccessibilityServiceIsLate() async {
    let backend = FakeBackend()
    await backend.setDescribeFailures(1)
    let runner = makeRunner(backend, GestureLog())
    let result = await runner.run(tool: "device_describe_screen", arguments: [:], target: target)
    #expect(!isError(result))
    #expect(await backend.calls == ["describe", "describe"])

    await backend.setDescribeFailures(2)
    let failed = await runner.run(tool: "device_describe_screen", arguments: [:], target: target)
    #expect(isError(failed))
    #expect(text(of: failed).contains("did not answer within 5.0s"))

    // A command Blitz itself stopped at its timeout is not repeated.
    let timedOut = FakeBackend()
    await timedOut.setDescribeFailures(1, error: ProcessRunner.TimeoutError(command: "idb ui describe-all", seconds: 25))
    _ = await makeRunner(timedOut, GestureLog()).run(tool: "device_describe_screen", arguments: [:], target: target)
    #expect(await timedOut.calls == ["describe"])
}

// MARK: - idb shell retry rule

@Test func onlyADeadReusedShellIsRetried() {
    let exited = IDBShellSession.Failure.shellExited(command: "ui tap 1 1 --json", status: 1, message: "")
    #expect(IDBClient.shouldRetryOnFreshShell(after: exited, sessionWasReused: true))
    #expect(!IDBClient.shouldRetryOnFreshShell(after: exited, sessionWasReused: false))
    #expect(IDBClient.shouldRetryOnFreshShell(after: IDBShellSession.Failure.unusable(command: "x"), sessionWasReused: true))
    #expect(!IDBClient.shouldRetryOnFreshShell(after: IDBShellSession.Failure.timedOut(command: "x", seconds: 15), sessionWasReused: true))
    #expect(!IDBClient.shouldRetryOnFreshShell(after: IDBShellSession.Failure.commandFailed(command: "x", message: "m"), sessionWasReused: true))
    #expect(!IDBClient.shouldRetryOnFreshShell(after: CocoaError(.fileNoSuchFile), sessionWasReused: true))
}

// MARK: - Keyboard passthrough

@Test func keysIdbCannotTypeAreNotConsumed() {
    #expect(SimulatorKeyForwarder.key(forCharacters: "a") == .text("a"))
    #expect(SimulatorKeyForwarder.key(forCharacters: "é") == nil)
    #expect(SimulatorKeyForwarder.key(forCharacters: "\u{F700}") == nil)
    #expect(SimulatorKeyForwarder.key(forCharacters: "") == nil)
    #expect(SimulatorKeyForwarder.key(forCharacters: nil) == nil)
}

// MARK: - Elements covered at their centre

private func element(_ type: String, _ label: String?, _ x: Double, _ y: Double, _ w: Double, _ h: Double) -> AccessibilityElement {
    AccessibilityElement(type: type, label: label, value: nil, identifier: nil, frame: CGRect(x: x, y: y, width: w, height: h))
}

/// Frames as idb reported them for Settings scrolled on an iPhone 17e.
@Test func hitTestTellsCoveredElementsFromVisibleOnes() {
    let camera = element("Button", "Camera", 16, 108, 358, 52)
    #expect(!AccessibilitySummary.isCovered(camera, hit: camera, hitIsStatusBar: false))

    // Under the navigation header, under the status bar, under the bottom search bar.
    let siri = element("Button", "Apple Intelligence & Siri", 16, 56, 358, 52)
    #expect(AccessibilitySummary.isCovered(siri, hit: element("Heading", "Settings", 162, 59, 67, 21), hitIsStatusBar: false))
    let action = element("Button", "Action Button", 16, 4, 358, 52)
    #expect(AccessibilitySummary.isCovered(action, hit: element("GenericElement", "Cellular", 302, 19, 17, 11), hitIsStatusBar: true))
    #expect(AccessibilitySummary.isCovered(action, hit: element("GenericElement", "Cellular", 302, 19, 17, 11), hitIsStatusBar: false))
    let developer = element("Button", "Developer", 16, 803, 358, 52)
    let searchField = element("TextField", nil, 33, 773, 324, 38)
    #expect(AccessibilitySummary.isCovered(developer, hit: searchField, hitIsStatusBar: false))

    // A container whose centre is one of its parts, and a text a row merges.
    #expect(!AccessibilitySummary.isCovered(element("Group", "Toolbar", 0, 758, 390, 86), hit: searchField, hitIsStatusBar: false))
    let row = element("Button", "Wi-Fi, Home", 16, 300, 358, 52)
    #expect(!AccessibilitySummary.isCovered(element("StaticText", "Wi-Fi", 60, 316, 80, 20), hit: row, hitIsStatusBar: false))
}

@Test func parseHitReadsTheElementAndTheStatusBarTrait() {
    let hit = AccessibilitySummary.parseHit(#"{"type":"GenericElement","AXLabel":"Cellular","frame":{"x":302,"y":19,"width":17,"height":11},"traits":["StatusBarElement"]}"#)
    #expect(hit?.element.label == "Cellular")
    #expect(hit?.isStatusBar == true)
    #expect(AccessibilitySummary.parseHit("idb failed") == nil)
}

@Test func describeLeavesOutAnElementUnderAHeaderAndTapRefusesIt() async {
    let backend = FakeBackend()
    // At the centre of "Welcome" (120, 115) the simulator reports a header.
    await backend.setPointOutput(x: 120, y: 115, #"{"type":"Heading","AXLabel":"Settings","frame":{"x":0,"y":90,"width":393,"height":50}}"#)
    let runner = makeRunner(backend, GestureLog())

    let described = await runner.run(tool: "device_describe_screen", arguments: [:], target: target)
    let text = (described["content"] as? [[String: Any]])?.first?["text"] as? String ?? ""
    #expect(text.contains("Left out, 1 element(s) under a header, toolbar or the status bar"))
    #expect(text.contains("StaticText \"Welcome\""))
    #expect(!text.contains("StaticText \"Welcome\" at"))
    #expect(text.contains("TextField \"Email\""))

    let tapped = await runner.run(tool: "device_tap", arguments: ["label": "Welcome"], target: target)
    #expect(tapped["isError"] as? Bool == true)
    let tapText = (tapped["content"] as? [[String: Any]])?.first?["text"] as? String ?? ""
    #expect(tapText.contains("under another element at its centre"))
    #expect(tapText.contains("Nothing was tapped"))
    #expect(!(await backend.calls).contains { $0.hasPrefix("tap") })
}

@Test func tapByLabelUsesTheFirstMatchATapCanReach() async {
    let backend = FakeBackend()
    await backend.setDescribeOutput("""
    [
      {"type": "Application", "AXLabel": "Demo", "frame": {"x": 0, "y": 0, "width": 393, "height": 852}, "enabled": true},
      {"type": "Button", "AXLabel": "Edit", "frame": {"x": 300, "y": 90, "width": 60, "height": 40}, "enabled": true},
      {"type": "Button", "AXLabel": "Edit", "frame": {"x": 300, "y": 300, "width": 60, "height": 40}, "enabled": true}
    ]
    """)
    // The first "Edit" (centre 330, 110) is under a header; the second is clear.
    let header = #"{"type":"Heading","AXLabel":"Lists","frame":{"x":0,"y":90,"width":393,"height":50}}"#
    await backend.setPointOutput(x: 330, y: 110, header)
    let runner = makeRunner(backend, GestureLog())

    let tapped = await runner.run(tool: "device_tap", arguments: ["label": "Edit"], target: target)
    #expect(tapped["isError"] as? Bool != true)
    let text = (tapped["content"] as? [[String: Any]])?.first?["text"] as? String ?? ""
    #expect(text.contains("the first match a tap can reach, of 2"))
    #expect((await backend.calls).contains("tap 330 320"))

    // Both covered: refused, and the message says so.
    await backend.setPointOutput(x: 330, y: 320, header)
    let refused = await runner.run(tool: "device_tap", arguments: ["label": "Edit"], target: target)
    #expect(refused["isError"] as? Bool == true)
    let refusedText = (refused["content"] as? [[String: Any]])?.first?["text"] as? String ?? ""
    #expect(refusedText.contains("Each of the 2 on-screen elements"))
    #expect((await backend.calls).filter { $0.hasPrefix("tap") }.count == 1)
}

@Test func aStoppedSelectionIsReportedWhenAnotherDeviceIsPickedLater() {
    // Still booted, or nothing selected and nothing booted: nothing to report.
    #expect(SimulatorManager.selectionChange(previous: "X", now: "X", stopped: nil) == (nil, nil))
    #expect(SimulatorManager.selectionChange(previous: nil, now: nil, stopped: nil) == (nil, nil))
    // X stopped and Y was picked in the same refresh.
    #expect(SimulatorManager.selectionChange(previous: "X", now: "Y", stopped: nil) == ("X", nil))
    // X stopped with nothing else booted; a later refresh picks Y.
    #expect(SimulatorManager.selectionChange(previous: "X", now: nil, stopped: nil) == (nil, "X"))
    #expect(SimulatorManager.selectionChange(previous: nil, now: nil, stopped: "X") == (nil, "X"))
    #expect(SimulatorManager.selectionChange(previous: nil, now: "Y", stopped: "X") == ("X", nil))
    // X itself came back: the same device, nothing to report.
    #expect(SimulatorManager.selectionChange(previous: nil, now: "X", stopped: "X") == (nil, nil))
    #expect(SimulatorManager.selectionChange(previous: nil, now: "Y", stopped: nil) == (nil, nil))
}

@Test func anEmptyAccessibilityTreeIsReportedAsTheServiceNotAnswering() {
    let app = AccessibilityElement(type: "Application", label: nil, value: nil, identifier: nil, frame: .zero)
    let text = AccessibilitySummary.render([app], fallbackScreen: CGSize(width: 390, height: 844))
    #expect(text.contains("accessibility service returned no elements"))
    #expect(text.contains("simctl shutdown"))

    let offScreen = AccessibilityElement(type: "Button", label: "Later", value: nil, identifier: nil, frame: CGRect(x: 0, y: 2000, width: 50, height: 50))
    let other = AccessibilitySummary.render([app, offScreen], fallbackScreen: CGSize(width: 390, height: 844))
    #expect(other.contains("No elements on screen."))
}

@Test func unlabeledContainersOfAnyTypeAreLeftOut() {
    let screen = CGSize(width: 390, height: 844)
    let frame = CGRect(x: 0, y: 47, width: 390, height: 797)
    let group = AccessibilityElement(type: "Group", label: nil, value: nil, identifier: nil, frame: frame)
    let named = AccessibilityElement(type: "Group", label: "Filters", value: nil, identifier: nil, frame: frame)
    let button = AccessibilityElement(type: "Button", label: nil, value: nil, identifier: nil, frame: CGRect(x: 10, y: 100, width: 44, height: 44))
    #expect(AccessibilitySummary.visibleElements([group, named, button], screen: screen) == [named, button])
}

@Test func anElementWithNothingAtItsCentreIsLeftOutAndNotTapped() async throws {
    let backend = FakeBackend()
    await backend.setDescribeOutput("""
    [
      {"type": "Application", "AXLabel": "Demo", "frame": {"x": 0, "y": 0, "width": 440, "height": 956}, "enabled": true},
      {"type": "Heading", "AXLabel": "Gallery", "frame": {"x": 20, "y": 39, "width": 400, "height": 40}, "enabled": true},
      {"type": "Button", "AXLabel": "Done", "frame": {"x": 350, "y": 86, "width": 66, "height": 36}, "enabled": true}
    ]
    """)
    await backend.setEmptyPoint("220,59")
    let runner = makeRunner(backend, GestureLog())

    let described = await runner.run(tool: "device_describe_screen", arguments: [:], target: target)
    let text = (described["content"] as? [[String: Any]])?.first?["text"] as? String ?? ""
    #expect(text.contains("Left out, 1 element(s)") && text.contains("Heading \"Gallery\""))
    #expect(!text.contains("Heading \"Gallery\" at"))
    #expect(text.contains("Button \"Done\" at"), "a hit test that only fails still counts as not covered")

    let tapped = await runner.run(tool: "device_tap", arguments: ["label": "Gallery"], target: target)
    #expect(((tapped["content"] as? [[String: Any]])?.first?["text"] as? String ?? "").contains("Nothing was tapped"))
    #expect(!(await backend.calls).contains { $0.hasPrefix("tap") })
}
