<div align="center">
  <img src=".github/assets/logo.png" width="100" />
  <h1>Blitz</h1>
  <p>Native macOS app for iOS development and App Store Connect, with an MCP server for coding agents.</p>
</div>

This is an independently maintained fork of [blitzdotdev/blitz-mac](https://github.com/blitzdotdev/blitz-mac). It is not affiliated with the original authors. The upstream project has had no code changes since May 2026 and does not respond to pull requests.

## What this fork changes

- Simulator taps and swipes work under Xcode 27 (idb companion v1.8.0); idb failures are reported instead of ignored. See [docs/idb-companion.md](docs/idb-companion.md).
- App Store Connect API calls are native Swift; the bundled, modified `asc` helper is gone. See [docs/asc.md](docs/asc.md).
- Agents get the unmodified community [App Store Connect CLI](https://github.com/rorkai/App-Store-Connect-CLI) at a pinned, checksum-verified release, with its telemetry off.
- No telemetry. The App Wall is removed.
- Agent launches leave no Blitz variables in your shell. Credential files are owner-only.
- The detached `iphone-mcp` server stops when its MCP client exits.
- One-line install from releases that GitHub Actions builds from the tagged source. The updater reads only this fork's releases. A separate dev build (`Blitz Dev.app`) can sit next to the release build.

## Install

```bash
curl -fsSL https://raw.githubusercontent.com/r0ck37c0d3r/blitz-mac/master/install.sh | bash
```

The script downloads the latest release for your Mac, checks its checksum and signature, installs `Blitz.app` to `/Applications` and runs the setup script below. [Read it first](install.sh); `--help` lists its options (pass them with `bash -s -- --help`).

- It works once this fork has published a release on its [releases page](https://github.com/r0ck37c0d3r/blitz-mac/releases). Until then it stops with a message, and you can build from source.
- The release binaries are built and ad-hoc signed by the public [Release workflow](.github/workflows/release.yml) from the tagged source. They are not notarized and need no Apple Developer account.
- An existing `Blitz.app` that is not a build of this fork (for example the original Blitz) is left alone unless you pass `--replace`. An installed copy updates itself from this fork's releases.
- To remove Blitz, run the same line with `bash -s -- --uninstall` in place of `bash`. Your data in `~/.blitz` stays unless you add `--purge`.

### Requirements

- macOS 14 or later.
- Xcode 16 or later (full Xcode, not only the Command Line Tools), with an iOS Simulator runtime installed.
- Apple silicon for simulator taps and swipes under Xcode 27. Intel Macs get idb companion v1.1.8, which cannot send touch input with Xcode 27.
- No Apple Developer account. Builds are signed ad hoc unless you set `APPLE_SIGNING_IDENTITY`.

### Build from source

Node.js is not needed to build; the app's Node runtime comes from the setup script.

```bash
git clone https://github.com/r0ck37c0d3r/blitz-mac.git
cd blitz-mac

# Dev build: .build/Blitz Dev.app (bundle id com.blitz.macos.dev, never auto-updates)
bash scripts/bundle.sh debug
open ".build/Blitz Dev.app"

# Release build: .build/Blitz.app (bundle id com.blitz.macos)
bash scripts/bundle.sh release
open .build/Blitz.app
```

To keep the release build, quit Blitz and copy it to `/Applications`, replacing any older copy:

```bash
rm -rf /Applications/Blitz.app
ditto .build/Blitz.app /Applications/Blitz.app
```

### Setup script

The installer runs it for you. A build from source needs it once; without it, simulator taps and swipes fail and the `blitz-iphone` MCP server does not start. Screen capture, App Store Connect and the `asc` CLI work without it. Run it as your own user (not with `sudo`):

```bash
bash scripts/pkg-scripts/postinstall --no-launch
```

It installs into `~/.blitz`:

| Piece | Location |
| --- | --- |
| Node.js 22.16.0 | `~/.blitz/node-runtime` |
| `@blitzdev/iphone-mcp` (latest from npm, optional) | `~/.blitz/node-runtime/bin/iphone-mcp` |
| Python 3.12 and fb-idb 1.1.7 | `~/.blitz/python` |
| idb companion (v1.8.0 on Apple silicon, v1.1.8 on Intel) | `~/.blitz/idb-companion` |

Pieces already at the pinned version are skipped, so it is safe to run again: to update `iphone-mcp`, or after the idb companion pin changes. It prints its progress and writes a log to `/tmp/blitz_install.log`, and exits non-zero if Node.js, Python + fb-idb or the idb companion could not be installed. Without `--no-launch` it quits a running Blitz and opens `/Applications/Blitz.app` at the end, which is what the installer package and the in-app updater rely on.

Alternatively, build an unsigned installer package and install it, which runs the same setup plus Xcode checks (this is what `npm run install:local` does):

```bash
bash scripts/bundle.sh release
bash scripts/build-pkg.sh
sudo installer -pkg build/Blitz-*.pkg -target /
```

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
| **MCP server (37 tools)** | Coding agents drive navigation, projects, simulator, App Store Connect forms, screenshots, and the build, sign and upload pipeline |
| **`asc` CLI** | `asc` command in Blitz agent sessions, signed in with the API key you entered in Blitz. Runs the [App Store Connect CLI](https://github.com/rorkai/App-Store-Connect-CLI), which Blitz downloads at a pinned, checksum-verified release at launch. [Details](docs/asc.md) |

Demo of submitting an app for review, recorded by the original project on an earlier version:

https://github.com/user-attachments/assets/07364d9f-f6a7-4375-acc8-b7ab46dcc60e

## MCP setup

Blitz configures agents for you. For each project it opens, creates or imports, it writes `.mcp.json` (Claude Code), `.codex/config.toml` (Codex) and `opencode.json` (OpenCode) with two servers:

- `blitz-macos`: the app's own tools, served by `~/.blitz/blitz-macos-mcp`, which Blitz copies there at launch. It talks to the running app over a Unix socket.
- `blitz-iphone`: simulator and device interaction from `@blitzdev/iphone-mcp` (needs the [setup script](#setup-script)).

For another MCP client, add a stdio server whose command is `~/.blitz/blitz-macos-mcp` (absolute path). Tools that change something ask for approval in the app. Start Claude Code or Codex in Blitz's built-in terminal or in your own.

## Still depends on upstream

- `@blitzdev/iphone-mcp` (npm): the `blitz-iphone` MCP server. The setup script installs the latest version; if it is missing, agent configs fall back to `npx -y @blitzdev/iphone-mcp`.
- [blitzdotdev/app-store-review-agent](https://github.com/blitzdotdev/app-store-review-agent): a reviewer agent that Blitz clones into each project's `.claude/` when the project is opened, created or imported, and updates with `git pull` after that.

Plans to fork these are in [docs/TODO.md](docs/TODO.md).

## Known issues

- `@blitzdev/iphone-mcp` reports failed taps and swipes as success. Blitz's own simulator input reports failures. See [docs/idb-companion.md](docs/idb-companion.md).

## Security and privacy

- **No telemetry.** Blitz sends no analytics or usage data, and runs the `asc` CLI with its usage telemetry off (`DO_NOT_TRACK=1`).
- **Network requests depend on the features you use.**
  - The app: Apple's App Store Connect API and website (and Apple ID sign-in, if you use the web session); GitHub at launch for the pinned `asc` CLI binary; GitHub for update checks (release build only, against `r0ck37c0d3r/blitz-mac`); `git clone`/`git pull` of `blitzdotdev/app-store-review-agent` and `rorkai/app-store-connect-cli-skills` into each project you open.
  - The installer: GitHub (this fork's release files).
  - The setup script: nodejs.org, the npm registry, GitHub (Python build, idb companion) and PyPI (fb-idb).
- **The MCP server is local only.** It listens on a Unix socket (`/tmp/blitz-mcp-<uid>.sock`), not on a network port.
- **Credential files are owner-only.** Files holding App Store Connect keys or web sessions (`~/.blitz/asc-credentials.json`, `~/.blitz/asc-agent/`, signing keys in `~/.blitz/signing/`) are written as mode 0600 in 0700 folders; older files are tightened at launch.
- **Screen capture** is limited to the iOS Simulator window. The app does not read contacts, photos or location.

## Development

Single-target SwiftUI app built with Swift Package Manager; all app source is in `src/`. Architecture, commands and conventions are in [AGENTS.md](AGENTS.md).

```bash
swift build
swift test
```

The **Build & Verify** workflow ([.github/workflows/build.yml](.github/workflows/build.yml)) builds ad-hoc signed bundles for arm64 and Intel on pushes to `master` and on pull requests. The **Release** workflow ([.github/workflows/release.yml](.github/workflows/release.yml)) publishes a release when a `v*` tag is pushed. Neither needs secrets.

## Credits and license

Blitz was created by Minjune Song and Palash Bansal ([blitzdotdev/blitz-mac](https://github.com/blitzdotdev/blitz-mac)). This fork keeps their copyright and license.

[Apache License 2.0](LICENSE). See [NOTICE](NOTICE) for attribution and third-party software.
