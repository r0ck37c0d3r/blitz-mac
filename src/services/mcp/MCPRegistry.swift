import Foundation

/// Static definitions for all MCP tools exposed by Blitz
enum MCPRegistry {

    /// Returns all tool definitions for the MCP tools/list response
    static func allTools() -> [[String: Any]] {
        var tools: [[String: Any]] = []

        // -- App State --
        tools.append(tool(
            name: "app_get_state",
            description: "Get current project, active tab, streaming status, and whether Apple ID web session features are on (appleWebSession.allowed) and a session is stored (appleWebSession.signedIn)",
            properties: [:],
            required: []
        ))

        // -- Navigation --
        tools.append(tool(
            name: "nav_switch_tab",
            description: "Switch the active sidebar tab. Legacy aliases `storeListing` and `appDetails` map to `appInformation`.",
            properties: [
                "tab": ["type": "string", "description": "Tab name. Use 'dashboard' or 'app' for top-level tabs. Legacy names (simulator, database, tests, assets, ascOverview) map to App sub-tabs.", "enum": [
                    "dashboard", "app",
                    "simulator", "database", "tests", "assets", "overview", "ascOverview",
                    "appInformation", "screenshots", "monetization", "review",
                    "analytics", "reviews",
                    "builds", "groups", "betaInfo", "feedback",
                    "settings"
                ]]
            ],
            required: ["tab"]
        ))

        tools.append(tool(
            name: "nav_list_tabs",
            description: "List all available tabs with their groups",
            properties: [:],
            required: []
        ))

        // -- Projects --
        tools.append(tool(
            name: "project_list",
            description: "List all projects",
            properties: [:],
            required: []
        ))

        tools.append(tool(
            name: "project_get_active",
            description: "Get active project details",
            properties: [:],
            required: []
        ))

        tools.append(tool(
            name: "project_open",
            description: "Open a project by its ID",
            properties: [
                "projectId": ["type": "string", "description": "Project ID to open"]
            ],
            required: ["projectId"]
        ))

        tools.append(tool(
            name: "project_create",
            description: "Create a new Blitz project",
            properties: [
                "name": ["type": "string", "description": "Project name"],
                "type": ["type": "string", "description": "Project type (blitz, react-native, flutter, swift)", "enum": ["blitz", "react-native", "flutter", "swift"]],
                "platform": ["type": "string", "description": "Target platform (iOS or macOS). Defaults to iOS.", "enum": ["iOS", "macOS"]]
            ],
            required: ["name", "type"]
        ))

        tools.append(tool(
            name: "project_import",
            description: "Import an existing project from a path",
            properties: [
                "path": ["type": "string", "description": "Absolute path to project"],
                "type": ["type": "string", "description": "Project type", "enum": ["blitz", "react-native", "flutter", "swift"]],
                "platform": ["type": "string", "description": "Target platform (iOS or macOS). Defaults to iOS.", "enum": ["iOS", "macOS"]]
            ],
            required: ["path", "type"]
        ))

        tools.append(tool(
            name: "project_close",
            description: "Close the current project",
            properties: [:],
            required: []
        ))

        // -- Simulator --
        tools.append(tool(
            name: "simulator_list_devices",
            description: "List the available iOS simulators with state; isSelected marks the one the device_* tools use by default.",
            properties: [:],
            required: []
        ))

        tools.append(tool(
            name: "simulator_select_device",
            description: "Select a simulator by UDID, booting it first if needed. Any available simulator can be selected; Blitz keeps it selected while it stays booted. The result names the selection Blitz stored.",
            properties: [
                "udid": ["type": "string", "description": "Device UDID"]
            ],
            required: ["udid"]
        ))

        // -- Device (simulator interaction) --
        tools.append(contentsOf: deviceTools())

        // -- Settings --
        tools.append(tool(
            name: "settings_get",
            description: "Get current app settings",
            properties: [:],
            required: []
        ))

        tools.append(tool(
            name: "settings_update",
            description: "Update app settings (cursor)",
            properties: [
                "showCursor": ["type": "boolean", "description": "Show cursor overlay"],
                "cursorSize": ["type": "number", "description": "Cursor size in pixels"]
            ],
            required: []
        ))

        tools.append(tool(
            name: "settings_save",
            description: "Save current settings to disk",
            properties: [:],
            required: []
        ))

        tools.append(tool(
            name: "get_blitz_screenshot",
            description: "Capture a screenshot of the Blitz macOS app main window",
            properties: [:],
            required: []
        ))

        // -- Rejection Feedback --
        tools.append(tool(
            name: "get_rejection_feedback",
            description: "Get Apple's detailed rejection feedback (guideline violations, reviewer messages) for the current or specified app version. App Review messages are read with the Apple ID web session: when Apple ID web session features are off or nobody is signed in, the result says to call asc_web_auth first. Use this when an app is rejected to understand what needs to be fixed.",
            properties: [
                "version": ["type": "string", "description": "Version string to get feedback for (e.g. \"1.0.0\"). Defaults to the latest rejected version."]
            ],
            required: []
        ))

        // -- Tab State --
        tools.append(tool(
            name: "get_tab_state",
            description: "Get the structured data state of any Blitz tab. Returns form field values, submission readiness, versions, builds, localizations, etc. Use this instead of screenshots to read UI state. Legacy aliases `storeListing` and `appDetails` map to `appInformation`.",
            properties: [
                "tab": ["type": "string", "description": "Tab to read state from (defaults to currently active tab). 'app' or 'ascOverview' returns overview/submission readiness.", "enum": [
                    "app", "ascOverview", "overview",
                    "appInformation", "screenshots", "monetization", "review",
                    "analytics", "reviews", "builds", "groups", "betaInfo", "feedback"
                ]]
            ],
            required: []
        ))

        // -- ASC Credentials --
        tools.append(tool(
            name: "asc_set_credentials",
            description: "Pre-fill the App Store Connect API credential form with issuer ID and private key file. `keyId` is optional; when omitted, Blitz derives it from Apple's default `.p8` filename. The user must confirm in the UI. Works in both onboarding and release tabs.",
            properties: [
                "issuerId": ["type": "string", "description": "Issuer ID (UUID format)"],
                "keyId": ["type": "string", "description": "Optional key ID (10-character alphanumeric). If omitted, Blitz derives it from a filename like AuthKey_XXXXXXXXXX.p8."],
                "privateKeyPath": ["type": "string", "description": "Absolute path to the .p8 private key file (e.g. ~/.blitz/AuthKey_XXXXXXXXXX.p8)"]
            ],
            required: ["issuerId", "privateKeyPath"]
        ))

        // -- ASC Form Tools --
        tools.append(tool(
            name: "asc_fill_form",
            description: "Fill one or more App Store Connect form fields. Navigates to the tab automatically if auto-nav is enabled. For `appInformation`, pass locale to target a specific localization safely. Legacy tabs `storeListing` and `appDetails` are still accepted. See the Blitz rules file (.claude/rules/blitz.md) for the complete field reference.",
            properties: [
                "tab": ["type": "string", "description": "Target form tab", "enum": [
                    "appInformation", "storeListing", "appDetails", "monetization", "review.ageRating", "review.contact", "settings.bundleId"
                ]],
                "locale": ["type": "string", "description": "For appInformation only: locale code to target (for example en-US or ja)."],
                "fields": [
                    "type": "array",
                    "items": [
                        "type": "object",
                        "properties": [
                            "field": ["type": "string"],
                            "value": ["type": "string"]
                        ],
                        "required": ["field", "value"]
                    ] as [String: Any]
                ] as [String: Any]
            ],
            required: ["tab", "fields"]
        ))

        tools.append(tool(
            name: "app_information_switch_localization",
            description: "Refresh app-information localizations from App Store Connect and switch the Blitz app-information tab to the requested locale.",
            properties: [
                "locale": ["type": "string", "description": "Locale code to select in the app-information tab (for example en-US or ja)"]
            ],
            required: ["locale"]
        ))

        tools.append(tool(
            name: "store_listing_switch_localization",
            description: "Deprecated alias for `app_information_switch_localization`.",
            properties: [
                "locale": ["type": "string", "description": "Locale code to select in the app-information tab (for example en-US or ja)"]
            ],
            required: ["locale"]
        ))

        // -- Screenshot Track Tools --
        tools.append(tool(
            name: "screenshots_switch_localization",
            description: "Refresh screenshot localizations from App Store Connect, switch the Blitz screenshots tab to the requested locale, and hydrate that locale's screenshot tracks. Call this before manipulating track slots or saving when targeting a specific locale.",
            properties: [
                "locale": ["type": "string", "description": "Locale code to select in the screenshots tab (for example en-US or en-GB)"]
            ],
            required: ["locale"]
        ))

        tools.append(tool(
            name: "screenshots_put_track_slot",
            description: "Import a screenshot file directly into a specific track slot (1-10). If the slot is occupied, Blitz inserts the new screenshot there and shifts later slots right. If you are targeting a specific locale, call screenshots_switch_localization first.",
            properties: [
                "sourcePath": ["type": "string", "description": "Absolute path to the source image file"],
                "slotIndex": ["type": "integer", "description": "Track slot position (1-10)"],
                "displayType": ["type": "string", "description": "Display type (default APP_IPHONE_67)", "enum": ["APP_IPHONE_67", "APP_IPAD_PRO_3GEN_129", "APP_DESKTOP"]],
                "locale": ["type": "string", "description": "Locale code. Must match the currently selected screenshots locale in Blitz."],
                "fileName": ["type": "string", "description": "Optional stored file name for the imported image (defaults to the source file name, converting to .png when needed)"]
            ],
            required: ["sourcePath", "slotIndex"]
        ))

        tools.append(tool(
            name: "screenshots_remove_track_slot",
            description: "Remove the screenshot currently staged in a specific track slot (1-10). If you are targeting a specific locale, call screenshots_switch_localization first.",
            properties: [
                "slotIndex": ["type": "integer", "description": "Track slot position (1-10)"],
                "displayType": ["type": "string", "description": "Display type (default APP_IPHONE_67)", "enum": ["APP_IPHONE_67", "APP_IPAD_PRO_3GEN_129", "APP_DESKTOP"]],
                "locale": ["type": "string", "description": "Locale code. Must match the currently selected screenshots locale in Blitz."]
            ],
            required: ["slotIndex"]
        ))

        tools.append(tool(
            name: "screenshots_reorder_track",
            description: "Reorder the current screenshot track using a full 10-element permutation of the current 0-based slot positions. For example, [0,2,1,4,3,5,6,7,8,9] swaps slots 2/3 and 4/5. If you are targeting a specific locale, call screenshots_switch_localization first.",
            properties: [
                "order": [
                    "type": "array",
                    "description": "Exactly 10 integers containing each slot index 0 through 9 once. The value at each position says which current slot moves there.",
                    "items": ["type": "integer"] as [String: Any]
                ] as [String: Any],
                "displayType": ["type": "string", "description": "Display type (default APP_IPHONE_67)", "enum": ["APP_IPHONE_67", "APP_IPAD_PRO_3GEN_129", "APP_DESKTOP"]],
                "locale": ["type": "string", "description": "Locale code. Must match the currently selected screenshots locale in Blitz."]
            ],
            required: ["order"]
        ))

        tools.append(tool(
            name: "screenshots_save",
            description: "Save screenshot track changes to App Store Connect. If displayType is provided, syncs that device family only; otherwise it syncs every prepared/staged device family for the current locale. If you are targeting a specific locale, call screenshots_switch_localization first.",
            properties: [
                "displayType": ["type": "string", "description": "Optional display type. Omit it to sync every prepared/staged device family for the selected locale.", "enum": ["APP_IPHONE_67", "APP_IPAD_PRO_3GEN_129", "APP_DESKTOP"]],
                "locale": ["type": "string", "description": "Locale code. Must match the currently selected screenshots locale in Blitz."]
            ],
            required: []
        ))

        tools.append(tool(
            name: "asc_select_version",
            description: "Select an App Store version in Blitz by version ID or version string, then refresh the active release tab or overview.",
            properties: [
                "version": ["type": "string", "description": "Version ID or version string (for example \"1.2.3\")"]
            ],
            required: ["version"]
        ))

        tools.append(tool(
            name: "asc_create_version",
            description: "Create a new App Store software update version for the current app. Optionally copy metadata or review contact details from another version and attach a build immediately.",
            properties: [
                "versionString": ["type": "string", "description": "New App Store version string (for example \"1.2.4\")"],
                "copyFromVersion": ["type": "string", "description": "Optional source version ID or version string to copy from"],
                "copyMetadata": ["type": "boolean", "description": "Copy store listing metadata from the source version. Defaults to true."],
                "copyReviewDetail": ["type": "boolean", "description": "Copy review contact details from the source version. Defaults to true."],
                "attachBuildId": ["type": "string", "description": "Optional build ID to attach to the new version immediately"]
            ],
            required: ["versionString"]
        ))

        tools.append(tool(
            name: "asc_open_submit_preview",
            description: "Check submission readiness and open the Submit for Review modal. Returns list of missing required fields if incomplete.",
            properties: [:],
            required: []
        ))

        // -- ASC IAP / Subscriptions / Pricing --
        tools.append(tool(
            name: "asc_create_iap",
            description: "Create an in-app purchase in App Store Connect. Creates the IAP, adds en-US localization, sets the price, and uploads a review screenshot. You MUST provide a screenshot — take one of the IAP content in the app simulator first (e.g. the purchase UI or content being unlocked), save to /tmp, then pass the path.",
            properties: [
                "productId": ["type": "string", "description": "Unique product identifier (e.g. com.app.coins100)"],
                "name": ["type": "string", "description": "Internal reference name"],
                "type": ["type": "string", "description": "IAP type", "enum": ["CONSUMABLE", "NON_CONSUMABLE", "NON_RENEWING_SUBSCRIPTION"]],
                "displayName": ["type": "string", "description": "User-facing display name (en-US localization)"],
                "price": ["type": "string", "description": "Price in USD (e.g. \"0.99\", \"4.99\")"],
                "description": ["type": "string", "description": "User-facing description (optional)"],
                "screenshotPath": ["type": "string", "description": "Path to review screenshot (min 640x920px PNG/JPEG). Use device_screenshot to capture the IAP content in the simulator."]
            ],
            required: ["productId", "name", "type", "displayName", "price", "screenshotPath"]
        ))

        tools.append(tool(
            name: "asc_create_subscription",
            description: "Create an auto-renewable subscription in App Store Connect. Creates or reuses a subscription group, adds the subscription with en-US localization, sets the price, and uploads a review screenshot. You MUST provide a screenshot — take one of the subscription content in the app simulator first (e.g. the paywall or premium features screen), save to /tmp, then pass the path.",
            properties: [
                "groupName": ["type": "string", "description": "Subscription group name (created if doesn't exist)"],
                "productId": ["type": "string", "description": "Unique product identifier"],
                "name": ["type": "string", "description": "Internal reference name"],
                "displayName": ["type": "string", "description": "User-facing display name (en-US localization)"],
                "duration": ["type": "string", "description": "Billing period", "enum": [
                    "ONE_WEEK", "ONE_MONTH", "TWO_MONTHS", "THREE_MONTHS", "SIX_MONTHS", "ONE_YEAR"
                ]],
                "price": ["type": "string", "description": "Price in USD (e.g. \"4.99\")"],
                "description": ["type": "string", "description": "User-facing description (optional)"],
                "screenshotPath": ["type": "string", "description": "Path to review screenshot (min 640x920px PNG/JPEG). Use device_screenshot to capture the subscription content in the simulator."]
            ],
            required: ["groupName", "productId", "name", "displayName", "duration", "price", "screenshotPath"]
        ))

        tools.append(tool(
            name: "asc_web_auth",
            description: "Get an Apple ID web session for the skills that use Apple's internal App Store Connect (iris) endpoints. If the user has not turned on Apple ID web session features in Blitz, Blitz first asks them; if they decline, the result has declined: true: tell the user and stop, do not work around it. If the features are on and a session is stored, returns success at once without a window. Otherwise opens the Apple ID sign-in in Blitz (Apple ID + 2FA by the user). The session is synced to ~/.blitz/asc-agent/web-session.json only while the features are on. Pass forceLogin: true after an iris request returned 401, to sign in again.",
            properties: [
                "forceLogin": ["type": "boolean", "description": "Sign in again even when a session is stored. Use after an iris request returned 401."]
            ],
            required: []
        ))

        tools.append(tool(
            name: "asc_confirm_created_app",
            description: "Poll App Store Connect for the app record created from the current bundle-ID setup flow, then programmatically run the same confirmation path as the Confirm button in BundleIDSetupView. Retries up to 10 times before giving up.",
            properties: [
                "bundleId": ["type": "string", "description": "Optional bundle ID override. If omitted, uses the pending bundle-ID setup flow in Blitz."]
            ],
            required: []
        ))

        tools.append(tool(
            name: "asc_set_app_price",
            description: "Set the app's price on the App Store. Use \"0\" for free. Optionally schedule a future price change with effectiveDate.",
            properties: [
                "price": ["type": "string", "description": "Price in USD (e.g. \"0.99\", \"0\" for free)"],
                "effectiveDate": ["type": "string", "description": "ISO date for scheduled price change (e.g. \"2026-06-01\"). Omit for immediate change."]
            ],
            required: ["price"]
        ))

        // -- Build Pipeline --
        tools.append(tool(
            name: "app_store_setup_signing",
            description: "Set up code signing for iOS or macOS: registers bundle ID, creates distribution certificate (and installer certificate for macOS), installs provisioning profile, and configures the Xcode project. Automatically detects platform from project metadata. Idempotent — re-running skips completed steps, and a saved certificate that left the team is replaced. For apps with one target: a project with an app extension, watch app or App Clip is refused and left unchanged.",
            properties: [
                "teamId": ["type": "string", "description": "Apple Developer Team ID (optional if already saved in project metadata)"]
            ],
            required: []
        ))

        tools.append(tool(
            name: "app_store_build",
            description: "Build an IPA for App Store submission. Archives the Xcode project and exports a signed IPA. For apps with one target: a project with an app extension, watch app or App Clip is refused; build it with Xcode or xcodebuild and pass the .ipa to app_store_upload.",
            properties: [
                "scheme": ["type": "string", "description": "Xcode scheme (auto-detected if omitted)"],
                "configuration": ["type": "string", "description": "Build configuration (default: Release)"]
            ],
            required: []
        ))

        tools.append(tool(
            name: "app_store_upload",
            description: "Upload an IPA to App Store Connect / TestFlight. Optionally polls until build processing completes.",
            properties: [
                "ipaPath": ["type": "string", "description": "Path to IPA file (uses latest build output if omitted)"],
                "skipPolling": ["type": "boolean", "description": "Skip waiting for build processing (default: false)"]
            ],
            required: []
        ))

        return tools
    }

