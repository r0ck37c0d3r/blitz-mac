# Changelog

## 1.0.36
- First release of the independently maintained fork (r0ck37c0d3r/blitz-mac). Updates now come from this fork's releases
- Apple silicon only; Intel builds are no longer made
- Agents control the simulator through Blitz's own MCP server: read the screen, tap, swipe, type, press buttons, launch apps, take screenshots
- Blitz no longer installs or configures the blitz-iphone server and no longer needs Node.js. Leftover blitz-iphone entries are removed from projects
- Simulator taps and swipes work under Xcode 27 on Apple silicon, and failed taps are reported instead of ignored
- App Store Connect calls are made by the app itself, and agents get the community asc CLI at a pinned, verified release
- The App Store review agent ships inside the app
- Build uploads can run as long as App Store processing takes
- No telemetry. App Wall is removed
- Opening a project through an agent waits for its App Store Connect data, so the next tool call no longer reports a missing version or no rejection while the data loads
- The screen description no longer lists elements scrolled under a header, toolbar or the status bar. A tap by label goes to the first match a tap can reach and is refused when there is none
- When the selected simulator stops, device tools say so before they use another one
- Device tools answer at once, with what to do next, when the simulator is shut down or the udid is unknown
- New projects no longer let agents run curl without asking, and the shared agent folder no longer pre-approves python3
- Credential files are readable only by you, and agent launches leave no Blitz variables in your shell
- One-line install script, and a separate dev build that can sit next to the release build
- Blitz edits only its own entries in your agent config files (`.mcp.json`, `opencode.json`, `.codex/config.toml`, Claude settings) and keeps their formatting, key order and your own settings. It leaves a file it cannot read safely untouched, and saves a copy beside the file before changing it (`<name>.blitz-backup-<time>`: the original and the two newest are kept, with the file's permissions)
- Blitz no longer creates `CLAUDE.md`, so a project's `AGENTS.md` stays visible to Claude Code. Its agent guide is `.claude/rules/blitz.md`, which says it is generated; an edited copy is backed up before it is rewritten. An unedited `CLAUDE.md` from an older Blitz is removed
- Blitz replaces only the skill folders it installs, repairs and retires its own, and does not install a project copy of a skill you already have in `~/.claude/skills` or `~/.agents/skills`
- In git repositories, including worktrees and sub-folder projects, Blitz's files are added to `.git/info/exclude`. Config files you wrote yourself stay visible to `git status`
- Opening a project no longer removes ASC CLI permissions you granted
- Shell integration keeps every byte it does not own, writes through a symlinked rc file, refuses read-only files and files with stray Blitz markers, and writes bash's block to the login file
- Apple ID web session features (creating apps, attaching in-app purchases, App Review messages) need your permission, asked once. Turn them on or off and sign out in Settings > Apple ID. While they are off, Blitz sends nothing with your Apple ID session
- The Apple ID session is sent only to App Store Connect and never across a redirect
- The `asc` commands that use an Apple ID session (`asc web`, `asc validate --deep`, CloudKit Console commands, rating reset) run only while Apple ID web session features are on
- App Store Connect outages, rate limits and network failures are shown as that error with Retry, not as a missing bundle ID. Rate-limited requests are retried
- iPad screenshots are required only when the app supports iPad. Submission history shows Apple's current state for each submission
- Updates install where Blitz runs, with the same checks as the installer, can be cancelled, and always leave a working app. A failed update is reported at the next launch. Updates also refresh Python, fb-idb and the idb companion
- The installer allows one install at a time and stops a stalled download. Setup downloads are verified by checksum. Logs are in `~/Library/Logs/Blitz/`
- Removed the unused installer package, two code-signing exceptions and the camera permission
- The MCP socket moved from `/tmp` to `~/.blitz/run/mcp.sock`. A slow client no longer blocks other requests, quitting one Blitz no longer breaks another, and a delivered request is never sent twice
- An approval request nobody answers is now denied after 4 minutes; before, it stayed open and the agent's call timed out
- Fixed a crash when an agent disconnected while a tool was running, and a crash at launch on a Codex config with an empty Blitz table
- Command timeouts stop the whole process group and return the output read so far
- Selecting a simulator works on Xcode 27, and Blitz keeps your choice while the device stays booted. Device tool results name the simulator they acted on
- Screenshots use the device's real screen size, so tap positions match on every model
- `device_type_text` types newlines, tabs and quotes correctly. Tapping by label no longer taps off screen. Closing an app that is not running no longer stops a batch of actions
- `get_tab_state` loads a tab's data before it reports
- On Xcode 27, which has no Simulator app, the live simulator view is not available; simulators and the agent device tools work
- Quitting Blitz or switching devices shuts down only simulators Blitz booted; one you started keeps running
- Failed agent tool calls are reported to the agent as errors. `project_open` with an unknown id and `get_tab_state` with an unknown tab or no open project now say so
- `asc_fill_form` refuses a name, subtitle, keywords, promotional text, description or What's New over App Store Connect's length limit before anything is sent
- Agents attach in-app purchases and subscriptions for review through the official App Store Connect API first; the Apple ID web session route is the fallback
- `get_rejection_feedback` asks for the Apple ID session through `asc_web_auth` when it has none, instead of pointing to the Overview tab
- `device_type_text` reminds agents that text goes to the focused field and to check the screen after typing
- Signing setup replaces a saved distribution certificate that is no longer on your team, and prefers a certificate whose private key is on this Mac
- Signing setup and builds through Blitz are for apps with one target. A project with an app extension, watch app or App Clip is left unchanged; before, every target got the app's bundle identifier
- When the simulator's accessibility service returns nothing, the screen description says so and how to recover

## 1.0.35
- Blitz now detects all of your apps in App Store Connect and imports them into the dashboard, no more manual bundleID setup for existing projects. 
- Screenshot tab has been greatly simplified 

## 1.0.34
- Security updates
- Onboarding Improvements
- Simplified UI: Merge app details and store listing tab into one

## 1.0.33
- Fixed codex breaking in built-in terminal
- Show Review messages only when the attached version is selected in Overview tab
- Lots of bug fixes
- Minimal usage analytics to improve Blitz - no personal info whatsoever logged

## 1.0.32
Features
- Live gesture visualization overlays to see agents tap/swipe on simulator
- Automatically discover bundle IDs when importing projects already on App Store

Bug fixes
- Improved release version selection/update flow by ignoring stale historical versions when choosing defaults
- Improved imported project metadata/icon hydration and local blitz-iphone MCP command resolution

## 1.0.31
- Version-aware ASC release workflow with create/update flow and unified version picker
- Better ASC diagnostics, fetch resilience, and project switching reliability
- Dashboard and app grid polish, plus improved launch logging

## 1.0.30
- New built-in terminal 
- New Dashboard and App navigation
- Project switching performance improvements
- Share ASC auth between asc-cli and Blitz MCP tools  
- Improved release/update reliability and simulator behavior
- Localization fixes (screenshot, store listing, overview tab)

## 1.0.29
- Faster App Store Connect setup with improved onboarding, credential entry, and bundle ID guidance
- Better review workflows with rejection feedback in Overview and Review, plus a submission history timeline
- More reliable ASC automation: pricing fixes, auth/session handling, screenshot support, and terminal fallbacks
- Release pipeline improvements including Intel builds, leaner packaging, and better Codex/MCP project setup

## 1.0.26
- ASC CLI skills: auto-provision 21 App Store Connect skills into each project's .claude/skills/
- Auto-install asc CLI if not present on the system
- Fix Apple ID email not captured during auto-create flow (sync XHR + ephemeral URLSession fallback)
- Auto-create via Claude Code now cd's into project dir so skills are discovered
- Fix shell injection in Terminal launch for auto-create flow

## 1.0.25
- Add App Store rejection feedback 
- Screenshot track-based workflow: arrange, reorder, and sync screenshots to ASC
- Paginate in-app purchases and subscriptions (up to 200 per page)
- App store review agent for Claude Code available in Blitz projects
- New MCP tools: screenshots_add_asset, screenshots_set_track, screenshots_save, get_rejection_feedback

## 1.0.24
Mac App Support! Now you can import or create macOS applications and upload to the App Store. 

## 1.0.23
- Improve auto-update UX: faster dialog, indeterminate progress, no admin prompt

## 1.0.20
- Better instructions for App Store Connect API key generation

## 1.0.19
- Hardcode FPS to 50

## 1.0.18
- MCP tool bug fix

## 1.0.11 
- Clear TCC bug fix

## 1.0.10
- Simulator bug fixes and pkg script fix

## 1.0.9
- Fix MCP bridge dropping responses when Claude Code sends notifications (root cause of asc_fill_form hanging)
- Fix App Store build for Xcode 26 (manual distribution signing, export method "app-store")
- Add early guard when provisioning profile is missing from app_store_build
- Fix MCP server rejecting notification messages that have no JSON-RPC id
- Add --max-time to bridge script curl to prevent silent hangs
- Add RN project template, remove warm-template logic
- Fix screenshot counts showing 0 in submission readiness
- Fix sidebar push caused by HSplitView in detail views

## 1.0.8
- Test Auto Update UI fix
## 1.0.7
- Auto Update UI fix 

## 1.0.6 
- Test Auto-Update Logic 

## 1.0.5
- Bug fixes

## 1.0.4
- Bug fixes

## 1.0.3
- Fix app crash on launch caused by Bundle.module failing to locate SPM resource bundle in .app
- Add auto-update: app checks for updates on launch and can download/install in-place
- Embed pkg-scripts in .app bundle for auto-updater to run postinstall on update

## 1.0.2
- Initial release of blitz-macos: native Swift rewrite of Blitz
