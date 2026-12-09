import Foundation

/// The user's choice about Apple ID web session features
/// (`SettingsService.appleWebSessionAllowed`, default off), mirrored here so code
/// off the main actor can check it. While it is off, `IrisService` builds no
/// request (it is the only code that puts the session cookie on one) and
/// `ASCAuthBridge.syncWebSession` deletes `~/.blitz/asc-agent/web-session.json`
/// instead of writing it.
final class AppleWebSessionConsent: @unchecked Sendable {
    static let shared = AppleWebSessionConsent()

    private let lock = NSLock()
    private var allowed: Bool

    init(allowed: Bool = false) {
        self.allowed = allowed
    }

    var isAllowed: Bool {
        get { lock.withLock { allowed } }
        set { lock.withLock { allowed = newValue } }
    }
}

/// The notice shown once before the Apple ID sign-in, and when the setting is turned on.
enum AppleWebSessionNotice {
    static let title = "Use your Apple ID session with Blitz"
    static let body = "Some actions, such as creating an app, attaching in-app purchases and reading App Review messages, are not part of Apple's official App Store Connect API. Blitz and your coding agents perform them with your Apple ID web session. Apple does not support automated use of these endpoints and may restrict accounts that use them. You can turn this off in Settings at any time."
    static let allowButton = "Allow and Continue"
    static let notNowButton = "Not Now"
}

/// What `asc_web_auth` (and a Sign In button) does, given the consent and the stored session.
enum AppleWebAuthPlan: Equatable {
    /// Consent is on and a session is stored: report success without a sheet.
    case reuseStoredSession
    /// Show the sheet; `notice` puts the consent notice in front of the sign-in.
    case showSheet(notice: Bool)

    static func plan(consentAllowed: Bool, hasStoredSession: Bool, forceLogin: Bool) -> AppleWebAuthPlan {
        guard consentAllowed else { return .showSheet(notice: true) }
        if hasStoredSession && !forceLogin { return .reuseStoredSession }
        return .showSheet(notice: false)
    }
}

/// How an Apple ID sign-in request ended.
enum AppleWebAuthResult: Equatable {
    case signedIn(email: String?, reused: Bool)
    /// The user chose Not Now on the consent notice.
    case declined
    /// The sheet was closed before a session was captured.
    case cancelled
    case failed(String)

    /// The `asc_web_auth` tool result.
    var mcpPayload: [String: Any] {
        switch self {
        case .signedIn(let email, let reused):
            return [
                "success": true,
                "email": email ?? "unknown",
                "reusedExistingSession": reused,
                "message": reused
                    ? "An Apple ID web session is already active and synced to ~/.blitz/asc-agent/web-session.json. If an iris request returns 401, call asc_web_auth with forceLogin: true."
                    : "Web session authenticated and synced to ~/.blitz/asc-agent/web-session.json. Skills that need the Apple ID web session can now run."
            ]
        case .declined:
            return [
                "success": false,
                "declined": true,
                "message": "The user answered Not Now when Blitz asked to turn on Apple ID web session features (this is the user's answer, not a timeout). Tell the user that this task needs them. Do not look for another way to use the Apple ID web session or Apple's internal App Store Connect endpoints."
            ]
        case .cancelled:
            return [
                "success": false,
                "cancelled": true,
                "message": "Web authentication was cancelled before a session was captured."
            ]
        case .failed(let message):
            return [
                "success": false,
                "cancelled": false,
                "message": message
            ]
        }
    }
}
