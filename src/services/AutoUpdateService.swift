import AppKit
import Darwin
import Foundation

/// Checks the latest GitHub release of `BlitzBuild.updateRepository` and installs it
/// over the running app, wherever that app is.
///
/// Installing runs the `install.sh` shipped inside the running app
/// (`Contents/Resources/install.sh`, the same script new users run) with
/// `--version v<new> --open` and a minimal environment: `BLITZ_INSTALL_DIR` set to the
/// folder holding the running app, `BLITZ_APP_PID` to this process and
/// `BLITZ_UPDATE_CONTEXT=auto-update`. The script downloads the zip and
/// `SHA256SUMS.txt`, checks the checksum, bundle id, source repository, version and
/// code signature, copies the new app next to the running one, waits for Blitz to quit,
/// swaps the apps (putting the old one back on failure), runs the setup script and
/// opens the new app. Its output goes to `updateLogURL`; the app follows it to show
/// progress and quits itself when the script reaches the swap. Until then the user can
/// cancel, which terminates the script's process group (its trap cleans up). A run that
/// failed after Blitz quit is reported once at the next launch (`checkAtLaunch`).
@MainActor
@Observable
final class AutoUpdateManager {
    enum State: Equatable {
        case idle
        case checking
        case upToDate
        case available(version: String, releaseNotes: String)
        case downloading(percent: Int)
        case installing
        case failed(String)
        /// A check the user started could not reach the release server.
        case checkFailed
    }

    var state: State = .idle

    var isUpdateAvailable: Bool {
        if case .available = state { return true }
        return false
    }

    /// True when the update UI should cover the entire welcome window.
    var showsFullScreenOverlay: Bool {
        switch state {
        case .idle, .checking, .upToDate, .checkFailed: return false
        default: return true
        }
    }

    private var latestVersion: String?
    /// The `.available` state an update started from, restored when it is cancelled.
    private var availableState: State?
    /// The running install.sh (also its process group: it starts a new session).
    private var installerPID: pid_t?
    private var cancelRequested = false

    /// True while install.sh runs or a check is in flight.
    var isBusy: Bool {
        if installerPID != nil { return true }
        switch state {
        case .checking, .downloading, .installing: return true
        default: return false
        }
    }

    /// The update can be cancelled until install.sh starts quitting Blitz.
    var canCancelUpdate: Bool {
        installerPID != nil && !quitRequested && !cancelRequested
    }

    private static let releasesURL = "https://api.github.com/repos/\(BlitzBuild.updateRepository)/releases/latest"
    private static let changelogURL = "https://raw.githubusercontent.com/\(BlitzBuild.updateRepository)/master/CHANGELOG.md"
    /// Release assets must be served from this repository's release downloads.
    nonisolated private static let downloadPathPrefix = "/\(BlitzBuild.updateRepository)/releases/download/"

    /// Why this copy of Blitz cannot update itself, or nil when it can.
    let unsupportedReason: String? = AutoUpdateManager.updateBlocker(
        bundleURL: Bundle.main.bundleURL,
        bundleIdentifier: Bundle.main.bundleIdentifier,
        sourceRepository: Bundle.main.infoDictionary?["BlitzSourceRepository"] as? String
    )

    /// False for dev builds, `swift run`, builds inside `.build`, copies not built from
    /// this fork, and copies in a folder the user cannot write to.
    var isSupported: Bool { unsupportedReason == nil }

