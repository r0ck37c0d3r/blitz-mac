import CoreGraphics
import Foundation

extension MCPExecutor {
    /// Runs a `device_*` tool against the simulator selected in Blitz, or the
    /// one named by the `udid` argument.
    func executeDeviceTool(name: String, arguments: [String: Any]) async -> [String: Any] {
        let target: DeviceTarget
        switch await resolveDeviceTarget(arguments["udid"] as? String) {
        case .success(let resolved):
            target = resolved
        case .failure(let failure):
            return ["content": [["type": "text", "text": failure.text]], "isError": true]
        }
        let overlay = await MainActor.run { appState.gestureVisualization }
        let runner = DeviceToolRunner(
            backend: LiveDeviceToolBackend(interaction: appState.deviceInteraction),
            recordGesture: { event in await overlay.record(event) }
        )
        return await runner.run(tool: name, arguments: arguments, target: target)
    }

    struct DeviceTargetError: Error { let text: String }

    private func resolveDeviceTarget(_ requested: String?) async -> Result<DeviceTarget, DeviceTargetError> {
        let requested = requested?.trimmingCharacters(in: .whitespacesAndNewlines)
        let state = await MainActor.run { () -> (selected: String?, sims: [String: SimulatorInfo]) in
            let sims = appState.simulatorManager.simulators
            return (appState.simulatorManager.bootedDeviceId,
                    Dictionary(sims.map { ($0.udid, $0) }, uniquingKeysWith: { first, _ in first }))
        }
        let given: String
        if let requested, !requested.isEmpty {
            given = requested
        } else if let selected = state.selected {
            given = selected
        } else {
            return .failure(DeviceTargetError(text:
                "No simulator is selected in Blitz. Call simulator_list_devices, then simulator_select_device with a udid."))
        }
        guard let udid = Self.normalizedSimulatorUDID(given) else {
            return .failure(DeviceTargetError(text:
                "\(given) is not a simulator. The device tools work with iOS simulators only; physical devices are not supported."))
        }
        // Only an exact model match gives a size: a guessed size would make
        // screenshot pixels and overlay positions disagree with tap points.
        let sim = state.sims[udid]
        let screen = SimulatorConfigDatabase.exactConfig(name: sim?.name, deviceTypeIdentifier: sim?.deviceTypeIdentifier)
            .map { CGSize(width: $0.widthPoints, height: $0.heightPoints) }
        return .success(DeviceTarget(udid: udid, screenPoints: screen, name: sim?.name))
    }

    /// Simulator UDIDs are UUIDs; physical device UDIDs are not.
    static func isSimulatorUDID(_ udid: String) -> Bool {
        UUID(uuidString: udid) != nil
    }

    /// The UDID in the uppercase form simctl reports, or nil if it is not a
    /// simulator UDID. Lowercase input is valid but would miss the simulator list.
    static func normalizedSimulatorUDID(_ udid: String) -> String? {
        isSimulatorUDID(udid) ? udid.uppercased() : nil
    }
}
