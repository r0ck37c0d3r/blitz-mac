import CryptoKit
import Foundation
import Testing
@testable import Blitz

private actor CallCounter {
    private(set) var count = 0
    func increment() { count += 1 }
}

private struct InstallerFixture {
    let root: URL
    let payload = Data("#!/bin/sh\necho fake asc\n".utf8)
    let counter = CallCounter()

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("asc-cli-installer-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    var binDirectory: URL { root.appendingPathComponent("bin", isDirectory: true) }
    var binaryURL: URL { binDirectory.appendingPathComponent("asc-real") }
    var markerURL: URL { binDirectory.appendingPathComponent(".asc-version") }

    var payloadSHA256: String {
        SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
    }

    func release(version: String = "9.9.9", sha256: String? = nil) -> ASCCLIRelease {
        ASCCLIRelease(
            version: version,
            asset: .init(url: URL(string: "https://example.invalid/asc_arm64")!, sha256: sha256 ?? payloadSHA256)
        )
    }

    func installer(
        release: ASCCLIRelease,
        reportedVersion: String? = "9.9.9 (commit: abc1234, date: 2026-01-01T00:00:00Z)",
        downloadDelay: UInt64 = 0,
        downloadError: Error? = nil
    ) -> ASCCLIInstaller {
        let payload = payload
        let counter = counter
        return ASCCLIInstaller(
            blitzRoot: root,
            release: release,
            download: { _, destination in
                await counter.increment()
                if downloadDelay > 0 { try await Task.sleep(nanoseconds: downloadDelay) }
                if let downloadError { throw downloadError }
                try payload.write(to: destination)
            },
            probeVersion: { _ in reportedVersion }
        )
    }

    func installOld() throws {
        try FileManager.default.createDirectory(at: binDirectory, withIntermediateDirectories: true)
        try Data("old binary".utf8).write(to: binaryURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binaryURL.path)
        try Data("1.0.0\n".utf8).write(to: markerURL)
    }

    func stagingFiles() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: binDirectory.path)) ?? [])
            .filter { $0.hasPrefix(ASCCLIInstaller.stagingPrefix) }
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }
}

@Test func ascCLIInstallerInstallsWhenChecksumMatches() async throws {
    let fixture = try InstallerFixture()
    defer { fixture.cleanup() }
    try fixture.installOld()

    let outcome = await fixture.installer(release: fixture.release()).ensureInstalled()

    #expect(outcome == .installed(version: "9.9.9"))
    #expect(try Data(contentsOf: fixture.binaryURL) == fixture.payload)
    #expect(FileManager.default.isExecutableFile(atPath: fixture.binaryURL.path))
    #expect(try String(contentsOf: fixture.markerURL, encoding: .utf8) == "9.9.9\n")
    #expect(fixture.stagingFiles().isEmpty)
}

@Test func ascCLIInstallerKeepsOldBinaryOnChecksumMismatch() async throws {
    let fixture = try InstallerFixture()
    defer { fixture.cleanup() }
    try fixture.installOld()

    let release = fixture.release(sha256: String(repeating: "0", count: 64))
    let outcome = await fixture.installer(release: release).ensureInstalled()

    guard case .failed(let reason) = outcome else {
        Issue.record("expected failure, got \(outcome)")
        return
    }
    #expect(reason.contains("checksum mismatch"))
    #expect(try String(contentsOf: fixture.binaryURL, encoding: .utf8) == "old binary")
    #expect(try String(contentsOf: fixture.markerURL, encoding: .utf8) == "1.0.0\n")
    #expect(fixture.stagingFiles().isEmpty)
}

@Test func ascCLIInstallerSkipsWhenMarkerMatches() async throws {
    let fixture = try InstallerFixture()
    defer { fixture.cleanup() }
    try fixture.installOld()

    let outcome = await fixture.installer(release: fixture.release(version: "1.0.0")).ensureInstalled()

    #expect(outcome == .alreadyInstalled)
    #expect(await fixture.counter.count == 0)
    #expect(try String(contentsOf: fixture.binaryURL, encoding: .utf8) == "old binary")
}

@Test func ascCLIInstallerReinstallsWhenMarkerMatchesButBinaryIsMissing() async throws {
    let fixture = try InstallerFixture()
    defer { fixture.cleanup() }
    try fixture.installOld()
    try FileManager.default.removeItem(at: fixture.binaryURL)

    let outcome = await fixture.installer(
        release: fixture.release(version: "1.0.0"),
        reportedVersion: "1.0.0"
    ).ensureInstalled()

    #expect(outcome == .installed(version: "1.0.0"))
    #expect(await fixture.counter.count == 1)
}

