# Bundled App Store Connect CLI (`ascd` / `asc`)

Blitz ships `Contents/Helpers/ascd`, a build of a fork of
[App Store Connect CLI](https://github.com/rudrankriyam/App-Store-Connect-CLI)
by Rudrank Riyam (MIT, see `NOTICE`). The same binary serves Blitz's own App
Store Connect calls and the `asc` command that agents use. `scripts/bundle.sh`
copies `NOTICE` and `LICENSE` into `Contents/Resources` and stops if either is
missing.

## What is bundled

| | |
|---|---|
| Source | Fork https://github.com/pythonlearner1025/App-Store-Connect-CLI, branch `release/blitz-helper-20260404` |
| Pin | Git submodule `deps/App-Store-Connect-CLI-helper` at `c17dc083` (4 April 2026) |
| Upstream base | Release **1.0.1** (tagged 4 April 2026) plus 40 later upstream `main` commits, up to `42b4ce48`; before 1.1.0 |
| Recorded in | `deps/asc-helper-upstream.txt` |

Upstream has moved on since then. On 8 December 2026 its latest release was
7.16.0, 11,681 commits past the fork's base. To check today:

```bash
git ls-remote --tags --sort=-v:refname https://github.com/rudrankriyam/App-Store-Connect-CLI.git | head -3
```

`asc --version` names the build:

```
1.0.1+blitz-fork (commit: c17dc0836359, date: 2026-04-05T01:04:04Z)
```

That is the upstream release, the fork marker, the fork commit (with `-dirty`
if the checkout had local changes) and the fork commit's date in UTC.
`scripts/bundle.sh` stamps these values with `-ldflags`. It uses the commit
date, not the build time, and builds with `-trimpath -buildvcs=false`, so the
same commit and Go version give a byte-identical helper from any checkout
path. Builds made before
this stamping existed report `dev (commit: unknown, date: unknown)`.

## What the fork adds

Four commits on top of upstream (`git log 42b4ce48..c17dc083` in the submodule):

- `cmd/ascd/main.go`: the `ascd` entry point. With no arguments it runs as a
  long-lived daemon. `ascd __ascd_run_cli__ <args>` runs the normal CLI.
- `internal/helper/`: the daemon's JSON-lines protocol on stdin/stdout:
  `ping`, `session.open`, `session.request`, `session.close`, `cli.exec`.
  Blitz drives it from `src/services/asc/ASCDaemonClient.swift`.
- `internal/asc/raw_request.go`: raw App Store Connect API requests for
  `session.request`.
- `cmd/run.go`: exports `CommandName` (normalized command path) for analytics.
- `cmd/ascd/analytics.go`: the usage event described below.
- `docs/long-lived-helper-fork.md`: the fork's design notes.

All other commands and behaviour are upstream 1.0.1-era code.

## Analytics sent by the helper

After each CLI run (`__ascd_run_cli__`, which covers both the `asc` shim and
the daemon's `cli.exec`), `ascd` posts one `asc_usage` event
(`main` in `cmd/ascd/main.go`, `enqueueAgentDirectAnalytics` in `cmd/ascd/analytics.go`) only when all of these
environment variables are set: `BLITZ_AGENT_SESSION=1`,
`BLITZ_ANALYTICS_ENDPOINT`, `BLITZ_ANALYTICS_TOKEN`,
`BLITZ_ANALYTICS_DEVICE_ID`, `BLITZ_ANALYTICS_APP_VERSION`,
`BLITZ_ANALYTICS_OS_VERSION`. A detached child process sends it with a
one-second timeout. Fields: event ID, timestamp, device ID, app version, OS
version, `source: "agent_direct"`, command path (subcommand names only, such
as `asc builds list`; no flags, values or positional arguments), success,
duration.

Blitz sets those variables (`AnalyticsService.agentSessionEnvironment`,
`src/services/analytics/AnalyticsService.swift`) only when:

1. the app's `Info.plist` contains `BlitzAnalyticsEndpoint` and
   `BlitzAnalyticsToken`. `scripts/bundle.sh` embeds them only for release
   builds with both `BLITZ_ANALYTICS_ENDPOINT` and `BLITZ_ANALYTICS_TOKEN` set,
   which the official GitHub workflow does. Source, fork and debug builds
   therefore never send it; and
2. the process is an AI agent session that Blitz launches: an agent in the
   built-in terminal (`src/managers/app/TerminalManager.swift`, not plain
   shell tabs), or an agent opened in an external terminal
   (`buildAgentCommand` in `src/services/TerminalLauncher.swift`, any project path).

Only the agent process and its children get the variables, so `asc` runs by
the agent report. In an external terminal they are set on the agent command
alone (`BLITZ_AGENT_SESSION='1' ... claude`), not exported, so `asc` typed in
that shell after the agent exits does not report. The daemon Blitz starts for
its own App Store Connect calls does not get these variables; Blitz records
those calls itself as `blitz_managed`.

## The `asc` shim and PATH

On every launch Blitz copies the bundled helper to `~/.blitz/bin/ascd` and
writes `~/.blitz/bin/asc` (`installCLIShims` and `wrapperScript` in `src/services/asc/ASCAuthBridge.swift`; `installASCEnvironment` in `src/BlitzApp.swift`).
The shim sets `ASC_CONFIG_PATH=~/.blitz/asc-agent/config.json` and
`ASC_BYPASS_KEYCHAIN=1` when they are unset, then runs
`ascd __ascd_run_cli__ "$@"`. The config holds the API key you entered in
Blitz, so `asc` needs no separate login.

`~/.blitz/bin` goes first on PATH, ahead of any other `asc`, in these cases:

- **Agent sessions and built-in terminal tabs for Blitz projects.** When the
  working directory is under `~/.blitz/projects` or `~/.blitz/mcps`
  (`ASCAuthBridge.shouldInjectEnvironment`), Blitz prepends it
  (`environmentOverrides`, `shellExportCommands`). In an external terminal this
  is an `export`, so it stays in that shell after the agent exits. In a plain
  built-in shell tab your login
  startup files run afterwards and can reorder PATH again.
- **Every new zsh or bash shell, if "Enable ASC shell integration" is on**
  (Settings, off by default: `enableASCShellIntegration` in `src/services/SettingsService.swift`). Blitz appends a block to the end of `~/.zshrc` or
  `~/.bashrc` that sources `~/.blitz/shell/init.sh`, which prepends
  `~/.blitz/bin` unless it is already on PATH
  (`install`, `writeInitScript` and `managedBlock` in `src/services/ShellIntegrationService.swift`). Because
  the block comes last, it overrides an `asc` installed by Homebrew or
  elsewhere.

Blitz's own App Store Connect features run the bundled helper directly and do
not depend on PATH.

## Using the official `asc` instead

- Check which one you get: `command -v asc && asc --version`.
- Install upstream (`brew install asc`, or see its README).
- Turn off "Enable ASC shell integration" so new shells keep your PATH order.
- In a Blitz agent session, call it by full path (for example
  `/opt/homebrew/bin/asc`). It keeps its own credentials: run `asc auth login`
  once with your API key.

## Building against a different source

`scripts/bundle.sh` picks the helper in this order:

1. `BLITZ_ASCD_PATH`: a prebuilt binary, copied as is. It cannot be
   re-stamped; the script prints the version it reports and warns if it says
   `dev`.
2. `BLITZ_ASCD_SOURCE_DIR`: a checkout built with the local Go toolchain
   (`go build ./cmd/ascd`). If its commit is not `fork_commit` in
   `deps/asc-helper-upstream.txt`, the version reads `unknown+blitz-fork`.
3. The submodule. The script fails if the submodule commit and
   `deps/asc-helper-upstream.txt` disagree.

Every candidate must answer the daemon `ping`, or bundling stops.

To build and check only the helper:

```bash
cd deps/App-Store-Connect-CLI-helper && go build -o /tmp/ascd ./cmd/ascd && cd -
printf '{"id":"x","method":"ping"}\n' | /tmp/ascd | head -1
```

(A bare `go build` is unstamped; `bundle.sh` adds the version flags.)

## Moving the pin to a newer upstream

1. In the fork, rebase the four helper commits onto the chosen upstream tag,
   resolve conflicts, run `go test ./internal/helper/... ./cmd/ascd/...`, and
   push a new branch (for example `release/blitz-helper-YYYYMMDD`).
2. In Blitz:
   ```bash
   cd deps/App-Store-Connect-CLI-helper
   git fetch origin <branch> && git checkout <new commit>
   git fetch https://github.com/rudrankriyam/App-Store-Connect-CLI.git 'refs/tags/*:refs/tags/*'
   git describe --tags --abbrev=0 HEAD                     # upstream_version
   git merge-base HEAD <upstream tag or main commit>       # upstream_base_commit
   git rev-parse HEAD                                      # fork_commit
   ```
3. Write the three values to `deps/asc-helper-upstream.txt`, then
   `git add deps/App-Store-Connect-CLI-helper deps/asc-helper-upstream.txt`.
4. Run `bash scripts/bundle.sh release` (or the debug variant) and check that
   it prints the expected `ascd version:` line.
5. Check the `asc` commands quoted in `src/resources/rules/blitz-rules.md`,
   `src/resources/CLAUDE.md.template` and `src/resources/skills/` against
   `asc <command> --help`, and update the dates and counts in this file.
