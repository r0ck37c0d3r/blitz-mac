import Foundation
import os

private let logger = Logger(subsystem: "com.blitz.macos", category: "DeviceInteraction")

/// Handles simulator interactions (tap, swipe, text, button, key, accessibility
/// tree) via idb. One instance, shared by the simulator view and the MCP tools.
actor DeviceInteractionService {
    private let idb = IDBClient()

    /// Execute a device action on a simulator via idb.
    /// Throws when idb reports the action failed; failures are also logged,
    /// since UI call sites fire actions without awaiting a result.
    func execute(_ action: DeviceAction, udid: String) async throws -> String? {
        do {
            return try await perform(action, udid: udid)
        } catch {
            // Case name only: associated values can hold typed text.
            let name = Mirror(reflecting: action).children.first?.label ?? String(describing: action)
            logger.error("\(name, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            throw error
        }
    }

    /// The accessibility element at a point (idb `describe-point`).
    func describePoint(udid: String, x: Double, y: Double) async throws -> String {
        try await idb.describePoint(udid: udid, x: x, y: y)
    }

    private func perform(_ action: DeviceAction, udid: String) async throws -> String? {
        switch action {
        case .tap(let x, let y, let duration):
            try await idb.tap(udid: udid, x: x, y: y, duration: duration)
            return nil

        case .swipe(let fromX, let fromY, let toX, let toY, let duration, let delta):
            try await idb.swipe(udid: udid, fromX: fromX, fromY: fromY, toX: toX, toY: toY, duration: duration, delta: delta.map { Int($0) })
            return nil

        case .button(let buttonType):
            try await idb.pressButton(udid: udid, button: buttonType.rawValue)
            return nil

        case .inputText(let text):
            try await idb.inputText(udid: udid, text: text)
            return nil

        case .key(.keycode(let keycode), let duration):
            try await idb.pressKey(udid: udid, keycode: keycode, duration: duration)
            return nil

        case .describeAll:
            return try await idb.describeAll(udid: udid)
        }
    }
}
