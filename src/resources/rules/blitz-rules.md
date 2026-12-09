# Blitz MCP Integration

This project is open in **Blitz**, a native macOS iOS development environment.
The **`blitz-macos`** MCP server in `.mcp.json` controls Blitz: navigate tabs, read
project/simulator state, manage builds, fill App Store Connect forms, manage settings,
and drive the iOS simulator with the `device_*` tools (describe the screen, tap, swipe,
type, press buttons and keys, launch/terminate/list apps, run a batch of actions,
take a screenshot). The user sees the Build, Release, Insights and TestFlight tab groups
in Blitz, and the simulator under Build > Simulator.

Additionally, the **`asc`** CLI (the open-source App Store Connect CLI, which Blitz installs at a pinned release) is available at `~/.blitz/bin/asc`. It shares credentials with Blitz MCP tools automatically via an auth bridge — no separate login required. `asc --version` shows the installed release; confirm syntax with `asc <command> --help`.

## When to use Blitz MCP tools vs `asc` CLI vs direct API calls

**Default to MCP tools.** They are opinionated, safe, and designed for common workflows with built-in approval prompts for mutating operations. **When MCP tools don't cover an operation, use `asc` CLI** — it has 60+ subcommands covering nearly every App Store Connect API endpoint. **Direct API calls (python scripts, curl to api.appstoreconnect.apple.com, urllib, etc.) should be an absolute last resort** — only when both MCP tools AND `asc` CLI genuinely cannot accomplish the task. The `asc` CLI already handles JWT auth, pagination, error handling, and retries; writing raw API scripts bypasses all of that and is fragile.

### Use MCP tools when:
- **Filling ASC forms** — `asc_fill_form` handles app information, monetization, age rating, review contact with validation and auto-navigation
- **Reading app/tab state** — `get_tab_state` returns structured data (form values, submission readiness, builds, versions) without parsing CLI output
- **Build pipeline** — `app_store_setup_signing` → `app_store_build` → `app_store_upload` is the standard flow with progress tracking in Blitz UI
- **Creating IAPs/subscriptions** — `asc_create_iap` and `asc_create_subscription` handle the full creation flow (product + localization + pricing) in one call
- **Setting prices** — `asc_set_app_price` for app pricing, including scheduled price changes
- **Managing screenshots** — `screenshots_switch_localization` → `screenshots_put_track_slot` / `screenshots_remove_track_slot` / `screenshots_reorder_track` → `screenshots_save` for screenshot upload workflow
- **Submission** — `asc_open_submit_preview` checks readiness and opens the submit modal
- **Anything with a dedicated MCP tool** — the tool exists because it handles the common case safely

### Use `asc` CLI when:
- **Listing/querying resources** — `asc builds list`, `asc versions list`, `asc apps list` for quick lookups not exposed by MCP
- **Bulk operations** — updating localizations for multiple locales, managing many IAPs at once
- **Certificate/profile management** — `asc certificates list`, `asc profiles list`, `asc devices list` for inspecting signing state beyond what `app_store_setup_signing` manages
- **TestFlight management** — `asc testflight` for beta group management, tester invitations, build distribution beyond what MCP exposes
- **Analytics/finance** — `asc analytics`, `asc finance` for pulling reports
- **Release management** — `asc release`, `asc versions` (e.g. `asc versions phased-release`) for version-level operations
- **Submission management** — `asc review submissions-create`, `asc submit cancel` for creating/cancelling review submissions
- **Custom product pages** — `asc product-pages` for A/B testing store listings
- **Xcode Cloud** — `asc xcode-cloud` for CI/CD workflow management
- **Game Center** — `asc game-center` for leaderboards and achievements
- **Offer codes** — `asc subscriptions offers offer-codes` for subscription promotional codes
- **Any operation not covered by an MCP tool** — check `asc --help` and `asc <command> --help` before resorting to other approaches

### Direct API calls (last resort only):
Writing raw Python/curl/urllib scripts against `api.appstoreconnect.apple.com` should only happen when you have confirmed that **both** MCP tools and `asc` CLI cannot do what's needed. Before writing a script, always:
1. Check if there's an MCP tool for it
2. Run `asc --help` and `asc <command> --help` to see if `asc` covers it
3. Only then consider a direct API call

The `asc` CLI covers 60+ command groups — it almost certainly has what you need. Even for uncommon operations like cancelling a stuck review submission or creating API keys, try `asc` first.

### Examples: MCP vs CLI side-by-side

