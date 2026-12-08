import Foundation

/// Runs the `asc` App Store Connect CLI on Blitz's behalf (today only
/// `asc builds upload` from `BuildPipelineService`). The `~/.blitz/bin/asc`
/// shim written by `ASCAuthBridge` resolves the same binary in the same order.
/// Contract in docs/asc.md.
enum ASCCLI {
    struct Result: Sendable {
        let exitCode: Int32
        let stdout: String
        let stderr: String
    }

    enum Error: LocalizedError {
        case notInstalled(searched: [String])
        case timedOut(command: String, seconds: TimeInterval)
        case credentialSync(String)

        var errorDescription: String? {
            switch self {
            case .notInstalled(let searched):
                return "The asc CLI is not installed. Looked for: \(searched.joined(separator: ", "))"
            case .timedOut(let command, let seconds):
                return "asc \(command) did not finish within \(Int(seconds)) seconds and was stopped."
            case .credentialSync(let reason):
                return "Could not update the App Store Connect API key for the asc CLI: \(reason)"
            }
        }
    }

    /// Name of a Blitz-managed `asc` binary inside `~/.blitz/bin`, checked first.
    static let managedBinaryName = "asc-real"

    /// Checked in order after the managed binary. PATH is not searched: the
    /// shim itself is `~/.blitz/bin/asc` and is often first on PATH.
    static let standardLocations = ["/opt/homebrew/bin/asc", "/usr/local/bin/asc"]

    /// Candidates in resolution order.
    static func candidates(blitzRoot: URL = BlitzPaths.root) -> [String] {
        [blitzRoot.appendingPathComponent("bin/\(managedBinaryName)").path] + standardLocations
    }

    static func resolveExecutable(
        blitzRoot: URL = BlitzPaths.root,
        fileManager: FileManager = .default
    ) throws -> String {
        let candidates = candidates(blitzRoot: blitzRoot)
        guard let path = candidates.first(where: { fileManager.isExecutableFile(atPath: $0) }) else {
            throw Error.notInstalled(searched: candidates)
        }
        return path
    }

    /// Environment the CLI runs with: the API key Blitz stores, written by
    /// `ASCAuthBridge` to `~/.blitz/asc-agent/config.json`, no keychain
    /// lookups, and the CLI's usage telemetry off.
    static func environment(blitzRoot: URL = BlitzPaths.root) -> [String: String] {
        [
            "ASC_CONFIG_PATH": ASCAuthBridge(blitzRoot: blitzRoot).configURL.path,
            "ASC_BYPASS_KEYCHAIN": "1",
            "DO_NOT_TRACK": "1",
            "ASC_TELEMETRY_DISABLED": "1",
        ]
    }

    /// Variables that would make `asc` use another key than the one Blitz
    /// stores (bearer tokens win over every key; ASC_PROFILE picks another
    /// stored profile; key variables fill gaps or trip ASC_STRICT_AUTH). `run`
    /// removes them from the inherited environment. The shim keeps them: a
    /// user who sets them in a terminal means it.
    static func isCredentialOverride(_ name: String) -> Bool {
        let exact: Set<String> = ["ASC_KEY_ID", "ASC_ISSUER_ID", "ASC_KEY_TYPE", "ASC_PROFILE", "ASC_STRICT_AUTH"]
        return exact.contains(name)
            || name.hasPrefix("ASC_PRIVATE_KEY")
            || name.hasPrefix("ASC_BEARER_TOKEN")
    }

    static func credentialOverrides(in environment: [String: String]) -> Set<String> {
        Set(environment.keys.filter(isCredentialOverride))
    }

    /// Variables that change the CLI's request, upload and `--wait` deadlines.
    /// `run` removes them so the CLI keeps the defaults that
    /// `BuildPipelineService` sizes its process timeout on.
    static let timeoutOverrides: Set<String> = [
        "ASC_TIMEOUT", "ASC_TIMEOUT_SECONDS", "ASC_UPLOAD_TIMEOUT", "ASC_UPLOAD_TIMEOUT_SECONDS",
    ]

    /// Inherited variables `run` removes.
    static func unsetVariables(in environment: [String: String]) -> Set<String> {
        credentialOverrides(in: environment).union(timeoutOverrides.intersection(environment.keys))
    }

    /// Longest `run` waits for an install of the pinned CLI (`ASCCLIInstaller`).
    static let installWaitSeconds: TimeInterval = 120

    /// Installs the pinned CLI if needed (waiting at most `installWaitSeconds`),
    /// resolves the `asc` executable, refreshes the agent config from the
    /// stored credentials, and runs `asc <arguments>`. Returns whatever the exit code;
    /// throws `Error.notInstalled`, `Error.credentialSync` (the agent config could not
    /// be written, so `asc` would run with a stale key; nothing is run) or
    /// `Error.timedOut` (the process is terminated).
    static func run(
        _ arguments: [String],
        timeout: TimeInterval,
        blitzRoot: URL = BlitzPaths.root
    ) async throws -> Result {
        if blitzRoot.standardizedFileURL == ASCCLIInstaller.shared.blitzRoot.standardizedFileURL {
            await ASCCLIInstaller.shared.ensureInstalled(waitingAtMost: installWaitSeconds)
        }
        let executable = try resolveExecutable(blitzRoot: blitzRoot)
        do {
            try ASCAuthBridge(blitzRoot: blitzRoot).syncStoredCredentials()
        } catch {
            throw Error.credentialSync(error.localizedDescription)
        }
        let captured = try await ProcessRunner.capture(
            executable,
            arguments: arguments,
            environment: environment(blitzRoot: blitzRoot),
            unsetting: unsetVariables(in: ProcessInfo.processInfo.environment),
            timeout: timeout
        )
        if captured.timedOut {
            throw Error.timedOut(command: arguments.prefix(2).joined(separator: " "), seconds: timeout)
        }
        return Result(exitCode: captured.exitCode, stdout: captured.stdout, stderr: captured.stderr)
    }
}
