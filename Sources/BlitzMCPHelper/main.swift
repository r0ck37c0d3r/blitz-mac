import BlitzMCPCommon
import Darwin
import Foundation

@main
struct BlitzMCPHelper {
    private struct RequestMetadata {
        let expectsResponse: Bool
        let id: Any
        let startupTimeout: TimeInterval
        let responseTimeout: TimeInterval
    }

    private enum HelperError: LocalizedError {
        case bridgeUnavailable
        /// The request was sent in full, then the connection failed. Blitz may
        /// have run it, so it is never resent.
        case connectionLostAfterSend
        case responseTimeout
        case emptyResponse
        case invalidSocketPath
        case socketCreateFailed
        case writeFailed

        var errorDescription: String? {
            switch self {
            case .bridgeUnavailable:
                return "Cannot connect to Blitz. Is it running?"
            case .connectionLostAfterSend:
                return "The connection to Blitz closed before it answered. The request may have run; check the current state before trying again."
            case .responseTimeout:
                return "Timed out waiting for a response from Blitz."
            case .emptyResponse:
                return "Blitz returned an empty MCP response."
            case .invalidSocketPath:
                return "Blitz MCP socket path is too long for macOS: \(BlitzMCPTransportPaths.socket.path)"
            case .socketCreateFailed:
                return "Failed to open the Blitz MCP socket."
            case .writeFailed:
                return "Failed to send the MCP request to Blitz."
            }
        }
    }

    static func main() async {
        // A closed stdout (the agent went away) or a socket the app closed must
        // surface as a write error, not kill the helper with SIGPIPE.
        signal(SIGPIPE, SIG_IGN)
        do {
            for try await line in FileHandle.standardInput.bytes.lines {
                try handleLine(String(line))
            }
        } catch {
            log("MCP helper stopped: \(error.localizedDescription)")
            exit(1)
        }
    }

    private static func handleLine(_ line: String) throws {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let metadata = parseRequestMetadata(trimmed)

        do {
            if let response = try sendRequest(trimmed, metadata: metadata) {
                try writeLine(response, to: STDOUT_FILENO)
            }
        } catch {
            if metadata.expectsResponse {
                let response = errorResponse(id: metadata.id, message: error.localizedDescription)
                try writeLine(response, to: STDOUT_FILENO)
            } else {
                log("Notification failed: \(error.localizedDescription)")
            }
        }
    }

    private static func parseRequestMetadata(_ line: String) -> RequestMetadata {
        guard let data = line.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return RequestMetadata(expectsResponse: true, id: NSNull(), startupTimeout: 10, responseTimeout: 30)
        }

        let method = json["method"] as? String ?? ""
        let toolName = (json["params"] as? [String: Any])?["name"] as? String
        return RequestMetadata(
            expectsResponse: json["id"] != nil,
            id: json["id"] ?? NSNull(),
            startupTimeout: method == "initialize" ? 30 : 10,
            responseTimeout: BlitzMCPTimeouts.response(method: method, toolName: toolName)
        )
    }

    private static func sendRequest(_ line: String, metadata: RequestMetadata) throws -> String? {
        let deadline = Date().addingTimeInterval(metadata.startupTimeout)
        let socketPath = BlitzMCPTransportPaths.socket.path

        while true {
            do {
                return try sendRequestOnce(
                    line,
                    expectsResponse: metadata.expectsResponse,
                    responseTimeout: metadata.responseTimeout,
                    socketPath: socketPath
                )
            } catch HelperError.bridgeUnavailable {
                guard Date() < deadline else { throw HelperError.bridgeUnavailable }
                usleep(250_000)
            } catch let error as POSIXError where shouldRetry(error.code) {
                guard Date() < deadline else { throw HelperError.bridgeUnavailable }
                usleep(250_000)
            } catch {
                throw error
            }
        }
    }

    private static func sendRequestOnce(
        _ line: String,
        expectsResponse: Bool,
        responseTimeout: TimeInterval,
        socketPath: String
    ) throws -> String? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw HelperError.socketCreateFailed }
        defer { Darwin.close(fd) }
        BlitzMCPSocketIO.disableSIGPIPE(on: fd)

        guard var address = BlitzMCPSocketIO.address(path: socketPath) else {
            throw HelperError.invalidSocketPath
        }
        let addressLength = socklen_t(address.sun_len)
        let connectResult = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                Darwin.connect(fd, sockaddrPointer, addressLength)
            }
        }
        guard connectResult == 0 else {
            throw mapConnectError(errno)
        }

        do {
            try BlitzMCPSocketIO.writeLine(line, to: fd, deadline: Date().addingTimeInterval(30))
        } catch {
            throw HelperError.writeFailed
        }
        guard expectsResponse else { return nil }

        // From here on the request is with Blitz: no failure may lead to a resend.
        let response: Data?
        do {
            response = try BlitzMCPSocketIO.readLine(from: fd, deadline: Date().addingTimeInterval(responseTimeout))
        } catch BlitzMCPSocketIO.IOError.timedOut {
            throw HelperError.responseTimeout
        } catch {
            throw HelperError.connectionLostAfterSend
        }
        guard let response, !response.isEmpty else {
            throw HelperError.emptyResponse
        }
        return String(decoding: response, as: UTF8.self)
    }

    private static func shouldRetry(_ code: POSIXErrorCode) -> Bool {
        switch code {
        case .ENOENT, .ECONNREFUSED, .EAGAIN, .ETIMEDOUT, .ECONNRESET:
            return true
        default:
            return false
        }
    }

    private static func mapConnectError(_ code: Int32) -> Error {
        guard let posixCode = POSIXErrorCode(rawValue: code) else {
            return HelperError.bridgeUnavailable
        }
        if shouldRetry(posixCode) {
            return POSIXError(posixCode)
        }
        return HelperError.bridgeUnavailable
    }

    private static func errorResponse(id: Any, message: String) -> String {
        let payload: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id,
            "error": [
                "code": -32000,
                "message": message
            ] as [String: Any]
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8) else {
            return #"{"jsonrpc":"2.0","id":null,"error":{"code":-32000,"message":"Unknown Blitz MCP error."}}"#
        }
        return json
    }

    private static func log(_ message: String) {
        try? writeLine(message, to: STDERR_FILENO)
    }

    private static func writeLine(_ line: String, to fd: Int32) throws {
        let data = Data((line + "\n").utf8)
        try data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return }
            var bytesWritten = 0
            while bytesWritten < rawBuffer.count {
                let nextPointer = baseAddress.advanced(by: bytesWritten)
                let result = Darwin.write(fd, nextPointer, rawBuffer.count - bytesWritten)
                if result < 0 {
                    if errno == EINTR { continue }
                    throw HelperError.writeFailed
                }
                bytesWritten += result
            }
        }
    }
}
