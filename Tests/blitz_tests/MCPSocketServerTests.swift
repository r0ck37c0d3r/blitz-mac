import BlitzMCPCommon
import Darwin
import Foundation
import Testing
@testable import Blitz

/// `MCPSocketServer` on temporary socket paths (never the app's live socket).
@Suite(.timeLimit(.minutes(1)))
struct MCPSocketServerTests {
    private func temporarySocketPath() -> String {
        // Short name: the whole path must fit sun_path (103 bytes).
        let name = "bt-\(UUID().uuidString.prefix(8)).sock"
        return FileManager.default.temporaryDirectory.appendingPathComponent(name).path
    }

    private func connect(_ path: String) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        BlitzMCPSocketIO.disableSIGPIPE(on: fd)
        guard var address = BlitzMCPSocketIO.address(path: path) else { throw POSIXError(.ENAMETOOLONG) }
        let length = socklen_t(address.sun_len)
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, length) }
        }
        guard result == 0 else {
            let code = errno
            close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        return fd
    }

    private func request(_ path: String, _ line: String, timeout: TimeInterval = 10) throws -> String? {
        let fd = try connect(path)
        defer { close(fd) }
        try BlitzMCPSocketIO.writeLine(line, to: fd, deadline: Date().addingTimeInterval(timeout))
        return try BlitzMCPSocketIO.readLine(from: fd, deadline: Date().addingTimeInterval(timeout))
            .map { String(decoding: $0, as: UTF8.self) }
    }

    private func socketExists(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFSOCK
    }

    @Test func roundTripsALargeResponse() async throws {
        let path = temporarySocketPath()
        let big = String(repeating: "abcdefghij", count: 600_000)  // 6 MB
        let server = MCPSocketServer(path: path) { line in
            line == "big" ? big : "echo:\(line)"
        }
        try server.start()
        defer { server.stop() }

        var info = stat()
        #expect(lstat(path, &info) == 0)
        #expect(info.st_mode & 0o777 == 0o600)

        let response = try await Task.detached { try request(path, "big") }.value
        #expect(response?.utf8.count == big.utf8.count)
        #expect(response == big)
        let echo = try await Task.detached { try request(path, "{\"x\":1}") }.value
        #expect(echo == "echo:{\"x\":1}")
    }

    @Test func aSilentClientDoesNotBlockAnother() async throws {
        let path = temporarySocketPath()
        let server = MCPSocketServer(path: path) { line in "ok:\(line)" }
        try server.start()
        defer { server.stop() }

        let silent = try connect(path)
        defer { close(silent) }
        let start = Date()
        let response = try await Task.detached { try request(path, "second", timeout: 3) }.value
        #expect(response == "ok:second")
        #expect(Date().timeIntervalSince(start) < 1)
    }

    /// One byte every 0.2 s never completes a line; the request deadline is a
    /// total, so the server hangs up after it instead of waiting forever.
    @Test func aTricklingClientIsCutOffAtTheRequestDeadline() async throws {
        let path = temporarySocketPath()
        let server = MCPSocketServer(path: path, requestTimeout: 0.6) { _ in "never" }
        try server.start()
        defer { server.stop() }

        let fd = try connect(path)
        defer { close(fd) }
        let start = Date()
        var closedAfter: TimeInterval?
        for _ in 0..<20 {
            var byte: UInt8 = UInt8(ascii: "x")
            if write(fd, &byte, 1) != 1 {
                closedAfter = Date().timeIntervalSince(start)
                break
            }
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        if closedAfter == nil {
            // The last writes may still succeed into the buffer; the read sees the close.
            let line = try? BlitzMCPSocketIO.readLine(from: fd, deadline: Date().addingTimeInterval(1))
            #expect(line == nil)
            closedAfter = Date().timeIntervalSince(start)
        }
        #expect((closedAfter ?? 99) < 3)
    }

    @Test func stopLeavesASocketAnotherServerRebound() async throws {
        let path = temporarySocketPath()
        let first = MCPSocketServer(path: path) { _ in "first" }
        let second = MCPSocketServer(path: path) { _ in "second" }
        try first.start()
        try second.start()  // takes the path over, as a second Blitz does
        first.stop()

        #expect(socketExists(path))
        let response = try await Task.detached { try request(path, "who") }.value
        #expect(response == "second")

        second.stop()
        #expect(!socketExists(path))
    }

    @Test func startRefusesToReplaceSomethingThatIsNotASocket() throws {
        let path = temporarySocketPath()
        FileManager.default.createFile(atPath: path, contents: Data("keep".utf8))
        defer { unlink(path) }
        let server = MCPSocketServer(path: path) { _ in nil }
        #expect(throws: (any Error).self) { try server.start() }
        #expect(FileManager.default.contents(atPath: path) == Data("keep".utf8))
    }

    @Test func socketPathFitsSunPath() {
        let home = URL(fileURLWithPath: "/Users/someone/.blitz")
        #expect(BlitzMCPTransportPaths.socket(home: home).path == "/Users/someone/.blitz/run/mcp.sock")

        let longHome = URL(fileURLWithPath: "/Users/" + String(repeating: "x", count: 100) + "/.blitz")
        let fallback = BlitzMCPTransportPaths.socket(home: longHome)
        #expect(fallback.path.utf8.count <= BlitzMCPSocketIO.maxPathLength)
        #expect(fallback.lastPathComponent == "blitz-mcp.sock")
    }
}
