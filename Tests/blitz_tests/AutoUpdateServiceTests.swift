import Foundation
import Testing
@testable import Blitz

@Test func testUpdateDownloadsMustComeFromTheForkReleases() {
    #expect(AutoUpdateManager.isTrustedDownloadURL(
        "https://github.com/r0ck37c0d3r/blitz-mac/releases/download/v1.0.0/Blitz.app.zip"))
    #expect(!AutoUpdateManager.isTrustedDownloadURL(
        "https://github.com/blitzdotdev/blitz-mac/releases/download/v1.0.0/Blitz.app.zip"))
    #expect(!AutoUpdateManager.isTrustedDownloadURL(
        "http://github.com/r0ck37c0d3r/blitz-mac/releases/download/v1.0.0/Blitz.app.zip"))
    #expect(!AutoUpdateManager.isTrustedDownloadURL(
        "https://example.com/r0ck37c0d3r/blitz-mac/releases/download/v1.0.0/Blitz.app.zip"))
}

@Test func testUpdateAssetSelectionSkipsUntrustedAndPkgAndPicksThisArchitecture() {
    let base = "https://github.com/r0ck37c0d3r/blitz-mac/releases/download/v1.0.0/"
    let assets: [[String: Any]] = [
        ["name": "Blitz-x86_64.app.zip", "browser_download_url": base + "Blitz-x86_64.app.zip"],
        ["name": "Blitz.app.zip", "browser_download_url": "https://evil.example/Blitz.app.zip"],
        ["name": "Blitz.app.zip", "browser_download_url": base + "Blitz.app.zip"],
        ["name": "Blitz-1.0.0.pkg", "browser_download_url": base + "Blitz-1.0.0.pkg"],
    ]
    let selected = AutoUpdateManager.selectAsset(from: assets)
    #if arch(x86_64)
    #expect(selected?.filename == "Blitz-x86_64.app.zip")
    #else
    #expect(selected?.url == base + "Blitz.app.zip")
    #endif
    #expect(AutoUpdateManager.selectAsset(from: [assets[1]]) == nil)
    // A release with only a pkg offers nothing: the updater never installs a pkg.
    #expect(AutoUpdateManager.selectAsset(from: [assets[3]]) == nil)
}

@Test func testReleaseTagMustBeAPlainVersion() {
    #expect(AutoUpdateManager.releaseVersion(fromTag: "v1.0.36") == "1.0.36")
    #expect(AutoUpdateManager.releaseVersion(fromTag: "1.0.36") == nil)
    #expect(AutoUpdateManager.releaseVersion(fromTag: "v1.0") == nil)
    #expect(AutoUpdateManager.releaseVersion(fromTag: "v1.0.36-beta") == nil)
    #expect(AutoUpdateManager.releaseVersion(fromTag: "v1..3") == nil)
    #expect(AutoUpdateManager.releaseVersion(fromTag: "v1.0.3; rm") == nil)
}

@Test func testTestHostIsNotTheReleaseBuild() {
    // swift test runs without the release bundle id, so updates stay off.
    #expect(!BlitzBuild.isRelease)
}

/// Makes `<root>/<folder>/<name>` with an executable Contents/Resources/install.sh.
private func makeApp(in root: URL, folder: String, name: String = "Blitz.app", installer: Bool = true) throws -> URL {
    let app = root.appendingPathComponent(folder).appendingPathComponent(name)
    let resources = app.appendingPathComponent("Contents/Resources")
    try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
    if installer {
        let script = resources.appendingPathComponent("install.sh")
        try "#!/bin/bash\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
    }
    return app
}

