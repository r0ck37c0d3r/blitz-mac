import BlitzMCPCommon
import Darwin
import Foundation

/// MCP server endpoint owned by the Blitz app.
/// Codex launches a separate stdio helper, and the helper forwards each JSON-RPC
/// request over a Unix domain socket to the running app. Socket I/O runs in
/// `MCPSocketServer`, off this actor; the actor only answers requests.
actor MCPServerService {
    private var transport: MCPSocketServer?
    private(set) var isRunning = false

    private let toolExecutor: MCPExecutor

    init(appState: AppState) {
        self.toolExecutor = MCPExecutor(appState: appState)

        Task { @MainActor in
            appState.toolExecutor = self.toolExecutor
        }
    }

    func start() async throws {
        guard !isRunning else { return }

        Self.removeRetiredTmpSocket()
        let socketURL = BlitzPaths.mcpSocket
        if socketURL.deletingLastPathComponent().standardizedFileURL
            == BlitzMCPTransportPaths.socketDirectory.standardizedFileURL {
            try PrivateFile.ensureDirectory(BlitzMCPTransportPaths.socketDirectory)
        }

        let server = MCPSocketServer(path: socketURL.path) { [weak self] line in
            guard let self else { return nil }
            return await self.processMCPLine(line)
        }
        try server.start()
        transport = server
        isRunning = true

        print("[MCP] Server listening on Unix socket \(socketURL.path)")
    }

    func stop() {
        transport?.stop()
        transport = nil
        isRunning = false
    }

    /// Older versions listened on `/tmp/blitz-mcp-<uid>.sock`. Remove it if it
    /// is a socket owned by this user; anything else at that path is left alone.
    private static func removeRetiredTmpSocket() {
        let path = BlitzMCPTransportPaths.retiredTmpSocket.path
        var info = stat()
        guard lstat(path, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFSOCK,
              info.st_uid == getuid() else { return }
        unlink(path)
    }

    /// A write to a client that already hung up (for example while a slow
    /// tool ran) must fail with EPIPE, not raise SIGPIPE and kill Blitz.
    static func disableSIGPIPE(on fd: Int32) {
        BlitzMCPSocketIO.disableSIGPIPE(on: fd)
    }

    private func processMCPLine(_ line: String) async -> String? {
        guard let body = line.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            return errorResponse(id: NSNull(), code: -32700, message: "Invalid MCP JSON.")
        }

        guard let methodName = json["method"] as? String else {
            return errorResponse(id: json["id"] ?? NSNull(), code: -32600, message: "Invalid MCP request.")
        }

        let id: Any = json["id"] ?? NSNull()
        let hasResponseID = json["id"] != nil
        let isNotification = !hasResponseID || methodName.hasPrefix("notifications/")
        let params = json["params"] as? [String: Any] ?? [:]

        let result: Any
        switch methodName {
        case "initialize":
            let clientVersion = params["protocolVersion"] as? String ?? "2024-11-05"
            result = [
                "protocolVersion": clientVersion,
                "capabilities": [
                    "tools": ["listChanged": false]
                ],
                "serverInfo": [
                    "name": "blitz-mcp",
                    "version": Self.serverVersion()
                ],
                "instructions": Self.instructions
            ] as [String: Any]

        case "notifications/initialized":
            return nil

        case "tools/list":
            result = [
                "tools": MCPRegistry.allTools()
            ]

        case "tools/call":
            let toolName = params["name"] as? String ?? ""
            let toolArgs = params["arguments"] as? [String: Any] ?? [:]
            do {
                result = try await toolExecutor.execute(name: toolName, arguments: toolArgs)
            } catch {
                // A failed tool call is a tool result with isError, which agents
                // read as a failure, not a JSON-RPC error.
                result = MCPExecutor.toolError("Error: \(error.localizedDescription)")
            }

        default:
            if isNotification { return nil }
            return errorResponse(id: id, code: -32601, message: "Unknown MCP method: \(methodName)")
        }

        if isNotification { return nil }

        let response: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id,
            "result": result
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: response),
              let json = String(data: data, encoding: .utf8) else {
            return errorResponse(id: id, code: -32603, message: "Failed to encode MCP response.")
        }
        return json
    }

    /// Sent in the `initialize` result; MCP clients show it to the agent.
    static let instructions = """
    Blitz is a macOS app for building iOS apps. This server controls it: projects, \
    the iOS simulator, App Store Connect (metadata, screenshots, pricing, builds, \
    TestFlight, submission) and the build pipeline. Interact with the simulator through \
    the device_* tools (device_describe_screen, device_tap, device_swipe, \
    device_type_text, device_run_actions, device_screenshot, ...). Call \
    device_describe_screen before tapping and use the centre points it returns. Read \
    tab data with get_tab_state rather than screenshots. Tools that change App Store \
    Connect data, the project, settings or the build pipeline ask the user for approval \
    in Blitz unless the user turned that off; a denied call returns a message saying so.
    """

    /// The app's version (`CFBundleShortVersionString`), or "0.0.0" when not run from a bundle.
    static func serverVersion(bundle: Bundle = .main) -> String {
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        guard let version, !version.isEmpty else { return "0.0.0" }
        return version
    }

    private func errorResponse(id: Any, code: Int, message: String) -> String {
        let payload: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id,
            "error": [
                "code": code,
                "message": message
            ] as [String: Any]
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8) else {
            return #"{"jsonrpc":"2.0","id":null,"error":{"code":-32603,"message":"MCP error."}}"#
        }
        return json
    }

    enum MCPError: Error, LocalizedError {
        case socketCreationFailed
        case bindFailed(code: Int32)
        case listenFailed(code: Int32)
        case invalidSocketPath
        case socketPathTooLong(String)
        case socketPathOccupied(String)
        case readFailed(code: Int32)
        case writeFailed(code: Int32)
        case unknownTool(String)
        case invalidToolArgs

        var errorDescription: String? {
            switch self {
            case .socketCreationFailed:
                return "Failed to create the Blitz MCP socket."
            case .bindFailed(let code):
                return "Failed to bind Blitz MCP socket (\(code))."
            case .listenFailed(let code):
                return "Failed to listen on Blitz MCP socket (\(code))."
            case .invalidSocketPath:
                return "Invalid Blitz MCP socket path."
            case .socketPathTooLong(let path):
                return "The Blitz MCP socket path is longer than macOS allows (\(BlitzMCPSocketIO.maxPathLength) bytes): \(path)"
            case .socketPathOccupied(let path):
                return "Something other than a socket is at the Blitz MCP socket path; move it away: \(path)"
            case .readFailed(let code):
                return "Failed to read from Blitz MCP socket (\(code))."
            case .writeFailed(let code):
                return "Failed to write to Blitz MCP socket (\(code))."
            case .unknownTool(let tool):
                return "Unknown MCP tool: \(tool)"
            case .invalidToolArgs:
                return "Invalid tool arguments."
            }
        }
    }
}

