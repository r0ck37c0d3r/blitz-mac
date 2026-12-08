import CryptoKit
import Foundation
import Testing
@testable import Blitz

// MARK: - Stubs

/// Replays scripted responses and records the requests it received.
private final class StubTransport: ASCHTTPTransport, @unchecked Sendable {
    enum Reply {
        case response(Int, headers: [String: String] = [:], body: String = "{}")
        case failure(URLError.Code)
        case hang
    }

    private let lock = NSLock()
    private var replies: [Reply]
    private var recorded: [URLRequest] = []

    init(_ replies: [Reply]) {
        self.replies = replies
    }

    var requests: [URLRequest] {
        lock.lock(); defer { lock.unlock() }
        return recorded
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let reply: Reply = {
            lock.lock(); defer { lock.unlock() }
            recorded.append(request)
            return replies.isEmpty ? .response(500, body: "unscripted") : replies.removeFirst()
        }()
        switch reply {
        case let .response(status, headers, body):
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
            return (Data(body.utf8), response)
        case let .failure(code):
            throw URLError(code)
        case .hang:
            try await Task.sleep(nanoseconds: 10_000_000_000)
            throw URLError(.unknown)
        }
    }
}

private final class SleepRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [TimeInterval] = []

    var delays: [TimeInterval] {
        lock.lock(); defer { lock.unlock() }
        return values
    }

    func record(_ seconds: TimeInterval) {
        lock.lock(); values.append(seconds); lock.unlock()
    }
}

private final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_800_000_000)

    var now: Date {
        lock.lock(); defer { lock.unlock() }
        return current
    }

    func advance(_ seconds: TimeInterval) {
        lock.lock(); current += seconds; lock.unlock()
    }
}

private let testKey = P256.Signing.PrivateKey()
private let testCredentials = ASCCredentials(
    issuerId: "ISSUER-UUID-TEST",
    keyId: "KEYID12345",
    privateKey: testKey.pemRepresentation
)

private func makeClient(
    _ transport: StubTransport,
    clock: Clock = Clock(),
    sleeps: SleepRecorder = SleepRecorder()
) -> ASCAPIClient {
    ASCAPIClient(
        credentials: testCredentials,
        transport: transport,
        now: { clock.now },
        sleep: { sleeps.record($0) }
    )
}

private func base64URLDecode(_ value: String) -> Data? {
    var base64 = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
    return Data(base64Encoded: base64)
}

private func jsonPart(_ part: Substring) throws -> [String: Any] {
    let data = try #require(base64URLDecode(String(part)))
    return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
}

private func bearer(_ request: URLRequest) -> String? {
    request.value(forHTTPHeaderField: "Authorization").map { String($0.dropFirst("Bearer ".count)) }
}

private let appleError = #"{"errors":[{"status":"409","code":"ENTITY_ERROR","title":"Conflict","detail":"The version string is already used."}]}"#

// MARK: - JWT

