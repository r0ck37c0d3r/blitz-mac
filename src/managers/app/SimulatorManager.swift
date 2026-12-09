import Foundation
import os

@MainActor
@Observable
final class SimulatorManager {
    var simulators: [SimulatorInfo] = []
    var bootedDeviceId: String?
    var isStreaming = false
    var isBooting = false
    var bootingDeviceName: String?
    /// Simulators Blitz booted in this run (see `SimulatorBootLedger`).
    private(set) var bootLedger = SimulatorBootLedger()
    private static let logger = Logger(subsystem: "com.blitz.macos", category: "Simulator")

    /// Records the result of a `SimulatorService.boot` call made by Blitz:
    /// `didBoot` is false when the device was already booted.
    func recordBoot(udid: String, didBoot: Bool) {
        bootLedger.recordBoot(udid: udid, didBoot: didBoot)
        Self.logger.notice("Simulator \(udid, privacy: .public): \(didBoot ? "booted by Blitz" : "was already booted, not Blitz's to shut down", privacy: .public)")
    }

    /// Records that Blitz shut a simulator down.
    func recordShutdown(udid: String) {
        bootLedger.recordShutdown(udid: udid)
    }

    func loadSimulators() async {
        let client = SimctlClient()
        do {
            let devices = try await client.listDevices()
            simulators = devices.map { device in
                SimulatorInfo(
                    udid: device.udid,
                    name: device.name,
                    state: device.state,
                    deviceTypeIdentifier: device.deviceTypeIdentifier,
                    lastBootedAt: device.lastBootedAt
                )
            }
            bootedDeviceId = Self.resolveSelection(current: bootedDeviceId, simulators: simulators)
            bootLedger.forgetStopped(simulators: simulators)
        } catch {
            print("Failed to load simulators: \(error)")
        }
    }

    /// The device to keep selected after the list is refreshed: the current
    /// selection while it is still booted (whatever its name); otherwise a
    /// booted device, preferring one whose model Blitz has a config for; nil if
    /// none is booted.
    nonisolated static func resolveSelection(current: String?, simulators: [SimulatorInfo]) -> String? {
        if let current, simulators.contains(where: { $0.udid == current && $0.isBooted }) {
            return current
        }
        let booted = simulators.filter(\.isBooted)
        return (booted.first(where: { SimulatorConfigDatabase.isSupported($0.name) }) ?? booted.first)?.udid
    }

    /// The selected simulator, when it is in the list.
    var selectedSimulator: SimulatorInfo? {
        guard let bootedDeviceId else { return nil }
        return simulators.first(where: { $0.udid == bootedDeviceId })
    }

    /// Boot a simulator if none is currently running. Called when a project opens.
    /// Prefers supported devices (iPhone 16/17); falls back to any iPhone.
    func bootIfNeeded() async {
        await loadSimulators()

        // A booted device is already selected: keep it rather than boot another.
        if bootedDeviceId != nil { return }

        // Otherwise pick a supported device to boot (prefer shutdown ones to avoid conflicts)
        guard let target = simulators.first(where: {
            SimulatorConfigDatabase.isSupported($0.name) && !$0.isBooted
        }) ?? simulators.first(where: {
            SimulatorConfigDatabase.isSupported($0.name)
        }) else { return }

        isBooting = true
        defer { isBooting = false }

        let service = SimulatorService()
        do {
            let didBoot = try await service.boot(udid: target.udid)
            recordBoot(udid: target.udid, didBoot: didBoot)
            bootedDeviceId = target.udid
            await loadSimulators()
        } catch {
            print("Failed to auto-boot simulator: \(error)")
        }
    }

    /// Starts `simctl shutdown` for each simulator Blitz booted in this run
    /// and does not wait for it, so quitting is not held up. Called on app quit.
    func shutdownBlitzBootedSimulators() {
        for udid in bootLedger.udidsToShutDownAtQuit(simulators: simulators) {
            Self.logger.notice("Quit: shutting down simulator \(udid, privacy: .public), booted by Blitz")
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            process.arguments = ["simctl", "shutdown", udid]
            try? process.run()
        }
    }
}

/// The simulators Blitz booted during this run that were not already booted
/// when it asked. Only these are shut down when Blitz quits or switches away
/// from them; a simulator the user (or another tool) booted is left running.
struct SimulatorBootLedger: Equatable {
    private(set) var bootedByBlitz: Set<String> = []

    mutating func recordBoot(udid: String, didBoot: Bool) {
        if didBoot { bootedByBlitz.insert(udid) }
    }

    mutating func recordShutdown(udid: String) {
        bootedByBlitz.remove(udid)
    }

    func didBoot(_ udid: String) -> Bool {
        bootedByBlitz.contains(udid)
    }

    /// Drops devices the list shows as no longer booted: someone else shut them
    /// down, so a later boot of the same device is not Blitz's.
    mutating func forgetStopped(simulators: [SimulatorInfo]) {
        let stopped = Set(simulators.filter { !$0.isBooted }.map(\.udid))
        bootedByBlitz.subtract(stopped)
    }

    /// The devices to shut down at quit: those Blitz booted, minus any the last
    /// device list shows as no longer booted. Sorted for a stable order.
    func udidsToShutDownAtQuit(simulators: [SimulatorInfo]) -> [String] {
        bootedByBlitz.filter { udid in
            guard let known = simulators.first(where: { $0.udid == udid }) else { return true }
            return known.isBooted
        }.sorted()
    }
}