/// Listens on a Unix socket and answers one newline-terminated request per
/// connection with `handler`. Accepting, reading and writing run on dispatch
/// queues, never on an actor, so a client that connects and sends nothing (or
/// reads its response slowly) holds only its own connection, until a total
/// deadline: `requestTimeout` for the request, `responseTimeout` for writing
/// the response.
final class MCPSocketServer: @unchecked Sendable {
    typealias Handler = @Sendable (String) async -> String?

    let path: String
    private let handler: Handler
    private let requestTimeout: TimeInterval
    private let responseTimeout: TimeInterval
    private let maxRequestBytes: Int

    private let lock = NSLock()
    private var acceptSource: DispatchSourceRead?
    /// Device and inode of the socket file this server bound, so `stop()`
    /// removes only its own socket, not one another app bound at the same path since.
    private var boundFile: (device: dev_t, inode: ino_t)?

    private let acceptQueue = DispatchQueue(label: "blitz.mcp.accept")
    private static let clientQueue = DispatchQueue(label: "blitz.mcp.client", attributes: .concurrent)

    init(
        path: String,
        requestTimeout: TimeInterval = 30,
        responseTimeout: TimeInterval = 60,
        maxRequestBytes: Int = 64 * 1024 * 1024,
        handler: @escaping Handler
    ) {
        self.path = path
        self.handler = handler
        self.requestTimeout = requestTimeout
        self.responseTimeout = responseTimeout
        self.maxRequestBytes = maxRequestBytes
    }

    var isListening: Bool {
        lock.lock()
        defer { lock.unlock() }
        return acceptSource != nil
    }

