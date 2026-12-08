import Foundation

/// Reads `TARGETED_DEVICE_FAMILY` of a project's iOS app target from its
/// `project.pbxproj`, to tell whether the app runs on iPad ("2" in the list).
enum XcodeDeviceFamily {
    private static let applicationProductType = "com.apple.product-type.application"

    /// Whether the app target supports iPad, or nil when the project does not say
    /// (no project file, no app target, no `TARGETED_DEVICE_FAMILY`).
    /// Looks for `.xcodeproj` folders in the project root and in `ios`, `macos`
    /// and `apple`, the folders React Native, Flutter and Blitz layouts use.
    static func supportsIPad(projectPath: String, bundleId: String?) -> Bool? {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: projectPath).resolvingSymlinksInPath()
        var contents: [String] = []
        for dir in [root] + ["ios", "macos", "apple"].map({ root.appendingPathComponent($0) }) {
            guard let entries = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { continue }
            for entry in entries.sorted(by: { $0.path < $1.path }) where entry.pathExtension == "xcodeproj" {
                let pbxproj = entry.appendingPathComponent("project.pbxproj")
                if let text = try? String(contentsOf: pbxproj, encoding: .utf8) {
                    contents.append(text)
                }
            }
        }
        return supportsIPad(pbxprojContents: contents, bundleId: bundleId)
    }

    /// Union of `TARGETED_DEVICE_FAMILY` over every configuration of the app
    /// target(s). When several app targets exist, the ones whose
    /// `PRODUCT_BUNDLE_IDENTIFIER` equals `bundleId` decide; if none match, all do.
    /// Watch, extension, test and framework targets are ignored.
    static func supportsIPad(pbxprojContents: [String], bundleId: String?) -> Bool? {
        var targets: [AppTarget] = []
        for content in pbxprojContents {
            targets.append(contentsOf: appTargets(in: content))
        }
        guard !targets.isEmpty else { return nil }

        let wanted = bundleId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let matching = targets.filter { target in
            guard let wanted, !wanted.isEmpty else { return false }
            return target.bundleIds.contains(wanted)
        }
        let deciding = matching.isEmpty ? targets : matching

        let families = deciding.flatMap(\.families)
        guard !families.isEmpty else { return nil }
        return families.contains { $0.contains("2") }
    }

    /// Splits a `TARGETED_DEVICE_FAMILY` value ("1,2", "\"1, 2\"") into its
    /// numbers. Nil when it holds none (empty, only `$(VARIABLE)` references).
    static func parseFamily(_ raw: String) -> Set<String>? {
        let separators = CharacterSet(charactersIn: ", \t\"")
        let parts = raw.components(separatedBy: separators)
            .filter { !$0.isEmpty && $0.allSatisfy(\.isNumber) }
        return parts.isEmpty ? nil : Set(parts)
    }

    private struct AppTarget {
        var families: [Set<String>]
        var bundleIds: Set<String>
    }

    private static func appTargets(in content: String) -> [AppTarget] {
        guard let data = content.data(using: .utf8),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let objects = plist["objects"] as? [String: [String: Any]] else {
            return []
        }

        func settings(ofConfigurationList listId: Any?) -> [String: [String: Any]] {
            guard let listId = listId as? String,
                  let configIds = objects[listId]?["buildConfigurations"] as? [String] else { return [:] }
            var byName: [String: [String: Any]] = [:]
            for configId in configIds {
                guard let config = objects[configId],
                      let name = config["name"] as? String else { continue }
                byName[name] = config["buildSettings"] as? [String: Any] ?? [:]
            }
            return byName
        }

        // Project-level settings apply to a configuration whose target settings
        // do not set the key.
        let projectSettings = objects.values
            .first { $0["isa"] as? String == "PBXProject" }
            .map { settings(ofConfigurationList: $0["buildConfigurationList"]) } ?? [:]

        return objects.values.compactMap { object -> AppTarget? in
            guard object["isa"] as? String == "PBXNativeTarget",
                  object["productType"] as? String == applicationProductType else { return nil }
            var families: [Set<String>] = []
            var bundleIds: Set<String> = []
            for (name, buildSettings) in settings(ofConfigurationList: object["buildConfigurationList"]) {
                let raw = (buildSettings["TARGETED_DEVICE_FAMILY"] ?? projectSettings[name]?["TARGETED_DEVICE_FAMILY"])
                    .map { "\($0)" }
                if let raw, let family = parseFamily(raw) {
                    families.append(family)
                }
                if let bundleId = buildSettings["PRODUCT_BUNDLE_IDENTIFIER"] as? String {
                    bundleIds.insert(bundleId.trimmingCharacters(in: CharacterSet(charactersIn: "\" ")))
                }
            }
            return AppTarget(families: families, bundleIds: bundleIds)
        }
    }
}