| Task | MCP tool (preferred) | `asc` CLI (fallback/advanced) |
|---|---|---|
| Set app title & description | `asc_fill_form` tab="appInformation" | `asc localizations update --version VERSION_ID --locale en-US --description "..."` |
| Check if ready to submit | `get_tab_state` tab="ascOverview" | `asc versions list` + manual field checks |
| Create a subscription | `asc_create_subscription` (one call) | `asc subscriptions create` + `asc subscriptions versions localizations create` + `asc subscriptions pricing` (three steps) |
| List all builds | Not available via MCP | `asc builds list` |
| Add beta testers | Not available via MCP | `asc testflight testers add --app APP_ID --email user@example.com --group "Beta"` |
| Upload IPA | `app_store_upload` (with polling) | `asc builds upload --app APP_ID --ipa ./app.ipa` |
| Get financial reports | Not available via MCP | `asc finance reports --vendor VENDOR_ID --report-type FINANCIAL --region ZZ --date 2026-01` |
| Manage provisioning profiles | `app_store_setup_signing` (automated) | `asc profiles list`, `asc profiles create` (manual control) |

### Auth bridge

Both MCP tools and `asc` CLI share the same App Store Connect API key credentials. When you authenticate in Blitz (via `asc_set_credentials` or the Settings UI), the auth bridge automatically syncs credentials to `~/.blitz/asc-agent/config.json`. The `asc` wrapper at `~/.blitz/bin/asc` reads from this config — no separate `asc auth login` needed.

If `asc` is not on PATH, add it: `export PATH="$HOME/.blitz/bin:$PATH"`

### Apple ID web session

Some tasks use the user's Apple ID web session against Apple's internal App Store Connect endpoints, which are not part of the official API: the skills `asc-app-create-ui`, `asc-iap-attach` and `asc-team-key-create` (they read `~/.blitz/asc-agent/web-session.json`), and the CLI commands that keep their own Apple ID login (`asc web ...`, for example in `asc-privacy-nutrition-labels`, `asc validate --deep`, the CloudKit Console commands and `asc versions rating-reset`), which stop with a message while the features are off.

- These are available only when the user has turned on Apple ID web session features in Blitz. `app_get_state` reports it in `appleWebSession` (`allowed`, `signedIn`).
- To get a session, call `asc_web_auth`. If the features are off, it shows the user the choice; with a session already stored it returns at once. After a 401, call it with `forceLogin: true`.
- If the features are off or the user declines (`declined: true`), tell the user and stop. Never work around it: no other cookies, no browser automation, no other route to these endpoints.
- In-app purchases and subscriptions that must go in with a version: first try the official API, `asc review items add --submission <id> --item-type inAppPurchaseVersions|subscriptionVersions|subscriptionGroupVersions --item-id <version id>`. Only when Apple refuses it (for example a first purchase that must be submitted with a version) use `asc-iap-attach`; otherwise the version page in App Store Connect.

## Testing workflow

After making code changes:
1. Wait briefly for hot reload / rebuild
2. `device_describe_screen` — verify the UI updated as expected
3. `device_tap` / `device_type_text` / `device_swipe` (or `device_run_actions` for several steps) — interact, using the centre points from the description
4. `device_describe_screen` — confirm the result (`device_screenshot` when you need to see pixels)

## App Store Connect tool reference

Input schemas come with each tool; this section adds the field names and the order of a full release.

### asc_fill_form

Fills App Store Connect form fields. Blitz switches to the tab first when auto-navigation is on. For `appInformation`, pass `locale` (for example `en-US`) to target one localization. Legacy tab names `storeListing` and `appDetails` map to `appInformation`.

**appInformation**
| field | required | notes |
|---|---|---|
| title | yes | App name, max 30 chars (`name` is accepted as an alias) |
| subtitle | no | max 30 chars |
| description | yes | max 4000 chars |
| keywords | yes | comma-separated, max 100 chars total |
| promotionalText | no | max 170 chars |
| marketingUrl | no | |
| supportUrl | yes | |
| whatsNew | no | omit for the first version |
| privacyPolicyUrl | yes | |
| copyright | yes | e.g. "2026 Acme Inc" |
| primaryCategory | yes | GAMES, UTILITIES, PRODUCTIVITY, SOCIAL_NETWORKING, PHOTO_AND_VIDEO, MUSIC, TRAVEL, SPORTS, HEALTH_AND_FITNESS, EDUCATION, BUSINESS, FINANCE, NEWS, FOOD_AND_DRINK, LIFESTYLE, SHOPPING, ENTERTAINMENT, REFERENCE, MEDICAL, NAVIGATION, WEATHER, DEVELOPER_TOOLS |
| contentRightsDeclaration | yes | DOES_NOT_USE_THIRD_PARTY_CONTENT / USES_THIRD_PARTY_CONTENT |

To fill another locale, call `app_information_switch_localization` first or pass `locale`.

**monetization**: `isFree` ("true" / "false"). Set a paid price with `asc_set_app_price`; create in-app purchases and subscriptions with `asc_create_iap` and `asc_create_subscription`.