@Test func ascAPIClientSignsVerifiableES256Token() async throws {
    let clock = Clock()
    let client = makeClient(StubTransport([]), clock: clock)
    let token = try await client.token()

    let parts = token.split(separator: ".")
    #expect(parts.count == 3)

    let header = try jsonPart(parts[0])
    #expect(header["alg"] as? String == "ES256")
    #expect(header["kid"] as? String == "KEYID12345")
    #expect(header["typ"] as? String == "JWT")

    let claims = try jsonPart(parts[1])
    let issuedAt = Int(clock.now.timeIntervalSince1970)
    #expect(claims["iss"] as? String == "ISSUER-UUID-TEST")
    #expect(claims["aud"] as? String == "appstoreconnect-v1")
    #expect(claims["iat"] as? Int == issuedAt)
    #expect(claims["exp"] as? Int == issuedAt + 600)

    let signature = try P256.Signing.ECDSASignature(rawRepresentation: try #require(base64URLDecode(String(parts[2]))))
    let message = Data("\(parts[0]).\(parts[1])".utf8)
    #expect(testKey.publicKey.isValidSignature(signature, for: message))
    #expect(!P256.Signing.PrivateKey().publicKey.isValidSignature(signature, for: message))
}

@Test func ascAPIClientReusesTokenUntilRenewalWindow() async throws {
    let clock = Clock()
    let client = makeClient(StubTransport([]), clock: clock)
    let first = try await client.token()

    clock.advance(10 * 60 - 61)
    #expect(try await client.token() == first)

    clock.advance(2)
    let renewed = try await client.token()
    #expect(renewed != first)
    let claims = try jsonPart(renewed.split(separator: ".")[1])
    #expect(claims["iat"] as? Int == Int(clock.now.timeIntervalSince1970))
}

// MARK: - Requests

@Test func ascAPIClientSendsAuthenticatedRequestToAPIHost() async throws {
    let transport = StubTransport([.response(200, headers: ["Content-Type": "application/json"], body: #"{"data":[]}"#)])
    let client = makeClient(transport)

    let response = try await client.request(method: "get", path: "/v1/apps?limit=1", headers: ["Accept": "application/vnd.test"])

    #expect(response.statusCode == 200)
    #expect(response.contentType == "application/json")
    #expect(String(decoding: response.body, as: UTF8.self) == #"{"data":[]}"#)

    let request = try #require(transport.requests.first)
    #expect(request.httpMethod == "GET")
    #expect(request.url?.absoluteString == "https://api.appstoreconnect.apple.com/v1/apps?limit=1")
    #expect(request.value(forHTTPHeaderField: "Accept") == "application/vnd.test")
    #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
    #expect(bearer(request)?.split(separator: ".").count == 3)
    #expect(abs(request.timeoutInterval - ASCAPIClient.defaultTimeout) < 0.001)
}

@Test func ascAPIClientReturnsAppleErrorsThatMapToASCError() async throws {
    for status in [404, 409, 500] {
        // POST: no retries, so 500 comes straight back.
        let transport = StubTransport([.response(status, body: appleError)])
        let client = makeClient(transport)
        let response = try await client.request(method: "POST", path: "/v1/appStoreVersions", body: Data("{}".utf8))
        #expect(response.statusCode == status)
        #expect(transport.requests.count == 1)

        let error = ASCError.httpError(response.statusCode, String(decoding: response.body, as: UTF8.self))
        #expect(error.localizedDescription == "HTTP \(status): The version string is already used.")
        #expect(error.isConflict == (status == 409))
    }
}

@Test func ascAPIClientResignsOnceOn401() async throws {
    let clock = Clock()
    let transport = StubTransport([.response(401), .response(200)])
    let client = makeClient(transport, clock: clock)
    _ = try await client.token()
    clock.advance(1)

    let response = try await client.request(method: "PATCH", path: "/v1/builds/1", body: Data("{}".utf8))
    #expect(response.statusCode == 200)
    #expect(transport.requests.count == 2)
    #expect(bearer(transport.requests[0]) != bearer(transport.requests[1]))

    let twice = StubTransport([.response(401), .response(401), .response(200)])
    let second = try await makeClient(twice).request(method: "GET", path: "/v1/apps")
    #expect(second.statusCode == 401)
    #expect(twice.requests.count == 2)
}

@Test func ascAPIClientRetriesGetOn429HonouringRetryAfter() async throws {
    let sleeps = SleepRecorder()
    let transport = StubTransport([
        .response(429, headers: ["Retry-After": "7"], body: appleError),
        .response(503),
        .response(200),
    ])
    let response = try await makeClient(transport, sleeps: sleeps).request(method: "GET", path: "/v1/apps")

    #expect(response.statusCode == 200)
    #expect(transport.requests.count == 3)
    #expect(sleeps.delays == [7, 2])
}

@Test func ascAPIClientCapsRetries() async throws {
    let sleeps = SleepRecorder()
    let transport = StubTransport(Array(repeating: .response(503), count: 10))
    let response = try await makeClient(transport, sleeps: sleeps).request(method: "GET", path: "/v1/apps")

    #expect(response.statusCode == 503)
    #expect(transport.requests.count == ASCAPIClient.maxRetries + 1)
    #expect(sleeps.delays == [1, 2, 4])
}

@Test func ascAPIClientRetriesGetOnTransientNetworkError() async throws {
    let transport = StubTransport([.failure(.networkConnectionLost), .response(200)])
    let response = try await makeClient(transport).request(method: "GET", path: "/v1/apps")
    #expect(response.statusCode == 200)
    #expect(transport.requests.count == 2)
}

@Test func ascAPIClientDoesNotRetryWritesOn5xx() async throws {
    for method in ["POST", "PATCH", "DELETE"] {
        for status in [500, 503] {
            let transport = StubTransport([.response(status), .response(200)])
            let response = try await makeClient(transport).request(method: method, path: "/v1/apps/1")
            #expect(response.statusCode == status)
            #expect(transport.requests.count == 1)
        }
        let failing = StubTransport([.failure(.networkConnectionLost), .response(200)])
        await #expect(throws: URLError.self) {
            _ = try await makeClient(failing).request(method: method, path: "/v1/apps/1")
        }
        #expect(failing.requests.count == 1)
    }
}

@Test func ascAPIClientRetriesWritesOn429HonouringRetryAfter() async throws {
    for method in ["POST", "PATCH", "DELETE"] {
        let sleeps = SleepRecorder()
        let transport = StubTransport([
            .response(429, headers: ["Retry-After": "5"], body: appleError),
            .response(200),
        ])
        let response = try await makeClient(transport, sleeps: sleeps).request(method: method, path: "/v1/apps/1")
        #expect(response.statusCode == 200)
        #expect(transport.requests.count == 2)
        #expect(sleeps.delays == [5])
    }
}

@Test func ascAPIClientReturns429WhenRetryAfterExceedsRetryBudget() async throws {
    for method in ["GET", "POST"] {
        let sleeps = SleepRecorder()
        let transport = StubTransport([
            .response(429, headers: ["Retry-After": "\(Int(ASCAPIClient.maxRetryDelay) + 30)"], body: appleError),
            .response(200),
        ])
        let response = try await makeClient(transport, sleeps: sleeps).request(method: method, path: "/v1/apps/1")
        #expect(response.statusCode == 429)
        #expect(transport.requests.count == 1)
        #expect(sleeps.delays.isEmpty)
    }
}

@Test func ascAPIClientRestrictsRequestsToAPIHost() async throws {
    let rejected = [
        "https://example.com/v1/apps",
        "http://api.appstoreconnect.apple.com/v1/apps",
        "https://api.appstoreconnect.apple.com.evil.com/v1/apps",
        "https://user@api.appstoreconnect.apple.com/v1/apps",
        "https://api.appstoreconnect.apple.com:8443/v1/apps",
        "https://appstoreconnect.apple.com/iris/v1/apps",
        "/v1/../v2/apps",
        "/v1//apps",
        "/v1/apps#x",
        "/v1/apps%2F..",
        "",
    ]
    for path in rejected {
        let transport = StubTransport([.response(200)])
        await #expect(throws: ASCError.self, "\(path)") {
            _ = try await makeClient(transport).request(method: "GET", path: path)
        }
        #expect(transport.requests.isEmpty)
    }

    let transport = StubTransport([.response(200), .response(200)])
    let client = makeClient(transport)
    _ = try await client.request(method: "GET", path: "https://api.appstoreconnect.apple.com/v1/apps?cursor=abc%3D&limit=200")
    _ = try await client.request(method: "GET", path: "v1/apps?filter[bundleId]=com.example.app")
    #expect(transport.requests.map { $0.url?.host } == ["api.appstoreconnect.apple.com", "api.appstoreconnect.apple.com"])

    await #expect(throws: ASCError.self) {
        _ = try await client.request(method: "GET", path: "/v1/apps", headers: ["Authorization": "Bearer x"])
    }
}

@Test func ascAPIClientTimesOutAndDoesNotRetryTimeouts() async throws {
    let transport = StubTransport([.hang, .response(200)])
    let started = Date()
    do {
        _ = try await makeClient(transport).request(method: "GET", path: "/v1/apps", timeout: 0.2)
        Issue.record("expected a timeout")
    } catch let error as URLError {
        #expect(error.code == .timedOut)
    }
    #expect(Date().timeIntervalSince(started) < 5)
    #expect(transport.requests.count == 1)
    #expect(abs((transport.requests.first?.timeoutInterval ?? 0) - 0.2) < 0.001)
}

@Test func ascAPIClientParsesRetryAfterDates() {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(identifier: "GMT")
    formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
    let header = formatter.string(from: now.addingTimeInterval(12))

    #expect(ASCAPIClient.retryAfterSeconds(header, now: now) == 12)
    #expect(ASCAPIClient.retryAfterSeconds("3", now: now) == 3)
    #expect(ASCAPIClient.retryAfterSeconds("soon", now: now) == nil)
    #expect(ASCAPIClient.retryAfterSeconds(nil, now: now) == nil)
}

// MARK: - CLI seam

@Test func ascCLIResolvesManagedBinaryBeforeStandardLocations() throws {
    let fileManager = FileManager.default
    let root = fileManager.temporaryDirectory.appendingPathComponent("asc-cli-\(UUID().uuidString)", isDirectory: true)
    defer { try? fileManager.removeItem(at: root) }

    let candidates = ASCCLI.candidates(blitzRoot: root)
    #expect(candidates == [root.appendingPathComponent("bin/asc-real").path, "/opt/homebrew/bin/asc", "/usr/local/bin/asc"])

    let managed = root.appendingPathComponent("bin/asc-real")
    try fileManager.createDirectory(at: managed.deletingLastPathComponent(), withIntermediateDirectories: true)
    try "#!/bin/sh\necho ok\n".write(to: managed, atomically: true, encoding: .utf8)
    try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: managed.path)
    #expect(try ASCCLI.resolveExecutable(blitzRoot: root) == managed.path)

    let environment = ASCCLI.environment(blitzRoot: root)
    #expect(environment["ASC_CONFIG_PATH"] == root.appendingPathComponent("asc-agent/config.json").path)
    #expect(environment["ASC_BYPASS_KEYCHAIN"] == "1")
}

