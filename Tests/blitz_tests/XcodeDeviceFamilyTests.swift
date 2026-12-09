import Foundation
import Testing
@testable import Blitz

/// A minimal `project.pbxproj` in OpenStep plist form. Each target is
/// (id, productType, [(configName, buildSettings body)]).
private func pbxproj(
    targets: [(id: String, productType: String, configs: [(name: String, settings: String)])],
    projectSettings: String = ""
) -> String {
    var objects = ""
    var targetIds: [String] = []
    for target in targets {
        targetIds.append(target.id)
        var configIds: [String] = []
        for (index, config) in target.configs.enumerated() {
            let configId = "\(target.id)C\(index)"
            configIds.append(configId)
            objects += """
                \(configId) = { isa = XCBuildConfiguration; buildSettings = { \(config.settings) }; name = \(config.name); };

            """
        }
        objects += """
            \(target.id)L = { isa = XCConfigurationList; buildConfigurations = ( \(configIds.joined(separator: ", ")) ); };
            \(target.id) = { isa = PBXNativeTarget; buildConfigurationList = \(target.id)L; name = \(target.id); productType = "\(target.productType)"; };

        """
    }
    objects += """
        PROJC0 = { isa = XCBuildConfiguration; buildSettings = { \(projectSettings) }; name = Debug; };
        PROJC1 = { isa = XCBuildConfiguration; buildSettings = { \(projectSettings) }; name = Release; };
        PROJL = { isa = XCConfigurationList; buildConfigurations = ( PROJC0, PROJC1 ); };
        PROJ = { isa = PBXProject; buildConfigurationList = PROJL; targets = ( \(targetIds.joined(separator: ", ")) ); };

    """
    return """
    // !$*UTF8*$!
    {
        archiveVersion = 1;
        objectVersion = 56;
        objects = {
    \(objects)
        };
        rootObject = PROJ;
    }
    """
}

private let app = "com.apple.product-type.application"

private func appTarget(_ family: String?, bundleId: String = "com.example.app", id: String = "APP") -> (id: String, productType: String, configs: [(name: String, settings: String)]) {
    let familyLine = family.map { "TARGETED_DEVICE_FAMILY = \($0);" } ?? ""
    return (id, app, [
        ("Debug", "PRODUCT_BUNDLE_IDENTIFIER = \(bundleId); \(familyLine)"),
        ("Release", "PRODUCT_BUNDLE_IDENTIFIER = \(bundleId); \(familyLine)"),
    ])
}

private func supportsIPad(_ content: String, bundleId: String? = "com.example.app") -> Bool? {
    XcodeDeviceFamily.supportsIPad(pbxprojContents: [content], bundleId: bundleId)
}

@Test func deviceFamilyIPhoneOnly() {
    #expect(supportsIPad(pbxproj(targets: [appTarget("1")])) == false)
}

@Test func deviceFamilyUniversal() {
    #expect(supportsIPad(pbxproj(targets: [appTarget("\"1,2\"")])) == true)
}

@Test func deviceFamilyIPadOnly() {
    #expect(supportsIPad(pbxproj(targets: [appTarget("2")])) == true)
}

@Test func deviceFamilyQuotedWithSpaces() {
    #expect(supportsIPad(pbxproj(targets: [appTarget("\"1, 2\"")])) == true)
    #expect(supportsIPad(pbxproj(targets: [appTarget("\"1\"")])) == false)
}

@Test func deviceFamilyMissingKeyIsUnknown() {
    #expect(supportsIPad(pbxproj(targets: [appTarget(nil)])) == nil)
}

@Test func deviceFamilyMissingKeyFallsBackToProjectSettings() {
    let content = pbxproj(targets: [appTarget(nil)], projectSettings: "TARGETED_DEVICE_FAMILY = \"1,2\";")
    #expect(supportsIPad(content) == true)
}

@Test func deviceFamilyUnionOverConfigurations() {
    let target = (id: "APP", productType: app, configs: [
        (name: "Debug", settings: "TARGETED_DEVICE_FAMILY = 1;"),
        (name: "Release", settings: "TARGETED_DEVICE_FAMILY = \"1,2\";"),
    ])
    #expect(supportsIPad(pbxproj(targets: [target])) == true)
}

@Test func deviceFamilyIgnoresWatchAndExtensionTargets() {
    let watch = (id: "WATCH", productType: "com.apple.product-type.application.watchapp2",
                 configs: [(name: "Debug", settings: "TARGETED_DEVICE_FAMILY = 4;")])
    let widget = (id: "WIDGET", productType: "com.apple.product-type.app-extension",
                  configs: [(name: "Debug", settings: "TARGETED_DEVICE_FAMILY = \"1,2\";")])
    let content = pbxproj(targets: [appTarget("1"), watch, widget])
    #expect(supportsIPad(content) == false)
}

