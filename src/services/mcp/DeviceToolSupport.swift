import CoreGraphics
import Foundation

// Pure parts of the MCP `device_*` tools: argument parsing, the accessibility
// summary, and the app list parser. No processes, no app state.

/// Hardware buttons the device tools can press (idb `ui button`).
enum DeviceButton: String, CaseIterable, Sendable {
    case home, lock, sideButton = "side_button", siri, applePay = "apple_pay"

    var idbButton: DeviceAction.ButtonType {
        switch self {
        case .home: return .home
        case .lock: return .lock
        case .sideButton: return .sideButton
        case .siri: return .siri
        case .applePay: return .applePay
        }
    }
}

/// Named keys for `device_press_key`, as HID keyboard usage codes.
enum DeviceKey {
    static let named: [String: Int] = [
        "return": 40, "escape": 41, "delete": 42, "tab": 43, "space": 44,
        "forward_delete": 76, "right": 79, "left": 80, "down": 81, "up": 82,
    ]
    static var names: [String] { named.keys.sorted() }
}

/// How `device_tap` picks its point.
enum DeviceTapTarget: Equatable, Sendable {
    case point(x: Double, y: Double)
    case label(String)
    case identifier(String)
}

/// One action of a device tool, parsed and validated.
enum DeviceStep: Equatable, Sendable {
    case tap(DeviceTapTarget, duration: Double?)
    case swipe(fromX: Double, fromY: Double, toX: Double, toY: Double, duration: Double)
    case typeText(String)
    case pressButton(DeviceButton)
    case pressKey(keycode: Int, name: String)
    case launchApp(bundleId: String, relaunch: Bool)
    case terminateApp(bundleId: String)
    case wait(seconds: Double)

    /// Action names accepted in `device_run_actions`.
    static let actionNames = [
        "tap", "swipe", "type_text", "press_button", "press_key", "launch_app", "terminate_app", "wait",
    ]

    static let defaultSwipeDuration = 0.3
    static let maxGestureDuration = 10.0
    static let maxWaitSeconds = 30.0

    var name: String {
        switch self {
        case .tap(_, let duration): return duration == nil ? "tap" : "long press"
        case .swipe: return "swipe"
        case .typeText: return "type_text"
        case .pressButton: return "press_button"
        case .pressKey: return "press_key"
        case .launchApp: return "launch_app"
        case .terminateApp: return "terminate_app"
        case .wait: return "wait"
        }
    }

    /// Seconds the step itself takes on the device (gesture length, typing, waiting).
    var expectedSeconds: Double {
        switch self {
        case .tap(_, let duration): return duration ?? 0
        case .swipe(_, _, _, _, let duration): return duration
        case .typeText(let text): return Double(text.count) * IDBTextInput.secondsPerCharacter
        case .wait(let seconds): return seconds
        case .pressButton, .pressKey, .launchApp, .terminateApp: return 0
        }
    }

    struct ParseError: Error, LocalizedError, Equatable {
        let message: String
        var errorDescription: String? { message }
    }

