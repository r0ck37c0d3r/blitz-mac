import Foundation
import Testing
@testable import Blitz

/// Read-only check against the real App Store Connect API with the key stored
/// in ~/.blitz/asc-credentials.json. Off by default; run with
/// `BLITZ_ASC_LIVE=1 swift test --filter ascAPILiveReadOnlyCheck`.
/// Sends GET requests only and prints status codes and counts, nothing else.
@Test(.enabled(if: ProcessInfo.processInfo.environment["BLITZ_ASC_LIVE"] == "1"))
func ascAPILiveReadOnlyCheck() async throws {
    let credentials = try #require(ASCCredentials.load(), "No credentials in ~/.blitz/asc-credentials.json")
    let client = ASCAPIClient(credentials: credentials)

    let apps = try await client.request(method: "GET", path: "/v1/apps?limit=1&fields[apps]=bundleId,name")
    let appsJSON = try JSONSerialization.jsonObject(with: apps.body) as? [String: Any]
    let appList = appsJSON?["data"] as? [[String: Any]] ?? []
    let total = ((appsJSON?["meta"] as? [String: Any])?["paging"] as? [String: Any])?["total"] as? Int
    print("[live] GET /v1/apps?limit=1 -> \(apps.statusCode), items=\(appList.count), total=\(total.map(String.init) ?? "?")")
    #expect(apps.statusCode == 200)

    guard let appId = appList.first?["id"] as? String else {
        print("[live] account has no apps; skipping follow-up GET")
        return
    }
    // Same request the app makes for the release tabs.
    let versions = try await AppStoreConnectService(credentials: credentials).fetchAppStoreVersions(appId: appId)
    print("[live] GET /v1/apps/{id}/appStoreVersions?limit=50 -> 200, items=\(versions.count)")

    let next = try await client.request(method: "GET", path: "https://api.appstoreconnect.apple.com/v1/apps?limit=1&fields[apps]=name")
    print("[live] GET absolute https://api.appstoreconnect.apple.com/v1/apps?limit=1 -> \(next.statusCode)")
    #expect(next.statusCode == 200)
}
