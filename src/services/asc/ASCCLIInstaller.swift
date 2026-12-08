import CryptoKit
import Darwin
import Foundation

/// One pinned release of the App Store Connect CLI
/// (https://github.com/rorkai/App-Store-Connect-CLI, MIT): version plus one
/// download URL and SHA-256 per CPU architecture.
struct ASCCLIRelease: Sendable, Equatable {
    struct Asset: Sendable, Equatable {
        let url: URL
        /// Lowercase hex SHA-256 of the file at `url`.
        let sha256: String
    }

    enum Architecture: String, Sendable {
        case arm64
        case amd64

        static var current: Architecture {
            #if arch(arm64)
            return .arm64
            #else
            return .amd64
            #endif
        }
    }

    let version: String
    let assets: [Architecture: Asset]

    /// The release Blitz installs at `~/.blitz/bin/asc-real`.
    ///
    /// To move the pin: pick a release on
    /// https://github.com/rorkai/App-Store-Connect-CLI/releases, take the two
    /// macOS binaries (`asc_<version>_macOS_arm64`, `asc_<version>_macOS_amd64`)
    /// and their lines from that release's checksums file, update the three
    /// values below, then re-check docs/asc.md ("Moving the pin"). Never point
    /// this at "latest".
    static let pinned = ASCCLIRelease(
        version: "7.16.0",
        assets: [
            .arm64: Asset(
                url: URL(string: "https://github.com/rorkai/App-Store-Connect-CLI/releases/download/7.16.0/asc_7.16.0_macOS_arm64")!,
                sha256: "04e9de1cedb3f9fd848124264f7ee3cf3f1bfcdc001c9bbf987e5476d09da23c"
            ),
            .amd64: Asset(
                url: URL(string: "https://github.com/rorkai/App-Store-Connect-CLI/releases/download/7.16.0/asc_7.16.0_macOS_amd64")!,
                sha256: "26514b5db3fb0194f5798de8f1d6da899fa1d74c2bc65f36d4cd82e7117b86b0"
            ),
        ]
    )

    /// Commit of https://github.com/rorkai/app-store-connect-cli-skills that
    /// Blitz copies agent skills from (`ASCSkillsCheckout`). The skills call
    /// the CLI, so bump this together with `pinned`: take the skills repo's
    /// default-branch head (`git ls-remote <repo> HEAD`) when moving the CLI
    /// pin. Full 40-character SHA. Set 2026-12-08 (head of main that day).
    static let pinnedSkillsCommit = "945adb1c60371a792bf10c7fdc2c4dbae3d5795f"
}

