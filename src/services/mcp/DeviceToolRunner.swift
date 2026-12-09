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
    /// idb's JSON for the element at a point, the one a tap there reaches.
    func describePoint(udid: String, x: Double, y: Double) async throws -> String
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
        try await interaction.execute(.describeAll, udid: udid) ?? ""
    }

    func describePoint(udid: String, x: Double, y: Double) async throws -> String {
        try await interaction.describePoint(udid: udid, x: x, y: y)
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

/// The device the tools act on: its udid, its name in the simulator list, and
/// its screen size in points when Blitz knows the exact model (used to place
/// overlay gestures and as a fallback screen size).
struct DeviceTarget: Sendable, Equatable {
    let udid: String
    let screenPoints: CGSize?
    let name: String?

    init(udid: String, screenPoints: CGSize?, name: String? = nil) {
        self.udid = udid
        self.screenPoints = screenPoints
        self.name = name
    }

    /// One line naming the device, added to every device tool result.
    var resultLine: String {
        "Device: \(name ?? "simulator not in Blitz's list") (\(udid))"
    }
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

    /// idb cannot tell whether a field has focus; text typed without one is lost.
    static let typingFocusNote = "Typing goes to the focused field: after tapping a field, wait until the keyboard is up (about 1.5 s, a wait action in device_run_actions) and verify with device_describe_screen (or describeAfter in device_run_actions)."

    /// Longest text one `device_type_text` call types (idb takes about 0.1 s per character).
    static let maxTypedCharacters = Int(DeviceBatchLimits.maxExpectedSeconds / IDBTextInput.secondsPerCharacter)

    func run(tool name: String, arguments: [String: Any], target: DeviceTarget) async -> [String: Any] {
        Self.naming(target, in: await runTool(name, arguments: arguments, target: target))
    }

    /// Appends the device line to the result's first text item.
    static func naming(_ target: DeviceTarget, in result: [String: Any]) -> [String: Any] {
        var result = result
        var content = result["content"] as? [[String: Any]] ?? []
        if let index = content.firstIndex(where: { $0["type"] as? String == "text" }),
           let text = content[index]["text"] as? String {
            content[index]["text"] = text + "\n" + target.resultLine
        } else {
            content.insert(["type": "text", "text": target.resultLine], at: 0)
        }
        result["content"] = content
        return result
    }

    private func runTool(_ name: String, arguments: [String: Any], target: DeviceTarget) async -> [String: Any] {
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
                // Same limit as a batch: the stdio helper gives up on a call after 300 s.
                guard step.expectedSeconds <= DeviceBatchLimits.maxExpectedSeconds else {
                    return error("The \(step.name) action takes about \(Int(step.expectedSeconds)) s; the limit is \(Int(DeviceBatchLimits.maxExpectedSeconds)) s per call. Type at most \(Self.maxTypedCharacters) characters per call. Nothing was typed.")
                }
                let done = try await perform(step, target: target)
                if case .typeText = step {
                    return text(done + ". " + Self.typingFocusNote)
                }
                return text(done)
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
            let (rawX, rawY, note) = try await resolve(tapTarget, target: target)
            // idb takes whole points; report what is sent.
            let (x, y) = (IDBClient.wholePoint(rawX), IDBClient.wholePoint(rawY))
            await recordGesture(.tap(
                deviceId: udid, x: x, y: y, durationMs: duration.map { $0 * 1000 },
                reference: target.screenPoints ?? CGSize(width: 0, height: 0)
            ))
            try await backend.tap(udid: udid, x: x, y: y, duration: duration)
            let verb = duration == nil ? "Tapped" : "Long-pressed"
            return "\(verb) (\(Int(x)), \(Int(y)))\(note)"

        case .swipe(let rawFromX, let rawFromY, let rawToX, let rawToY, let duration):
            let (fromX, fromY) = (IDBClient.wholePoint(rawFromX), IDBClient.wholePoint(rawFromY))
            let (toX, toY) = (IDBClient.wholePoint(rawToX), IDBClient.wholePoint(rawToY))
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
            do {
                try await backend.terminateApp(udid: udid, bundleId: bundleId)
            } catch where SimctlClient.isNothingToTerminate(error) {
                // simctl gives the same answer for "not running" and "not installed".
                if let apps = try? InstalledApp.parseList(try await backend.listApps(udid: udid)),
                   !apps.contains(where: { $0.bundleId == bundleId }) {
                    throw DeviceStep.ParseError(message: "\(bundleId) is not installed on this simulator. Call device_list_apps for the installed apps.")
                }
                return "\(bundleId) was not running"
            }
            return "Terminated \(bundleId)"

        case .wait(let seconds):
            try await sleep(seconds)
            return "Waited \(seconds) s"
        }
    }

    private func resolve(_ tapTarget: DeviceTapTarget, target: DeviceTarget) async throws -> (Double, Double, String) {
        if case .point(let x, let y) = tapTarget { return (x, y, "") }
        let elements = try AccessibilityElement.parseList(try await describeAll(udid: target.udid))
        let what: String
        switch tapTarget {
        case .label(let label): what = "label \"\(label)\""
        case .identifier(let id): what = "identifier \"\(id)\""
        case .point: what = "point"
        }
        switch AccessibilitySummary.findTarget(tapTarget, in: elements, fallbackScreen: target.screenPoints) {
        case .notFound:
            throw DeviceStep.ParseError(message: "No element with \(what) on screen. Call device_describe_screen to see the elements.")
        case .offScreen(let count):
            throw DeviceStep.ParseError(message: "The element with \(what) is off screen (\(count) match(es), none visible); scroll it into view with device_swipe first. Nothing was tapped.")
        case .found(let matches, let matchCount):
            // The first match a tap would reach: one under a header must not
            // stop a visible one further down from being tapped.
            let candidates = Array(matches.prefix(Self.tapCandidateLimit))
            let covered = await coveredElements(among: candidates, udid: target.udid)
            guard let element = candidates.first(where: { candidate in !covered.contains { $0.element == candidate } }) else {
                let cover = covered[0]
                let all = candidates.count > 1 ? "Each of the \(candidates.count) on-screen elements" : "The element"
                // A hit in the status bar returns whichever of its items is nearest, so naming it would mislead.
                let under: String
                switch cover.by {
                case .statusBar: under = "under the status bar"
                case .nothing: under = "outside the part of the screen that takes taps (nothing answers at its centre)"
                case .element(let by): under = "under another element at its centre (\(AccessibilitySummary.line(for: by)))"
                }
                throw DeviceStep.ParseError(message: "\(all) with \(what) is \(under), so a tap would not reach it; scroll it clear with device_swipe first. Nothing was tapped.")
            }
            let c = element.center
            var note = " on \(AccessibilitySummary.line(for: element))"
            if element != candidates[0] { note += " (the first match a tap can reach, of \(matchCount))" }
            else if matchCount > 1 { note += " (first of \(matchCount) matches)" }
            if !element.enabled { note += " (disabled: the tap may have had no effect)" }
            return (Double(c.x), Double(c.y), note)
        }
    }

    /// Most on-screen matches a label or identifier tap hit-tests.
    static let tapCandidateLimit = 5

    // MARK: - Describe

    /// Seconds to wait before asking the accessibility service a second time.
    static let describeRetryPause = 1.0

    /// `describeAll`, asked a second time after a short pause when it fails: the
    /// simulator's accessibility service sometimes answers late ("did not answer
    /// within 5.0s"). A command Blitz stopped at its own timeout is not repeated.
    private func describeAll(udid: String) async throws -> String {
        do {
            return try await backend.describeAll(udid: udid)
        } catch where !(error is ProcessRunner.TimeoutError) {
            try await sleep(Self.describeRetryPause)
            return try await backend.describeAll(udid: udid)
        }
    }

    /// Seconds one describe or label tap may spend on hit tests (about 20 ms
    /// each, one at a time through the idb shell). Elements not reached by then
    /// are treated as not covered, so a slow accessibility service costs this
    /// much and no more.
    static let hitTestBudget: Double = 6

    struct CoveredElement: Equatable {
        let element: AccessibilityElement
        let by: Cover
    }

    enum Cover: Equatable {
        case element(AccessibilityElement)
        case statusBar
        /// idb found no accessibility element at the point: content above a
        /// sheet's top edge, for example.
        case nothing
    }

    /// idb's answer when no element is at a point. Other failures (a timeout,
    /// a dead shell) say nothing about the element.
    static func isNoElementAnswer(_ error: Error) -> Bool {
        "\(error) \(error.localizedDescription)".contains("No accessibility element at")
    }

    /// The elements of `candidates` that something else covers at their centre.
    /// The accessibility list also holds content scrolled under a header, a
    /// toolbar or the status bar, with frames inside the screen; only a hit
    /// test at the centre tells. A hit test that fails counts as not covered,
    /// except idb's "No accessibility element at" answer: nothing takes a tap there.
    private func coveredElements(among candidates: [AccessibilityElement], udid: String) async -> [CoveredElement] {
        let deadline = ContinuousClock.now + .seconds(Self.hitTestBudget)
        var covered: [CoveredElement] = []
        for element in candidates {
            if ContinuousClock.now >= deadline { break }
            let c = element.center
            let output: String
            do {
                output = try await backend.describePoint(udid: udid, x: Double(c.x), y: Double(c.y))
            } catch {
                if Self.isNoElementAnswer(error) { covered.append(CoveredElement(element: element, by: .nothing)) }
                continue
            }
            guard let hit = AccessibilitySummary.parseHit(output),
                  AccessibilitySummary.isCovered(element, hit: hit.element, hitIsStatusBar: hit.isStatusBar) else {
                continue
            }
            covered.append(CoveredElement(element: element, by: hit.isStatusBar ? .statusBar : .element(hit.element)))
        }
        return covered
    }

    private func describe(target: DeviceTarget, arguments: [String: Any]) async throws -> String {
        let elements = try AccessibilityElement.parseList(try await describeAll(udid: target.udid))
        let screen = AccessibilitySummary.screenSize(of: elements, fallback: target.screenPoints)
        let covered = await coveredElements(among: AccessibilitySummary.visibleElements(elements, screen: screen), udid: target.udid)
        return AccessibilitySummary.render(
            elements,
            covered: covered.map(\.element),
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
            try? await sleep(Self.settleSeconds(after: steps.last))
            do {
                lines.append("")
                lines.append(try await describe(target: target, arguments: [:]))
            } catch {
                lines.append("Describing the screen afterwards failed: \(error.localizedDescription)")
            }
        }
        return text(lines.joined(separator: "\n"))
    }

    /// Pause before `describeAfter`. A hardware button (lock, home) starts a
    /// longer transition, during which the tree still shows the old screen.
    static func settleSeconds(after step: DeviceStep?) -> Double {
        if case .pressButton = step { return 1.5 }
        return 0.5
    }

    // MARK: - Screenshot

    /// Folder for device screenshots; files older than a day are removed when
    /// the next screenshot is taken. The file stays after the call because its
    /// path is the result agents pass on (App Store and review screenshots).
    static let screenshotFolderName = "blitz-device-screenshots"
    static let screenshotMaxAge: TimeInterval = 24 * 60 * 60

    /// Saves a PNG of the simulator screen and returns its path plus the image:
    /// scaled to one pixel per point when the screen size in points is known
    /// (the accessibility tree's `Application` frame, else an exactly known
    /// model), otherwise at full size with a note that pixels are not points.
    private func screenshot(target: DeviceTarget) async throws -> [String: Any] {
        let folder = screenshotDirectory.appendingPathComponent(Self.screenshotFolderName, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        Self.removeOldScreenshots(in: folder, now: now())
        let stamp = Int(now().timeIntervalSince1970 * 1000)
        let path = folder.appendingPathComponent("screenshot-\(stamp).png").path
        try await backend.screenshot(udid: target.udid, to: path)

        let treeSize = (try? await backend.describeAll(udid: target.udid))
            .flatMap { try? AccessibilityElement.parseList($0) }
            .flatMap { AccessibilitySummary.applicationFrameSize(of: $0) }
        let points = treeSize ?? target.screenPoints
        guard let image = Self.scaledScreenshot(atPath: path, screenPoints: points) else {
            return ["content": [["type": "text", "text": "\(path)\nThe image could not be read; open the file instead."]]]
        }
        let size = "\(image.width)x\(image.height) pixels"
        let note = image.onePixelPerPoint
            ? "Image: \(size), one pixel per iOS point; a pixel position is the point device_tap takes."
            : "Image: \(size), full resolution. The screen size in points is unknown, so pixel positions are not tap points; use device_describe_screen for coordinates."
        return ["content": [
            ["type": "text", "text": "\(path)\n\(note)"],
            ["type": "image", "data": image.png.base64EncodedString(), "mimeType": "image/png"],
        ]]
    }

    /// Deletes screenshots in `folder` (only this tool's `screenshot-*.png`) older than `screenshotMaxAge`.
    static func removeOldScreenshots(in folder: URL, now: Date) {
        let fileManager = FileManager.default
        guard let files = try? fileManager.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        for file in files where file.lastPathComponent.hasPrefix("screenshot-") && file.pathExtension == "png" {
            guard let modified = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  now.timeIntervalSince(modified) > screenshotMaxAge else { continue }
            try? fileManager.removeItem(at: file)
        }
    }

    /// Long side, in pixels, of the copy of a screenshot `pixelSize` big that
    /// gives one pixel per point on a screen `screenPoints` big (either
    /// orientation), or the full size when the point size is unknown.
    static func scaledLongSide(pixelSize: CGSize, screenPoints: CGSize?) -> (pixels: Int, onePixelPerPoint: Bool) {
        let pixelLong = max(pixelSize.width, pixelSize.height)
        if let screenPoints, screenPoints.width > 0, screenPoints.height > 0 {
            let pointLong = max(screenPoints.width, screenPoints.height)
            return (max(Int(min(pointLong, pixelLong).rounded()), 1), true)
        }
        return (max(Int(pixelLong.rounded()), 1), false)
    }

    static func scaledScreenshot(atPath path: String, screenPoints: CGSize?) -> (png: Data, width: Int, height: Int, onePixelPerPoint: Bool)? {
        guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else { return nil }
        let target = scaledLongSide(pixelSize: CGSize(width: width, height: height), screenPoints: screenPoints)
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: target.pixels,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { return nil }
        return (png, image.width, image.height, target.onePixelPerPoint)
    }

    // MARK: - Results

    private func text(_ string: String) -> [String: Any] {
        ["content": [["type": "text", "text": string]]]
    }

    private func error(_ message: String) -> [String: Any] {
        ["content": [["type": "text", "text": message]], "isError": true]
    }
}
