import AppKit
import CoreGraphics
import Foundation
import ImageIO

/// What the device tools need from a simulator. The live implementation uses
/// idb (through `DeviceInteractionService`) and `xcrun simctl`; tests use a fake.
protocol DeviceToolBackend: Sendable {
    func tap(udid: String, x: Double, y: Double, duration: Double?) async throws
    func swipe(udid: String, fromX: Double, fromY: Double, toX: Double, toY: Double, duration: Double) async throws
    func typeText(udid: String, text: String) async throws
    func pressButton(udid: String, button: DeviceButton) async throws
    func pressKey(udid: String, keycode: Int) async throws
    /// Raw `idb ui describe-all` output.
    func describeAll(udid: String) async throws -> String
    func launchApp(udid: String, bundleId: String, relaunch: Bool) async throws -> String
    func terminateApp(udid: String, bundleId: String) async throws
    /// Raw `simctl listapps` output.
    func listApps(udid: String) async throws -> String
    func screenshot(udid: String, to path: String) async throws
}

struct LiveDeviceToolBackend: DeviceToolBackend {
    let interaction: DeviceInteractionService
    private let simctl = SimctlClient()

    init(interaction: DeviceInteractionService) {
        self.interaction = interaction
    }

    func tap(udid: String, x: Double, y: Double, duration: Double?) async throws {
        _ = try await interaction.execute(.tap(x: x, y: y, duration: duration), udid: udid)
    }

    func swipe(udid: String, fromX: Double, fromY: Double, toX: Double, toY: Double, duration: Double) async throws {
        _ = try await interaction.execute(.swipe(fromX: fromX, fromY: fromY, toX: toX, toY: toY, duration: duration), udid: udid)
    }

    func typeText(udid: String, text: String) async throws {
        _ = try await interaction.execute(.inputText(text), udid: udid)
    }

    func pressButton(udid: String, button: DeviceButton) async throws {
        _ = try await interaction.execute(.button(button.idbButton), udid: udid)
    }

    func pressKey(udid: String, keycode: Int) async throws {
        _ = try await interaction.execute(.key(.keycode(keycode)), udid: udid)
    }

    func describeAll(udid: String) async throws -> String {
        try await interaction.execute(.describeAll(), udid: udid) ?? ""
    }

    func launchApp(udid: String, bundleId: String, relaunch: Bool) async throws -> String {
        try await simctl.launch(udid: udid, bundleId: bundleId, relaunch: relaunch)
    }

    func terminateApp(udid: String, bundleId: String) async throws {
        try await simctl.terminate(udid: udid, bundleId: bundleId)
    }

    func listApps(udid: String) async throws -> String {
        try await simctl.listApps(udid: udid)
    }

    func screenshot(udid: String, to path: String) async throws {
        try await simctl.screenshot(udid: udid, path: path)
    }
}

/// The device the tools act on: its udid, and its screen size in points when
/// Blitz knows the model (used to place overlay gestures).
struct DeviceTarget: Sendable, Equatable {
    let udid: String
    let screenPoints: CGSize?
}

/// Runs the MCP `device_*` tools and returns MCP tool results. Failures come back
/// as results with `isError: true` carrying the underlying idb/simctl message.
struct DeviceToolRunner: Sendable {
    let backend: DeviceToolBackend
    /// Called for every tap and swipe, before it is sent, so the overlay can draw it.
    let recordGesture: @Sendable (GestureVisualizationEvent) async -> Void
    var sleep: @Sendable (Double) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
    var now: @Sendable () -> Date = { Date() }
    var screenshotDirectory: URL = URL(fileURLWithPath: NSTemporaryDirectory())

    static let toolNames = [
        "device_describe_screen", "device_tap", "device_swipe", "device_type_text",
        "device_press_button", "device_press_key", "device_launch_app", "device_terminate_app",
        "device_list_apps", "device_run_actions", "device_screenshot",
    ]

    /// Single-action tools and the `device_run_actions` action each maps to.
    static let singleActionTools: [String: String] = [
        "device_tap": "tap", "device_swipe": "swipe", "device_type_text": "type_text",
        "device_press_button": "press_button", "device_press_key": "press_key",
        "device_launch_app": "launch_app", "device_terminate_app": "terminate_app",
    ]