/// Installs the pinned `asc` release at `~/.blitz/bin/asc-real`, where
/// `ASCCLI` and the `~/.blitz/bin/asc` shim look first. Runs in the background
/// at launch. Downloads to a staging file in the same folder, checks SHA-256,
/// checks that `--version` reports the pinned version, then renames it over
/// `asc-real` and writes the marker `~/.blitz/bin/.asc-version`. Any failure
/// leaves the previous `asc-real` in place. One install runs at a time.
actor ASCCLIInstaller {
    enum Outcome: Sendable, Equatable {
        case alreadyInstalled
        case installed(version: String)
        case failed(reason: String)
    }

    /// Fetches `source` and leaves its bytes in the file at `destination`.
    typealias Download = @Sendable (_ source: URL, _ destination: URL) async throws -> Void
    /// Runs `<binary> --version` and returns stdout, or nil when it fails.
    typealias VersionProbe = @Sendable (_ binaryPath: String) async -> String?

    static let shared = ASCCLIInstaller()

    static let markerName = ".asc-version"
    static let stagingPrefix = ".asc-real.download-"

    let blitzRoot: URL
    let release: ASCCLIRelease
    let architecture: ASCCLIRelease.Architecture
    private let download: Download
    private let probeVersion: VersionProbe
    private var running: Task<Outcome, Never>?

    init(
        blitzRoot: URL = BlitzPaths.root,
        release: ASCCLIRelease = .pinned,
        architecture: ASCCLIRelease.Architecture = .current,
        download: @escaping Download = ASCCLIInstaller.urlSessionDownload,
        probeVersion: @escaping VersionProbe = ASCCLIInstaller.runVersion
    ) {
        self.blitzRoot = blitzRoot
        self.release = release
        self.architecture = architecture
        self.download = download
        self.probeVersion = probeVersion
    }

    nonisolated var binDirectory: URL { blitzRoot.appendingPathComponent("bin", isDirectory: true) }
    nonisolated var binaryURL: URL { binDirectory.appendingPathComponent(ASCCLI.managedBinaryName) }
    nonisolated var markerURL: URL { binDirectory.appendingPathComponent(Self.markerName) }

    /// Installs the pinned release unless the marker already names it and
    /// `asc-real` is executable. Concurrent callers share one install.
    @discardableResult
    func ensureInstalled() async -> Outcome {
        await startIfNeeded().value
    }

    /// Like `ensureInstalled`, but returns after `timeout` seconds while the
    /// install goes on in the background. Used by `ASCCLI.run`, so an upload
    /// also retries an install that failed at launch (offline, say).
    func ensureInstalled(waitingAtMost timeout: TimeInterval) async {
        if running == nil && isCurrent() { return }
        _ = startIfNeeded()
        // Poll rather than race the task: awaiting `task.value` in a child
        // task cannot be cancelled, so a task group would wait it out.
        let deadline = Date().addingTimeInterval(timeout)
        while running != nil, Date() < deadline {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    private func startIfNeeded() -> Task<Outcome, Never> {
        if let running { return running }
        let task = Task {
            let outcome = await self.install()
            self.finish(outcome)
            return outcome
        }
        running = task
        return task
    }

    private func finish(_ outcome: Outcome) {
        running = nil
        switch outcome {
        case .alreadyInstalled:
            break
        case .installed(let version):
            log("installed asc \(version) at \(binaryURL.path)")
        case .failed(let reason):
            log("asc \(release.version) not installed: \(reason)")
        }
    }

    nonisolated func isCurrent(fileManager: FileManager = .default) -> Bool {
        guard let data = try? Data(contentsOf: markerURL),
              let marker = String(data: data, encoding: .utf8) else { return false }
        return marker.trimmingCharacters(in: .whitespacesAndNewlines) == release.version
            && fileManager.isExecutableFile(atPath: binaryURL.path)
    }

    private func install() async -> Outcome {
        let fileManager = FileManager.default
        if isCurrent(fileManager: fileManager) {
            return .alreadyInstalled
        }
        guard let asset = release.assets[architecture] else {
            return .failed(reason: "no \(architecture.rawValue) build in the pinned release")
        }

        do {
            try fileManager.createDirectory(
                at: binDirectory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            return .failed(reason: "cannot create \(binDirectory.path): \(error.localizedDescription)")
        }
        removeStaleStagingFiles(fileManager: fileManager)

        let staging = binDirectory.appendingPathComponent(Self.stagingPrefix + UUID().uuidString)
        defer { try? fileManager.removeItem(at: staging) }

        do {
            try await download(asset.url, staging)
        } catch {
            return .failed(reason: "download of \(asset.url.absoluteString) failed: \(error.localizedDescription)")
        }

        guard let digest = Self.sha256Hex(of: staging) else {
            return .failed(reason: "cannot read the downloaded file")
        }
        guard digest == asset.sha256.lowercased() else {
            return .failed(reason: "checksum mismatch: expected \(asset.sha256), got \(digest)")
        }

        guard chmod(staging.path, 0o755) == 0 else {
            return .failed(reason: "chmod failed: \(String(cString: strerror(errno)))")
        }
        // URLSession does not quarantine downloads for this (unsandboxed) app
        // and the binary is notarized, so this is only a safeguard.
        removexattr(staging.path, "com.apple.quarantine", 0)

        guard let output = await probeVersion(staging.path) else {
            return .failed(reason: "the downloaded binary did not run")
        }
        let reported = output.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
        guard reported == release.version else {
            return .failed(reason: "the downloaded binary reports version \"\(reported)\", expected \(release.version)")
        }

        guard rename(staging.path, binaryURL.path) == 0 else {
            return .failed(reason: "cannot replace \(binaryURL.path): \(String(cString: strerror(errno)))")
        }
        do {
            try Data((release.version + "\n").utf8).write(to: markerURL, options: .atomic)
        } catch {
            // asc-real is the pinned version; without a marker the next launch
            // downloads it again.
            return .failed(reason: "installed, but cannot write \(markerURL.path): \(error.localizedDescription)")
        }
        return .installed(version: release.version)
    }

    private func removeStaleStagingFiles(fileManager: FileManager) {
        let names = (try? fileManager.contentsOfDirectory(atPath: binDirectory.path)) ?? []
        for name in names where name.hasPrefix(Self.stagingPrefix) {
            try? fileManager.removeItem(at: binDirectory.appendingPathComponent(name))
        }
    }

    private func log(_ message: String) {
        BlitzLaunchLog.append("[\(ISO8601DateFormatter().string(from: Date()))] [ASC-CLI] \(message)\n")
    }

    static func sha256Hex(of url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        do {
            // read(upToCount:) returns nil or empty data at end of file.
            while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
                hasher.update(data: chunk)
            }
        } catch {
            return nil
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Longest the whole download may take. `URLRequest.timeoutInterval` is only an
    /// idle timeout and `URLSession.shared` allows 7 days in total, so a slow-drip
    /// server could keep the install (and every `ASCCLI.run` waiting on it) busy.
    static let downloadResourceTimeout: TimeInterval = 5 * 60
    static let downloadIdleTimeout: TimeInterval = 60

    static let downloadSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = downloadIdleTimeout
        configuration.timeoutIntervalForResource = downloadResourceTimeout
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration)
    }()

    static let urlSessionDownload: Download = { source, destination in
        var request = URLRequest(url: source)
        request.timeoutInterval = downloadIdleTimeout
        let (temporary, response) = try await downloadSession.download(for: request)
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw ASCCLIInstallerError.httpStatus(status)
        }
        try FileManager.default.moveItem(at: temporary, to: destination)
    }

    static let runVersion: VersionProbe = { path in
        guard let captured = try? await ProcessRunner.capture(
            path,
            arguments: ["--version"],
            environment: ["DO_NOT_TRACK": "1", "ASC_TELEMETRY_DISABLED": "1"],
            timeout: 30
        ), !captured.timedOut, captured.exitCode == 0 else {
            return nil
        }
        return captured.stdout
    }
}

enum ASCCLIInstallerError: LocalizedError {
    case httpStatus(Int)

    var errorDescription: String? {
        switch self {
        case .httpStatus(let status):
            return "HTTP status \(status)"
        }
    }
}