@Test func ascCLIInstallerRejectsBinaryReportingAnotherVersion() async throws {
    let fixture = try InstallerFixture()
    defer { fixture.cleanup() }
    try fixture.installOld()

    let wrongVersion = await fixture.installer(release: fixture.release(), reportedVersion: "9.9.10 (commit: x)")
        .ensureInstalled()
    let didNotRun = await fixture.installer(release: fixture.release(), reportedVersion: nil).ensureInstalled()

    guard case .failed(let wrongReason) = wrongVersion, case .failed(let runReason) = didNotRun else {
        Issue.record("expected failures, got \(wrongVersion) and \(didNotRun)")
        return
    }
    #expect(wrongReason.contains("9.9.10"))
    #expect(runReason.contains("did not run"))
    #expect(try String(contentsOf: fixture.binaryURL, encoding: .utf8) == "old binary")
    #expect(try String(contentsOf: fixture.markerURL, encoding: .utf8) == "1.0.0\n")
    #expect(fixture.stagingFiles().isEmpty)
}

@Test func ascCLIInstallerKeepsOldBinaryWhenDownloadFails() async throws {
    let fixture = try InstallerFixture()
    defer { fixture.cleanup() }
    try fixture.installOld()

    let outcome = await fixture.installer(
        release: fixture.release(),
        downloadError: URLError(.notConnectedToInternet)
    ).ensureInstalled()

    guard case .failed(let reason) = outcome else {
        Issue.record("expected failure, got \(outcome)")
        return
    }
    #expect(reason.contains("download"))
    #expect(try String(contentsOf: fixture.binaryURL, encoding: .utf8) == "old binary")
}

@Test func ascCLIInstallerRunsOneInstallForConcurrentCallers() async throws {
    let fixture = try InstallerFixture()
    defer { fixture.cleanup() }

    let installer = fixture.installer(release: fixture.release(), downloadDelay: 100_000_000)
    async let first = installer.ensureInstalled()
    async let second = installer.ensureInstalled()
    async let bounded: Void = installer.ensureInstalled(waitingAtMost: 5)
    let outcomes = await [first, second]
    _ = await bounded

    #expect(outcomes == [.installed(version: "9.9.9"), .installed(version: "9.9.9")])
    #expect(await fixture.counter.count == 1)
}

@Test func ascCLIInstallerBoundedWaitReturnsBeforeSlowInstallFinishes() async throws {
    let fixture = try InstallerFixture()
    defer { fixture.cleanup() }

    let installer = fixture.installer(release: fixture.release(), downloadDelay: 2_000_000_000)
    let start = Date()
    await installer.ensureInstalled(waitingAtMost: 0.1)
    #expect(Date().timeIntervalSince(start) < 1.5)
    #expect(await installer.ensureInstalled() == .installed(version: "9.9.9"))
    #expect(await fixture.counter.count == 1)
}

@Test func ascCLIPinnedReleaseIsTheArm64Binary() {
    let pinned = ASCCLIRelease.pinned
    let asset = pinned.asset
    #expect(asset.url.scheme == "https")
    #expect(asset.url.host == "github.com")
    #expect(asset.url.path.contains("/rorkai/App-Store-Connect-CLI/releases/download/\(pinned.version)/"))
    #expect(asset.url.lastPathComponent == "asc_\(pinned.version)_macOS_arm64")
    #expect(asset.sha256.count == 64)
}

