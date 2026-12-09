import AppKit
import Foundation
import os

private let logger = Logger(subsystem: "com.blitz.macos", category: "SimulatorService")

/// High-level simulator management service
actor SimulatorService {
    private let simctl = SimctlClient()

    /// Bundle id of Xcode's Simulator app (Xcode 26 and earlier). Xcode 27 ships
    /// no Simulator app; simulators run headless and `simctl`/idb still work.
    static let simulatorAppBundleID = "com.apple.iphonesimulator"
    /// Seconds `open` may take to start the Simulator app.
    static let openTimeout: TimeInterval = 20

    /// List all available simulators
    func listDevices() async throws -> [SimctlClient.SimctlDevice] {
        try await simctl.listDevices()
    }

    /// Boot a simulator and wait until simctl reports it booted, then show its
    /// window in the Simulator app when this Xcode has one. Opening the window
    /// is best effort: booting never depends on it. Returns false when the
    /// device was already booted (simctl refused with "current state: Booted"),
    /// so the caller knows Blitz did not boot it.
    @discardableResult
    func boot(udid: String) async throws -> Bool {
        let didBoot = try await bootAndWait(udid: udid)
        // Open the Simulator app AFTER boot so it shows the correct device window
        // (opening before boot makes it boot its last-used device).
        await openSimulatorApp()
        return didBoot
    }

    /// Same as `boot`; the Simulator app is opened in the background either way.
    @discardableResult
    func bootInBackground(udid: String) async throws -> Bool {
        try await boot(udid: udid)
    }

    private func bootAndWait(udid: String) async throws -> Bool {
        logger.info("Booting simulator \(udid)...")
        var didBoot = true
        do {
            try await simctl.boot(udid: udid)
        } catch {
            // "Unable to boot device in current state: Booted" is not a real error
            if let processError = error as? ProcessRunner.ProcessError,
               processError.stderr.contains("current state: Booted") {
                logger.info("Simulator already booted")
                didBoot = false
            } else {
                throw error
            }
        }

        for i in 1...15 {
            let devices = try await simctl.listDevices()
            if let device = devices.first(where: { $0.udid == udid }), device.isBooted {
                logger.info("Simulator booted after \(i)s")
                return didBoot
            }
            try await Task.sleep(for: .seconds(1))
        }
        return didBoot
    }

    /// Shutdown a simulator
    func shutdown(udid: String) async throws {
        try await simctl.shutdown(udid: udid)
    }

    /// Install an app bundle
    func installApp(udid: String, appPath: String) async throws {
        try await simctl.install(udid: udid, appPath: appPath)
    }

    /// Launch an app by bundle ID
    func launchApp(udid: String, bundleId: String) async throws {
        try await simctl.launch(udid: udid, bundleId: bundleId)
    }

    /// Take a screenshot and save to path
    func screenshot(udid: String, saveTo path: String) async throws {
        try await simctl.screenshot(udid: udid, path: path)
    }

    /// Open the Simulator app in the background (`open -g`). Returns false, without
    /// throwing, when this Xcode has no Simulator app or it does not open.
    @discardableResult
    func openSimulatorApp() async -> Bool {
        guard let app = await Self.simulatorAppURL() else {
            logger.info("No Simulator app in this Xcode; the simulator runs without a window")
            return false
        }
        do {
            _ = try await ProcessRunner.run("open", arguments: ["-g", app.path], timeout: Self.openTimeout)
            try? await Task.sleep(for: .milliseconds(500))
            return true
        } catch {
            logger.warning("Could not open \(app.path): \(error.localizedDescription)")
            return false
        }
    }

    /// The Simulator app: `<xcode-select -p>/Applications/Simulator.app`, else
    /// wherever Launch Services has the bundle id. Nil on Xcode 27, which has none.
    static func simulatorAppURL() async -> URL? {
        let fileManager = FileManager.default
        if let developer = try? await ProcessRunner.run("xcode-select", arguments: ["-p"], timeout: 10) {
            let path = developer.trimmingCharacters(in: .whitespacesAndNewlines)
            let candidate = URL(fileURLWithPath: path).appendingPathComponent("Applications/Simulator.app")
            if !path.isEmpty, fileManager.fileExists(atPath: candidate.path) { return candidate }
        }
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: simulatorAppBundleID),
           fileManager.fileExists(atPath: url.path) {
            return url
        }
        return nil
    }
}