    /// Current app version from Info.plist (falls back to "0.0.0" in dev builds).
    var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"
    }

    /// Output of the last update run (install.sh and the setup script it starts).
    nonisolated static var updateLogURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/Blitz/update.log")
    }

    // MARK: - Check

    /// Launch: reports an update that failed after Blitz quit (once), else checks quietly.
    func checkAtLaunch() async {
        guard isSupported, !isBusy else { return }
        if let failure = Self.unreportedFailure(currentVersion: currentVersion) {
            state = .failed(failure)
            return
        }
        await checkForUpdate()
    }

    /// Checks the latest release. A failed check shows `.checkFailed` when the user
    /// started it and leaves the state idle otherwise.
    func checkForUpdate(userInitiated: Bool = false) async {
        guard isSupported else {
            state = .idle
            return
        }
        guard !isBusy else { return }
        state = .checking
        let failedState: State = userInitiated ? .checkFailed : .idle

        do {
            var request = URLRequest(url: URL(string: Self.releasesURL)!)
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")

            let (data, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status == 404 {
                // The repository has no published release yet.
                print("[AutoUpdate] No release published in \(BlitzBuild.updateRepository)")
                state = .upToDate
                return
            }
            guard status == 200,
                  let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let tagName = json["tag_name"] as? String,
                  let assets = json["assets"] as? [[String: Any]] else {
                print("[AutoUpdate] Check returned HTTP \(status) without a usable release")
                state = failedState
                return
            }

            guard let remoteVersion = Self.releaseVersion(fromTag: tagName) else {
                print("[AutoUpdate] Release tag \(tagName) is not v<major>.<minor>.<patch>")
                state = failedState
                return
            }

            // install.sh downloads the asset itself; the release must still list it,
            // served from this repository's release downloads.
            guard Self.selectAsset(from: assets) != nil else {
                print("[AutoUpdate] Release \(tagName) has no installable asset for this Mac")
                state = failedState
                return
            }

            guard Self.isNewer(remote: remoteVersion, current: currentVersion) else {
                print("[AutoUpdate] Up to date (current: \(currentVersion), remote: \(remoteVersion))")
                state = .upToDate
                return
            }

            print("[AutoUpdate] Update available: \(currentVersion) -> \(remoteVersion)")
            latestVersion = remoteVersion

            let notes = await Self.fetchChangelogNotes(for: remoteVersion)
            state = .available(version: remoteVersion, releaseNotes: notes)
        } catch {
            print("[AutoUpdate] Check failed: \(error)")
            state = failedState
        }
    }

    /// Picks `Blitz.app.zip` (the only app asset; Blitz is Apple silicon only).
    /// The download URL must point at this repository's release downloads on github.com.
    nonisolated static func selectAsset(from assets: [[String: Any]]) -> (url: String, filename: String)? {
        for asset in assets {
            guard let name = asset["name"] as? String, name == "Blitz.app.zip",
                  let urlString = asset["browser_download_url"] as? String,
                  isTrustedDownloadURL(urlString) else { continue }
            return (urlString, name)
        }
        return nil
    }

    nonisolated static func isTrustedDownloadURL(_ urlString: String) -> Bool {
        guard let components = URLComponents(string: urlString) else { return false }
        return components.scheme == "https"
            && components.host == "github.com"
            && components.path.hasPrefix(downloadPathPrefix)
    }

    /// "v1.2.3" -> "1.2.3"; nil for anything else (install.sh accepts only this form).
    nonisolated static func releaseVersion(fromTag tag: String) -> String? {
        guard tag.hasPrefix("v") else { return nil }
        let version = String(tag.dropFirst())
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3,
              parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }) else {
            return nil
        }
        return version
    }

    /// Why the app at `bundleURL` cannot update itself in place, or nil when it can.
    nonisolated static func updateBlocker(
        bundleURL: URL,
        bundleIdentifier: String?,
        sourceRepository: String?,
        fileManager: FileManager = .default
    ) -> String? {
        guard bundleIdentifier == BlitzBuild.releaseBundleIdentifier else {
            return "Updates are off in development builds."
        }
        guard sourceRepository == BlitzBuild.updateRepository else {
            return "This copy of Blitz is not a build of \(BlitzBuild.updateRepository), so it does not update itself."
        }
        let app = bundleURL.resolvingSymlinksInPath().standardizedFileURL
        if app.pathComponents.contains(".build") {
            return "Builds in a .build folder do not update themselves."
        }
        guard app.lastPathComponent == "Blitz.app" else {
            return "Blitz updates itself only when the app is named Blitz.app."
        }
        guard fileManager.isExecutableFile(atPath: installerURL(in: app).path) else {
            return "This copy of Blitz has no installer, so it does not update itself."
        }
        let folder = app.deletingLastPathComponent()
        guard fileManager.isWritableFile(atPath: folder.path) else {
            return "Blitz cannot update itself because \(folder.path) is not writable."
        }
        return nil
    }

    nonisolated static func installerURL(in app: URL) -> URL {
        app.appendingPathComponent("Contents/Resources/install.sh")
    }

    // MARK: - Install

    func performUpdate() async {
        guard isSupported, let version = latestVersion, installerPID == nil else { return }
        if case .available = state { availableState = state }
        state = .downloading(percent: -1)
        quitRequested = false
        cancelRequested = false

        let pid: pid_t
        do {
            pid = try launchInstaller(version: version)
        } catch {
            state = .failed(error.localizedDescription)
            return
        }
        installerPID = pid
        defer { installerPID = nil }

        let follower = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(300))
                guard let self else { return }
                self.followInstallerLog()
            }
        }
        let exitCode = await Self.waitForExit(of: pid)
        follower.cancel()
        followInstallerLog()

        if cancelRequested && !quitRequested {
            state = availableState ?? .idle
            return
        }
        switch exitCode {
        case 0?:
            // The new app is in place and install.sh opened it.
            terminateApp()
        case let code?:
            let detail = Self.lastError(inLog: Self.readLog())
                ?? (code < 0 ? "The installer was stopped." : "The installer stopped (exit code \(code)).")
            state = .failed("\(detail) Details: ~/Library/Logs/Blitz/update.log")
        case nil:
            state = .failed("The installer's result could not be read. Details: ~/Library/Logs/Blitz/update.log")
        }
    }

    /// Stops a running update before Blitz quits: terminates install.sh's process
    /// group; its trap removes the partial copy and puts the previous app back.
    func cancelUpdate() {
        guard let pid = installerPID, canCancelUpdate else { return }
        cancelRequested = true
        if kill(-pid, SIGTERM) != 0 {
            kill(pid, SIGTERM)
        }
    }

    /// Retry from the failed card: installs the version found by the last check, or
    /// checks again when the failure was reported at launch.
    func retry() async {
        if latestVersion != nil {
            await performUpdate()
        } else {
            await checkForUpdate(userInitiated: true)
        }
    }

    func dismiss() {
        guard installerPID == nil else { return }
        state = .idle
    }

    // MARK: - Private

    private var quitRequested = false

    /// Mirrors install.sh's steps in `state`, and quits once it waits for Blitz to quit.
    private func followInstallerLog() {
        guard let step = Self.lastStep(inLog: Self.readLog()) else { return }
        switch step {
        case .downloading:
            if case .downloading = state {} else { state = .downloading(percent: -1) }
        case .installing:
            if state != .installing { state = .installing }
        case .quitting:
            if state != .installing { state = .installing }
            if !quitRequested {
                quitRequested = true
                terminateApp()
            }
        }
    }

    enum InstallerStep: Equatable { case downloading, installing, quitting }

    /// The last `==> ` step install.sh printed, mapped to what the update UI shows.
    nonisolated static func lastStep(inLog log: String) -> InstallerStep? {
        for line in log.split(separator: "\n").reversed() where line.hasPrefix("==> ") {
            let step = line.dropFirst(4)
            if step.hasPrefix("Quitting Blitz") { return .quitting }
            if step.hasPrefix("Downloading") || step.hasPrefix("Checking this Mac") { return .downloading }
            return .installing
        }
        return nil
    }

    /// The last `Error: ` line install.sh printed, without the prefix.
    nonisolated static func lastError(inLog log: String) -> String? {
        log.split(separator: "\n").last { $0.hasPrefix("Error: ") }
            .map { String($0.dropFirst("Error: ".count)) }
    }

    /// The failure of an update to a version newer than `currentVersion` that the log
    /// ends with, when it has not been reported yet. Marks it reported.
    private static func unreportedFailure(currentVersion: String) -> String? {
        guard let failure = failedUpdate(inLog: readLog(), currentVersion: currentVersion) else { return nil }
        let defaults = UserDefaults.standard
        let key = "AutoUpdate.reportedFailureHeader"
        guard defaults.string(forKey: key) != failure.header else { return nil }
        defaults.set(failure.header, forKey: key)
        return "Blitz \(failure.version) could not be installed. \(failure.message) Details: ~/Library/Logs/Blitz/update.log"
    }

    /// Parses an update log: the run's header (`=== Blitz update <from> -> <to>, ... ===`)
    /// and its last `Error:` line, when `<to>` is newer than `currentVersion`. nil when
    /// the run succeeded (or failed only in setup, which prints no `Error:` line) or
    /// was for this version or an older one.
    nonisolated static func failedUpdate(
        inLog log: String,
        currentVersion: String
    ) -> (header: String, version: String, message: String)? {
        guard let header = log.split(separator: "\n").last(where: { $0.hasPrefix("=== Blitz update ") }),
              let arrow = header.range(of: " -> ") else { return nil }
        let target = header[arrow.upperBound...].prefix { $0 != "," && $0 != " " }
        guard !target.isEmpty, isNewer(remote: String(target), current: currentVersion),
              let message = lastError(inLog: log) else { return nil }
        return (String(header), String(target), message)
    }

    nonisolated private static func readLog() -> String {
        (try? String(contentsOf: updateLogURL, encoding: .utf8)) ?? ""
    }

    /// Arguments and environment for install.sh. The environment is minimal: the user's
    /// identity, home, temp folder and language from the app's own, a fixed system PATH,
    /// and the variables install.sh reads. Nothing else of the app's environment (and so
    /// none of install.sh's testing overrides) reaches it.
    nonisolated static func installerInvocation(
        version: String,
        installDirectory: URL,
        appPID: pid_t,
        environment: [String: String]
    ) -> (arguments: [String], environment: [String: String]) {
        var env: [String: String] = [:]
        for key in ["HOME", "USER", "LOGNAME", "TMPDIR", "LANG"] {
            if let value = environment[key] { env[key] = value }
        }
        env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
        env["BLITZ_INSTALL_DIR"] = installDirectory.path
        env["BLITZ_APP_PID"] = String(appPID)
        env["BLITZ_UPDATE_CONTEXT"] = "auto-update"
        return (["--version", "v\(version)", "--open"], env)
    }

    /// Starts install.sh in its own session, so it keeps running after Blitz quits,
    /// with output to the update log and none of Blitz's other file descriptors.
    private func launchInstaller(version: String) throws -> pid_t {
        let fm = FileManager.default
        let app = Bundle.main.bundleURL.resolvingSymlinksInPath().standardizedFileURL

        // Run a copy: install.sh moves the app that holds the original.
        let workDir = fm.temporaryDirectory.appendingPathComponent("blitz-update", isDirectory: true)
        try? fm.removeItem(at: workDir)
        try fm.createDirectory(at: workDir, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        let script = workDir.appendingPathComponent("install.sh")
        try fm.copyItem(at: Self.installerURL(in: app), to: script)

        let logFD = try Self.openUpdateLog()
        defer { close(logFD) }
        let header = "=== Blitz update \(currentVersion) -> \(version), \(Date()) ===\n"
        _ = header.withCString { write(logFD, $0, strlen($0)) }

        let invocation = Self.installerInvocation(
            version: version,
            installDirectory: app.deletingLastPathComponent(),
            appPID: getpid(),
            environment: ProcessInfo.processInfo.environment
        )
        return try Self.spawnDetached(
            executable: "/bin/bash",
            arguments: [script.path] + invocation.arguments,
            environment: invocation.environment,
            outputFD: logFD
        )
    }

    /// Opens (truncating) the update log, owner-only, refusing symbolic links.
    nonisolated private static func openUpdateLog() throws -> Int32 {
        let dir = updateLogURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let fd = open(updateLogURL.path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw UpdateError(message: "Could not open \(updateLogURL.path) (\(String(cString: strerror(errno)))).")
        }
        return fd
    }

    nonisolated private static func spawnDetached(
        executable: String,
        arguments: [String],
        environment: [String: String],
        outputFD: Int32
    ) throws -> pid_t {
        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        // New session; only the descriptors set up below are inherited; default
        // signal handling and an empty signal mask.
        let flags = POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK
        posix_spawnattr_setflags(&attr, Int16(flags))
        var allSignals = sigset_t()
        sigfillset(&allSignals)
        posix_spawnattr_setsigdefault(&attr, &allSignals)
        var noSignals = sigset_t()
        sigemptyset(&noSignals)
        posix_spawnattr_setsigmask(&attr, &noSignals)

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, outputFD, 1)
        posix_spawn_file_actions_adddup2(&actions, outputFD, 2)

        let argv: [UnsafeMutablePointer<CChar>?] = ([executable] + arguments).map { strdup($0) } + [nil]
        let envp: [UnsafeMutablePointer<CChar>?] = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }

        var pid: pid_t = 0
        let rc = posix_spawn(&pid, executable, &actions, &attr, argv, envp)
        guard rc == 0 else {
            throw UpdateError(message: "Could not start the installer (\(String(cString: strerror(rc)))).")
        }
        return pid
    }

    /// Waits off the main thread; returns the exit code, -1 if killed by a signal, or
    /// nil if waitpid failed (the status is unknown, which is not success).
    nonisolated private static func waitForExit(of pid: pid_t) async -> Int32? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                var status: Int32 = 0
                var rc: pid_t
                repeat { rc = waitpid(pid, &status, 0) } while rc == -1 && errno == EINTR
                guard rc == pid else {
                    continuation.resume(returning: nil)
                    return
                }
                let exited = (status & 0x7f) == 0
                continuation.resume(returning: exited ? (status >> 8) & 0xff : -1)
            }
        }
    }

    /// Quits the app so install.sh can swap it. Uses exit(0) as a fallback in case
    /// terminate(nil) is blocked by the app delegate.
    private func terminateApp() {
        NSApplication.shared.terminate(nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            exit(0)
        }
    }

    /// Fetches CHANGELOG.md from the repo and extracts the notes for the given version.
    private static func fetchChangelogNotes(for version: String) async -> String {
        do {
            let (data, _) = try await URLSession.shared.data(for: URLRequest(url: URL(string: changelogURL)!))
            guard let content = String(data: data, encoding: .utf8) else { return "" }
            return parseChangelog(content, version: version)
        } catch {
            print("[AutoUpdate] Failed to fetch CHANGELOG.md: \(error)")
            return ""
        }
    }

    /// Extracts bullet points under the `## <version>` heading from a changelog string.
    private static func parseChangelog(_ content: String, version: String) -> String {
        let lines = content.components(separatedBy: "\n")
        var capturing = false
        var notes: [String] = []

        for line in lines {
            if line.hasPrefix("## ") {
                if capturing { break }
                let heading = line.dropFirst(3).trimmingCharacters(in: .whitespaces)
                if heading == version {
                    capturing = true
                }
            } else if capturing {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if !trimmed.isEmpty {
                    notes.append(trimmed)
                }
            }
        }

        return notes.joined(separator: "\n")
    }

    /// Simple semver comparison (major.minor.patch).
    nonisolated static func isNewer(remote: String, current: String) -> Bool {
        let parse = { (v: String) -> [Int] in
            v.trimmingCharacters(in: .whitespaces)
             .replacingOccurrences(of: "v", with: "")
             .split(separator: ".")
             .compactMap { Int($0) }
        }
        let r = parse(remote)
        let c = parse(current)
        guard r.count >= 3, c.count >= 3 else { return false }
        if r[0] != c[0] { return r[0] > c[0] }
        if r[1] != c[1] { return r[1] > c[1] }
        return r[2] > c[2]
    }

    struct UpdateError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }
}