@Test func testUpdateBlockerAllowsOnlyAWritableForkReleaseOutsideBuildFolders() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("blitz-update-blocker-\(UUID().uuidString)")
    defer {
        try? FileManager.default.setAttributes([.posixPermissions: 0o755],
                                               ofItemAtPath: root.appendingPathComponent("ReadOnly").path)
        try? FileManager.default.removeItem(at: root)
    }
    let repo = BlitzBuild.updateRepository
    let release = BlitzBuild.releaseBundleIdentifier

    let good = try makeApp(in: root, folder: "Applications")
    #expect(AutoUpdateManager.updateBlocker(bundleURL: good, bundleIdentifier: release, sourceRepository: repo) == nil)

    // Dev bundle id, missing or foreign source marker.
    #expect(AutoUpdateManager.updateBlocker(bundleURL: good, bundleIdentifier: BlitzBuild.devBundleIdentifier,
                                            sourceRepository: repo) != nil)
    #expect(AutoUpdateManager.updateBlocker(bundleURL: good, bundleIdentifier: release, sourceRepository: nil) != nil)
    #expect(AutoUpdateManager.updateBlocker(bundleURL: good, bundleIdentifier: release,
                                            sourceRepository: "blitzdotdev/blitz-mac") != nil)

    // `./run.sh release` output.
    let built = try makeApp(in: root, folder: "checkout/.build")
    #expect(AutoUpdateManager.updateBlocker(bundleURL: built, bundleIdentifier: release, sourceRepository: repo) != nil)

    // install.sh only installs Blitz.app.
    let renamed = try makeApp(in: root, folder: "Other", name: "Blitz 2.app")
    #expect(AutoUpdateManager.updateBlocker(bundleURL: renamed, bundleIdentifier: release, sourceRepository: repo) != nil)

    // No installer in the bundle (an app built before it shipped one).
    let bare = try makeApp(in: root, folder: "Bare", installer: false)
    #expect(AutoUpdateManager.updateBlocker(bundleURL: bare, bundleIdentifier: release, sourceRepository: repo) != nil)

    // A folder the user cannot write to.
    let readOnly = try makeApp(in: root, folder: "ReadOnly")
    try FileManager.default.setAttributes([.posixPermissions: 0o555],
                                          ofItemAtPath: readOnly.deletingLastPathComponent().path)
    #expect(AutoUpdateManager.updateBlocker(bundleURL: readOnly, bundleIdentifier: release, sourceRepository: repo) != nil)
}

@Test func testInstallerInvocationTargetsTheRunningAppsFolder() {
    let invocation = AutoUpdateManager.installerInvocation(
        version: "1.2.3",
        installDirectory: URL(fileURLWithPath: "/Users/someone/Applications"),
        environment: ["HOME": "/Users/someone", "BLITZ_HOME": "/tmp/x", "BLITZ_RELEASE_BASE_URL": "file:///tmp",
                      "BLITZ_SETUP_SCRIPT": "/tmp/s", "BLITZ_SETUP_NO_LAUNCH": "1", "PATH": "/opt/evil"]
    )
    #expect(invocation.arguments == ["--version", "v1.2.3", "--open"])
    #expect(invocation.environment["BLITZ_INSTALL_DIR"] == "/Users/someone/Applications")
    #expect(invocation.environment["BLITZ_UPDATE_CONTEXT"] == "auto-update")
    #expect(invocation.environment["PATH"] == "/usr/bin:/bin:/usr/sbin:/sbin")
    #expect(invocation.environment["HOME"] == "/Users/someone")
    for key in ["BLITZ_HOME", "BLITZ_RELEASE_BASE_URL", "BLITZ_SETUP_SCRIPT", "BLITZ_SETUP_NO_LAUNCH"] {
        #expect(invocation.environment[key] == nil)
    }
}

@Test func testInstallerLogFollowing() {
    let log = """
    === Blitz update 1.0.35 -> 1.0.36 ===
    ==> Checking this Mac
        macOS 26.1, arm64
    ==> Downloading Blitz.app.zip from release v1.0.36
    """
    #expect(AutoUpdateManager.lastStep(inLog: log) == .downloading)
    #expect(AutoUpdateManager.lastStep(inLog: log + "\n==> Checking the download\n") == .installing)
    #expect(AutoUpdateManager.lastStep(inLog: log + "\n==> Installing to /Applications/Blitz.app\n") == .installing)
    #expect(AutoUpdateManager.lastStep(inLog: log
        + "\n==> Installing to /Applications/Blitz.app\n==> Quitting Blitz (running from /Applications/Blitz.app)\n")
        == .quitting)
    #expect(AutoUpdateManager.lastStep(inLog: "") == nil)

    let failed = log + "\nError: checksum mismatch for Blitz.app.zip (expected a, got b). Nothing was installed.\n"
    #expect(AutoUpdateManager.lastError(inLog: failed)
        == "checksum mismatch for Blitz.app.zip (expected a, got b). Nothing was installed.")
    #expect(AutoUpdateManager.lastError(inLog: log) == nil)
}
