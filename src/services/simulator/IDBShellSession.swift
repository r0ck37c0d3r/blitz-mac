import Foundation

/// One persistent `idb shell --no-prompt` process.
///
/// Protocol (fb-idb `idb/cli/commands/shell.py`): each command line written to
/// stdin is answered on stdout with `SUCCESS=1`, or with `SUCCESS=0` after the
/// error text on stderr; what the command prints (the JSON of `ui
/// describe-point`) comes on stdout before that line. Argument errors and
/// unexpected exceptions end the process instead. `send` waits for that answer,
/// so a failed tap or swipe surfaces as a thrown error rather than being lost,
/// and returns the printed lines.
///
/// Commands are serialised: one is written only after the previous one was
/// answered, and its timeout starts when it is written, so a command queued
/// behind a long typing call does not time out while it waits. After a timeout
/// the session is poisoned: a late answer could otherwise be taken for the next
/// command's, so it refuses further commands and the shell is terminated.
final class IDBShellSession: @unchecked Sendable {
    enum Failure: Error, LocalizedError, Equatable {
        case commandFailed(command: String, message: String)
        case shellExited(command: String, status: Int32, message: String)
        case timedOut(command: String, seconds: Double)
        case writeFailed(command: String, message: String)
        /// The session timed out earlier (or exited) and takes no more commands.
        case unusable(command: String)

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
            case let .unusable(command):
                return "idb shell is no longer usable (an earlier command timed out); `\(command)` was not sent"
            }
        }
    }

    private struct Pending {
        let id: UInt64
        let command: String
        let continuation: CheckedContinuation<String, Error>
    }

    private static let maxStderrBytes = 16 * 1024
    private static let maxOutputBytes = 4 * 1024 * 1024

    private let process: Process
    private let stdin: FileHandle
    private let lock = NSLock()
    private var pending: [Pending] = []
    private var nextID: UInt64 = 0
    private var stdoutBuffer = Data()
    private var stderrBuffer = Data()
    /// Lines the command in progress printed before its `SUCCESS=` answer.
    private var output: [String] = []
    private var outputBytes = 0
    private var exited = false
    /// Set when a command timed out; the session takes no more commands.
    private var poisoned = false
    /// A command is written and waiting for its answer.
    private var busy = false
    /// Commands waiting for their turn, in order.
    private var waiters: [CheckedContinuation<Void, Never>] = []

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

    /// Running and not poisoned: safe to send another command.
    var isUsable: Bool {
        lock.lock(); defer { lock.unlock() }
        return !exited && !poisoned && process.isRunning
    }

    /// Send one command and wait for its `SUCCESS=` answer. Waits for earlier
    /// commands first; `timeout` counts from when this command is written.
    /// Returns what the command printed on stdout.
    @discardableResult
    func send(_ command: String, timeout: Double) async throws -> String {
        await acquireTurn()
        defer { releaseTurn() }

        if lock.withLock({ poisoned }) {
            throw Failure.unusable(command: command)
        }

        let id: UInt64 = lock.withLock { nextID += 1; return nextID }
        let timeoutTask = Task { [weak self] in
            try await Task.sleep(for: .seconds(timeout))
            // If the answer arrived just in time there is nothing to fail and
            // the shell is healthy. Otherwise answers can no longer be matched
            // to commands: poison the session at once (a late answer must not
            // answer the next command) and stop the shell.
            if self?.fail(id: id, with: .timedOut(command: command, seconds: timeout), poison: true) == true {
                self?.terminate()
            }
        }
        defer { timeoutTask.cancel() }

        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
            lock.lock()
            if poisoned {
                lock.unlock()
                continuation.resume(throwing: Failure.unusable(command: command))
                return
            }
            if exited {
                let message = stderrText()
                let status = process.terminationStatus
                lock.unlock()
                continuation.resume(throwing: Failure.shellExited(command: command, status: status, message: message))
                return
            }
            output.removeAll()
            outputBytes = 0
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

    // MARK: - Turns

    private func acquireTurn() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if busy {
                waiters.append(continuation)
                lock.unlock()
            } else {
                busy = true
                lock.unlock()
                continuation.resume()
            }
        }
    }

    private func releaseTurn() {
        lock.lock()
        if waiters.isEmpty {
            busy = false
            lock.unlock()
        } else {
            // Hand the turn straight to the next command; `busy` stays true.
            let next = waiters.removeFirst()
            lock.unlock()
            next.resume()
        }
    }

    // MARK: - Output handling

    private func consumeStdout(_ data: Data) {
        var succeeded: [(request: Pending, output: String)] = []
        var failed: [Pending] = []
        lock.lock()
        stdoutBuffer.append(data)
        while let newline = stdoutBuffer.firstIndex(of: UInt8(ascii: "\n")) {
            let lineData = stdoutBuffer[stdoutBuffer.startIndex..<newline]
            stdoutBuffer.removeSubrange(stdoutBuffer.startIndex...newline)
            let line = String(decoding: lineData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            // After a timeout, answers cannot be matched to commands any more.
            guard !poisoned, !pending.isEmpty else { continue }
            guard line.hasPrefix("SUCCESS=") else {
                if outputBytes + line.utf8.count <= Self.maxOutputBytes {
                    output.append(line)
                    outputBytes += line.utf8.count
                }
                continue
            }
            let request = pending.removeFirst()
            if line == "SUCCESS=1" {
                succeeded.append((request, output.joined(separator: "\n")))
                stderrBuffer.removeAll()
            } else {
                failed.append(request)
            }
            output.removeAll()
            outputBytes = 0
        }
        lock.unlock()

        for answer in succeeded {
            answer.request.continuation.resume(returning: answer.output)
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
    private func fail(id: UInt64, with failure: Failure, poison: Bool = false) -> Bool {
        lock.lock()
        guard let index = pending.firstIndex(where: { $0.id == id }) else { lock.unlock(); return false }
        if poison { poisoned = true }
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
