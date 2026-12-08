import Foundation

/// How long the stdio helper (`blitz-macos-mcp`) waits for Blitz to answer one
/// request before it returns a timeout error to the agent.
public enum BlitzMCPTimeouts {
    public static let initializeResponse: TimeInterval = 30
    public static let defaultResponse: TimeInterval = 300

    /// `app_store_upload` covers the approval alert (auto-denied after 5
    /// minutes), the `asc builds upload --wait` process (killed after
    /// `BuildPipelineService.cliUploadWaitTimeoutSeconds`, 45 minutes) and the
    /// App Store Connect calls before and after it. A test keeps it longer than
    /// their sum.
    public static let appStoreUploadResponse: TimeInterval = 60 * 60

    /// Response timeout for a JSON-RPC request; `toolName` is `params.name`
    /// of a `tools/call`.
    public static func response(method: String, toolName: String?) -> TimeInterval {
        if method == "initialize" { return initializeResponse }
        if method == "tools/call", toolName == "app_store_upload" { return appStoreUploadResponse }
        return defaultResponse
    }
}
