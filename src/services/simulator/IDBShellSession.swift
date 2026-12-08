import Foundation

/// One persistent `idb shell --no-prompt` process.
///
/// Protocol (fb-idb `idb/cli/commands/shell.py`): each command line written to
/// stdin is answered on stdout with `SUCCESS=1`, or with `SUCCESS=0` after the
/// error text on stderr. Argument errors and unexpected exceptions end the
/// process instead. `send` waits for that answer, so a failed tap or swipe
/// surfaces as a thrown error rather than being lost.
final class IDBShellSession: @unchecked Sendable {
    enum Failure: Error, LocalizedError, Equatable {
        case commandFailed(command: String, message: String)
        case shellExited(command: String, status: Int32, message: String)
        case timedOut(command: String, seconds: Double)
        case writeFailed(command: String, message: String)

        var errorDescription: String? {
            switch self {
            case let .commandFailed(command, message):
                return "idb `\(command)` failed: \(message.isEmpty ? "no error output" : message)"
            case let .shellExited(command, status, message):
                return "idb shell exited (status \(status)) during `\(command)`: \(message.isEmpty ? "no error output" : message)"
            case let .timedOut(command, seconds):
                return "idb `\(command)` did not answer within \(Int(seconds))s"
            case let .writeFailed(command, message):
                return "Could not send `\(command)` to idb shell: \(message)"
            }
        }
    }

    private struct Pending {
        let id: UInt64
        let command: String
        let continuation: CheckedContinuation<Void, Error>
    }

    private static let maxStderrBytes = 16 * 1024

    private let process: Process
    private let stdin: FileHandle
    private let lock = NSLock()
    private var pending: [Pending] = []
    private var nextID: UInt64 = 0
    private var stdoutBuffer = Data()
    private var stderrBuffer = Data()
    private var exited = false

    /// Launch `executable arguments...`; arguments must end in `shell --no-prompt ...`.
    init(executable: String, arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        // A write after the shell died must fail with EPIPE, not kill Blitz with SIGPIPE.
        _ = fcntl(stdinPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)

        self.process = process
        self.stdin = stdinPipe.fileHandleForWriting

        stdoutPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil; return }
            self?.consumeStdout(data)
        }
        stderrPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil; return }
            self?.consumeStderr(data)
        }
        process.terminationHandler = { [weak self] proc in
            self?.handleExit(status: proc.terminationStatus)
        }

        try process.run()
    }

    var isRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        return !exited && process.isRunning
    }

    /// Send one command and wait for its `SUCCESS=` answer.
    func send(_ command: String, timeout: Double) async throws {
        let id: UInt64 = lock.withLock { nextID += 1; return nextID }
        let timeoutTask = Task { [weak self] in
            try await Task.sleep(for: .seconds(timeout))
            // If the answer arrived just in time there is nothing to fail and
            // the shell is healthy. Otherwise answers can no longer be matched
            // to commands, so start a fresh shell next time.
            if self?.fail(id: id, with: .timedOut(command: command, seconds: timeout)) == true {
                self?.terminate()
            }
        }
        defer { timeoutTask.cancel() }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            lock.lock()
            if exited {
                let message = stderrText()
                let status = process.terminationStatus
                lock.unlock()
                continuation.resume(throwing: Failure.shellExited(command: command, status: status, message: message))
                return
            }
            pending.append(Pending(id: id, command: command, continuation: continuation))
            lock.unlock()

            do {
                try stdin.write(contentsOf: Data((command + "\n").utf8))
            } catch {
                fail(id: id, with: .writeFailed(command: command, message: error.localizedDescription))
            }
        }
    }

    func terminate() {
        if process.isRunning { process.terminate() }
    }

    // MARK: - Output handling

    private func consumeStdout(_ data: Data) {
        var succeeded: [Pending] = []
        var failed: [Pending] = []
        lock.lock()
        stdoutBuffer.append(data)
        while let newline = stdoutBuffer.firstIndex(of: UInt8(ascii: "\n")) {
            let lineData = stdoutBuffer[stdoutBuffer.startIndex..<newline]
            stdoutBuffer.removeSubrange(stdoutBuffer.startIndex...newline)
            let line = String(decoding: lineData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            guard line.hasPrefix("SUCCESS="), !pending.isEmpty else { continue }
            let request = pending.removeFirst()
            if line == "SUCCESS=1" {
                succeeded.append(request)
                stderrBuffer.removeAll()
            } else {
                failed.append(request)
            }
        }
        lock.unlock()

        for request in succeeded {
            request.continuation.resume()
        }
        guard !failed.isEmpty else { return }
        // idb prints the error to stderr just before SUCCESS=0 on stdout; the
        // two pipes can be delivered in either order, so let stderr catch up.
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { [self] in
            lock.lock()
            let message = stderrText()
            stderrBuffer.removeAll()
            lock.unlock()
            for request in failed {
                request.continuation.resume(throwing: Failure.commandFailed(command: request.command, message: message))
            }
        }
    }

    private func consumeStderr(_ data: Data) {
        lock.lock(); defer { lock.unlock() }
        stderrBuffer.append(data)
        if stderrBuffer.count > Self.maxStderrBytes {
            stderrBuffer.removeFirst(stderrBuffer.count - Self.maxStderrBytes)
        }
    }

    private func handleExit(status: Int32) {
        // Give the stderr handler a moment to deliver the last error text.
        Thread.sleep(forTimeInterval: 0.05)
        lock.lock()
        exited = true
        let message = stderrText()
        let failed = pending
        pending.removeAll()
        lock.unlock()
        for request in failed {
            request.continuation.resume(throwing: Failure.shellExited(command: request.command, status: status, message: message))
        }
    }

    /// Fail the request `id` if it is still waiting. Returns false when it
    /// was already answered (or failed) and nothing was done.
    @discardableResult
    private func fail(id: UInt64, with failure: Failure) -> Bool {
        lock.lock()
        guard let index = pending.firstIndex(where: { $0.id == id }) else { lock.unlock(); return false }
        let request = pending.remove(at: index)
        lock.unlock()
        request.continuation.resume(throwing: failure)
        return true
    }

    /// Caller holds `lock`.
    private func stderrText() -> String {
        String(decoding: stderrBuffer, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