    /// Determine the category for a given tool name
    static func category(for toolName: String) -> ApprovalRequest.ToolCategory {
        switch toolName {
        // Navigation / read-only
        case "app_get_state", "nav_switch_tab", "nav_list_tabs":
            return .navigation
        case "project_list", "project_get_active":
            return .query
        case "simulator_list_devices":
            return .query
        case _ where DeviceToolRunner.toolNames.contains(toolName):
            return .deviceInteraction
        case "settings_get":
            return .query
        case "get_blitz_screenshot", "get_tab_state", "get_rejection_feedback":
            return .query

        // Mutations
        case "project_open", "project_create", "project_import", "project_close":
            return .projectMutation
        case "simulator_select_device":
            return .simulatorControl
        case "settings_update", "settings_save":
            return .settingsMutation

        // ASC credential pre-fill — no approval needed, user must click Save
        case "asc_set_credentials":
            return .query
        case "asc_fill_form":
            return .ascFormMutation
        case "app_information_switch_localization", "store_listing_switch_localization":
            return .ascFormMutation
        case "asc_select_version":
            return .query
        case "asc_create_version":
            return .ascSubmitMutation
        case "screenshots_switch_localization", "screenshots_put_track_slot",
             "screenshots_remove_track_slot", "screenshots_reorder_track", "screenshots_save":
            return .ascScreenshotMutation
        case "asc_open_submit_preview":
            return .ascSubmitMutation
        case "asc_web_auth":
            return .query  // user-interactive (Apple ID login) — no approval needed
        case "asc_confirm_created_app":
            return .query
        case "asc_create_iap", "asc_create_subscription", "asc_set_app_price":
            return .ascFormMutation

        // Build pipeline tools
        case "app_store_setup_signing", "app_store_build", "app_store_upload":
            return .buildPipeline

        default:
            return .unknown
        }
    }