    func run(tool name: String, arguments: [String: Any], target: DeviceTarget) async -> [String: Any] {
        do {
            switch name {
            case "device_describe_screen":
                return text(try await describe(target: target, arguments: arguments))
            case "device_list_apps":
                return text(InstalledApp.render(try InstalledApp.parseList(try await backend.listApps(udid: target.udid))))
            case "device_screenshot":
                return try await screenshot(target: target)
            case "device_run_actions":
                return try await runBatch(arguments: arguments, target: target)
            default:
                guard let action = Self.singleActionTools[name] else {
                    return error("Unknown device tool: \(name)")
                }
                let step = try DeviceStep.parse(action: action, arguments)
                return text(try await perform(step, target: target))
            }
        } catch {
            return self.error(error.localizedDescription)
        }
    }

    // MARK: - Steps

    /// Performs one step and returns a one-line result.
    func perform(_ step: DeviceStep, target: DeviceTarget) async throws -> String {
        let udid = target.udid
        switch step {
        case .tap(let tapTarget, let duration):
            let (x, y, note) = try await resolve(tapTarget, target: target)
            await recordGesture(.tap(
                deviceId: udid, x: x, y: y, durationMs: duration.map { $0 * 1000 },
                reference: target.screenPoints ?? CGSize(width: 0, height: 0)
            ))
            try await backend.tap(udid: udid, x: x, y: y, duration: duration)
            let verb = duration == nil ? "Tapped" : "Long-pressed"
            return "\(verb) (\(AccessibilitySummary.format(x)), \(AccessibilitySummary.format(y)))\(note)"

        case .swipe(let fromX, let fromY, let toX, let toY, let duration):
            await recordGesture(.swipe(
                deviceId: udid, fromX: fromX, fromY: fromY, toX: toX, toY: toY, durationMs: duration * 1000,
                reference: target.screenPoints ?? CGSize(width: 0, height: 0)
            ))
            try await backend.swipe(udid: udid, fromX: fromX, fromY: fromY, toX: toX, toY: toY, duration: duration)
            return "Swiped (\(Int(fromX)), \(Int(fromY))) to (\(Int(toX)), \(Int(toY)))"

        case .typeText(let text):
            try await backend.typeText(udid: udid, text: text)
            return "Typed \(text.count) character(s)"

        case .pressButton(let button):
            try await backend.pressButton(udid: udid, button: button)
            return "Pressed \(button.rawValue)"

        case .pressKey(let keycode, let name):
            try await backend.pressKey(udid: udid, keycode: keycode)
            return "Pressed \(name)"

        case .launchApp(let bundleId, let relaunch):
            let output = try await backend.launchApp(udid: udid, bundleId: bundleId, relaunch: relaunch)
            let pid = output.split(separator: ":").last.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
            return "Launched \(bundleId)" + (pid.isEmpty ? "" : " (pid \(pid))")

        case .terminateApp(let bundleId):
            try await backend.terminateApp(udid: udid, bundleId: bundleId)
            return "Terminated \(bundleId)"

        case .wait(let seconds):
            try await sleep(seconds)
            return "Waited \(seconds) s"
        }
    }

    private func resolve(_ tapTarget: DeviceTapTarget, target: DeviceTarget) async throws -> (Double, Double, String) {
        if case .point(let x, let y) = tapTarget { return (x, y, "") }
        let elements = try AccessibilityElement.parseList(try await backend.describeAll(udid: target.udid))
        guard let match = AccessibilitySummary.findTarget(tapTarget, in: elements, fallbackScreen: target.screenPoints) else {
            let what: String
            switch tapTarget {
            case .label(let label): what = "label \"\(label)\""
            case .identifier(let id): what = "identifier \"\(id)\""
            case .point: what = "point"
            }
            throw DeviceStep.ParseError(message: "No element with \(what) on screen. Call device_describe_screen to see the elements.")
        }
        let c = match.element.center
        var note = " on \(AccessibilitySummary.line(for: match.element))"
        if match.matchCount > 1 { note += " (first of \(match.matchCount) matches)" }
        return (Double(c.x), Double(c.y), note)
    }