    /// Parses one action from tool arguments. `action` is one of `actionNames`.
    static func parse(action: String, _ args: [String: Any]) throws -> DeviceStep {
        switch action {
        case "tap":
            let duration = try optionalNumber(args, "duration", in: 0.05...maxGestureDuration)
            let label = nonEmptyString(args["label"])
            let identifier = nonEmptyString(args["identifier"])
            let hasPoint = args["x"] != nil || args["y"] != nil
            let targets = [hasPoint, label != nil, identifier != nil].filter { $0 }.count
            guard targets == 1 else {
                throw ParseError(message: "tap: give exactly one of x and y, label, or identifier")
            }
            if let label { return .tap(.label(label), duration: duration) }
            if let identifier { return .tap(.identifier(identifier), duration: duration) }
            return .tap(.point(x: try coordinate(args, "x"), y: try coordinate(args, "y")), duration: duration)

        case "swipe":
            return .swipe(
                fromX: try coordinate(args, "fromX"), fromY: try coordinate(args, "fromY"),
                toX: try coordinate(args, "toX"), toY: try coordinate(args, "toY"),
                duration: try optionalNumber(args, "duration", in: 0.05...maxGestureDuration) ?? defaultSwipeDuration
            )

        case "type_text":
            guard let text = args["text"] as? String, !text.isEmpty else {
                throw ParseError(message: "type_text: text is required")
            }
            do {
                _ = try IDBTextInput.commands(for: text)
            } catch {
                throw ParseError(message: "type_text: \(error.localizedDescription)")
            }
            return .typeText(text)

        case "press_button":
            guard let raw = args["button"] as? String,
                  let button = DeviceButton(rawValue: raw.lowercased()) else {
                let names = DeviceButton.allCases.map(\.rawValue).joined(separator: ", ")
                throw ParseError(message: "press_button: button must be one of \(names)")
            }
            return .pressButton(button)

        case "press_key":
            if let raw = args["key"] as? String, let code = DeviceKey.named[raw.lowercased()] {
                return .pressKey(keycode: code, name: raw.lowercased())
            }
            if let code = number(args["keycode"]), code >= 0, code <= 255, code == code.rounded() {
                return .pressKey(keycode: Int(code), name: "keycode \(Int(code))")
            }
            throw ParseError(message: "press_key: key must be one of \(DeviceKey.names.joined(separator: ", ")), or give keycode (HID usage code)")

        case "launch_app":
            return .launchApp(bundleId: try bundleId(args), relaunch: args["relaunch"] as? Bool ?? false)

        case "terminate_app":
            return .terminateApp(bundleId: try bundleId(args))

        case "wait":
            guard let seconds = try optionalNumber(args, "seconds", in: 0...maxWaitSeconds) else {
                throw ParseError(message: "wait: seconds is required")
            }
            return .wait(seconds: seconds)

        default:
            throw ParseError(message: "unknown action '\(action)'; use one of \(actionNames.joined(separator: ", "))")
        }
    }

    // MARK: Argument helpers

    static func number(_ value: Any?) -> Double? {
        switch value {
        case let number as NSNumber where !(number === kCFBooleanTrue || number === kCFBooleanFalse):
            return number.doubleValue
        case let string as String:
            return Double(string.trimmingCharacters(in: .whitespaces))
        default:
            return nil
        }
    }

    private static func coordinate(_ args: [String: Any], _ key: String) throws -> Double {
        guard let value = number(args[key]), value.isFinite, value >= 0, value <= 10_000 else {
            throw ParseError(message: "\(key) must be a number of points, 0 or more")
        }
        return value
    }

    private static func optionalNumber(_ args: [String: Any], _ key: String, in range: ClosedRange<Double>) throws -> Double? {
        guard args[key] != nil, !(args[key] is NSNull) else { return nil }
        guard let value = number(args[key]), range.contains(value) else {
            throw ParseError(message: "\(key) must be a number from \(range.lowerBound) to \(range.upperBound)")
        }
        return value
    }

    private static func bundleId(_ args: [String: Any]) throws -> String {
        guard let id = nonEmptyString(args["bundleId"]),
              id.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" || $0 == "_" }) else {
            throw ParseError(message: "bundleId is required (for example com.apple.Preferences)")
        }
        return id
    }

    private static func nonEmptyString(_ value: Any?) -> String? {
        guard let string = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !string.isEmpty else { return nil }
        return string
    }
}

/// Limits for `device_run_actions`. The stdio helper gives up on a request after
/// `BlitzMCPTimeouts.defaultResponse` (300 s); a batch must finish well before that.
enum DeviceBatchLimits {
    static let maxSteps = 50
    /// Sum of waits, gesture durations and typing time a batch may ask for.
    static let maxExpectedSeconds = 60.0
    /// Wall-clock limit; no new step starts after it.
    static let deadlineSeconds = 180.0
}

/// One element of the accessibility tree, as reported by `idb ui describe-all`.
struct AccessibilityElement: Equatable, Sendable {
    var type: String
    var label: String?
    var value: String?
    var identifier: String?
    var frame: CGRect
    var enabled: Bool

    var center: CGPoint { CGPoint(x: frame.midX, y: frame.midY) }

    static let interactiveTypes: Set<String> = [
        "Button", "Link", "TextField", "SecureTextField", "TextView", "SearchField",
        "Switch", "Toggle", "Slider", "Stepper", "Picker", "PickerWheel", "SegmentedControl",
        "Cell", "Icon", "Tab", "TabBar", "MenuItem", "MenuBarItem", "Key", "CheckBox",
        "RadioButton", "PopUpButton", "ComboBox", "Incrementor",
    ]