**review.ageRating**
- Boolean fields ("true" / "false"): `gambling`, `messagingAndChat`, `unrestrictedWebAccess`, `userGeneratedContent`, `advertising`, `lootBox`, `healthOrWellnessTopics`, `parentalControls`, `ageAssurance`
- Three-level fields ("NONE" / "INFREQUENT_OR_MILD" / "FREQUENT_OR_INTENSE"): `alcoholTobaccoOrDrugUseOrReferences`, `contests`, `gamblingSimulated`, `gunsOrOtherWeapons`, `horrorOrFearThemes`, `matureOrSuggestiveThemes`, `medicalOrTreatmentInformation`, `profanityOrCrudeHumor`, `sexualContentGraphicAndNudity`, `sexualContentOrNudity`, `violenceCartoonOrFantasy`, `violenceRealistic`, `violenceRealisticProlongedGraphicOrSadistic`

**review.contact**: `contactFirstName`, `contactLastName`, `contactEmail`, `contactPhone` (all required); `notes`, `demoAccountRequired` (optional); `demoAccountName`, `demoAccountPassword` (required when `demoAccountRequired` is "true").

**settings.bundleId**: `bundleId` (required).

### get_tab_state

Returns the structured state of a Blitz tab: form values, submission readiness, versions, builds, localizations. Use it instead of screenshots to read UI state. `tab` is optional (defaults to the active tab): `app`, `ascOverview`, `overview`, `appInformation`, `screenshots`, `monetization`, `review`, `analytics`, `reviews`, `builds`, `groups`, `betaInfo`, `feedback`. `app`, `ascOverview` and `overview` return the overview with submission readiness. Legacy aliases `storeListing` and `appDetails` map to `appInformation`.

### Versions and submission

- `asc_select_version` (`version`: ID or version string) selects a version in Blitz.
- `asc_create_version` (`versionString`; optional `copyFromVersion`, `copyMetadata`, `copyReviewDetail`, `attachBuildId`) creates an App Store update version.
- `asc_open_submit_preview` (no arguments) checks the required fields and opens the Submit for Review modal, or returns the missing fields.
- `get_rejection_feedback` returns Apple's rejection details for the current or a given version.

### Build pipeline

| tool | params | notes |
|---|---|---|
| `app_store_setup_signing` | `teamId` (optional after first use) | iOS or macOS, detected from the project. Idempotent. Registers the bundle ID, creates the distribution certificate (and the installer certificate on macOS), installs the profile, configures the Xcode project. |
| `app_store_build` | `scheme`, `configuration` (both optional; default Release) | Archives and exports a signed IPA. |
| `app_store_upload` | `ipaPath` (optional; latest build output), `skipPolling` (default false) | Uploads to App Store Connect / TestFlight and waits for processing unless `skipPolling`. |

### Pricing, in-app purchases and subscriptions

- `asc_set_app_price`: `price` (USD string, "0" for free, required), `effectiveDate` (ISO date for a scheduled change, optional).
- `asc_create_iap`: `productId`, `name` (internal reference), `type` (CONSUMABLE, NON_CONSUMABLE, NON_RENEWING_SUBSCRIPTION), `displayName` (en-US), `price` (USD), `screenshotPath` are required; `description` is optional. Creates the IAP, the en-US localization and the price, and uploads the review screenshot.
- `asc_create_subscription`: `groupName` (created when missing), `productId`, `name`, `displayName`, `duration` (ONE_WEEK, ONE_MONTH, TWO_MONTHS, THREE_MONTHS, SIX_MONTHS, ONE_YEAR), `price` (USD), `screenshotPath` are required; `description` is optional.
- `screenshotPath` is the review screenshot (PNG/JPEG, at least 640x920). Capture the purchase or premium screen with `device_screenshot`, then pass the file path.

### Recommended full workflow (code, build, submission)

0. Write the app in this project's language and framework.
1. `get_tab_state` with `tab: "ascOverview"`: check `submissionReadiness.isComplete` and `submissionReadiness.missingRequired`.
2. Fill the required forms until readiness is complete:
   - `asc_fill_form` tab `"appInformation"`: title, description, keywords, supportUrl, privacyPolicyUrl, copyright, primaryCategory, contentRightsDeclaration
   - `asc_fill_form` tab `"monetization"`: isFree (`asc_set_app_price` for a paid app)
   - `asc_fill_form` tab `"review.ageRating"`: all content descriptors
   - `asc_fill_form` tab `"review.contact"`: contactFirstName, contactLastName, contactEmail, contactPhone
   - Screenshots: `screenshots_switch_localization`, then `screenshots_put_track_slot` / `screenshots_remove_track_slot` / `screenshots_reorder_track`, then `screenshots_save`, for APP_IPHONE_67 and APP_IPAD_PRO_3GEN_129 (iOS) or APP_DESKTOP (macOS)
   - Run `get_tab_state` tab `"ascOverview"` again to confirm
3. Privacy nutrition labels: use the `asc-privacy-nutrition-labels` skill.
4. `app_store_setup_signing` with `teamId` (once per bundle ID)
5. `app_store_build`
6. `app_store_upload`
7. `asc_open_submit_preview`: fix any missing fields, then submit
