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
        bootLedger.recordBoot(udid: udid, didBoot: didBoot, bootPID: didBoot ? SimulatorBootProcess.pid(udid: udid) : nil)
        Self.logger.notice("Simulator \(udid, privacy: .public): \(didBoot ? "booted by Blitz" : "was already booted, not Blitz's to shut down", privacy: .public)")
    }

    /// Records that Blitz shut a simulator down.
    func recordShutdown(udid: String) {
        bootLedger.recordShutdown(udid: udid)
    }

    /// The selection the last list refresh replaced because that device stopped
    /// (see `resolveSelection`). The device tools report it once, so an agent
    /// does not act on a simulator it did not choose.
    private(set) var replacedSelection: String?

    /// An explicit choice by the user or an agent.
    func select(udid: String) {
        bootedDeviceId = udid
        replacedSelection = nil
    }

    func takeReplacedSelection() -> String? {
        defer { replacedSelection = nil }
        return replacedSelection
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
            let previous = bootedDeviceId
            bootedDeviceId = Self.resolveSelection(current: previous, simulators: simulators)
            if let previous, let now = bootedDeviceId, previous != now {
                replacedSelection = previous
            }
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
            select(udid: target.udid)
            await loadSimulators()
        } catch {
            print("Failed to auto-boot simulator: \(error)")
        }
    }

    /// Starts `simctl shutdown` for each simulator Blitz booted in this run
    /// and does not wait for it, so quitting is not held up. Called on app quit.
    func shutdownBlitzBootedSimulators() {
        for udid in bootLedger.udidsToShutDownAtQuit(simulators: simulators, currentBootPID: SimulatorBootProcess.pid(udid:)) {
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
    /// udid -> the pid of that boot's `launchd_sim` (nil when it was not found).
    private(set) var bootedByBlitz: [String: Int32?] = [:]

    mutating func recordBoot(udid: String, didBoot: Bool, bootPID: Int32? = nil) {
        if didBoot { bootedByBlitz[udid] = .some(bootPID) }
    }

    mutating func recordShutdown(udid: String) {
        bootedByBlitz.removeValue(forKey: udid)
    }

    func didBoot(_ udid: String) -> Bool {
        bootedByBlitz[udid] != nil
    }

    /// Drops devices the list shows as no longer booted: someone else shut them
    /// down, so a later boot of the same device is not Blitz's.
    mutating func forgetStopped(simulators: [SimulatorInfo]) {
        for sim in simulators where !sim.isBooted {
            bootedByBlitz.removeValue(forKey: sim.udid)
        }
    }

    /// The devices to shut down at quit: those still running the boot Blitz
    /// started (same `launchd_sim` pid; a device someone shut down and booted
    /// again has another). Without a recorded pid, those Blitz booted minus any
    /// the last device list shows as no longer booted. Sorted for a stable order.
    func udidsToShutDownAtQuit(simulators: [SimulatorInfo], currentBootPID: (String) -> Int32? = { _ in nil }) -> [String] {
        bootedByBlitz.filter { udid, recordedPID in
            if let recordedPID { return currentBootPID(udid) == recordedPID }
            guard let known = simulators.first(where: { $0.udid == udid }) else { return true }
            return known.isBooted
        }.keys.sorted()
    }
}

/// Each boot of a simulator runs its own `launchd_sim`, whose arguments hold
/// the device folder; its pid tells one boot from the next. (`simctl list`
/// gives no boot time on Xcode 27.)
enum SimulatorBootProcess {
    /// Blocks for a few milliseconds (`pgrep`); nil when the device is not booted.
    static func pid(udid: String) -> Int32? {
        guard UUID(uuidString: udid) != nil else { return nil }
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        process.arguments = ["-f", "launchd_sim .*/Devices/\(udid.uppercased())/"]
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let pids = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).compactMap { Int32($0) }
        return pids.count == 1 ? pids[0] : nil
    }
}