    var isInteractive: Bool { Self.interactiveTypes.contains(type) }

    /// Parses `idb ui describe-all` output: a JSON array of element objects.
    /// Text before the array (idb warnings) is ignored.
    static func parseList(_ output: String) throws -> [AccessibilityElement] {
        guard let start = output.firstIndex(of: "["),
              let data = String(output[start...]).data(using: .utf8),
              let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw DeviceStep.ParseError(message: "could not read the accessibility tree from idb")
        }
        return array.compactMap(AccessibilityElement.init(json:))
    }

    init(type: String, label: String?, value: String?, identifier: String?, frame: CGRect, enabled: Bool = true) {
        self.type = type
        self.label = label
        self.value = value
        self.identifier = identifier
        self.frame = frame
        self.enabled = enabled
    }

    init?(json: [String: Any]) {
        guard let frame = Self.frame(from: json) else { return nil }
        self.frame = frame
        type = (json["type"] as? String) ?? (json["role"] as? String).map { $0.replacingOccurrences(of: "AX", with: "") } ?? "Other"
        label = Self.text(json["AXLabel"]) ?? Self.text(json["title"])
        value = Self.text(json["AXValue"])
        identifier = Self.text(json["AXUniqueId"])
        enabled = json["enabled"] as? Bool ?? true
    }

    private static func text(_ value: Any?) -> String? {
        guard let string = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !string.isEmpty else { return nil }
        return string
    }

    private static func frame(from json: [String: Any]) -> CGRect? {
        if let f = json["frame"] as? [String: Any],
           let x = DeviceStep.number(f["x"]), let y = DeviceStep.number(f["y"]),
           let w = DeviceStep.number(f["width"]), let h = DeviceStep.number(f["height"]) {
            return CGRect(x: x, y: y, width: w, height: h)
        }
        // "{{x, y}, {w, h}}"
        if let axFrame = json["AXFrame"] as? String {
            let numbers = axFrame
                .split(whereSeparator: { !"0123456789.-".contains($0) })
                .compactMap { Double($0) }
            if numbers.count == 4 {
                return CGRect(x: numbers[0], y: numbers[1], width: numbers[2], height: numbers[3])
            }
        }
        return nil
    }
}

/// Turns the raw accessibility list into the short text `device_describe_screen` returns.
///
/// Filtering follows the summary the `@blitzdev/iphone-mcp` package gave agents
/// (MIT, blitzdotdev/iPhone-mcp): drop unlabeled containers, drop elements
/// whose centre is off screen, drop duplicates.
enum AccessibilitySummary {
    static let maxElements = 200

    /// The `Application` element's frame size: the screen in points, as iOS reports it.
    static func applicationFrameSize(of elements: [AccessibilityElement]) -> CGSize? {
        guard let app = elements.first(where: { $0.type == "Application" }), app.frame.width > 0, app.frame.height > 0 else {
            return nil
        }
        return app.frame.size
    }

    /// Screen size in points: the `Application` element's frame, else the fallback, else the extent of all elements.
    static func screenSize(of elements: [AccessibilityElement], fallback: CGSize?) -> CGSize {
        if let size = applicationFrameSize(of: elements) { return size }
        if let fallback { return fallback }
        let maxX = elements.map(\.frame.maxX).max() ?? 0
        let maxY = elements.map(\.frame.maxY).max() ?? 0
        return CGSize(width: maxX, height: maxY)
    }

    static func visibleElements(_ elements: [AccessibilityElement], screen: CGSize) -> [AccessibilityElement] {
        var seen = Set<String>()
        return elements.filter { element in
            if element.type == "Application" { return false }
            // A container with nothing to read or tap by: `Other`, `Group`, …
            if !element.isInteractive, element.label == nil, element.identifier == nil, element.value == nil { return false }
            let c = element.center
            guard c.x >= 0, c.y >= 0, c.x <= screen.width, c.y <= screen.height else { return false }
            let key = "\(element.type)|\(element.label ?? "")|\(element.identifier ?? "")|\(element.frame)"
            return seen.insert(key).inserted
        }
    }