@Test func ascCLIRunReturnsOutputAndExitCodeAndEnforcesTimeout() async throws {
    let fileManager = FileManager.default
    let root = fileManager.temporaryDirectory.appendingPathComponent("asc-cli-run-\(UUID().uuidString)", isDirectory: true)
    defer { try? fileManager.removeItem(at: root) }

    let managed = root.appendingPathComponent("bin/asc-real")
    try fileManager.createDirectory(at: managed.deletingLastPathComponent(), withIntermediateDirectories: true)
    try """
    #!/bin/sh
    if [ "$1" = "sleep" ]; then exec sleep 30; fi
    echo "out $1 $ASC_BYPASS_KEYCHAIN"
    echo "err" >&2
    exit 3
    """.write(to: managed, atomically: true, encoding: .utf8)
    try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: managed.path)

    let result = try await ASCCLI.run(["hello"], timeout: 10, blitzRoot: root)
    #expect(result.exitCode == 3)
    #expect(result.stdout == "out hello 1\n")
    #expect(result.stderr == "err\n")

    let started = Date()
    await #expect(throws: ASCCLI.Error.self) {
        _ = try await ASCCLI.run(["sleep"], timeout: 0.3, blitzRoot: root)
    }
    #expect(Date().timeIntervalSince(started) < 10)
}

