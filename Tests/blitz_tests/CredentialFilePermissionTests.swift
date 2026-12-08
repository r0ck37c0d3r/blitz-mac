import Foundation
import Testing
@testable import Blitz

// Credential files must be 0600 in 0700 directories from the moment they exist,
// and files left wider by older builds must be tightened on load or launch.

private func mode(_ url: URL) throws -> Int {
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    return (attributes[.posixPermissions] as! NSNumber).intValue & 0o777
}

private func makeTempHome() throws -> URL {
    let home = FileManager.default.temporaryDirectory
        .appendingPathComponent("blitz-perms-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    return home
}

private let testCredentials = ASCCredentials(
    issuerId: "ISSUER-123",
    keyId: "KEY-123",
    privateKey: "-----BEGIN PRIVATE KEY-----\nTESTKEY\n-----END PRIVATE KEY-----"
)

@Test func credentialsSaveCreatesPrivateFilesAndDirectories() throws {
    let home = try makeTempHome()
    defer { try? FileManager.default.removeItem(at: home) }
    let root = home.appendingPathComponent(".blitz", isDirectory: true)

    try testCredentials.save(blitzRoot: root)

    let bridge = ASCAuthBridge(blitzRoot: root, bundledASCDPathProvider: { nil })
    #expect(try mode(root) == 0o700)
    #expect(try mode(ASCCredentials.credentialsURL(blitzRoot: root)) == 0o600)
    #expect(try mode(bridge.bridgeDirectory) == 0o700)
    #expect(try mode(bridge.configURL) == 0o600)
    #expect(try mode(bridge.privateKeyURL) == 0o600)
    #expect(ASCCredentials.load(blitzRoot: root)?.keyId == "KEY-123")

    // No temporary files are left next to the credentials.
    let leftovers = try FileManager.default.contentsOfDirectory(atPath: root.path)
        .filter { $0.hasSuffix(".tmp") }
    #expect(leftovers.isEmpty)
}

@Test func credentialsSaveReplacesWorldReadableFileAndKeepsSharedRootMode() throws {
    let home = try makeTempHome()
    defer { try? FileManager.default.removeItem(at: home) }
    let root = home.appendingPathComponent(".blitz", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path)
    let url = ASCCredentials.credentialsURL(blitzRoot: root)
    try Data("{}".utf8).write(to: url)
    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)

    try testCredentials.save(blitzRoot: root)

    #expect(try mode(url) == 0o600)
    #expect(try mode(root) == 0o755)
}

@Test func credentialsLoadTightensWorldReadableFile() throws {
    let home = try makeTempHome()
    defer { try? FileManager.default.removeItem(at: home) }
    let root = home.appendingPathComponent(".blitz", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let url = ASCCredentials.credentialsURL(blitzRoot: root)
    try JSONEncoder().encode(testCredentials).write(to: url)
    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)

    #expect(ASCCredentials.load(blitzRoot: root)?.issuerId == "ISSUER-123")
    #expect(try mode(url) == 0o600)
}

@Test func launchTighteningFixesAgentCredentialFiles() throws {
    let home = try makeTempHome()
    defer { try? FileManager.default.removeItem(at: home) }
    let root = home.appendingPathComponent(".blitz", isDirectory: true)
    let bridge = ASCAuthBridge(blitzRoot: root, bundledASCDPathProvider: { nil })
    let fm = FileManager.default
    try fm.createDirectory(at: bridge.bridgeDirectory, withIntermediateDirectories: true)
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bridge.bridgeDirectory.path)
    let files = [
        ASCCredentials.credentialsURL(blitzRoot: root),
        bridge.configURL,
        bridge.privateKeyURL,
        bridge.webSessionURL,
    ]
    for file in files {
        try Data("x".utf8).write(to: file)
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
    }

    bridge.tightenCredentialFilePermissions()

    #expect(try mode(bridge.bridgeDirectory) == 0o700)
    for file in files {
        #expect(try mode(file) == 0o600, "\(file.lastPathComponent)")
    }
}

@Test func webSessionSyncWritesPrivateFile() throws {
    let home = try makeTempHome()
    defer { try? FileManager.default.removeItem(at: home) }
    let bridge = ASCAuthBridge(
        blitzRoot: home.appendingPathComponent(".blitz", isDirectory: true),
        bundledASCDPathProvider: { nil }
    )

    try bridge.syncWebSession(Data(#"{"version":1}"#.utf8))

    #expect(try mode(bridge.bridgeDirectory) == 0o700)
    #expect(try mode(bridge.webSessionURL) == 0o600)
}

@Test func signingTighteningFixesKeysAndBundlesOnly() throws {
    let home = try makeTempHome()
    defer { try? FileManager.default.removeItem(at: home) }
    let fm = FileManager.default
    let signingRoot = home.appendingPathComponent(".blitz/signing", isDirectory: true)
    let bundleDir = signingRoot.appendingPathComponent("com.example.app", isDirectory: true)
    try fm.createDirectory(at: bundleDir, withIntermediateDirectories: true)
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bundleDir.path)
    for name in ["development.key", "development.p12", "development.csr"] {
        let url = bundleDir.appendingPathComponent(name)
        try Data("x".utf8).write(to: url)
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
    }

    BuildPipelineService.tightenSigningFilePermissions(signingRoot: signingRoot)

    #expect(try mode(bundleDir) == 0o700)
    #expect(try mode(bundleDir.appendingPathComponent("development.key")) == 0o600)
    #expect(try mode(bundleDir.appendingPathComponent("development.p12")) == 0o600)
    #expect(try mode(bundleDir.appendingPathComponent("development.csr")) == 0o644)
}

/// The signing flow pre-creates the key file as 0600 and lets openssl fill it.
/// This checks that the system openssl keeps that file (and its mode).
@Test func opensslKeepsModeOfPrecreatedKeyFile() throws {
    let home = try makeTempHome()
    defer { try? FileManager.default.removeItem(at: home) }
    let keyURL = home.appendingPathComponent("test.key")

    try PrivateFile.createEmpty(at: keyURL)
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
    process.arguments = ["genrsa", "-out", keyURL.path, "2048"]
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()

    #expect(process.terminationStatus == 0)
    #expect(try mode(keyURL) == 0o600)
    #expect(try String(contentsOf: keyURL, encoding: .utf8).contains("PRIVATE KEY"))
}

@Test func privateFileWriteReplacesExistingFileWithOwnerOnlyMode() throws {
    let home = try makeTempHome()
    defer { try? FileManager.default.removeItem(at: home) }
    let dir = home.appendingPathComponent("private_keys", isDirectory: true)
    let url = dir.appendingPathComponent("AuthKey_TEST.p8")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try Data("old".utf8).write(to: url)
    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)

    try PrivateFile.ensureDirectory(dir)
    try PrivateFile.write(Data("new".utf8), to: url)

    #expect(try mode(dir) == 0o700)
    #expect(try mode(url) == 0o600)
    #expect(try String(contentsOf: url, encoding: .utf8) == "new")
    #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["AuthKey_TEST.p8"])
}
