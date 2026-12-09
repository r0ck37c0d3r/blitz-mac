import Foundation
import Testing
@testable import Blitz

@Test func testASCAuthBridgeWritesManagedConfigForAgentSessions() throws {
    let fileManager = FileManager.default
    let root = fileManager.temporaryDirectory
        .appendingPathComponent("asc-auth-bridge-\(UUID().uuidString)", isDirectory: true)
    try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fileManager.removeItem(at: root) }

    let bridge = ASCAuthBridge(blitzRoot: root, fileManager: fileManager)
    let credentials = ASCCredentials(
        issuerId: "ISSUER-123",
        keyId: "KEY-123",
        privateKey: """
        -----BEGIN PRIVATE KEY-----
        TESTKEY
        -----END PRIVATE KEY-----
        """
    )

    try bridge.syncCredentials(credentials)

    let configData = try Data(contentsOf: bridge.configURL)
    let configJSON = try JSONSerialization.jsonObject(with: configData) as? [String: Any]

    #expect(configJSON?["default_key_name"] as? String == "BlitzKey")
    #expect(configJSON?["key_id"] as? String == "KEY-123")
    #expect(configJSON?["issuer_id"] as? String == "ISSUER-123")
    #expect(configJSON?["private_key_path"] as? String == bridge.privateKeyURL.path)

    let keys = configJSON?["keys"] as? [[String: Any]]
    #expect(keys?.count == 1)
    #expect(keys?.first?["name"] as? String == "BlitzKey")

    let persistedPrivateKey = try String(contentsOf: bridge.privateKeyURL, encoding: .utf8)
    #expect(persistedPrivateKey.contains("BEGIN PRIVATE KEY"))

    let managedLaunchPath = root.appendingPathComponent("projects/demo").path
    let env = bridge.environmentOverrides(forLaunchPath: managedLaunchPath)
    #expect(env["PATH"]?.hasPrefix(bridge.binDirectory.path + ":") == true)
    let mergedEnv = bridge.environmentOverrides(
        forLaunchPath: managedLaunchPath,
        baseEnvironment: ["PATH": "/tmp/login-shell/bin:/usr/bin:/bin"]
    )
    #expect(mergedEnv["PATH"] == "\(bridge.binDirectory.path):/tmp/login-shell/bin:/usr/bin:/bin")
    #expect(FileManager.default.isExecutableFile(atPath: bridge.ascWrapperURL.path))

    let wrapper = try String(contentsOf: bridge.ascWrapperURL, encoding: .utf8)
    #expect(!wrapper.contains("ascd"))
    #expect(wrapper.contains("ASC_CONFIG_PATH"))
    #expect(wrapper.contains(bridge.configURL.path))
    #expect(wrapper.contains(bridge.binDirectory.appendingPathComponent("asc-real").path))
    #expect(wrapper.contains("/opt/homebrew/bin/asc"))

    #expect(bridge.agentCommandAssignments(forLaunchPath: managedLaunchPath)
        == ["PATH='\(bridge.binDirectory.path)':\"$PATH\""])
    #expect(bridge.agentCommandAssignments(forLaunchPath: "/tmp/not-managed").isEmpty)

    let unrelatedEnv = bridge.environmentOverrides(forLaunchPath: "/tmp/not-managed")
    #expect(unrelatedEnv.isEmpty)
}