@Test func ascCLIRunDropsCredentialOverridesFromEnvironment() {
    let inherited = [
        "ASC_KEY_ID": "x", "ASC_ISSUER_ID": "x", "ASC_KEY_TYPE": "x",
        "ASC_PRIVATE_KEY": "x", "ASC_PRIVATE_KEY_PATH": "x", "ASC_PRIVATE_KEY_B64": "x",
        "ASC_BEARER_TOKEN": "x", "ASC_BEARER_TOKEN_COMMAND": "x",
        "ASC_PROFILE": "x", "ASC_STRICT_AUTH": "x",
        "ASC_APP_ID": "x", "PATH": "/usr/bin", "HOME": "/tmp",
    ]
    #expect(ASCCLI.credentialOverrides(in: inherited) == [
        "ASC_KEY_ID", "ASC_ISSUER_ID", "ASC_KEY_TYPE",
        "ASC_PRIVATE_KEY", "ASC_PRIVATE_KEY_PATH", "ASC_PRIVATE_KEY_B64",
        "ASC_BEARER_TOKEN", "ASC_BEARER_TOKEN_COMMAND",
        "ASC_PROFILE", "ASC_STRICT_AUTH",
    ])

    #expect(ASCCLI.unsetVariables(in: inherited) == ASCCLI.credentialOverrides(in: inherited))

    let withTimeouts = inherited.merging([
        "ASC_TIMEOUT": "2h", "ASC_TIMEOUT_SECONDS": "7200",
        "ASC_UPLOAD_TIMEOUT": "2h", "ASC_UPLOAD_TIMEOUT_SECONDS": "7200",
    ]) { _, new in new }
    #expect(ASCCLI.unsetVariables(in: withTimeouts) == ASCCLI.credentialOverrides(in: inherited).union([
        "ASC_TIMEOUT", "ASC_TIMEOUT_SECONDS", "ASC_UPLOAD_TIMEOUT", "ASC_UPLOAD_TIMEOUT_SECONDS",
    ]))

    let environment = ASCCLI.environment(blitzRoot: URL(fileURLWithPath: "/tmp/blitz-root"))
    #expect(environment["ASC_CONFIG_PATH"] == "/tmp/blitz-root/asc-agent/config.json")
    #expect(environment["ASC_BYPASS_KEYCHAIN"] == "1")
    #expect(environment["DO_NOT_TRACK"] == "1")
}

@Test func processRunnerCaptureRemovesUnsetVariables() async throws {
    let name = "BLITZ_TEST_UNSET_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
    setenv(name, "inherited", 1)
    defer { unsetenv(name) }

    let kept = try await ProcessRunner.capture("/usr/bin/env", environment: ["BLITZ_TEST_ADDED": "1"], timeout: 10)
    let removed = try await ProcessRunner.capture("/usr/bin/env", unsetting: [name], timeout: 10)

    #expect(kept.stdout.contains("\(name)=inherited"))
    #expect(!removed.stdout.contains(name))
}

/// Downloads the pinned release from GitHub into a temporary root (never
/// `~/.blitz`), checks it and runs `--version`. Off by default (network):
/// `BLITZ_ASC_CLI_LIVE=1 swift test --filter ascCLIInstallerLiveDownload`.
@Test(.enabled(if: ProcessInfo.processInfo.environment["BLITZ_ASC_CLI_LIVE"] == "1"))
func ascCLIInstallerLiveDownload() async throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("asc-cli-installer-live-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let installer = ASCCLIInstaller(blitzRoot: root)
    #expect(await installer.ensureInstalled() == .installed(version: ASCCLIRelease.pinned.version))
    #expect(await installer.ensureInstalled() == .alreadyInstalled)

    let attributes = try FileManager.default.attributesOfItem(atPath: installer.binaryURL.path)
    #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o755)
    #expect(getxattr(installer.binaryURL.path, "com.apple.quarantine", nil, 0, 0, 0) < 0)
}

@Test func ascCLIInstallerDownloadSessionCapsTotalDownloadTime() {
    let configuration = ASCCLIInstaller.downloadSession.configuration
    #expect(configuration.timeoutIntervalForResource == ASCCLIInstaller.downloadResourceTimeout)
    #expect(ASCCLIInstaller.downloadResourceTimeout <= 5 * 60)
    #expect(configuration.timeoutIntervalForRequest == ASCCLIInstaller.downloadIdleTimeout)
}

@Test func ascCLIInstallerKeepsRecentStagingFilesOfAnotherDownload() async throws {
    let fixture = try InstallerFixture()
    defer { fixture.cleanup() }
    try fixture.installOld()
    let fm = FileManager.default
    let recent = fixture.binDirectory.appendingPathComponent(ASCCLIInstaller.stagingPrefix + "other-app")
    let stale = fixture.binDirectory.appendingPathComponent(ASCCLIInstaller.stagingPrefix + "killed-run")
    try Data("partial".utf8).write(to: recent)
    try Data("partial".utf8).write(to: stale)
    let old = Date().addingTimeInterval(-ASCCLIInstaller.staleStagingAge - 60)
    try fm.setAttributes([.modificationDate: old], ofItemAtPath: stale.path)

    let outcome = await fixture.installer(release: fixture.release()).ensureInstalled()

    #expect(outcome == .installed(version: "9.9.9"))
    #expect(fixture.stagingFiles() == [recent.lastPathComponent])
}
