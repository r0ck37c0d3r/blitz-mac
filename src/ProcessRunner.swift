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
    /// exit code. With a `timeout`, the process is terminated (SIGTERM, then
    /// SIGKILL after `killGrace`) once it runs longer and the result has
    /// `timedOut` set. If a child the command left behind still holds the
    /// output pipes open, the result is returned anyway after the grace period,
    /// with empty output. `environment` is merged
    /// into the app's environment after the names in `unsetting` are removed.
    static func capture(
        _ executable: String,
        arguments: [String] = [],
        environment: [String: String]? = nil,
        unsetting: Set<String> = [],
        currentDirectory: String? = nil,
        timeout: TimeInterval?
    ) async throws -> Captured {
        try await withCheckedThrowingContinuation { continuation in
            let process = Process()
            let stdoutPipe = Pipe()
            let stderrPipe = Pipe()

            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = [executable] + arguments
            process.standardOutput = stdoutPipe
            process.standardError = stderrPipe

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

            // Use a DispatchGroup to wait for both pipe reads AND process termination.
            // Pipes must be drained on background threads BEFORE the process exits,
            // otherwise the process can block waiting for the pipe buffer to drain
            // while we only start reading after termination — a classic deadlock.
            let group = DispatchGroup()

            var stdoutResult = ""
            var stderrResult = ""

            // Read stdout on a background thread
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                let data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                stdoutResult = String(data: data, encoding: .utf8) ?? ""
                group.leave()
            }

            // Read stderr on a background thread
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                let data = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                stderrResult = String(data: data, encoding: .utf8) ?? ""
                group.leave()
            }

            // Wait for process termination
            group.enter()
            process.terminationHandler = { _ in
                group.leave()
            }

            do {
                try process.run()
            } catch {
                // Process failed to launch. The pipes will return empty data
                // immediately since nothing is writing to them, so the background
                // reads will complete on their own. We still need to wait for
                // the group to avoid resuming the continuation twice.
                group.notify(queue: .global(qos: .userInitiated)) {
                    continuation.resume(throwing: error)
                }
                return
            }

            let timeoutFlag = TimeoutFlag()
            let resumed = TimeoutFlag()
            let finish: @Sendable (Captured) -> Void = { captured in
                guard resumed.setIfUnset() else { return }
                continuation.resume(returning: captured)
            }
            if let timeout {
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) {
                    guard process.isRunning else { return }
                    timeoutFlag.set()
                    process.terminate()
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + killGrace) {
                        if process.isRunning {
                            kill(process.processIdentifier, SIGKILL)
                        }
                        // Do not wait forever on pipes a leftover child keeps open.
                        finish(Captured(exitCode: -1, stdout: "", stderr: "", timedOut: true))
                    }
                }
            }

            // Once all three (stdout read, stderr read, termination) are done, resume
            group.notify(queue: .global(qos: .userInitiated)) {
                finish(Captured(
                    exitCode: process.terminationStatus,
                    stdout: stdoutResult,
                    stderr: stderrResult,
                    timedOut: timeoutFlag.value
                ))
            }
        }
    }

    /// Seconds between SIGTERM and SIGKILL for a command past its timeout.
    static let killGrace: TimeInterval = 2

    private final class TimeoutFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var isSet = false

        func set() {
            lock.lock()
            isSet = true
            lock.unlock()
        }

        /// Sets the flag; returns false if it was already set.
        func setIfUnset() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if isSet { return false }
            isSet = true
            return true
        }

        var value: Bool {
            lock.lock()
            defer { lock.unlock() }
            return isSet
        }
    }

    /// Run a command and stream stdout/stderr line by line.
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
            guard !data.isEmpty, let line = String(data: data, encoding: .utf8) else { return }
            onStdout(line)
        }

        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty, let line = String(data: data, encoding: .utf8) else { return }
            onStderr(line)
        }

        var launchErr: Error?
        do {
            try process.run()
        } catch {
            launchErr = error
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

    func terminate() {
        stdoutPipe.fileHandleForReading.readabilityHandler = nil
        stderrPipe.fileHandleForReading.readabilityHandler = nil
        if process.isRunning {
            process.terminate()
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
