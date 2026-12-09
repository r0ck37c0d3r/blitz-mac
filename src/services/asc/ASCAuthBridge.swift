import Foundation

struct ASCAuthBridge {
    static let managedProfileName = "BlitzKey"

    let blitzRoot: URL
    let fileManager: FileManager
    let webSessionConsent: AppleWebSessionConsent

    init(
        blitzRoot: URL = BlitzPaths.root,
        fileManager: FileManager = .default,
        webSessionConsent: AppleWebSessionConsent = .shared
    ) {
        self.blitzRoot = blitzRoot
        self.fileManager = fileManager
        self.webSessionConsent = webSessionConsent
    }

    var bridgeDirectory: URL {
        blitzRoot.appendingPathComponent("asc-agent", isDirectory: true)
    }

    var binDirectory: URL {
        blitzRoot.appendingPathComponent("bin", isDirectory: true)
    }

    var configURL: URL {
        bridgeDirectory.appendingPathComponent("config.json")
    }

    var privateKeyURL: URL {
        bridgeDirectory.appendingPathComponent("AuthKey_\(Self.managedProfileName).p8")
    }

    /// Blitz's settings file; the shim reads `appleWebSessionAllowed` from it.
    var settingsURL: URL {
        blitzRoot.appendingPathComponent("settings.json")
    }

    var webSessionURL: URL {
        bridgeDirectory.appendingPathComponent("web-session.json")
    }

    var ascWrapperURL: URL {
        binDirectory.appendingPathComponent("asc")
    }

    func environmentOverrides(
        forLaunchPath launchPath: String?,
        baseEnvironment: [String: String]? = nil
    ) -> [String: String] {
        guard shouldInjectEnvironment(forLaunchPath: launchPath) else {
            return [:]
        }

        prepareEnvironment()
        let currentPath = baseEnvironment?["PATH"]
            ?? ProcessInfo.processInfo.environment["PATH"]
            ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        return [
            "PATH": "\(binDirectory.path):\(currentPath)",
        ]
    }

    /// Shell assignments to put in front of an agent command typed into an
    /// external terminal (`PATH='~/.blitz/bin':"$PATH" claude`), so only the
    /// agent process sees them. Same rule as `environmentOverrides`; they hold
    /// no secrets. Works in bash, zsh and fish 3.1+ (fish joins a quoted
    /// `$PATH` with colons).
    func agentCommandAssignments(forLaunchPath launchPath: String?) -> [String] {
        guard shouldInjectEnvironment(forLaunchPath: launchPath) else {
            return []
        }

        prepareEnvironment()
        return [
            "PATH=\(shellQuote(binDirectory.path)):\"$PATH\"",
        ]
    }

    func syncStoredCredentials() throws {
        try syncCredentials(ASCCredentials.load(blitzRoot: blitzRoot))
    }

    /// Sets credential files left readable by others (by builds before
    /// `PrivateFile`) to 0600 and `asc-agent/` to 0700. Run at launch.
    func tightenCredentialFilePermissions() {
        PrivateFile.tighten(ASCCredentials.credentialsURL(blitzRoot: blitzRoot))
        PrivateFile.tighten(bridgeDirectory)
        PrivateFile.tighten(configURL)
        PrivateFile.tighten(privateKeyURL)
        PrivateFile.tighten(webSessionURL)
    }

    func syncCredentials(_ credentials: ASCCredentials?) throws {
        guard let credentials else {
            cleanup()
            return
        }

        try ensureBridgeDirectory()
        try writePrivateKey(credentials.privateKey)
        try writeConfig(credentials: credentials)
    }

    /// Write web session data to a file so CLI scripts can read it without Keychain popups.
    /// While Apple ID web session features are off, deletes the file instead.
    func syncWebSession(_ data: Data) throws {
        guard webSessionConsent.isAllowed else {
            removeWebSession()
            return
        }
        try ensureBridgeDirectory()
        try PrivateFile.write(data, to: webSessionURL)
    }

    func removeWebSession() {
        try? fileManager.removeItem(at: webSessionURL)
    }

    func cleanup() {
        try? fileManager.removeItem(at: configURL)
        try? fileManager.removeItem(at: privateKeyURL)
    }

    /// Writes the `~/.blitz/bin/asc` shim. Also deletes `~/.blitz/bin/ascd`,
    /// the helper binary that builds before the native API client copied there.
    func installCLIShims() throws {
        try ensureBinDirectory()
        try? fileManager.removeItem(at: binDirectory.appendingPathComponent("ascd"))
        try ensureCLIWrapper()
    }

    private func prepareEnvironment() {
        try? syncStoredCredentials()
        try? installCLIShims()
    }

    private func ensureBridgeDirectory() throws {
        try PrivateFile.ensureDirectory(bridgeDirectory)
    }

