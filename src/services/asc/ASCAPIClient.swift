import CryptoKit
import Foundation

/// Sends one HTTP request. `URLSession` in the app, a stub in tests.
protocol ASCHTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

extension URLSession: ASCHTTPTransport {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (data, http)
    }
}

/// Talks to the App Store Connect API (https://api.appstoreconnect.apple.com)
/// with an ES256 JWT signed from the stored API key. Non-2xx responses are
/// returned, not thrown; `AppStoreConnectService` maps them to `ASCError`.
/// See docs/asc.md for the request rules.
actor ASCAPIClient {
    struct HTTPResponse: Sendable {
        let statusCode: Int
        let contentType: String
        let body: Data
    }

    static let host = "api.appstoreconnect.apple.com"
    static let defaultTimeout: TimeInterval = 30
    static let tokenLifetime: TimeInterval = 10 * 60
    static let tokenRenewalMargin: TimeInterval = 60
    static let maxRetries = 3
    static let baseRetryDelay: TimeInterval = 1
    static let maxRetryDelay: TimeInterval = 30
    static let mutatingRequestLimit = 8

    private let credentials: ASCCredentials
    private let transport: ASCHTTPTransport
    private let now: @Sendable () -> Date
    private let sleep: @Sendable (TimeInterval) async throws -> Void
    private let logger = ASCAPILogger.shared

    private var cachedToken: String?
    private var cachedTokenExpiry: Date?
    private var mutatingInFlight = 0
    private var mutatingWaiters: [CheckedContinuation<Void, Never>] = []

    init(
        credentials: ASCCredentials,
        transport: ASCHTTPTransport = URLSession.shared,
        now: @escaping @Sendable () -> Date = { Date() },
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { seconds in
            try await Task.sleep(nanoseconds: UInt64(max(seconds, 0) * 1_000_000_000))
        }
    ) {
        self.credentials = credentials
        self.transport = transport
        self.now = now
        self.sleep = sleep
        Task { [logger] in
            await logger.info("ASCAPIClient initialized keyId=\(Self.redact(credentials.keyId)) issuerId=\(Self.redact(credentials.issuerId))")
        }
    }

    /// `path` is an API path (`/v1/apps?limit=1`) or an absolute
    /// `https://api.appstoreconnect.apple.com/...` URL such as a `links.next`
    /// value. Anything else throws `ASCError.invalidURL`. `timeout` bounds the
    /// whole call, retries included.
    func request(
        method: String,
        path: String,
        headers: [String: String] = [:],
        body: Data? = nil,
        timeout: TimeInterval = ASCAPIClient.defaultTimeout,
        expectedStatusCodes: Set<Int> = []
    ) async throws -> HTTPResponse {
        let method = method.trimmingCharacters(in: .whitespaces).uppercased()
        let url = try Self.validatedURL(for: path)
        try Self.validateHeaders(headers)
        let label = "\(method) \(Self.truncate(Self.logPath(url)))"

        let isMutating = ["POST", "PATCH", "PUT", "DELETE"].contains(method)
        if isMutating { await acquireMutatingSlot() }
        defer { if isMutating { releaseMutatingSlot() } }

        // Like the old helper, a queued write gets its full timeout once it holds a slot.
        let deadline = now().addingTimeInterval(timeout)
        let canRetry = method == "GET" || method == "HEAD"
        var retries = 0
        var resigned = false

        while true {
            let remaining = deadline.timeIntervalSince(now())
            guard remaining > 0 else { throw URLError(.timedOut) }

            var request = URLRequest(url: url)
            request.httpMethod = method
            request.timeoutInterval = remaining
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            for (name, value) in headers {
                request.setValue(value, forHTTPHeaderField: name)
            }
            request.setValue("Bearer \(try token())", forHTTPHeaderField: "Authorization")
            request.httpBody = body

            let data: Data
            let http: HTTPURLResponse
            do {
                (data, http) = try await send(request, within: remaining)
            } catch let error as URLError where canRetry && retries < Self.maxRetries && Self.isTransient(error) {
                let delay = Self.backoff(retries)
                guard delay < deadline.timeIntervalSince(now()) else { throw error }
                retries += 1
                await logger.info("\(label) failed (\(error.code.rawValue)); retry \(retries) in \(Self.format(delay))s")
                try await sleep(delay)
                continue
            } catch {
                await logger.error("\(label) failed: \(error.localizedDescription)")
                throw error
            }

            let status = http.statusCode
            if status == 401 && !resigned {
                resigned = true
                invalidateToken()
                await logger.info("\(label) -> 401; signing a new token and retrying once")
                continue
            }
            // 429 means Apple rejected the request without acting on it, so any method may
            // retry it; a 5xx may have been applied, so only reads retry those. A
            // Retry-After beyond maxRetryDelay returns the 429 instead of retrying early.
            let retriableStatus = status == 429 || (canRetry && [500, 502, 503, 504].contains(status))
            if retriableStatus && retries < Self.maxRetries {
                let retryAfter = Self.retryAfterSeconds(http.value(forHTTPHeaderField: "Retry-After"), now: now())
                let delay = retryAfter ?? Self.backoff(retries)
                if delay <= Self.maxRetryDelay && delay < deadline.timeIntervalSince(now()) {
                    retries += 1
                    await logger.info("\(label) -> \(status); retry \(retries) in \(Self.format(delay))s")
                    try await sleep(delay)
                    continue
                }
            }

            let response = HTTPResponse(
                statusCode: status,
                contentType: http.value(forHTTPHeaderField: "Content-Type") ?? "",
                body: data
            )
            if (200..<300).contains(status) || expectedStatusCodes.contains(status) {
                await logger.debug("\(label) -> \(status) bytes=\(data.count)")
            } else {
                let snippet = Self.truncate(String(decoding: data, as: UTF8.self), limit: 1200)
                await logger.error("\(label) -> \(status) contentType=\(response.contentType) body=\(snippet)")
            }
            return response
        }
    }

    // MARK: - JWT

    /// Cached JWT, re-signed when less than `tokenRenewalMargin` is left. Never logged.
    func token() throws -> String {
        let current = now()
        if let cachedToken, let cachedTokenExpiry,
           current.addingTimeInterval(Self.tokenRenewalMargin) < cachedTokenExpiry {
            return cachedToken
        }
        let expiry = current.addingTimeInterval(Self.tokenLifetime)
        let token = try Self.signJWT(credentials: credentials, issuedAt: current, expiresAt: expiry)
        cachedToken = token
        cachedTokenExpiry = expiry
        return token
    }

    private func invalidateToken() {
        cachedToken = nil
        cachedTokenExpiry = nil
    }

    static func signJWT(credentials: ASCCredentials, issuedAt: Date, expiresAt: Date) throws -> String {
        let header: [String: Any] = ["alg": "ES256", "kid": credentials.keyId, "typ": "JWT"]
        let claims: [String: Any] = [
            "iss": credentials.issuerId,
            "iat": Int(issuedAt.timeIntervalSince1970),
            "exp": Int(expiresAt.timeIntervalSince1970),
            "aud": "appstoreconnect-v1",
        ]
        let headerPart = base64URL(try JSONSerialization.data(withJSONObject: header, options: [.sortedKeys]))
        let claimsPart = base64URL(try JSONSerialization.data(withJSONObject: claims, options: [.sortedKeys]))
        let message = "\(headerPart).\(claimsPart)"
        let key = try P256.Signing.PrivateKey(
            pemRepresentation: credentials.privateKey.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        let signature = try key.signature(for: Data(message.utf8))
        return "\(message).\(base64URL(signature.rawRepresentation))"
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    // MARK: - Transport with deadline

    /// `URLRequest.timeoutInterval` is an idle timeout, so the whole exchange is
    /// also raced against the remaining budget.
    private func send(_ request: URLRequest, within seconds: TimeInterval) async throws -> (Data, HTTPURLResponse) {
        let transport = transport
        return try await withThrowingTaskGroup(of: (Data, HTTPURLResponse).self) { group in
            group.addTask { try await transport.send(request) }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                throw URLError(.timedOut)
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else { throw URLError(.timedOut) }
            return result
        }
    }

    // MARK: - Mutating request limit

    /// At most `mutatingRequestLimit` POST/PATCH/PUT/DELETE requests in flight,
    /// as the old helper enforced.
    private func acquireMutatingSlot() async {
        if mutatingInFlight < Self.mutatingRequestLimit {
            mutatingInFlight += 1
            return
        }
        await withCheckedContinuation { mutatingWaiters.append($0) }
    }

    private func releaseMutatingSlot() {
        if mutatingWaiters.isEmpty {
            mutatingInFlight -= 1
        } else {
            mutatingWaiters.removeFirst().resume()
        }
    }

    // MARK: - Validation

    static func validatedURL(for rawPath: String) throws -> URL {
        let path = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { throw ASCError.invalidURL }

        if path.lowercased().hasPrefix("http://") || path.lowercased().hasPrefix("https://") {
            guard let url = URL(string: path),
                  url.scheme?.lowercased() == "https",
                  url.host?.lowercased() == host,
                  url.port == nil || url.port == 443,
                  url.user == nil, url.password == nil else {
                throw ASCError.invalidURL
            }
            return url
        }

        let relative = path.hasPrefix("/") ? path : "/" + path
        let pathOnly = relative.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? relative
        let unsafe = pathOnly.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F || "#%\\".unicodeScalars.contains($0) }
        guard !unsafe,
              !pathOnly.contains("//"),
              !pathOnly.split(separator: "/").contains(".."),
              let url = URL(string: "https://\(host)\(relative)"),
              url.host == host else {
            throw ASCError.invalidURL
        }
        return url
    }

    private static func validateHeaders(_ headers: [String: String]) throws {
        for (name, value) in headers {
            let hasControl = (name + value).unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
            if hasControl || name.caseInsensitiveCompare("Authorization") == .orderedSame {
                throw ASCError.invalidURL
            }
        }
    }

    // MARK: - Retry helpers

    private static func isTransient(_ error: URLError) -> Bool {
        [.networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost,
         .cannotFindHost, .dnsLookupFailed, .secureConnectionFailed].contains(error.code)
    }

    private static func backoff(_ attempt: Int) -> TimeInterval {
        min(baseRetryDelay * pow(2, Double(attempt)), maxRetryDelay)
    }

    /// Seconds (`"5"`) or an HTTP date.
    static func retryAfterSeconds(_ value: String?, now: Date) -> TimeInterval? {
        guard let value = value?.trimmingCharacters(in: .whitespaces), !value.isEmpty else { return nil }
        if let seconds = TimeInterval(value) { return seconds >= 0 ? seconds : nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        guard let date = formatter.date(from: value) else { return nil }
        return max(date.timeIntervalSince(now), 0)
    }

    // MARK: - Logging helpers

    private static func logPath(_ url: URL) -> String {
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.scheme = nil
        components?.host = nil
        return components?.string ?? url.path
    }

    private static func format(_ seconds: TimeInterval) -> String {
        String(format: "%.1f", seconds)
    }

    static func redact(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > 8 else { return String(repeating: "*", count: max(trimmed.count, 1)) }
        return "\(trimmed.prefix(4))...\(trimmed.suffix(4))"
    }

    static func truncate(_ value: String, limit: Int = 300) -> String {
        let normalized = value.replacingOccurrences(of: "\n", with: "\\n")
        return normalized.count <= limit ? normalized : String(normalized.prefix(limit)) + "..."
    }
}