    // MARK: - Device tools

    private static let udidProperty: [String: Any] = [
        "type": "string",
        "description": "Simulator UDID. Defaults to the simulator selected in Blitz (see simulator_list_devices / simulator_select_device).",
    ]

    private static let pointsNote = "Coordinates are iOS points from the top-left corner of the screen, as returned by device_describe_screen."

    /// Properties of each action, shared by the single-action tools and device_run_actions.
    private static func deviceActionProperties(_ action: String) -> [String: Any] {
        switch action {
        case "tap":
            return [
                "x": ["type": "number", "description": "X in points. Use with y."],
                "y": ["type": "number", "description": "Y in points. Use with x."],
                "label": ["type": "string", "description": "Tap the centre of the on-screen element with this accessibility label (exact, case-insensitive). Instead of x/y."],
                "identifier": ["type": "string", "description": "Tap the centre of the on-screen element with this accessibility identifier. Instead of x/y."],
                "duration": ["type": "number", "description": "Hold for this many seconds (0.05-10) for a long press. Omit for a normal tap."],
            ]
        case "swipe":
            return [
                "fromX": ["type": "number"], "fromY": ["type": "number"],
                "toX": ["type": "number"], "toY": ["type": "number"],
                "duration": ["type": "number", "description": "Seconds (0.05-10, default 0.3)."],
            ]
        case "type_text":
            return ["text": ["type": "string", "description": "Text to type into the focused field."]]
        case "press_button":
            return ["button": ["type": "string", "enum": DeviceButton.allCases.map(\.rawValue)]]
        case "press_key":
            return [
                "key": ["type": "string", "enum": DeviceKey.names],
                "keycode": ["type": "integer", "description": "HID keyboard usage code, instead of key."],
            ]
        case "launch_app":
            return [
                "bundleId": ["type": "string", "description": "Bundle identifier, for example com.apple.Preferences."],
                "relaunch": ["type": "boolean", "description": "Terminate a running copy first. Default false."],
            ]
        case "terminate_app":
            return ["bundleId": ["type": "string", "description": "Bundle identifier."]]
        case "wait":
            return ["seconds": ["type": "number", "description": "Seconds to wait (0-30)."]]
        default:
            return [:]
        }
    }

