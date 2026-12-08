import Foundation
import Testing
@testable import Blitz

@Test @MainActor func testAppUpdateInstallScriptKeepsBundleGuardsAndFailsOnScriptErrors() {
    let zipPath = URL(fileURLWithPath: "/tmp/Blitz.app.zip")
    let script = AutoUpdateManager.appUpdateInstallScript(zipPath: zipPath)

    #expect(!script.contains("/usr/bin/codesign --verify --deep --strict"))
    #expect(!script.contains("/usr/sbin/spctl --assess --verbose=4"))
    #expect(script.contains("CFBundleIdentifier"))
    #expect(script.contains("Contents/MacOS/Blitz"))
    #expect(!script.contains("Contents/Helpers/ascd"))
    #expect(script.contains("BLITZ_UPDATE_CONTEXT='auto-update'"))
    #expect(!script.contains("PREINSTALL\\\" '' '' '/' >> \\\"$UPDATE_LOG\\\" 2>&1 || true"))
    #expect(!script.contains("POSTINSTALL\\\" '' '' '/' >> \\\"$UPDATE_LOG\\\" 2>&1 || true"))
}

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

@Test func testUpdateAssetSelectionSkipsUntrustedAndPicksThisArchitecture() {
    let base = "https://github.com/r0ck37c0d3r/blitz-mac/releases/download/v1.0.0/"
    let assets: [[String: Any]] = [
        ["name": "Blitz-1.0.0-x86_64.app.zip", "browser_download_url": base + "Blitz-1.0.0-x86_64.app.zip"],
        ["name": "Blitz.app.zip", "browser_download_url": "https://evil.example/Blitz.app.zip"],
        ["name": "Blitz.app.zip", "browser_download_url": base + "Blitz.app.zip"],
        ["name": "Blitz-1.0.0.pkg", "browser_download_url": base + "Blitz-1.0.0.pkg"],
    ]
    let selected = AutoUpdateManager.selectAsset(from: assets)
    #if arch(x86_64)
    #expect(selected?.filename == "Blitz-1.0.0-x86_64.app.zip")
    #else
    #expect(selected?.url == base + "Blitz.app.zip")
    #endif
    #expect(AutoUpdateManager.selectAsset(from: [assets[1]]) == nil)
}

@Test func testTestHostIsNotTheReleaseBuild() {
    // swift test runs without the release bundle id, so updates stay off.
    #expect(!BlitzBuild.isRelease)
}
