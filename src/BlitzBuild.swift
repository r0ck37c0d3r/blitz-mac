import Foundation

/// Identity of the running build. `scripts/bundle.sh release` produces `Blitz.app`
/// (`com.blitz.macos`); `scripts/bundle.sh debug` produces `Blitz Dev.app`
/// (`com.blitz.macos.dev`). Anything else (e.g. `swift run`) has no bundle id.
enum BlitzBuild {
    static let releaseBundleIdentifier = "com.blitz.macos"
    static let devBundleIdentifier = "com.blitz.macos.dev"

    /// GitHub repository whose releases the auto-updater installs.
    static let updateRepository = "r0ck37c0d3r/blitz-mac"

    /// True for the release bundle id. `AutoUpdateManager.updateBlocker` adds the
    /// other conditions for self-updates (source repository, location, writable folder).
    static var isRelease: Bool {
        Bundle.main.bundleIdentifier == releaseBundleIdentifier
    }
}
