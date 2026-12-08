import BlitzMCPCommon
import Foundation
import Testing
@testable import Blitz

@Test func processOutputCollectorPrioritizesAppIconFailures() {
    let collector = ProcessOutputCollector(maxStoredLines: 40, maxSummaryLines: 12)

    collector.appendStdout("CompileAssetCatalogVariant thinned /tmp/Assets.car")
    collector.appendStderr("/tmp/App.xcassets: error: The app icon set named \"AppIcon\" did not have any applicable content.")
    collector.appendStdout("** ARCHIVE FAILED **")

    let summary = collector.summary

    #expect(summary.contains("CompileAssetCatalogVariant"))
    #expect(summary.contains("app icon set named \"AppIcon\""))
}

@Test func artifactMetadataParsesBuildAndVersionFromInfoPlist() {
    let plistXML = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
        <key>CFBundleShortVersionString</key>
        <string>1.0</string>
        <key>CFBundleVersion</key>
        <string>42</string>
        <key>ITSAppUsesNonExemptEncryption</key>
        <false/>
    </dict>
    </plist>
    """

    let metadata = MCPExecutor.artifactMetadata(fromPlistXML: plistXML)

    #expect(metadata?.shortVersion == "1.0")
    #expect(metadata?.buildNumber == "42")
    #expect(metadata?.hasEncryptionDeclaration == true)
}

@Test func buildUploadProcessingHintDecodesKnownAppIconErrorCodes() {
    let hint = MCPExecutor.buildUploadProcessingHint(codes: ["90023", "90713", "90022"])

    #expect(hint?.contains("app icon payload") == true)
    #expect(hint?.contains("1024x1024 App Store icon") == true)
}

@Test func buildsUploadCommandArgumentsUseHelperUploadPath() {
    let args = BuildPipelineService.buildsUploadCommandArguments(
        appId: "6761669298",
        artifactPath: "/tmp/NotesApp.ipa",
        platform: .iOS,
        skipPolling: true
    )

    #expect(Array(args.prefix(3)) == ["builds", "upload", "--app"])
    #expect(args.contains("--ipa"))
    #expect(args.contains("--verify-timeout"))
    #expect(!args.contains("altool"))
}

@Test func buildsUploadCommandArgumentsWaitForProcessingUnlessSkipped() {
    let skipping = BuildPipelineService.buildsUploadCommandArguments(
        appId: "1", artifactPath: "/tmp/App.ipa", platform: .iOS, skipPolling: true
    )
    let verifyIndex = skipping.firstIndex(of: "--verify-timeout")
    #expect(verifyIndex.map { skipping[$0 + 1] } == "15s")
    #expect(!skipping.contains("--wait"))

    let waiting = BuildPipelineService.buildsUploadCommandArguments(
        appId: "1", artifactPath: "/tmp/App.pkg", platform: .macOS, skipPolling: false
    )
    #expect(waiting.contains("--wait"))
    #expect(!waiting.contains("--verify-timeout"))
    #expect(Array(waiting.suffix(2)) == ["--output", "json"])
}

@Test func uploadTimeoutsOutlastTheCLIAndTheMCPHelperOutlastsTheUpload() {
    // asc 7.16.0: --wait 30 min, transfer and commit 5 min each.
    #expect(BuildPipelineService.cliBuildWaitSeconds == 30 * 60)
    #expect(BuildPipelineService.cliUploadWaitTimeoutSeconds == 45 * 60)
    #expect(BuildPipelineService.cliUploadWaitTimeoutSeconds
        > BuildPipelineService.cliBuildWaitSeconds + 2 * BuildPipelineService.cliTransferStepSeconds)
    #expect(BuildPipelineService.cliUploadTimeoutSeconds
        > 2 * BuildPipelineService.cliTransferStepSeconds + TimeInterval(BuildPipelineService.cliUploadVerifySeconds))

    // The agent's tool call must not time out while the upload still runs.
    let helperWait = BlitzMCPTimeouts.response(method: "tools/call", toolName: "app_store_upload")
    #expect(helperWait == BlitzMCPTimeouts.appStoreUploadResponse)
    #expect(helperWait >= MCPExecutor.approvalTimeoutSeconds + BuildPipelineService.cliUploadWaitTimeoutSeconds + 5 * 60)
    #expect(BlitzMCPTimeouts.response(method: "tools/call", toolName: "app_get_state") == BlitzMCPTimeouts.defaultResponse)
    #expect(BlitzMCPTimeouts.response(method: "initialize", toolName: nil) == BlitzMCPTimeouts.initializeResponse)
}

@Test func validatedBuildUploadCLIResultRejectsUnuploadedReservations() {
    let stdout = """
    {"uploadId":"upload-1","fileId":"file-1","uploaded":false}
    """

    do {
        _ = try BuildPipelineService.validatedBuildUploadCLIResult(from: stdout)
        Issue.record("Expected helper upload validation to reject an unuploaded reservation")
    } catch {
        #expect(error.localizedDescription.contains("was not marked uploaded"))
    }
}

@Test func p12ExportKeepsThePasswordOffTheCommandLine() throws {
    let password = try BuildPipelineService.makeP12Password()
    let other = try BuildPipelineService.makeP12Password()
    #expect(password.count == 64)
    #expect(password != other)

    let arguments = BuildPipelineService.p12ExportArguments(keyPath: "/k.key", certPath: "/c.pem", outputPath: "/o.p12")
    #expect(!arguments.contains { $0.contains(password) || $0.hasPrefix("pass:") })
    let passout = try #require(arguments.firstIndex(of: "-passout"))
    #expect(arguments[passout + 1] == "env:\(BuildPipelineService.p12PasswordEnvironmentKey)")
}

@Test func keychainImportErrorDropsTheCommandLineWithThePassword() {
    let password = "0123abcd" + String(repeating: "f", count: 56)
    let command = "security import /tmp/x.p12 -k login.keychain-db -P \(password) -T /usr/bin/codesign"
    let failures: [Error] = [
        ProcessRunner.ProcessError(command: command, exitCode: 1, stderr: "bad password \(password)\n"),
        ProcessRunner.TimeoutError(command: command, seconds: 30),
        NSError(domain: "x", code: 1, userInfo: [NSLocalizedDescriptionKey: command]),
    ]
    for failure in failures {
        let text = BuildPipelineService.keychainImportError(from: failure, password: password).localizedDescription
        #expect(!text.contains(password), "\(text)")
        #expect(!text.contains("-P"), "\(text)")
        #expect(text.contains("keychain"))
    }
}