@Test func testASCWebSessionStoreMatchesASCCacheShapeAndPreservesSessions() throws {
    let firstSession = IrisSession(
        cookies: [
            .init(name: "DES123", value: "alpha", domain: ".apple.com", path: "/"),
            .init(name: "itctx", value: "beta", domain: ".appstoreconnect.apple.com", path: "/"),
        ],
        email: "first@example.com",
        capturedAt: Date(timeIntervalSince1970: 1)
    )
    let secondSession = IrisSession(
        cookies: [
            .init(name: "myacinfo", value: "gamma", domain: ".apple.com", path: "/"),
        ],
        email: "second@example.com",
        capturedAt: Date(timeIntervalSince1970: 2)
    )

    let firstData = try ASCWebSessionStore.mergedData(
        storing: firstSession,
        into: nil,
        now: Date(timeIntervalSince1970: 10)
    )
    let mergedData = try ASCWebSessionStore.mergedData(
        storing: secondSession,
        into: firstData,
        now: Date(timeIntervalSince1970: 20)
    )

    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let mergedStore = try decoder.decode(ASCWebSessionStore.self, from: mergedData)

    #expect(mergedStore.version == 1)
    #expect(mergedStore.sessions.count == 2)
    #expect(mergedStore.lastKey != nil)

    let storedEmails = Set(mergedStore.sessions.values.compactMap(\.userEmail))
    #expect(storedEmails == Set(["first@example.com", "second@example.com"]))

    let firstStoredSession = mergedStore.sessions.values.first { $0.userEmail == "first@example.com" }
    #expect(firstStoredSession?.cookies["https://appstoreconnect.apple.com/"]?.count == 2)
    #expect(firstStoredSession?.cookies["https://idmsa.apple.com/"]?.count == 1)
    #expect(firstStoredSession?.cookies["https://gsa.apple.com/"]?.count == 1)

    let removedData = try ASCWebSessionStore.removingSession(
        email: "second@example.com",
        from: mergedData
    )
    #expect(removedData != nil)

    let removedStore = try decoder.decode(ASCWebSessionStore.self, from: try #require(removedData))
    #expect(removedStore.sessions.count == 1)
    #expect(removedStore.sessions.values.first?.userEmail == "first@example.com")
    #expect(removedStore.lastKey == removedStore.sessions.keys.first)
}

/// Runs the shim against a fake `asc` that prints its arguments.
private func runASCShim(allowed: Bool?, _ arguments: [String]) throws -> (status: Int32, out: String, err: String) {
    let fileManager = FileManager.default
    let root = fileManager.temporaryDirectory
        .appendingPathComponent("asc-shim-\(UUID().uuidString)", isDirectory: true)
    try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fileManager.removeItem(at: root) }

    let bridge = ASCAuthBridge(blitzRoot: root, fileManager: fileManager)
    try bridge.installCLIShims()
    let fake = bridge.binDirectory.appendingPathComponent("asc-real")
    try "#!/bin/sh\necho \"ran: $*\"\necho \"auto-login-off=${ASC_WEB_NO_AUTO_LOGIN:-}\" >&2\n".write(to: fake, atomically: true, encoding: .utf8)
    try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
    if let allowed {
        let settings = try JSONSerialization.data(withJSONObject: ["appleWebSessionAllowed": allowed, "showCursor": true])
        try settings.write(to: bridge.settingsURL)
    }

    let process = Process()
    process.executableURL = bridge.ascWrapperURL
    process.arguments = arguments
    let out = Pipe(), err = Pipe()
    process.standardOutput = out
    process.standardError = err
    try process.run()
    let outData = out.fileHandleForReading.readDataToEndOfFile()
    let errData = err.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (process.terminationStatus, String(decoding: outData, as: UTF8.self), String(decoding: errData, as: UTF8.self))
}

@Test func testASCShimRefusesWebSessionCommandsWhileConsentIsOff() throws {
    let refused: [[String]] = [
        ["web", "privacy", "pull", "--app", "1"],
        ["--profile", "Work", "web", "auth", "status"],
        ["--debug", "web", "apps", "create"],
        ["validate", "--app", "1", "--deep"],
        ["validate", "--deep=true", "--app", "1"],
        ["cloudkit", "console", "login", "--apple-id", "a@example.com"],
        ["cloudkit", "tokens", "list"],
        ["cloudkit", "schema", "deploy", "--container", "c", "--confirm"],
        ["cloudkit", "--debug", "schema", "history"],
        ["versions", "rating-reset", "view", "--app", "1"],
    ]
    for allowed in [false, nil] as [Bool?] {
        for arguments in refused {
            let result = try runASCShim(allowed: allowed, arguments)
            #expect(result.status == 1, "\(arguments)")
            #expect(result.out.isEmpty, "\(arguments)")
            #expect(result.err.contains("Apple ID web session"), "\(arguments)")
        }
    }
    let message = try runASCShim(allowed: false, ["validate", "--deep"]).err
    #expect(message.contains("asc validate --deep uses"))
}

@Test func testASCShimRunsOtherCommandsAndWebCommandsWithConsent() throws {
    let passes: [[String]] = [
        ["builds", "list"],
        ["apps", "list", "--name", "web"],
        ["--profile", "web", "apps", "list"],
        ["validate", "--app", "1"],
        ["validate", "--app", "1", "--deep=false"],
        ["webhooks", "list"],
        ["apps", "list", "--deep"],
        ["cloudkit", "teams", "list"],
        ["cloudkit", "schema", "export", "--container", "c"],
        ["versions", "list", "--app", "1"],
        [],
    ]
    for arguments in passes {
        let result = try runASCShim(allowed: false, arguments)
        #expect(result.status == 0, "\(arguments)")
        #expect(result.out == "ran: \(arguments.joined(separator: " "))\n", "\(arguments)")
    }
    for arguments in [["web", "privacy", "pull"], ["validate", "--deep"], ["cloudkit", "console", "login"]] {
        let result = try runASCShim(allowed: true, arguments)
        #expect(result.status == 0, "\(arguments)")
        #expect(result.out == "ran: \(arguments.joined(separator: " "))\n", "\(arguments)")
        #expect(result.err == "auto-login-off=\n", "\(arguments)")
    }
    // While off, the CLI may not sign in on its own in any command.
    #expect(try runASCShim(allowed: false, ["builds", "list"]).err == "auto-login-off=1\n")
}