    private func writePrivateKey(_ privateKey: String) throws {
        let data = Data(privateKey.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
        try PrivateFile.write(data, to: privateKeyURL)
    }

    private func writeConfig(credentials: ASCCredentials) throws {
        let config = ManagedConfig(
            keyID: credentials.keyId,
            issuerID: credentials.issuerId,
            privateKeyPath: privateKeyURL.path,
            defaultKeyName: Self.managedProfileName,
            keys: [
                ManagedCredential(
                    name: Self.managedProfileName,
                    keyID: credentials.keyId,
                    issuerID: credentials.issuerId,
                    privateKeyPath: privateKeyURL.path
                )
            ]
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(config)
        try PrivateFile.write(data, to: configURL)
    }

    private func ensureBinDirectory() throws {
        try fileManager.createDirectory(
            at: binDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try? fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binDirectory.path)
    }

    private func ensureCLIWrapper() throws {
        let script = wrapperScript()
        try script.write(to: ascWrapperURL, atomically: true, encoding: .utf8)
        try? fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: ascWrapperURL.path)
    }

    /// Runs the same `asc` that `ASCCLI.resolveExecutable` picks, with the
    /// same defaults for `ASC_CONFIG_PATH` and `ASC_BYPASS_KEYCHAIN`, and the
    /// CLI's usage telemetry off (`DO_NOT_TRACK`) unless the caller set it.
    /// It refuses `asc web ...` and `asc validate --deep` while Apple ID web
    /// session features are off: those use the CLI's own Apple ID login.
    func wrapperScript() -> String {
        let paths = ASCCLI.candidates(blitzRoot: blitzRoot)
        let candidates = paths.map(shellQuote).joined(separator: " ")
        let missing = shellQuote(
            "asc: the App Store Connect CLI is not installed. Looked in: \(paths.joined(separator: ", "))"
        )
        return """
        #!/bin/sh
        set -eu

        ASC_BIN=""
        for candidate in \(candidates); do
            if [ -x "$candidate" ]; then
                ASC_BIN="$candidate"
                break
            fi
        done

        if [ -z "$ASC_BIN" ]; then
            echo \(missing) >&2
            exit 127
        fi

        if [ -z "${ASC_CONFIG_PATH:-}" ]; then
            export ASC_CONFIG_PATH=\(shellQuote(configURL.path))
        fi

        if [ -z "${ASC_BYPASS_KEYCHAIN:-}" ]; then
            export ASC_BYPASS_KEYCHAIN='1'
        fi

        if [ -z "${DO_NOT_TRACK:-}" ]; then
            export DO_NOT_TRACK='1'
        fi

        # Commands that use the Apple ID web session run only while the user
        # allows that session in Blitz (appleWebSessionAllowed in settings.json).
        web_command=""
        skip_next=0
        for arg in "$@"; do
            if [ "$skip_next" = 1 ]; then
                skip_next=0
                continue
            fi
            case "$arg" in
                -profile|--profile|-error-format|--error-format|-report|--report|-report-file|--report-file)
                    skip_next=1 ;;
                -*) ;;
                web)
                    web_command="asc web"
                    break ;;
                validate)
                    for flag in "$@"; do
                        case "$flag" in
                            -deep=false|--deep=false|-deep=0|--deep=0) ;;
                            -deep|--deep|-deep=*|--deep=*) web_command="asc validate --deep" ;;
                        esac
                    done
                    break ;;
                *) break ;;
            esac
        done

        if [ -n "$web_command" ]; then
            allowed="$(/usr/bin/plutil -extract appleWebSessionAllowed raw -o - \(shellQuote(settingsURL.path)) 2>/dev/null || true)"
            if [ "$allowed" != "true" ]; then
                echo "asc: $web_command uses your Apple ID web session. Turn on Apple ID web session features in Blitz (Settings > Apple ID, or the asc_web_auth tool), then run the command again." >&2
                exit 1
            fi
        fi

        exec "$ASC_BIN" "$@"
        """
    }

    private func shouldInjectEnvironment(forLaunchPath launchPath: String?) -> Bool {
        guard let launchPath else { return false }

        let normalizedPath = URL(fileURLWithPath: launchPath).standardizedFileURL.path
        let projectsRoot = blitzRoot.appendingPathComponent("projects", isDirectory: true).standardizedFileURL.path
        let mcpsRoot = blitzRoot.appendingPathComponent("mcps", isDirectory: true).standardizedFileURL.path

        return normalizedPath == projectsRoot
            || normalizedPath.hasPrefix(projectsRoot + "/")
            || normalizedPath == mcpsRoot
            || normalizedPath.hasPrefix(mcpsRoot + "/")
    }

    private func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

private struct ManagedConfig: Codable {
    let keyID: String
    let issuerID: String
    let privateKeyPath: String
    let defaultKeyName: String
    let keys: [ManagedCredential]

    private enum CodingKeys: String, CodingKey {
        case keyID = "key_id"
        case issuerID = "issuer_id"
        case privateKeyPath = "private_key_path"
        case defaultKeyName = "default_key_name"
        case keys
    }
}

private struct ManagedCredential: Codable {
    let name: String
    let keyID: String
    let issuerID: String
    let privateKeyPath: String

    private enum CodingKeys: String, CodingKey {
        case name
        case keyID = "key_id"
        case issuerID = "issuer_id"
        case privateKeyPath = "private_key_path"
    }
}
