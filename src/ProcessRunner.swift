import Foundation

/// Async wrapper around Process for running shell commands
struct ProcessRunner: Sendable {

    init() {}

    struct ProcessError: Error, LocalizedError {
        let command: String
        let exitCode: Int32
        let stderr: String

        init(command: String, exitCode: Int32, stderr: String) {
            self.command = command
            self.exitCode = exitCode
            self.stderr = stderr
        }

        var errorDescription: String? {
            "Command '\(command)' failed with exit code \(exitCode): \(stderr)"
        }
    }

    /// Output of a finished command.
    struct Captured: Sendable {
        let exitCode: Int32
        let stdout: String
        let stderr: String
        /// The command ran past its timeout and was terminated.
        let timedOut: Bool
    }

    /// A command ran past its timeout and was terminated.
    struct TimeoutError: Error, LocalizedError {
        let command: String
        let seconds: TimeInterval

        var errorDescription: String? {
            "Command '\(command)' did not finish within \(Int(seconds.rounded())) s and was stopped"
        }
    }

    /// Run a command and return stdout. Throws `ProcessError` on a non-zero
    /// exit and `TimeoutError` when a `timeout` is given and the command runs
    /// longer (it is terminated). Without a timeout it may run indefinitely.
    ///
    /// - Note: Pipe reads happen on background threads concurrently with the process
    ///   to avoid deadlocks when the pipe buffer (64KB) fills up.
    @discardableResult
    static func run(
        _ executable: String,
        arguments: [String] = [],
        environment: [String: String]? = nil,
        currentDirectory: String? = nil,
        timeout: TimeInterval? = nil
    ) async throws -> String {
        let result = try await capture(
            executable,
            arguments: arguments,
            environment: environment,
            currentDirectory: currentDirectory,
            timeout: timeout
        )
        let command = "\(executable) \(arguments.joined(separator: " "))"
        if result.timedOut, let timeout {
            throw TimeoutError(command: command, seconds: timeout)
        }
        guard result.exitCode == 0 else {
            throw ProcessError(
                command: command,
                exitCode: result.exitCode,
                stderr: result.stderr.isEmpty ? result.stdout : result.stderr
            )
        }
        return result.stdout
    }