    // MARK: - Describe

    private func describe(target: DeviceTarget, arguments: [String: Any]) async throws -> String {
        let elements = try AccessibilityElement.parseList(try await backend.describeAll(udid: target.udid))
        return AccessibilitySummary.render(
            elements,
            fallbackScreen: target.screenPoints,
            query: arguments["query"] as? String,
            interactiveOnly: arguments["interactiveOnly"] as? Bool ?? false
        )
    }

    // MARK: - Batch

    private func runBatch(arguments: [String: Any], target: DeviceTarget) async throws -> [String: Any] {
        guard let rawActions = arguments["actions"] as? [Any], !rawActions.isEmpty else {
            return error("actions must be a non-empty array")
        }
        guard rawActions.count <= DeviceBatchLimits.maxSteps else {
            return error("At most \(DeviceBatchLimits.maxSteps) actions per call; split the batch.")
        }
        var steps: [DeviceStep] = []
        for (index, raw) in rawActions.enumerated() {
            guard let object = raw as? [String: Any], let action = object["action"] as? String else {
                return error("Action \(index + 1): each action is an object with an `action` field")
            }
            do {
                steps.append(try DeviceStep.parse(action: action, object))
            } catch {
                return self.error("Action \(index + 1): \(error.localizedDescription). No actions were run.")
            }
        }
        let expected = steps.map(\.expectedSeconds).reduce(0, +)
        guard expected <= DeviceBatchLimits.maxExpectedSeconds else {
            return error("The actions wait or gesture for \(Int(expected)) s in total; the limit is \(Int(DeviceBatchLimits.maxExpectedSeconds)) s per call. Split the batch. No actions were run.")
        }

        let start = now()
        var lines: [String] = []
        for (index, step) in steps.enumerated() {
            if now().timeIntervalSince(start) > DeviceBatchLimits.deadlineSeconds {
                lines.append("Stopped before action \(index + 1): the call ran longer than \(Int(DeviceBatchLimits.deadlineSeconds)) s.")
                return error(lines.joined(separator: "\n"))
            }
            do {
                lines.append("\(index + 1). \(try await perform(step, target: target))")
            } catch {
                lines.append("\(index + 1). \(step.name) failed: \(error.localizedDescription)")
                lines.append(index == 0 ? "No actions completed." : "Actions 1-\(index) completed; the rest were not run.")
                return self.error(lines.joined(separator: "\n"))
            }
        }

        if arguments["describeAfter"] as? Bool == true {
            try? await sleep(0.5)
            do {
                lines.append("")
                lines.append(try await describe(target: target, arguments: [:]))
            } catch {
                lines.append("Describing the screen afterwards failed: \(error.localizedDescription)")
            }
        }
        return text(lines.joined(separator: "\n"))
    }

    // MARK: - Screenshot

    /// Saves a PNG of the simulator screen and returns its path plus a copy
    /// scaled to about one pixel per point, small enough for an agent to view.
    private func screenshot(target: DeviceTarget) async throws -> [String: Any] {
        let stamp = Int(now().timeIntervalSince1970 * 1000)
        let path = screenshotDirectory.appendingPathComponent("blitz-device-screenshot-\(stamp).png").path
        try await backend.screenshot(udid: target.udid, to: path)
        var content: [[String: Any]] = [["type": "text", "text": path]]
        if let png = Self.scaledPNG(atPath: path, divisor: 3) {
            content.append(["type": "image", "data": png.base64EncodedString(), "mimeType": "image/png"])
        }
        return ["content": content]
    }

    static func scaledPNG(atPath path: String, divisor: Int) -> Data? {
        guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: max(max(width, height) / max(divisor, 1), 1),
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
    }

    // MARK: - Results

    private func text(_ string: String) -> [String: Any] {
        ["content": [["type": "text", "text": string]]]
    }

    private func error(_ message: String) -> [String: Any] {
        ["content": [["type": "text", "text": message]], "isError": true]
    }
}