    static func matches(_ element: AccessibilityElement, query: String) -> Bool {
        [element.label, element.value, element.identifier].contains { field in
            field?.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
    }

    /// The element idb reports at a point (`describe-point --json`: one object),
    /// and whether it belongs to the status bar.
    static func parseHit(_ output: String) -> (element: AccessibilityElement, isStatusBar: Bool)? {
        guard let start = output.firstIndex(of: "{"),
              let data = String(output[start...]).data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let element = AccessibilityElement(json: json) else { return nil }
        let traits = json["traits"] as? [String] ?? []
        return (element, traits.contains("StatusBarElement"))
    }

    /// Whether `hit`, the element at `element`'s centre, shows that `element`
    /// is covered there (scrolled under a header, a toolbar, the status bar).
    /// Not covered: the hit is the element itself; a part of a non-interactive
    /// container (a toolbar's field); or a row that merges it (its frame holds
    /// the element and its label includes the element's).
    static func isCovered(_ element: AccessibilityElement, hit: AccessibilityElement, hitIsStatusBar: Bool) -> Bool {
        func close(_ a: CGRect, _ b: CGRect) -> Bool {
            abs(a.minX - b.minX) <= 1.5 && abs(a.minY - b.minY) <= 1.5 && abs(a.maxX - b.maxX) <= 1.5 && abs(a.maxY - b.maxY) <= 1.5
        }
        if hit.type == element.type, hit.label == element.label, close(hit.frame, element.frame) { return false }
        if hitIsStatusBar { return true }
        let slack: CGFloat = 1.5
        if !element.isInteractive, element.frame.insetBy(dx: -slack, dy: -slack).contains(hit.frame) { return false }
        if hit.frame.insetBy(dx: -slack, dy: -slack).contains(element.frame),
           let label = element.label, hit.label?.localizedCaseInsensitiveContains(label) == true { return false }
        return true
    }

    static func render(
        _ elements: [AccessibilityElement],
        covered: [AccessibilityElement] = [],
        fallbackScreen: CGSize? = nil,
        query: String? = nil,
        interactiveOnly: Bool = false
    ) -> String {
        let screen = screenSize(of: elements, fallback: fallbackScreen)
        var shown = visibleElements(elements, screen: screen).filter { !covered.contains($0) }
        if interactiveOnly { shown = shown.filter(\.isInteractive) }
        var notes: [String] = []
        if !covered.isEmpty {
            let names = covered.prefix(8).map { "\($0.type) \"\(truncate($0.label ?? $0.identifier ?? "", limit: 30))\"" }
            notes.append("Left out, \(covered.count) element(s) under a header, toolbar or the status bar, or above a sheet (a tap would not reach them; scroll to bring them clear): "
                + names.joined(separator: ", ") + (covered.count > 8 ? ", …" : "") + ".")
        }
        if let query, !query.isEmpty {
            let hits = shown.filter { matches($0, query: query) }
            if hits.isEmpty {
                let offScreen = elements.filter { $0.type != "Application" && matches($0, query: query) }
                notes.append(offScreen.isEmpty
                    ? "No element matches \"\(query)\". Showing every element instead."
                    : "No on-screen element matches \"\(query)\"; \(offScreen.count) off-screen element(s) do. Scroll to bring them into view.")
            } else {
                shown = hits
            }
        }

        var lines = [
            "Screen \(format(screen.width))x\(format(screen.height)) points. Coordinates are iOS points from the top-left corner of the screen, the space device_tap and device_swipe take. Tap the centre `at (x, y)`.",
        ]
        lines += notes
        if shown.isEmpty {
            // idb answers with one empty `Application` when the simulator's accessibility service is down.
            lines.append(elements.contains { $0.type != "Application" }
                ? "No elements on screen. If an app is starting, wait and describe again."
                : "The simulator's accessibility service returned no elements. If an app is starting, wait and describe again. "
                    + "If device_screenshot shows a screen with content, the service is not answering on this boot: "
                    + "shut the simulator down and boot it again (xcrun simctl shutdown <udid>, then xcrun simctl boot <udid>).")
        }
        for element in shown.prefix(maxElements) {
            lines.append(line(for: element))
        }
        if shown.count > maxElements {
            lines.append("… \(shown.count - maxElements) more. Pass query to narrow the list.")
        }
        return lines.joined(separator: "\n")
    }

    static func line(for element: AccessibilityElement) -> String {
        var parts = [element.type]
        if let label = element.label { parts.append("\"\(truncate(label))\"") }
        if let value = element.value, value != element.label { parts.append("value=\"\(truncate(value))\"") }
        if let id = element.identifier, id != element.label { parts.append("id=\(truncate(id))") }
        let f = element.frame
        parts.append("at (\(format(element.center.x)), \(format(element.center.y)))")
        parts.append("frame \(format(f.minX)),\(format(f.minY)) \(format(f.width))x\(format(f.height))")
        if !element.enabled { parts.append("disabled") }
        return parts.joined(separator: " ")
    }

    /// Result of looking up a `device_tap` label or identifier.
    enum TargetLookup: Equatable {
        /// The on-screen matches, the one to prefer first, and how many
        /// elements matched in total.
        case found([AccessibilityElement], matchCount: Int)
        /// Elements match, but none has its centre on screen.
        case offScreen(matchCount: Int)
        case notFound
    }

    /// The element `device_tap` should hit for a label or identifier: exact,
    /// case-insensitive match among elements whose centre is on screen,
    /// interactive ones before others. Off-screen matches are never tapped.
    static func findTarget(_ target: DeviceTapTarget, in elements: [AccessibilityElement], fallbackScreen: CGSize?) -> TargetLookup {
        let candidates: [AccessibilityElement]
        switch target {
        case .point: return .notFound
        case .label(let label):
            candidates = elements.filter { $0.type != "Application" && $0.label?.caseInsensitiveCompare(label) == .orderedSame }
        case .identifier(let id):
            candidates = elements.filter { $0.type != "Application" && $0.identifier == id }
        }
        guard !candidates.isEmpty else { return .notFound }
        let screen = screenSize(of: elements, fallback: fallbackScreen)
        let onScreen = candidates.filter {
            let c = $0.center
            return c.x >= 0 && c.y >= 0 && c.x <= screen.width && c.y <= screen.height
        }
        guard !onScreen.isEmpty else { return .offScreen(matchCount: candidates.count) }
        return .found(onScreen.filter(\.isInteractive) + onScreen.filter { !$0.isInteractive }, matchCount: candidates.count)
    }

    private static func truncate(_ text: String, limit: Int = 80) -> String {
        let oneLine = text.replacingOccurrences(of: "\n", with: " ")
        return oneLine.count > limit ? String(oneLine.prefix(limit)) + "…" : oneLine
    }

    static func format(_ value: CGFloat) -> String {
        value == value.rounded() ? String(Int(value)) : String(format: "%.1f", Double(value))
    }
}

/// An installed app, from `simctl listapps`.
struct InstalledApp: Equatable, Sendable {
    let bundleId: String
    let name: String
    let isSystem: Bool

    /// Parses `simctl listapps` output (an OpenStep property list keyed by bundle id).
    static func parseList(_ output: String) throws -> [InstalledApp] {
        guard let data = output.data(using: .utf8),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw DeviceStep.ParseError(message: "could not read the app list from simctl")
        }
        return plist.compactMap { bundleId, value -> InstalledApp? in
            guard let info = value as? [String: Any] else { return nil }
            let name = (info["CFBundleDisplayName"] as? String) ?? (info["CFBundleName"] as? String) ?? bundleId
            return InstalledApp(bundleId: bundleId, name: name, isSystem: (info["ApplicationType"] as? String) == "System")
        }
        .sorted { ($0.isSystem ? 1 : 0, $0.name.lowercased()) < ($1.isSystem ? 1 : 0, $1.name.lowercased()) }
    }

    static func render(_ apps: [InstalledApp]) -> String {
        let user = apps.filter { !$0.isSystem }
        let system = apps.filter(\.isSystem)
        var lines = ["User apps (\(user.count)):"]
        lines += user.map { "  \($0.name) — \($0.bundleId)" }
        lines.append("System apps (\(system.count)):")
        lines += system.map { "  \($0.name) — \($0.bundleId)" }
        return lines.joined(separator: "\n")
    }
}