@Test func ascCLIRunFailsWithoutRunningWhenCredentialSyncFails() async throws {
    let fileManager = FileManager.default
    let root = fileManager.temporaryDirectory.appendingPathComponent("asc-cli-sync-\(UUID().uuidString)", isDirectory: true)
    defer { try? fileManager.removeItem(at: root) }

    let marker = root.appendingPathComponent("ran")
    let managed = root.appendingPathComponent("bin/asc-real")
    try fileManager.createDirectory(at: managed.deletingLastPathComponent(), withIntermediateDirectories: true)
    try "#!/bin/sh\ntouch '\(marker.path)'\n".write(to: managed, atomically: true, encoding: .utf8)
    try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: managed.path)

    // Stored credentials exist, but a regular file where asc-agent/ belongs makes the sync fail.
    try JSONEncoder().encode(testCredentials).write(to: ASCCredentials.credentialsURL(blitzRoot: root))
    try Data().write(to: root.appendingPathComponent("asc-agent"))

    await #expect {
        _ = try await ASCCLI.run(["builds", "upload"], timeout: 10, blitzRoot: root)
    } throws: { error in
        if case ASCCLI.Error.credentialSync = error { return true }
        return false
    }
    #expect(!fileManager.fileExists(atPath: marker.path))
}

@Test func ascShimRunsResolvedBinaryOrExplainsItIsMissing() throws {
    let fileManager = FileManager.default
    let root = fileManager.temporaryDirectory.appendingPathComponent("asc-shim-\(UUID().uuidString)", isDirectory: true)
    defer { try? fileManager.removeItem(at: root) }
    let bridge = ASCAuthBridge(blitzRoot: root)

    // Leftover helper copy from older builds is removed.
    try fileManager.createDirectory(at: bridge.binDirectory, withIntermediateDirectories: true)
    try "old".write(to: bridge.binDirectory.appendingPathComponent("ascd"), atomically: true, encoding: .utf8)
    try bridge.installCLIShims()
    #expect(!fileManager.fileExists(atPath: bridge.binDirectory.appendingPathComponent("ascd").path))

    let managed = bridge.binDirectory.appendingPathComponent("asc-real")
    try "#!/bin/sh\necho \"real $* $ASC_CONFIG_PATH\"\n".write(to: managed, atomically: true, encoding: .utf8)
    try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: managed.path)

    func runShim() throws -> (Int32, String) {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = bridge.ascWrapperURL
        process.arguments = ["apps", "list"]
        process.environment = ["PATH": "/usr/bin:/bin"]
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        process.waitUntilExit()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        return (process.terminationStatus, output)
    }

    let (status, output) = try runShim()
    #expect(status == 0)
    #expect(output == "real apps list \(bridge.configURL.path)\n")

    try fileManager.removeItem(at: managed)
    let hasStandardASC = ASCCLI.standardLocations.contains { fileManager.isExecutableFile(atPath: $0) }
    if !hasStandardASC {
        let (missingStatus, missingOutput) = try runShim()
        #expect(missingStatus == 127)
        #expect(missingOutput.contains("not installed"))
    }
}