    func start() throws {
        lock.lock()
        defer { lock.unlock() }
        guard acceptSource == nil else { return }

        guard var address = BlitzMCPSocketIO.address(path: path) else {
            throw MCPServerService.MCPError.socketPathTooLong(path)
        }
        // The last app launched takes the path over: remove a socket left
        // there (by a crash, or by another running Blitz). Never anything else.
        var existing = stat()
        if lstat(path, &existing) == 0 {
            guard (existing.st_mode & S_IFMT) == S_IFSOCK else {
                throw MCPServerService.MCPError.socketPathOccupied(path)
            }
            unlink(path)
        }

        let socketFD = socket(AF_UNIX, SOCK_STREAM, 0)
        guard socketFD >= 0 else {
            throw MCPServerService.MCPError.socketCreationFailed
        }
        _ = fcntl(socketFD, F_SETFD, FD_CLOEXEC)

        let addressLength = socklen_t(address.sun_len)
        let bindResult = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(socketFD, $0, addressLength)
            }
        }
        guard bindResult == 0 else {
            let code = errno
            Darwin.close(socketFD)
            throw MCPServerService.MCPError.bindFailed(code: code)
        }
        _ = chmod(path, mode_t(0o600))
        var bound = stat()
        if lstat(path, &bound) == 0 {
            boundFile = (bound.st_dev, bound.st_ino)
        }

        guard Darwin.listen(socketFD, SOMAXCONN) == 0 else {
            let code = errno
            Darwin.close(socketFD)
            unlinkIfOurs()
            throw MCPServerService.MCPError.listenFailed(code: code)
        }

        let currentFlags = fcntl(socketFD, F_GETFL, 0)
        if currentFlags >= 0 {
            _ = fcntl(socketFD, F_SETFL, currentFlags | O_NONBLOCK)
        }

        let source = DispatchSource.makeReadSource(fileDescriptor: socketFD, queue: acceptQueue)
        source.setEventHandler { [weak self] in
            self?.acceptPending(on: socketFD)
        }
        source.setCancelHandler {
            Darwin.close(socketFD)
        }
        source.resume()
        acceptSource = source
    }

    /// Stops accepting and removes the socket file if it is still the one
    /// this server bound. Requests already accepted still get their response.
    func stop() {
        lock.lock()
        let source = acceptSource
        acceptSource = nil
        unlinkIfOurs()
        boundFile = nil
        lock.unlock()
        source?.cancel()
    }

    /// Caller holds `lock`.
    private func unlinkIfOurs() {
        guard let boundFile else { return }
        var current = stat()
        guard lstat(path, &current) == 0,
              current.st_dev == boundFile.device,
              current.st_ino == boundFile.inode else { return }
        unlink(path)
    }

    private func acceptPending(on listenFD: Int32) {
        while true {
            let clientFD = Darwin.accept(listenFD, nil, nil)
            if clientFD < 0 {
                let code = errno
                if code == EINTR { continue }
                if code != EWOULDBLOCK && code != EAGAIN {
                    print("[MCP] accept() failed: \(code)")
                }
                return
            }

            // Client sockets inherit O_NONBLOCK from the listening socket.
            // Make them blocking; the reads and writes use socket timeouts.
            let flags = fcntl(clientFD, F_GETFL, 0)
            if flags >= 0 {
                _ = fcntl(clientFD, F_SETFL, flags & ~O_NONBLOCK)
            }
            _ = fcntl(clientFD, F_SETFD, FD_CLOEXEC)
            BlitzMCPSocketIO.disableSIGPIPE(on: clientFD)

            Self.clientQueue.async { [self] in
                serve(clientFD)
            }
        }
    }

    /// Runs on `clientQueue`: read the request (blocking, with a deadline),
    /// answer it on the Swift concurrency pool, write the response back on
    /// `clientQueue`.
    private func serve(_ clientFD: Int32) {
        let line: String
        do {
            guard let data = try BlitzMCPSocketIO.readLine(
                from: clientFD,
                deadline: Date().addingTimeInterval(requestTimeout),
                maxBytes: maxRequestBytes
            ) else {
                Darwin.close(clientFD)
                return
            }
            line = String(decoding: data, as: UTF8.self)
        } catch {
            print("[MCP] Socket client failed while sending its request: \(error)")
            Darwin.close(clientFD)
            return
        }

        let handler = self.handler
        let responseTimeout = self.responseTimeout
        Task.detached {
            let response = await handler(line)
            Self.clientQueue.async {
                defer { Darwin.close(clientFD) }
                guard let response else { return }
                do {
                    try BlitzMCPSocketIO.writeLine(
                        response,
                        to: clientFD,
                        deadline: Date().addingTimeInterval(responseTimeout)
                    )
                } catch {
                    print("[MCP] Socket client failed while reading its response: \(error)")
                }
            }
        }
    }
}