    /// Run a command and return its exit code, stdout and stderr whatever the
    /// exit code. `environment` is merged into the app's environment after the
    /// names in `unsetting` are removed.
    ///
    /// - Output is read as it arrives, so a command that writes more than a
    ///   pipe buffer does not block.
    /// - Once the command has exited, the pipes get `drainGrace` to reach EOF;
    ///   then the result is returned with what was read, even if a child the
    ///   command left behind still holds the pipes open.
    /// - With a `timeout`, the command's process group (Foundation makes the
    ///   child a group leader) gets SIGTERM once it runs longer, SIGKILL after
    ///   `killGrace`, and the result has `timedOut` set and the output read so
    ///   far. A command that exited before the deadline is never reported as
    ///   timed out.
    /// - A launch failure (missing executable, bad working directory) throws.
    /// - Cancelling the calling task stops the command the same way and throws
    ///   `CancellationError`.
    static func capture(
        _ executable: String,
        arguments: [String] = [],
        environment: [String: String]? = nil,
        unsetting: Set<String> = [],
        currentDirectory: String? = nil,
        timeout: TimeInterval?
    ) async throws -> Captured {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [executable] + arguments
        if environment != nil || !unsetting.isEmpty {
            var processEnv = ProcessInfo.processInfo.environment
            for key in unsetting {
                processEnv.removeValue(forKey: key)
            }
            for (key, value) in environment ?? [:] {
                processEnv[key] = value
            }
            process.environment = processEnv
        }
        if let dir = currentDirectory {
            process.currentDirectoryURL = URL(fileURLWithPath: dir)
        }

        let run = CaptureRun(process: process)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                run.start(continuation: continuation, timeout: timeout)
            }
        } onCancel: {
            run.cancel()
        }
    }

    /// Seconds between SIGTERM and SIGKILL for a command past its timeout.
    static let killGrace: TimeInterval = 2

    /// Seconds the output pipes get to reach EOF after the command exited.
    static let drainGrace: TimeInterval = 0.5

    /// Signals the process group led by `pid`, or only `pid` if it does not
    /// lead its group (Foundation makes each child a group leader).
    fileprivate static func signalGroup(_ pid: pid_t, _ signal: Int32) {
        guard pid > 0 else { return }
        if getpgid(pid) == pid || kill(pid, 0) != 0 {
            // Leader alive and leading its group, or already reaped: the
            // group id stays reserved while any member is alive.
            kill(-pid, signal)
        } else {
            kill(pid, signal)
        }
    }

    /// One `capture` call: buffers, completion state and timers, under a lock.
    private final class CaptureRun: @unchecked Sendable {
        private enum Stream { case stdout, stderr }

        private let process: Process
        private let stdoutPipe = Pipe()
        private let stderrPipe = Pipe()
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Captured, Error>?
        private var stdoutData = Data()
        private var stderrData = Data()
        private var stdoutEOF = false
        private var stderrEOF = false
        private var launched = false
        private var exited = false
        private var exitCode: Int32 = -1
        private var timedOut = false
        private var cancelled = false
        private var finished = false

        init(process: Process) {
            self.process = process
        }

        func start(continuation: CheckedContinuation<Captured, Error>, timeout: TimeInterval?) {
            lock.lock()
            if cancelled {
                lock.unlock()
                continuation.resume(throwing: CancellationError())
                return
            }
            self.continuation = continuation
            lock.unlock()

            process.standardOutput = stdoutPipe
            process.standardError = stderrPipe
            stdoutPipe.fileHandleForReading.readabilityHandler = { [self] handle in
                read(handle, .stdout)
            }
            stderrPipe.fileHandleForReading.readabilityHandler = { [self] handle in
                read(handle, .stderr)
            }
            process.terminationHandler = { [self] process in
                process.terminationHandler = nil  // break the process -> handler -> self cycle
                didExit(status: process.terminationStatus)
            }

            do {
                try process.run()
            } catch {
                // Nothing will ever write to or close the pipes: close every end.
                for pipe in [stdoutPipe, stderrPipe] {
                    pipe.fileHandleForReading.readabilityHandler = nil
                    try? pipe.fileHandleForWriting.close()
                    try? pipe.fileHandleForReading.close()
                }
                lock.lock()
                finished = true
                let continuation = self.continuation
                self.continuation = nil
                lock.unlock()
                continuation?.resume(throwing: error)
                return
            }

            lock.lock()
            launched = true
            let stopNow = cancelled && !exited
            lock.unlock()
            if stopNow { stop() }

            if let timeout {
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) { [self] in
                    deadlineReached()
                }
            }
        }

        func cancel() {
            lock.lock()
            cancelled = true
            let stopNow = launched && !exited && !finished
            lock.unlock()
            if stopNow { stop() }
            finish()
        }

        private func read(_ handle: FileHandle, _ stream: Stream) {
            let data = handle.availableData
            lock.lock()
            if data.isEmpty {
                // EOF. Clearing the handler also stops it firing again.
                handle.readabilityHandler = nil
                switch stream {
                case .stdout: stdoutEOF = true
                case .stderr: stderrEOF = true
                }
                let done = stdoutEOF && stderrEOF && exited
                lock.unlock()
                if done { finish() }
                return
            }
            // After the result is returned, keep draining (so a leftover child
            // writing to the pipe does not get SIGPIPE) but drop the data.
            if !finished {
                switch stream {
                case .stdout: stdoutData.append(data)
                case .stderr: stderrData.append(data)
                }
            }
            lock.unlock()
        }

        private func didExit(status: Int32) {
            lock.lock()
            exited = true
            exitCode = status
            let done = stdoutEOF && stderrEOF
            lock.unlock()
            if done {
                finish()
            } else {
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + ProcessRunner.drainGrace) { [self] in
                    finish()
                }
            }
        }

        private func deadlineReached() {
            lock.lock()
            let skip = exited || finished
            lock.unlock()
            // The process may have exited and not been reaped yet: not a timeout.
            guard !skip, !Self.hasExited(process.processIdentifier) else { return }
            lock.lock()
            timedOut = true
            lock.unlock()
            stop()
        }

        /// SIGTERM to the group now, SIGKILL after `killGrace`, then return
        /// what was read if the pipes still have not closed.
        private func stop() {
            let pid = process.processIdentifier
            ProcessRunner.signalGroup(pid, SIGTERM)
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + ProcessRunner.killGrace) { [self] in
                lock.lock()
                let leftovers = !exited || !stdoutEOF || !stderrEOF
                lock.unlock()
                if leftovers {
                    ProcessRunner.signalGroup(pid, SIGKILL)
                }
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + ProcessRunner.drainGrace) { [self] in
                    finish()
                }
            }
        }

        private func finish() {
            lock.lock()
            guard !finished, let continuation else {
                lock.unlock()
                return
            }
            finished = true
            self.continuation = nil
            let result = Captured(
                exitCode: exited ? exitCode : -1,
                stdout: String(decoding: stdoutData, as: UTF8.self),
                stderr: String(decoding: stderrData, as: UTF8.self),
                timedOut: timedOut
            )
            let wasCancelled = cancelled
            stdoutData = Data()
            stderrData = Data()
            lock.unlock()
            if wasCancelled {
                continuation.resume(throwing: CancellationError())
            } else {
                continuation.resume(returning: result)
            }
        }

        /// Whether the child has exited, reaped or not, without reaping it.
        private static func hasExited(_ pid: pid_t) -> Bool {
            var info = siginfo_t()
            while true {
                if waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT) == 0 {
                    return info.si_pid != 0
                }
                if errno != EINTR { return true }  // ECHILD: already reaped
            }
        }
    }

    /// Run a command and stream stdout/stderr in chunks as they arrive.
    /// Check `ManagedProcess.launchError` after calling to detect launch failures.
    static func stream(
        _ executable: String,
        arguments: [String] = [],
        environment: [String: String]? = nil,
        currentDirectory: String? = nil,
        onStdout: @escaping @Sendable (String) -> Void,
        onStderr: @escaping @Sendable (String) -> Void
    ) -> ManagedProcess {
        let process = Process()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()

        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [executable] + arguments
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        if let env = environment {
            var processEnv = ProcessInfo.processInfo.environment
            for (key, value) in env {
                processEnv[key] = value
            }
            process.environment = processEnv
        }

        if let dir = currentDirectory {
            process.currentDirectoryURL = URL(fileURLWithPath: dir)
        }

        stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                // EOF: clear the handler or it fires again and again.
                handle.readabilityHandler = nil
                return
            }
            guard let line = String(data: data, encoding: .utf8) else { return }
            onStdout(line)
        }

        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            guard let line = String(data: data, encoding: .utf8) else { return }
            onStderr(line)
        }

        var launchErr: Error?
        do {
            try process.run()
        } catch {
            launchErr = error
            // Nothing will ever write to or close the pipes: close every end.
            for pipe in [stdoutPipe, stderrPipe] {
                pipe.fileHandleForReading.readabilityHandler = nil
                try? pipe.fileHandleForWriting.close()
                try? pipe.fileHandleForReading.close()
            }
        }

        return ManagedProcess(process: process, stdoutPipe: stdoutPipe, stderrPipe: stderrPipe, launchError: launchErr)
    }
}

