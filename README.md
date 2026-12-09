<div align="center">
  <img src=".github/assets/logo.png" width="100" />
  <h1>Blitz</h1>
  <p>Native macOS app for iOS development and App Store Connect, with an MCP server for coding agents.</p>
</div>

This is an independently maintained fork of [blitzdotdev/blitz-mac](https://github.com/blitzdotdev/blitz-mac). It is not affiliated with the original authors. The upstream project has had no code changes since May 2026 and does not respond to pull requests.

## What this fork changes

- Simulator taps and swipes work under Xcode 27 (idb companion v1.8.0); idb failures are reported instead of ignored. See [docs/idb-companion.md](docs/idb-companion.md).
- On Xcode 27, which has no Simulator app, simulators and the agent device tools work; the live simulator view needs Xcode 26 or earlier.
- App Store Connect API calls are native Swift; the bundled, modified `asc` helper is gone. See [docs/asc.md](docs/asc.md).
- Agents get the unmodified community [App Store Connect CLI](https://github.com/rorkai/App-Store-Connect-CLI) at a pinned, checksum-verified release, with its telemetry off.
- No telemetry. The App Wall is removed.
- Agent launches leave no Blitz variables in your shell. Credential files are owner-only.
- Agents control the simulator through Blitz's own MCP server (`device_*` tools). The deprecated `@blitzdev/iphone-mcp` server is no longer installed or configured; Blitz removes leftover `blitz-iphone` entries from project configs.
- The App Store review agent ships inside the app instead of being cloned from GitHub into each project.
- The `asc` skills come from a pinned commit of [rorkai/app-store-connect-cli-skills](https://github.com/rorkai/app-store-connect-cli-skills), moved together with the CLI pin, instead of a clone pulled per project.
- One-line install from releases that GitHub Actions builds from the tagged source. The updater reads only this fork's releases. A separate dev build (`Blitz Dev.app`) can sit next to the release build.

## Install

```bash
curl -fsSL https://raw.githubusercontent.com/r0ck37c0d3r/blitz-mac/master/install.sh | bash
```

The script downloads the latest release for your Mac, checks its checksum, signature and source, installs `Blitz.app` to `/Applications` (or `~/Applications` when `/Applications` is not writable) and runs the setup script below. [Read it first](install.sh); `--help` lists its options (pass them with `bash -s -- --help`).

- It works once this fork has published a release on its [releases page](https://github.com/r0ck37c0d3r/blitz-mac/releases). Until then it stops with a message, and you can build from source.
- The release binaries are built and ad-hoc signed by the public [Release workflow](.github/workflows/release.yml) from the tagged source. They are not notarized and need no Apple Developer account.
- An existing `Blitz.app` that is not a build of this fork (for example the original Blitz) is left alone unless you pass `--replace`.
- An installed copy updates itself from this fork's releases, in the folder it runs from, through the copy of this script inside the app. You can cancel an update until Blitz quits for the swap; an update that fails after that is reported at the next launch. The update log is `~/Library/Logs/Blitz/update.log`. Builds in `.build` do not update themselves.
- One install at a time per folder: a second run stops while the first holds `.Blitz.app.lock` in the install folder (a lock left by a killed run is taken over).
- To remove Blitz, run the same line with `bash -s -- --uninstall` in place of `bash`. Your data in `~/.blitz` stays unless you add `--purge`.

### Requirements

- A Mac with Apple silicon, macOS 14 or later.
- Xcode 16 or later (full Xcode, not only the Command Line Tools), with an iOS Simulator runtime installed.
- No Apple Developer account. Builds are signed ad hoc unless you set `APPLE_SIGNING_IDENTITY`.

### Build from source

Node.js is not needed to build or run Blitz.

```bash
git clone https://github.com/r0ck37c0d3r/blitz-mac.git
cd blitz-mac

# Dev build: .build/Blitz Dev.app (bundle id com.blitz.macos.dev, never auto-updates)
./run.sh

# Release build: .build/Blitz.app (bundle id com.blitz.macos)
./run.sh release
```

`run.sh` compiles, quits the copy that is already running (a build error leaves it running), bundles and opens the new one. `./run.sh stop` quits both. It never touches `/Applications/Blitz.app`.

To keep the release build, quit Blitz and copy it to `/Applications`, replacing any older copy:

```bash
rm -rf /Applications/Blitz.app
ditto .build/Blitz.app /Applications/Blitz.app
```

### Setup script

The installer runs it for you. A build from source needs it once; without it, taps in the simulator view and the `device_*` tools that read or drive the screen (describe, tap, swipe, type, buttons, keys) fail. Screen capture, screenshots, launching apps, App Store Connect and the `asc` CLI work without it. Run it as your own user (not with `sudo`):

```bash
bash scripts/setup/setup.sh
```

It installs into `~/.blitz`:

| Piece | Location |
| --- | --- |
| Python 3.12 and fb-idb 1.1.7 | `~/.blitz/python` |
| idb companion v1.8.0 | `~/.blitz/idb-companion` |

Pieces already at the pinned version are skipped, so it is safe to run again, for example after the idb companion pin changes; updates of the app run it again. It also removes `~/.blitz/node-runtime`, which older versions installed. Downloads are pinned: Python by SHA-256, fb-idb and its dependencies by hash in `scripts/setup/fb-idb-requirements.txt`. It prints its progress and writes a log to `~/Library/Logs/Blitz/install.log`, and exits non-zero if Python + fb-idb or the idb companion could not be installed. It refuses to run as root.

### Signing and running both builds

- With ad-hoc signing, macOS may ask again for Screen Recording permission after each rebuild or update. For a stable signature on your own builds, set `APPLE_SIGNING_IDENTITY` to a certificate in your keychain, or copy `.env.example` to `.env` and fill it in. `bundle.sh` prints which signature it used.
- `Blitz Dev.app` and `Blitz.app` have separate permissions and settings, but they share `~/.blitz` and the MCP socket. Run one at a time.

## What Blitz does

<div align="center">
  <img src=".github/assets/hero.png" width="600" />
  <p><sub>Screenshot from an earlier version; the sidebar has changed since.</sub></p>
</div>

| Feature | |
| --- | --- |
| **App Store Connect** | App information, pricing, versions, submission for review, review status and rejection feedback |
| **In-app purchases** | Create IAPs and subscriptions, attach them to a version before submission |
| **Screenshots** | Upload screenshots per device size and locale |
| **TestFlight** | Builds, tester groups, beta information, feedback |
| **Insights** | Analytics and customer reviews |
| **iOS Simulator** | Boot and shut down, live screen capture, touch and swipe |
| **MCP server (48 tools)** | Coding agents drive navigation, projects, the simulator (read the screen, tap, type, launch apps, screenshots), App Store Connect forms, screenshots, and the build, sign and upload pipeline |
| **`asc` CLI** | `asc` command in Blitz agent sessions, signed in with the API key you entered in Blitz. Runs the [App Store Connect CLI](https://github.com/rorkai/App-Store-Connect-CLI), which Blitz downloads at a pinned, checksum-verified release at launch. [Details](docs/asc.md) |

Demo of submitting an app for review, recorded by the original project on an earlier version:

https://github.com/user-attachments/assets/07364d9f-f6a7-4375-acc8-b7ab46dcc60e

## MCP setup

Blitz configures agents for you. For each project it opens, creates or imports, it writes:

- `.mcp.json` (Claude Code), `.codex/config.toml` (Codex) and `opencode.json` (OpenCode), each with one server, `blitz-macos`, and `.claude/settings.local.json` (tool permissions). Existing files are merged: Blitz changes only its own entries, leaves a file it cannot parse (for example JSON with comments) alone, and first saves a copy beside the file as `<name>.blitz-backup-<date>-<time>` (the newest 3 are kept).
- `.claude/rules/blitz.md`: how to use the Blitz tools and the App Store Connect field reference. Claude Code reads it directly, OpenCode through `instructions` in `opencode.json`, Codex through `project_doc_fallback_filenames` (when the project has no `AGENTS.md`). `.codex/rules/blitz.rules` when ASC CLI calls are allowed.
- The App Store review agent in `.claude/app-store-review-agent/` (linked as `.claude/agents/reviewer.md`), and agent skills in `.claude/skills/` and `.agents/skills/`: the four Blitz skills and the [asc skills](https://github.com/rorkai/app-store-connect-cli-skills). The release app also installs the Blitz skills into `~/.claude/skills/`. Blitz owns the skill folders whose names it installs and replaces them when its version changes (a `.blitz-skill.json` marker holds the version); other skills are never touched.
- In a git repository, the files above (except ones you track) and `*.blitz-backup-*` are added to `.git/info/exclude`.

Blitz no longer creates `CLAUDE.md`; a `CLAUDE.md` an older Blitz created and you never edited is removed (with a backup). The server is `~/.blitz/blitz-macos-mcp`, which Blitz copies there at launch; it talks to the running app over a Unix socket. Projects set up by an older Blitz get their `blitz-iphone` entries removed the next time they are opened.

The `device_*` tools act on the booted iOS simulator: describe the screen (accessibility tree), tap, swipe, type text, press hardware buttons and keys, launch, terminate and list apps, run a batch of actions, and take a screenshot. Reading and driving the screen needs the [setup script](#setup-script).

Tools that change App Store Connect data, projects or settings, or run the build pipeline, ask for approval in the app unless you allow that category in Settings; device tools, navigation and queries do not. A session that is already open keeps the tool list it started with; restart it after updating Blitz.

For another MCP client, add a stdio server whose command is `~/.blitz/blitz-macos-mcp` (absolute path). Start Claude Code or Codex in Blitz's built-in terminal or in your own.

## Third-party components

- From [rorkai](https://github.com/rorkai): the [App Store Connect CLI](https://github.com/rorkai/App-Store-Connect-CLI) binary at a pinned release, and the [asc skills](https://github.com/rorkai/app-store-connect-cli-skills) at a pinned commit. See [docs/asc.md](docs/asc.md).
- From Meta: the idb companion and the fb-idb client, installed by the setup script. See [docs/idb-companion.md](docs/idb-companion.md).
- Nothing from the original Blitz team is downloaded at runtime. The App Store review agent is part of the app (see [NOTICE](NOTICE)).

## Known issues

- The device tools work with iOS simulators only, not physical devices.

## Security and privacy

- **No telemetry.** Blitz sends no analytics or usage data, and runs the `asc` CLI with its usage telemetry off (`DO_NOT_TRACK=1`).
- **Network requests depend on the features you use.**
  - The app: Apple's App Store Connect API and website (and Apple ID sign-in, only if you turn on Apple ID web session in Settings); GitHub at launch for the pinned `asc` CLI binary; GitHub once per pin for the `rorkai/app-store-connect-cli-skills` commit; GitHub for update checks (release build only, against `r0ck37c0d3r/blitz-mac`).
  - The installer: GitHub (this fork's release files).
  - The setup script: GitHub (Python build, idb companion) and PyPI (fb-idb).
- **The MCP server is local only.** It listens on a Unix socket (`~/.blitz/run/mcp.sock`, readable only by your user), not on a network port.
- **Apple ID web session is opt-in.** Features that use Apple's internal App Store Connect endpoints stay off until you allow them; while off, `~/.blitz/asc-agent/web-session.json` does not exist. Settings > Apple ID turns them off and signs out.
- **Credential files are owner-only.** Files holding App Store Connect keys or web sessions (`~/.blitz/asc-credentials.json`, `~/.blitz/asc-agent/`, signing keys in `~/.blitz/signing/`) are written as mode 0600 in 0700 folders; older files are tightened at launch.
- **Screen capture** is limited to the iOS Simulator window. The app does not read contacts, photos or location.

## Development

Single-target SwiftUI app built with Swift Package Manager; all app source is in `src/`. Build with `swift build`, test with `swift test`, run a dev copy with `./run.sh`. Topic docs are in [docs/](docs/).

```bash
swift build
swift test
```

The **Build & Verify** workflow ([.github/workflows/build.yml](.github/workflows/build.yml)) builds an ad-hoc signed arm64 bundle on pushes to `master` and on pull requests. The **Release** workflow ([.github/workflows/release.yml](.github/workflows/release.yml)) publishes a release when a `v*` tag is pushed. Neither needs secrets.

## Credits and license

Blitz was created by Minjune Song and Palash Bansal ([blitzdotdev/blitz-mac](https://github.com/blitzdotdev/blitz-mac)). This fork keeps their copyright and license.

[Apache License 2.0](LICENSE). See [NOTICE](NOTICE) for attribution and third-party software.
