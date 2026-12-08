import Foundation

/// Parses `xcrun simctl list devices -j` output
struct SimctlClient: Sendable {

    init() {}

    struct DeviceList: Codable, Sendable {
        let devices: [String: [SimctlDevice]]
    }

    struct SimctlDevice: Codable, Sendable, Identifiable {
        let udid: String
        let name: String
        let state: String
        let isAvailable: Bool
        let deviceTypeIdentifier: String?
        let lastBootedAt: String?

        var id: String { udid }
        var isBooted: Bool { state == "Booted" }
    }

    /// Parse the JSON output of `xcrun simctl list devices -j`
    func parseDeviceList(json: Data) throws -> [SimctlDevice] {
        let decoded = try JSONDecoder().decode(DeviceList.self, from: json)
        return decoded.devices.values
            .flatMap { $0 }
            .filter { $0.isAvailable }
            .sorted { ($0.name) < ($1.name) }
    }

    /// Seconds a quick simctl command (list, launch, terminate, screenshot) may
    /// take before it is stopped and reported as failed.
    static let quickCommandTimeout: TimeInterval = 30
    /// Boot, shutdown and install can take minutes, but an MCP tool call must
    /// answer before the stdio helper gives up at 300 s, so each has a limit.
    static let bootTimeout: TimeInterval = 180
    static let shutdownTimeout: TimeInterval = 60
    static let installTimeout: TimeInterval = 240
    /// `simctl launch` waits for the app to start; a first launch can be slow.
    static let launchTimeout: TimeInterval = 60
    /// CoreSimulator can take a while to start after a reboot.
    static let listTimeout: TimeInterval = 60

    /// List all available simulators
    func listDevices() async throws -> [SimctlDevice] {
        let result = try await ProcessRunner.run("xcrun", arguments: ["simctl", "list", "devices", "-j"], timeout: Self.listTimeout)
        return try parseDeviceList(json: Data(result.utf8))
    }

    /// Boot a simulator
    func boot(udid: String) async throws {
        _ = try await ProcessRunner.run("xcrun", arguments: ["simctl", "boot", udid], timeout: Self.bootTimeout)
    }

    /// Shutdown a simulator
    func shutdown(udid: String) async throws {
        _ = try await ProcessRunner.run("xcrun", arguments: ["simctl", "shutdown", udid], timeout: Self.shutdownTimeout)
    }

    /// Install an app bundle
    func install(udid: String, appPath: String) async throws {
        _ = try await ProcessRunner.run("xcrun", arguments: ["simctl", "install", udid, appPath], timeout: Self.installTimeout)
    }

    /// Launch an app by bundle ID. With `relaunch`, a running copy is terminated
    /// first. Returns simctl's output (`<bundle id>: <pid>`).
    @discardableResult
    func launch(udid: String, bundleId: String, relaunch: Bool = false) async throws -> String {
        var arguments = ["simctl", "launch"]
        if relaunch { arguments.append("--terminate-running-process") }
        arguments += [udid, bundleId]
        return try await ProcessRunner.run("xcrun", arguments: arguments, timeout: Self.launchTimeout)
    }

    /// Terminate a running app by bundle ID. Throws when nothing was terminated;
    /// see `isNothingToTerminate`.
    func terminate(udid: String, bundleId: String) async throws {
        _ = try await ProcessRunner.run("xcrun", arguments: ["simctl", "terminate", udid, bundleId], timeout: Self.quickCommandTimeout)
    }

    /// Whether a `simctl terminate` failure means no process of that bundle id was
    /// running. simctl (Xcode 27) answers the same for an app that is installed but
    /// not running and for one that is not installed: exit status 3 (ESRCH) and
    /// "found nothing to terminate"; `listapps` tells the two apart.
    static func isNothingToTerminate(_ error: Error) -> Bool {
        if let processError = error as? ProcessRunner.ProcessError {
            return processError.stderr.contains("found nothing to terminate")
        }
        return error.localizedDescription.contains("found nothing to terminate")
    }

    /// `simctl listapps` output: an old-style (OpenStep) property list keyed by bundle id.
    func listApps(udid: String) async throws -> String {
        try await ProcessRunner.run("xcrun", arguments: ["simctl", "listapps", udid], timeout: Self.quickCommandTimeout)
    }

    /// Take a screenshot
    func screenshot(udid: String, path: String) async throws {
        _ = try await ProcessRunner.run("xcrun", arguments: ["simctl", "io", udid, "screenshot", path], timeout: Self.quickCommandTimeout)
    }
}
