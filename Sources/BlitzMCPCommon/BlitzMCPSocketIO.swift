import Darwin
import Foundation

/// Blocking socket I/O shared by the app's MCP socket server and the stdio
/// helper. The wire format is one newline-terminated JSON-RPC message per
/// direction per connection. Reads and writes run in 64 KB chunks against a
/// total deadline (not a per-syscall timeout), so a peer that trickles bytes
/// cannot hold a connection open past it.
public enum BlitzMCPSocketIO {
    public static let chunkSize = 64 * 1024

    public enum IOError: Error, Equatable {
        /// The deadline passed before the line was complete.
        case timedOut
        /// The line grew past the allowed size.
        case tooLarge
        /// `read`/`write` failed with this errno (EPIPE, ECONNRESET, ...).
        case failed(Int32)
    }

    /// A `sockaddr_un` for `path`, or nil if the path does not fit `sun_path`.
    public static func address(path: String) -> sockaddr_un? {
        var address = sockaddr_un()
        let pathLength = path.utf8.count
        guard pathLength > 0, pathLength <= maxPathLength else { return nil }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { destination in
            path.withCString { source in
                destination.copyBytes(from: UnsafeRawBufferPointer(start: source, count: pathLength + 1))
            }
        }
        return address
    }

    /// Longest socket path in bytes (`sun_path` is 104 bytes, NUL-terminated).
    public static var maxPathLength: Int {
        MemoryLayout.size(ofValue: sockaddr_un().sun_path) - 1
    }

    /// A write to a peer that hung up fails with EPIPE instead of raising SIGPIPE.
    public static func disableSIGPIPE(on fd: Int32) {
        var on: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    /// Reads up to the first newline (not included). Returns nil if the peer
    /// closed the connection before sending anything; bytes before a close
    /// without a newline count as the line. Bytes after the newline are dropped.
    public static func readLine(from fd: Int32, deadline: Date, maxBytes: Int = .max) throws -> Data? {
        var line = Data()
        var buffer = [UInt8](repeating: 0, count: chunkSize)
        while true {
            try setTimeout(fd, SO_RCVTIMEO, until: deadline)
            let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, chunkSize) }
            if count == 0 {
                return line.isEmpty ? nil : line
            }
            if count < 0 {
                let code = errno
                if code == EINTR { continue }
                if code == EAGAIN || code == EWOULDBLOCK {
                    if Date() >= deadline { throw IOError.timedOut }
                    continue
                }
                throw IOError.failed(code)
            }
            if let newline = buffer[0..<count].firstIndex(of: 0x0A) {
                line.append(contentsOf: buffer[0..<newline])
                guard line.count <= maxBytes else { throw IOError.tooLarge }
                return line
            }
            line.append(contentsOf: buffer[0..<count])
            guard line.count <= maxBytes else { throw IOError.tooLarge }
        }
    }

    /// Writes `line` and a newline, all of it, before `deadline`.
    public static func writeLine(_ line: String, to fd: Int32, deadline: Date) throws {
        let data = Data((line + "\n").utf8)
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < raw.count {
                try setTimeout(fd, SO_SNDTIMEO, until: deadline)
                let result = Darwin.write(fd, base.advanced(by: written), min(chunkSize, raw.count - written))
                if result < 0 {
                    let code = errno
                    if code == EINTR { continue }
                    if code == EAGAIN || code == EWOULDBLOCK {
                        if Date() >= deadline { throw IOError.timedOut }
                        continue
                    }
                    throw IOError.failed(code)
                }
                written += result
            }
        }
    }

    /// Sets a socket timeout to the time left until `deadline` (at least 1 ms:
    /// a zero timeout would mean "wait forever").
    private static func setTimeout(_ fd: Int32, _ option: Int32, until deadline: Date) throws {
        let remaining = deadline.timeIntervalSinceNow
        guard remaining > 0 else { throw IOError.timedOut }
        let clamped = max(remaining, 0.001)
        var timeout = timeval(
            tv_sec: Int(clamped),
            tv_usec: Int32((clamped - clamped.rounded(.down)) * 1_000_000)
        )
        _ = setsockopt(fd, SOL_SOCKET, option, &timeout, socklen_t(MemoryLayout<timeval>.size))
    }
}