@Test func deviceFamilyPrefersAppTargetMatchingBundleId() {
    let content = pbxproj(targets: [
        appTarget("1", bundleId: "com.example.app", id: "APP"),
        appTarget("\"1,2\"", bundleId: "com.example.other", id: "OTHER"),
    ])
    #expect(supportsIPad(content, bundleId: "com.example.app") == false)
    #expect(supportsIPad(content, bundleId: "com.example.other") == true)
    // No match: every app target counts.
    #expect(supportsIPad(content, bundleId: "com.example.unknown") == true)
}

@Test func deviceFamilyNoAppTargetOrUnreadableIsUnknown() {
    #expect(supportsIPad("not a plist {{{") == nil)
    #expect(XcodeDeviceFamily.supportsIPad(pbxprojContents: [], bundleId: nil) == nil)
    let framework = (id: "FW", productType: "com.apple.product-type.framework",
                     configs: [(name: "Debug", settings: "TARGETED_DEVICE_FAMILY = \"1,2\";")])
    #expect(supportsIPad(pbxproj(targets: [framework])) == nil)
}

@Test func deviceFamilyReadsProjectFolder() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("blitz-device-family-\(UUID().uuidString)")
    let xcodeproj = root.appendingPathComponent("ios/App.xcodeproj")
    try FileManager.default.createDirectory(at: xcodeproj, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try pbxproj(targets: [appTarget("1")]).write(
        to: xcodeproj.appendingPathComponent("project.pbxproj"), atomically: true, encoding: .utf8
    )

    #expect(XcodeDeviceFamily.supportsIPad(projectPath: root.path, bundleId: "com.example.app") == false)
    #expect(XcodeDeviceFamily.supportsIPad(projectPath: root.appendingPathComponent("missing").path, bundleId: nil) == nil)
}

@Test func iPadScreenshotsRequirement() {
    #expect(ASCManager.iPadScreenshotsRequired(projectSupportsIPad: true, hasIPadScreenshotSets: false))
    #expect(!ASCManager.iPadScreenshotsRequired(projectSupportsIPad: false, hasIPadScreenshotSets: true))
    #expect(ASCManager.iPadScreenshotsRequired(projectSupportsIPad: nil, hasIPadScreenshotSets: true))
    #expect(!ASCManager.iPadScreenshotsRequired(projectSupportsIPad: nil, hasIPadScreenshotSets: false))
}

@Test func unattachedPurchasesHintPrefersOfficialCLIThenConsentedSkill() {
    let hint = ASCManager.unattachedPurchasesHint(count: 2, names: "Pro Monthly, Pro Yearly")
    #expect(hint.contains("asc review items add"))
    #expect(hint.contains("inAppPurchaseVersions"))
    #expect(hint.contains("subscriptionVersions"))
    #expect(hint.contains("subscriptionGroupVersions"))
    #expect(hint.contains("asc-iap-attach"))
    // The official CLI route comes before the web-session skill and the web page.
    let cli = hint.range(of: "asc review items add")!.lowerBound
    let skill = hint.range(of: "asc-iap-attach")!.lowerBound
    let web = hint.range(of: "version page in App Store Connect")!.lowerBound
    #expect(cli < skill && skill < web)
    #expect(hint.contains("If they decline, do not work around it."))
    #expect(hint.contains("asc_web_auth"))
    #expect(hint.contains("Apple ID web session features"))
    #expect(hint.contains("Pro Monthly, Pro Yearly"))
    #expect(!hint.contains("/iris/"))
    #expect(!hint.contains("POST"))
}

@Test func submissionStatusLabelFromAppleState() {
    #expect(ASCSubmissionHistoryEvent.submissionStatusLabel(forAppleState: "UNRESOLVED_ISSUES") == "Unresolved Issues")
    #expect(ASCSubmissionHistoryEvent.submissionStatusLabel(forAppleState: "COMPLETE") == "Complete")
    #expect(ASCSubmissionHistoryEvent.submissionStatusLabel(forAppleState: "CANCELING") == "Withdrawing")
    #expect(ASCSubmissionHistoryEvent.submissionStatusLabel(forAppleState: "READY_FOR_REVIEW") == nil)
    #expect(ASCSubmissionHistoryEvent.submissionStatusLabel(forAppleState: nil) == nil)
    #expect(ASCSubmissionHistoryEvent.submissionStatusLabel(forAppleState: "SOMETHING_NEW") == "Something New")
}