/// A running process that can be terminated
final class ManagedProcess: @unchecked Sendable {
    let process: Process
    private let stdoutPipe: Pipe
    private let stderrPipe: Pipe

    /// Non-nil if the process failed to launch
    let launchError: Error?

    init(process: Process, stdoutPipe: Pipe, stderrPipe: Pipe, launchError: Error? = nil) {
        self.process = process
        self.stdoutPipe = stdoutPipe
        self.stderrPipe = stderrPipe
        self.launchError = launchError
    }

    var isRunning: Bool { process.isRunning }

    /// Whether the process was successfully started
    var didLaunch: Bool { launchError == nil && process.processIdentifier != 0 }

    /// SIGTERM to the process group, SIGKILL after `ProcessRunner.killGrace`
    /// if the process is still running.
    func terminate() {
        stdoutPipe.fileHandleForReading.readabilityHandler = nil
        stderrPipe.fileHandleForReading.readabilityHandler = nil
        guard didLaunch, process.isRunning else { return }
        let process = self.process
        let pid = process.processIdentifier
        ProcessRunner.signalGroup(pid, SIGTERM)
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + ProcessRunner.killGrace) {
            if process.isRunning {
                ProcessRunner.signalGroup(pid, SIGKILL)
            }
        }
    }

    /// Wait for the process to exit. Returns immediately if the process never launched.
    func waitUntilExit() async {
        // If the process never started, return immediately
        guard didLaunch else { return }

        // Use Process.waitUntilExit() on a background queue to avoid race conditions
        // with terminationHandler + isRunning check
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async { [process] in
                process.waitUntilExit()
                continuation.resume()
            }
        }
    }

    deinit {
        terminate()
    }
}
