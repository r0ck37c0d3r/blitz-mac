import Foundation
import Testing
@testable import Blitz

// Every test uses its own AppleWebSessionConsent and temporary folders: nothing here
// reads or writes the real ~/.blitz, the real settings or the Keychain, and no
// request leaves the process (the consent check runs before any URLSession call).

private func makeTempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("blitz-consent-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private let irisURL = URL(string: "https://appstoreconnect.apple.com/iris/v1/apps/1/resolutionCenterThreads")!

// MARK: - IrisService

@Test func irisRequestIsNotBuiltWhileConsentIsOff() {
    let off = AppleWebSessionConsent(allowed: false)
    #expect(IrisService.makeRequest(url: irisURL, cookieHeader: "a=b", consent: off) == nil)

    let on = AppleWebSessionConsent(allowed: true)
    let request = IrisService.makeRequest(url: irisURL, cookieHeader: "a=b", consent: on)
    #expect(request?.value(forHTTPHeaderField: "Cookie") == "a=b")
}

@Test func irisGetOnceSendsNothingWhileConsentIsOff() async {
    let result = await IrisService.getOnce(
        irisURL.absoluteString,
        cookieHeader: "a=b",
        consent: AppleWebSessionConsent(allowed: false)
    )
    #expect(result == nil)
}

// MARK: - Session file

@Test func webSessionFileIsNotWrittenAndIsDeletedWhileConsentIsOff() throws {
    let root = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: root) }
    let consent = AppleWebSessionConsent(allowed: true)
    let bridge = ASCAuthBridge(blitzRoot: root, webSessionConsent: consent)

    try bridge.syncWebSession(Data(#"{"version":1}"#.utf8))
    #expect(FileManager.default.fileExists(atPath: bridge.webSessionURL.path))

    consent.isAllowed = false
    try bridge.syncWebSession(Data(#"{"version":2}"#.utf8))
    #expect(!FileManager.default.fileExists(atPath: bridge.webSessionURL.path))

    try bridge.syncWebSession(Data(#"{"version":3}"#.utf8))
    #expect(!FileManager.default.fileExists(atPath: bridge.webSessionURL.path))
}

// MARK: - asc_web_auth decisions

@Test func webAuthPlanShowsNoticeWhenConsentIsOff() {
    #expect(AppleWebAuthPlan.plan(consentAllowed: false, hasStoredSession: true, forceLogin: false) == .showSheet(notice: true))
    #expect(AppleWebAuthPlan.plan(consentAllowed: false, hasStoredSession: false, forceLogin: false) == .showSheet(notice: true))
    #expect(AppleWebAuthPlan.plan(consentAllowed: false, hasStoredSession: true, forceLogin: true) == .showSheet(notice: true))
}

@Test func webAuthPlanReusesStoredSessionWhenConsentIsOn() {
    #expect(AppleWebAuthPlan.plan(consentAllowed: true, hasStoredSession: true, forceLogin: false) == .reuseStoredSession)
}

@Test func webAuthPlanSignsInWithoutNoticeWhenOnAndNoSessionOrForced() {
    #expect(AppleWebAuthPlan.plan(consentAllowed: true, hasStoredSession: false, forceLogin: false) == .showSheet(notice: false))
    #expect(AppleWebAuthPlan.plan(consentAllowed: true, hasStoredSession: true, forceLogin: true) == .showSheet(notice: false))
}

@Test func webAuthDeclinedPayloadTellsAgentToStop() {
    let payload = AppleWebAuthResult.declined.mcpPayload
    #expect(payload["success"] as? Bool == false)
    #expect(payload["declined"] as? Bool == true)
    let message = payload["message"] as? String ?? ""
    #expect(message.contains("answered Not Now") && message.contains("not a timeout"))
    #expect(message.contains("Do not look for another way"))
}

@Test func webAuthSignedInPayloadReportsReuse() {
    let reused = AppleWebAuthResult.signedIn(email: nil, reused: true).mcpPayload
    #expect(reused["success"] as? Bool == true)
    #expect(reused["reusedExistingSession"] as? Bool == true)
    #expect((reused["message"] as? String ?? "").contains("forceLogin"))

    let fresh = AppleWebAuthResult.signedIn(email: nil, reused: false).mcpPayload
    #expect(fresh["success"] as? Bool == true)
    #expect(fresh["reusedExistingSession"] as? Bool == false)

    let cancelled = AppleWebAuthResult.cancelled.mcpPayload
    #expect(cancelled["success"] as? Bool == false)
    #expect(cancelled["cancelled"] as? Bool == true)
}

// MARK: - Settings

@MainActor
@Test func appleWebSessionSettingDefaultsOffAndRoundTrips() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("settings.json")

    // An existing settings file without the key: off.
    try Data(#"{"showCursor": false}"#.utf8).write(to: url)
    let consent = AppleWebSessionConsent(allowed: true)
    let settings = SettingsService(settingsURL: url, webSessionConsent: consent)
    #expect(settings.appleWebSessionAllowed == false)
    #expect(consent.isAllowed == false)
    #expect(settings.showCursor == false)

    settings.setAppleWebSessionAllowed(true)
    #expect(consent.isAllowed == true)

    let reloadedConsent = AppleWebSessionConsent(allowed: false)
    let reloaded = SettingsService(settingsURL: url, webSessionConsent: reloadedConsent)
    #expect(reloaded.appleWebSessionAllowed == true)
    #expect(reloadedConsent.isAllowed == true)

    reloaded.setAppleWebSessionAllowed(false)
    let again = SettingsService(settingsURL: url, webSessionConsent: AppleWebSessionConsent(allowed: true))
    #expect(again.appleWebSessionAllowed == false)
}

@MainActor
@Test func appleWebSessionSettingIsOffWithoutSettingsFile() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let consent = AppleWebSessionConsent(allowed: true)
    let settings = SettingsService(
        settingsURL: dir.appendingPathComponent("settings.json"),
        webSessionConsent: consent
    )
    #expect(settings.appleWebSessionAllowed == false)
    #expect(consent.isAllowed == false)
}