    private static func deviceTools() -> [[String: Any]] {
        func withUDID(_ properties: [String: Any]) -> [String: Any] {
            properties.merging(["udid": udidProperty]) { current, _ in current }
        }
        var batchItemProperties: [String: Any] = [
            "action": ["type": "string", "enum": DeviceStep.actionNames],
        ]
        for action in DeviceStep.actionNames {
            batchItemProperties.merge(deviceActionProperties(action)) { current, _ in current }
        }
        return [
            tool(
                name: "device_describe_screen",
                description: "List the elements on the simulator screen: type, label, value, accessibility identifier, centre point and frame, one line each. \(pointsNote) Call this before tapping and after each step that changes the screen. Off-screen elements and unlabeled containers are left out; elements scrolled under a header, toolbar or the status bar are named in a note, not listed.",
                properties: withUDID([
                    "query": ["type": "string", "description": "Only list elements whose label, value or identifier contains this text (case-insensitive)."],
                    "interactiveOnly": ["type": "boolean", "description": "Only list buttons, fields, switches, cells and other controls. Default false."],
                ]),
                required: []
            ),
            tool(
                name: "device_tap",
                description: "Tap the simulator screen at a point, or on the element with a given accessibility label or identifier. Pass duration for a long press. \(pointsNote)",
                properties: withUDID(deviceActionProperties("tap")),
                required: []
            ),
            tool(
                name: "device_swipe",
                description: "Swipe on the simulator screen from one point to another. To scroll down, swipe upwards (fromY greater than toY). \(pointsNote)",
                properties: withUDID(deviceActionProperties("swipe")),
                required: ["fromX", "fromY", "toX", "toY"]
            ),
            tool(
                name: "device_type_text",
                description: "Type text into the focused field on the simulator. \(DeviceToolRunner.typingFocusNote) Supports printable ASCII characters; a newline presses return and a tab presses tab. Typing takes about 0.1 s per character, so one call takes at most \(DeviceToolRunner.maxTypedCharacters) characters.",
                properties: withUDID(deviceActionProperties("type_text")),
                required: ["text"]
            ),
            tool(
                name: "device_press_button",
                description: "Press a hardware button on the simulator: home, lock, side_button, siri or apple_pay.",
                properties: withUDID(deviceActionProperties("press_button")),
                required: ["button"]
            ),
            tool(
                name: "device_press_key",
                description: "Press a keyboard key on the simulator, for example return to submit a field or delete to erase one character.",
                properties: withUDID(deviceActionProperties("press_key")),
                required: []
            ),
            tool(
                name: "device_launch_app",
                description: "Launch an installed app on the simulator by bundle identifier. Returns the process id.",
                properties: withUDID(deviceActionProperties("launch_app")),
                required: ["bundleId"]
            ),
            tool(
                name: "device_terminate_app",
                description: "Terminate a running app on the simulator by bundle identifier. An installed app that is not running counts as success; an app that is not installed is an error.",
                properties: withUDID(deviceActionProperties("terminate_app")),
                required: ["bundleId"]
            ),
            tool(
                name: "device_list_apps",
                description: "List the apps installed on the simulator: name and bundle identifier, user apps first.",
                properties: withUDID([:]),
                required: []
            ),
            tool(
                name: "device_run_actions",
                description: "Run several device actions in order in one call: tap, swipe, type_text, press_button, press_key, launch_app, terminate_app, wait. Each item takes the same fields as the matching device_* tool plus `action`. Stops at the first failure and reports which actions ran. Limits: \(DeviceBatchLimits.maxSteps) actions, \(Int(DeviceBatchLimits.maxExpectedSeconds)) s of waits and gestures in total. Set describeAfter to get the screen description at the end. \(pointsNote)",
                properties: withUDID([
                    "actions": [
                        "type": "array",
                        "items": [
                            "type": "object",
                            "properties": batchItemProperties,
                            "required": ["action"],
                        ] as [String: Any],
                    ] as [String: Any],
                    "describeAfter": ["type": "boolean", "description": "After the actions, wait 0.5 s and append device_describe_screen output. Default false."],
                ]),
                required: ["actions"]
            ),
            tool(
                name: "device_screenshot",
                description: "Capture the simulator screen. Returns the path of the full-resolution PNG and the image: scaled to one pixel per iOS point when the screen size in points is known (from the accessibility tree, else an exactly known model), so a pixel position is the point device_tap takes; otherwise at full resolution, where pixel positions are not tap points. The text result states which. Use the path for App Store screenshots and review attachments. Prefer device_describe_screen for finding elements.",
                properties: withUDID([:]),
                required: []
            ),
        ]
    }

    // MARK: - Helper

    /// Returns all tool names registered in the registry.
    static func allToolNames() -> [String] {
        allTools().compactMap { $0["name"] as? String }
    }

    private static func tool(
        name: String,
        description: String,
        properties: [String: Any],
        required: [String]
    ) -> [String: Any] {
        var schema: [String: Any] = [
            "type": "object",
            "properties": properties
        ]
        if !required.isEmpty {
            schema["required"] = required
        }
        return [
            "name": name,
            "description": description,
            "inputSchema": schema
        ]
    }
}
