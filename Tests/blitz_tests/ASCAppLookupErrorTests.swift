import CryptoKit
import Foundation
import Testing
@testable import Blitz

/// Replays scripted HTTP replies for `AppStoreConnectService`.
private final class LookupStubTransport: ASCHTTPTransport, @unchecked Sendable {
    enum Reply {
        case response(Int, headers: [String: String] = [:], body: String = "{}")
        case failure(URLError.Code)
    }

    private let lock = NSLock()
    private var replies: [Reply]

    init(_ replies: [Reply]) { self.replies = replies }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let reply: Reply = {
            lock.lock(); defer { lock.unlock() }
            return replies.isEmpty ? .response(500, headers: ["Retry-After": "0"]) : replies.removeFirst()
        }()
        switch reply {
        case let .response(status, headers, body):
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
            return (Data(body.utf8), response)
        case let .failure(code):
            throw URLError(code)
        }
    }
}

private let lookupCredentials = ASCCredentials(
    issuerId: "ISSUER-UUID-TEST",
    keyId: "KEYID12345",
    privateKey: P256.Signing.PrivateKey().pemRepresentation
)

private let bundleId = "com.example.app"

@MainActor
private func makeManager(_ replies: [LookupStubTransport.Reply]) -> ASCManager {
    let manager = ASCManager()
    manager.credentials = lookupCredentials
    manager.service = AppStoreConnectService(
        credentials: lookupCredentials,
        transport: LookupStubTransport(replies)
    )
    return manager
}

private func appJSON(id: String = "app-1", bundleId: String = bundleId) -> String {
    """
    {"data":[{"id":"\(id)","type":"apps","attributes":{"bundleId":"\(bundleId)","name":"Example"}}]}
    """
}

private func makeApp(bundleId: String) -> ASCApp {
    ASCApp(
        id: "app-1",
        attributes: ASCApp.Attributes(
            bundleId: bundleId,
            name: "Example",
            primaryLocale: "en-US",
            vendorNumber: nil,
            contentRightsDeclaration: nil
        ),
        relationships: nil
    )
}

/// Every retry of a 5xx/429 read is answered at once (`Retry-After: 0`).
private let serverError = LookupStubTransport.Reply.response(500, headers: ["Retry-After": "0"])

@MainActor
@Test func appLookupEmptyResultIsNotFound() async {
    let manager = makeManager([.response(200, body: #"{"data":[]}"#)])

    let found = await manager.fetchApp(bundleId: bundleId)

    #expect(!found)
    #expect(manager.app == nil)
    #expect(manager.appLookupError == nil)
    #expect(manager.credentialsError != nil)

    await manager.fetchTabData(.app)
    #expect(manager.tabError[.app]?.contains("bundle ID (set in project settings) not found") == true)
}

@MainActor
@Test func appLookupServerErrorIsNotReportedAsNotFound() async {
    let manager = makeManager(Array(repeating: serverError, count: 4))

    let found = await manager.fetchApp(bundleId: bundleId)

    #expect(!found)
    #expect(manager.app == nil)
    #expect(manager.appLookupError?.statusCode == 500)
    #expect(manager.appLookupError?.message == "App Store Connect returned 500. Try again later.")
    #expect(manager.appLookupError?.isAuthFailure == false)
    #expect(manager.credentialsError == nil)
}

@MainActor
@Test func appLookupFailureKeepsAppLoadedForSameBundleId() async {
    let manager = makeManager(Array(repeating: serverError, count: 4))
    manager.app = makeApp(bundleId: bundleId)

    await manager.fetchApp(bundleId: bundleId)

    #expect(manager.app?.id == "app-1")
    #expect(manager.appLookupError != nil)
}

@MainActor
@Test func appLookupFailureDropsAppOfAnotherBundleId() async {
    let manager = makeManager([.failure(.timedOut)])
    manager.app = makeApp(bundleId: "com.example.other")

    await manager.fetchApp(bundleId: bundleId)

    #expect(manager.app == nil)
    #expect(manager.appLookupError?.message == "App Store Connect did not respond in time. Try again.")
}

@MainActor
@Test func appLookupRateLimitAndNetworkFailuresCarryTheCause() async {
    let rateLimited = makeManager(Array(repeating: .response(429, headers: ["Retry-After": "0"]), count: 4))
    await rateLimited.fetchApp(bundleId: bundleId)
    #expect(rateLimited.appLookupError?.statusCode == 429)

    let offline = makeManager([.failure(.badServerResponse)])
    await offline.fetchApp(bundleId: bundleId)
    #expect(offline.appLookupError?.message.hasPrefix("Could not reach App Store Connect") == true)
    #expect(offline.app == nil)
}

@MainActor
@Test func appLookupAuthFailureSetsCredentialsMessage() async {
    // The client re-signs once after a 401, so the stub answers 401 twice.
    let manager = makeManager([.response(401), .response(401)])

    await manager.fetchApp(bundleId: bundleId)

    #expect(manager.appLookupError?.isAuthFailure == true)
    #expect(manager.appLookupError?.statusCode == 401)
    #expect(manager.credentialsError == manager.appLookupError?.message)
}

@MainActor
@Test func tabLoadAfterFailedLookupReportsTheCauseThenRecoversOnRetry() async {
    // 4 x 500 for the first lookup, 4 x 500 for the retry inside fetchTabData,
    // then success for the explicit refresh.
    var replies = Array(repeating: serverError, count: 8)
    replies.append(.response(200, body: appJSON()))
    let manager = makeManager(replies)

    await manager.fetchApp(bundleId: bundleId)
    await manager.fetchTabData(.app)

    let error = manager.tabError[.app] ?? ""
    #expect(error == "App Store Connect returned 500. Try again later.")
    #expect(!error.contains("bundle ID"))

    // Retry repeats the lookup before loading the tab; the tab data requests
    // that follow are unscripted and fail, but the app is found.
    await manager.refreshTabData(.app)
    #expect(manager.app?.id == "app-1")
    #expect(manager.appLookupError == nil)
}

@Test func appLookupClassifierMapsErrorTypes() {
    #expect(ASCAppLookupError.classify(ASCError.notFound("App"), bundleId: bundleId) == .notFound)
    #expect(ASCAppLookupError.classify(CancellationError(), bundleId: bundleId) == .cancelled)
    #expect(ASCAppLookupError.classify(URLError(.cancelled), bundleId: bundleId) == .cancelled)

    guard case .failed(let gateway) = ASCAppLookupError.classify(ASCError.httpError(503, ""), bundleId: " \(bundleId) ") else {
        Issue.record("503 should be a failure")
        return
    }
    #expect(gateway.message == "App Store Connect returned 503. Try again later.")
    #expect(gateway.bundleId == bundleId)

    guard case .failed(let forbidden) = ASCAppLookupError.classify(ASCError.httpError(403, "{}"), bundleId: bundleId) else {
        Issue.record("403 should be a failure")
        return
    }
    #expect(forbidden.isAuthFailure)

    guard case .failed(let badRequest) = ASCAppLookupError.classify(ASCError.httpError(400, "bad"), bundleId: bundleId) else {
        Issue.record("400 should be a failure")
        return
    }
    #expect(!badRequest.isAuthFailure)
    #expect(badRequest.statusCode == 400)
}
