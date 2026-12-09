# App Store Connect in Blitz

Blitz reaches App Store Connect in two ways:

- **The app itself** calls the App Store Connect API from Swift
  (`ASCAPIClient`). Nothing else is bundled or launched for this.
- **Build uploads and agents** use the `asc` command line tool
  ([App Store Connect CLI](https://github.com/rorkai/App-Store-Connect-CLI),
  a community project, MIT). Blitz does not bundle it: it downloads one
  pinned release on launch (see "Installer").

## Credentials

The API key entered in Blitz (issuer ID, key ID, `.p8` contents) is stored in
`~/.blitz/asc-credentials.json` (`ASCCredentials`). `ASCAuthBridge` mirrors it
for the CLI into `~/.blitz/asc-agent/config.json` and
`~/.blitz/asc-agent/AuthKey_BlitzKey.p8`. All three are written with
`PrivateFile` (0600 files, 0700 folders).

The Apple ID web session (the cookies from signing in to App Store Connect in
Blitz) is used for Apple's internal iris endpoints, which are not part of the
official API: App Review messages in the app, attached-purchase checks in
submission readiness, and the bundled skills `asc-app-create-ui`,
`asc-iap-attach` and `asc-team-key-create`.

**Consent.** Nothing uses the session unless the user turned on Apple ID web
session features: `appleWebSessionAllowed` in `~/.blitz/settings.json`
(`SettingsService`), off when the key is absent, so users from older versions
start off. `AppleWebSessionConsent.shared` mirrors it for code off the main
actor. The notice (`AppleWebSessionNotice`, `AppleWebSessionNoticeView`) is the
first page of the Apple ID sheet (`AppleIDLoginSheet`) while the setting is off,
whether a Sign In button or the MCP tool `asc_web_auth` opened it, and it also
shows when the switch in Settings > Apple ID is turned on. Allow turns the
setting on and goes to the sign-in page, or closes at once when a session is
already stored; Not Now stores nothing and the notice shows again next time.
`asc_web_auth` (`AppleWebAuthPlan`) returns `declined: true` on Not Now, returns
at once when the setting is on and a session is stored, and otherwise opens the
sign-in; Blitz learns that a session expired only from a 401, so the skills pass
`forceLogin: true` after one. `app_get_state` reports `appleWebSession.allowed`
and `.signedIn`.

**While off:** `IrisService.makeRequest` builds no request (`getRaw` throws
`IrisError.notAllowed`, `getOnce` returns nil), the review-message and
attached-purchase refreshes skip quietly, and `ASCAuthBridge.syncWebSession`
deletes `~/.blitz/asc-agent/web-session.json` instead of writing it (launch
runs it through `loadStoredCredentialsIfNeeded`). The Keychain items are kept,
so Allow can reuse them.

**Where it lives.** Keychain items `dev.blitz.iris-session` (Blitz's own copy)
and `asc-web-session` (the shared store format, `ASCWebSessionStore`). While the
setting is on, `ASCAuthBridge.syncWebSession` mirrors the store to
`~/.blitz/asc-agent/web-session.json` (0600) so skill scripts can use it without
a Keychain prompt; it is rewritten on every load. That file is a live login: any
process running as the user can read it and act on App Store Connect as that
Apple ID until the session expires or the user signs out.

**Sign out.** Settings > Apple ID > Sign Out, and turning the switch off, run
`ASCManager.clearIrisSession`: both Keychain items, the file and the in-memory
`IrisService` go. Sign Out leaves the setting on.

`IrisService.makeRequest` is the only Swift code that puts those cookies on a
request (the monetization tab's one-off query goes through
`IrisService.getOnce`); they go only to
`https://appstoreconnect.apple.com/iris/...`, and every URL, `links.next` and
redirect is checked (`IrisService.validatedURL`, `IrisRedirectGuard`). The
bundled skill scripts that send the cookie open URLs with a urllib opener that
refuses redirects.

**The CLI's own login.** Some CLI commands use the same kind of endpoints with
a login the CLI keeps itself (`asc web auth login`, `asc cloudkit console
login`), not Blitz's session. The shim `~/.blitz/bin/asc` reads
`appleWebSessionAllowed` from `~/.blitz/settings.json` with `plutil` on every
call. While it is not `true` the shim:

- refuses, with a message that says what to turn on and exit 1, the commands
  whose help says they use that login: `asc web ...`, `asc validate --deep`,
  `asc cloudkit console|keys|tokens|telemetry|logs|admin`, `asc cloudkit schema
  deploy|history` and `asc versions rating-reset`. The command is named by the
  first three words that are not flags; root flags with a value before it
  (`--profile X web ...`) are skipped. This is a list by name, made from the
  help of the pinned release: check it when the pin is bumped
  (`asc capabilities --status web-session`).
- sets `ASC_WEB_NO_AUTO_LOGIN=1` (unless the caller set it), so no other
  command signs in on its own.

A command that is not on the list and finds a session the user stored in the
CLI earlier still runs. The gate is in the shim only: the binary it wraps
(`~/.blitz/bin/asc-real`, a Homebrew `asc`) run by its own path is not gated.

## The native API client

`src/services/asc/ASCAPIClient.swift`, used only by `AppStoreConnectService`
(`src/services/asc/ASCService.swift`), which maps non-2xx responses to
`ASCError.httpError(status, body)`.

- **Host.** Requests go to `https://api.appstoreconnect.apple.com` only. A path
  (`/v1/apps?limit=1`) is appended to it; an absolute URL (a `links.next`
  value) must be `https` on that host, default port, no user info. Paths with
  `..`, `//`, `#`, `%`, `\` or control characters, and an `Authorization`
  header from the caller, are rejected with `ASCError.invalidURL` before
  anything is sent. Screenshot and asset uploads go to the presigned URLs
  Apple returns, through `AppStoreConnectService.upload` and plain
  `URLSession`, without the API token.
- **Token.** ES256 JWT (`kid`, `iss`, `iat`, `exp`, `aud: appstoreconnect-v1`)
  signed with CryptoKit, valid 10 minutes, cached and re-signed when less than
  60 seconds remain. A 401 discards the token and retries once with a new
  one. The token is never logged.
- **Timeout.** 30 seconds by default, covering the whole call including
  retries.
- **Retries.** Any method on 429 (Apple rejected the request without acting
  on it); GET and HEAD only on 500, 502, 503, 504 and on connection errors
  (lost connection, offline, host not found or unreachable, TLS failure). At
  most 3 retries, waiting 1, 2, 4 s or the `Retry-After` header (seconds or
  HTTP date). A `Retry-After` over 30 s returns the 429 instead of retrying
  early. No retry when the wait would pass the timeout. Otherwise POST, PATCH,
  PUT and DELETE are retried only for the single 401 re-sign.
- **Writes.** At most 8 POST/PATCH/PUT/DELETE requests run at once per
  client; the rest wait, and their timeout starts when they get a slot.
- **Logging.** `ASCAPILogger` writes to the launch log (`[ASC-API]`): method,
  path, status, byte count, and the body of unexpected error responses. Key
  and issuer IDs appear only shortened (`ABCD...WXYZ`).

Tests: `Tests/blitz_tests/ASCAPIClientTests.swift` (stubbed transport, test
key generated per run). A read-only check against the real API with your
stored key, off by default, sends GETs only and prints status codes and
counts:

```bash
BLITZ_ASC_LIVE=1 swift test --filter ascAPILiveReadOnlyCheck
```

## The `asc` CLI

Blitz runs `asc` in two places, both resolving the binary the same way:

1. The app: `asc builds upload` in `BuildPipelineService.uploadToTestFlight`.
2. Agents and terminals: the shim `~/.blitz/bin/asc`, written on every launch
   by `ASCAuthBridge.installCLIShims`. It also deletes `~/.blitz/bin/ascd`, the
   helper binary that older builds installed.

### Contract (`src/services/asc/ASCCLI.swift`)

```swift
enum ASCCLI {
    static func run(_ arguments: [String], timeout: TimeInterval,
                    blitzRoot: URL = BlitzPaths.root) async throws -> Result
    // Result: exitCode: Int32, stdout: String, stderr: String
    // throws ASCCLI.Error.notInstalled(searched:), .credentialSync(_:)
    // or .timedOut(command:seconds:)
}
```

- **Resolution order** (`ASCCLI.candidates`), first executable wins:
  1. `~/.blitz/bin/asc-real`
  2. `/opt/homebrew/bin/asc`
  3. `/usr/local/bin/asc`

  PATH is not searched, because the shim `~/.blitz/bin/asc` is often first on
  it. So when the pinned install fails (no network, checksum mismatch) and the
  user has a Homebrew `asc`, Blitz and the shim run that one, whatever its
  version (`ASCCLI.standardLocations`).
- **Environment:** the app's environment plus
  `ASC_CONFIG_PATH=~/.blitz/asc-agent/config.json`, `ASC_BYPASS_KEYCHAIN=1`
  and `DO_NOT_TRACK=1`/`ASC_TELEMETRY_DISABLED=1` (the CLI sends usage
  telemetry by default). `run` refreshes that config from
  `asc-credentials.json` first; if that write fails, `run` throws
  `credentialSync` and runs nothing, so `asc` never uses a stale key. With `ASC_BYPASS_KEYCHAIN` the CLI prefers the
  config file over key variables, but `ASC_BEARER_TOKEN*` wins over every key
  and `ASC_PROFILE`, `ASC_KEY_*`, `ASC_ISSUER_ID`, `ASC_PRIVATE_KEY*` and
  `ASC_STRICT_AUTH` can change or break the choice, so `run` removes those
  from the inherited environment (`ASCCLI.isCredentialOverride`). The shim
  sets `ASC_CONFIG_PATH`, `ASC_BYPASS_KEYCHAIN` and `DO_NOT_TRACK` only when
  they are unset and removes nothing: a user who sets them means it.
  `run` also removes `ASC_TIMEOUT*` and `ASC_UPLOAD_TIMEOUT*`, so the CLI keeps
  its built-in deadlines (see Upload timeouts).
- **Install wait:** `run` first calls
  `ASCCLIInstaller.shared.ensureInstalled(waitingAtMost: 120)`, so it waits
  for an install in progress, or starts one if launch's failed.
- **Run:** through `ProcessRunner.capture`. A non-zero exit is returned, not
  thrown. Past `timeout` the process gets SIGTERM and `run` throws `timedOut`.
- **Missing CLI:** `run` throws `notInstalled`; the shim prints
  `asc: the App Store Connect CLI is not installed. Looked in: ...` and exits
  127.

### Installer (`src/services/asc/ASCCLIInstaller.swift`)

The pin lives in `ASCCLIRelease.pinned`: version, and the GitHub release
asset URL and SHA-256 of the macOS arm64 binary. Currently 7.16.0. It is never "latest".

On every launch `installASCEnvironment` (`src/BlitzApp.swift`) starts
`ASCCLIInstaller.shared.ensureInstalled()` in a background task:

1. If `~/.blitz/bin/.asc-version` holds the pinned version and
   `~/.blitz/bin/asc-real` is executable, stop.
2. Download the asset for this Mac to `~/.blitz/bin/.asc-real.download-<uuid>`
   (same volume as the target), through a session that stops after 60 s idle or
   5 minutes in total (`downloadSession`), so a stalled server cannot hold up
   `run`'s install wait.
3. Check SHA-256 (CryptoKit), `chmod 755`, remove `com.apple.quarantine` if
   present (URLSession does not set it for this unsandboxed app, and the
   binary is a notarized Developer ID build that runs either way).
4. Run `<staging> --version`; the first word must be the pinned version.
5. `rename` it over `asc-real`, then write the marker.

Any failure deletes the staging file, keeps the old `asc-real`, and logs one
`[ASC-CLI]` line to the launch log. Staging files left by other runs are
deleted only when older than an hour (another Blitz may be downloading). Concurrent callers share one install.
Download, `--version` probe, root folder and release are injectable; tests in
`Tests/blitz_tests/ASCCLIInstallerTests.swift`. A live download into a
temporary folder, off by default:

```bash
BLITZ_ASC_CLI_LIVE=1 swift test --filter ascCLIInstallerLiveDownload
```

### Skills pin (`src/services/project/ASCSkillsCheckout.swift`)

Project skills from https://github.com/rorkai/app-store-connect-cli-skills come
from one commit, `ASCCLIRelease.pinnedSkillsCommit` (next to `pinned` in
`ASCCLIInstaller.swift`). `ASCSkillsCheckout` keeps one checkout per user at
`~/.blitz/asc-skills/<sha>/`: `git init` + `git fetch --depth 1 <repo> <sha>` +
checkout of `FETCH_HEAD` in a staging folder, checked (`.git` present,
`git rev-parse HEAD` = the pin), then renamed into place. A present checkout
means no network. git runs with every `GIT_*` variable removed,
`GIT_TERMINAL_PROMPT=0`, `GIT_CONFIG_NOSYSTEM=1` and `GIT_CONFIG_GLOBAL=/dev/null`
(no user `insteadOf`), and is killed after 120 s. A failed fetch is not retried
for 5 minutes (in memory). Callers use `withCheckout { dir in ... }`: it holds a
shared `flock` on `~/.blitz/asc-skills/.lock` while the closure copies, takes it
exclusive only to fetch, and touches `<sha>/.blitz-last-used`. The release and
dev apps can pin different commits, so a fetch deletes another `<sha>` folder
only when its marker (or, without one, the folder) is older than 14 days, and
staging folders older than an hour. On project open,
`ProjectAgentConfigService.ensureProjectSkills` copies its `skills/*` into the
project's `.claude/skills` and `.agents/skills`, then the bundled Blitz skills
(which win on a name clash). If the fetch fails, the project keeps its current
skills. Per-project `.claude/asc-skills` clones from older versions are removed
when their `.git/config` names only the rorkai remote.

### Moving the pin

Move the CLI and the skills pin together: the skills call the CLI.

1. Take the macOS arm64 binary (`asc_<version>_macOS_arm64`) and its SHA-256
   line from the release's checksums file on the
   [releases page](https://github.com/rorkai/App-Store-Connect-CLI/releases),
   and update `ASCCLIRelease.pinned`.
2. Set `ASCCLIRelease.pinnedSkillsCommit` to the skills repo's default-branch
   head (`git ls-remote https://github.com/rorkai/app-store-connect-cli-skills.git HEAD`,
   full 40-character SHA) and update the date in its comment.
3. Against the new binary, check:
   - it reads the config `ASCAuthBridge.writeConfig` writes (`key_id`,
     `issuer_id`, `private_key_path`, `default_key_name`, `keys`) with
     `ASC_CONFIG_PATH` and `ASC_BYPASS_KEYCHAIN=1`;
   - credential environment precedence still matches
     `ASCCLI.isCredentialOverride` (`internal/cli/shared/shared.go`,
     `resolveCredentialsForProfile`), and telemetry still honours
     `DO_NOT_TRACK`;
   - `asc builds upload --help` still has the flags
     `BuildPipelineService.buildsUploadCommandArguments` passes, and
     `--output json` still prints `uploadId`, `fileId`, `uploaded`
     (`BuildUploadResult` in `internal/asc/output_builds.go`);
   - the CLI's upload deadlines still match the `cli*Seconds` constants in
     `BuildPipelineService` (see Upload timeouts);
   - every `asc ...` command in `src/resources/rules/blitz-rules.md`,
     `src/resources/CLAUDE.md.template`, `src/resources/skills/`, `.claude/skills/`
     and the pinned skills checkout's `skills/` against `asc <command> --help`.

Users get the new release on their next launch.

### Upload timeouts

`asc builds upload` 7.16.0 has no flag for its deadlines; they are built in
(`internal/cli/builds/builds_commands.go`, `internal/asc/client_core.go`):
5 minutes for the file transfer and 5 for the commit (`DefaultUploadTimeout`),
then with `--wait` 30 minutes for build discovery and processing
(`buildWaitDefaultTimeout`). `ASC_TIMEOUT` would change the wait but also the
per-request HTTP timeout (30 s), so Blitz does not set it; `ASCCLI.run` removes
it and `ASC_UPLOAD_TIMEOUT` instead.

Blitz sizes everything above on those numbers:

- `BuildPipelineService` kills the CLI after 45 minutes with `--wait`
  (transfer + commit + wait + 5 minutes) and after 15 minutes 15 s without it
  (`--verify-timeout 15s`).
- The MCP helper waits 60 minutes for an `app_store_upload` reply
  (`BlitzMCPTimeouts`, approval alert + CLI + API calls); other tool calls get
  5 minutes.

`uploadTimeoutsOutlastTheCLIAndTheMCPHelperOutlastsTheUpload` checks the chain.

### PATH in agent sessions

`~/.blitz/bin` goes first on PATH, ahead of any other `asc`, in these cases:

- **Agent sessions and built-in terminal tabs for Blitz projects.** When the
  working directory is under `~/.blitz/projects` or `~/.blitz/mcps`
  (`ASCAuthBridge.shouldInjectEnvironment`), Blitz prepends it. In the
  built-in terminal it is set in the process environment
  (`environmentOverrides`); in a plain built-in shell tab your login startup
  files run afterwards and can reorder PATH again. In an external terminal it
  is a prefix on the agent command only
  (`cd '<project>' && PATH='~/.blitz/bin':"$PATH" claude`, from
  `agentCommandAssignments` and `TerminalLauncher.buildAgentCommand`), so the
  shell left after the agent exits keeps its PATH. PATH is the only variable
  Blitz adds to agent sessions; nothing secret is passed.
- **Every new zsh or bash shell, if "Enable ASC shell integration" is on**
  (Settings, off by default: `enableASCShellIntegration` in
  `src/services/SettingsService.swift`). Blitz appends a block that sources
  `~/.blitz/shell/init.sh`, which prepends `~/.blitz/bin` unless it is already
  on PATH, to `$ZDOTDIR/.zshrc` (`~/.zshrc` when the app's environment has no
  `ZDOTDIR`) for zsh, or for bash (Terminal and iTerm start login shells) to the
  first of `~/.bash_profile`, `~/.bash_login`, `~/.profile` that exists, else a
  new `~/.bash_profile`. Turning it off removes the block from all of those and
  from `~/.bashrc` and `~/.zshrc` (older versions). Parsing and editing are pure
  byte functions (`ShellRCBlocks` in `src/services/ShellIntegrationService.swift`):
  a marker counts only as a whole line; a block is a start line, the body Blitz
  writes (the only body any version wrote) and an end line. Any other marker
  (orphan, nested, unknown body) makes Blitz change nothing and report the file
  and line, asking the user to remove the stray markers by hand. Removal deletes
  whole lines plus the one empty line Blitz adds before its block; CRLF and
  non-UTF-8 bytes are kept. The file is written only when the block is missing;
  a symbolic link (dotfiles repo) is resolved with realpath (a loop or a link to
  nothing is an error) and its target written in place with its mode kept; a
  read-only file, an unwritable folder or an unreadable file is an error, checked
  before any backup. The launch-time sync logs a refusal to the launch log. Before
  each change Blitz copies the file beside it as
  `<name>.blitz-backup-<yyyyMMdd-HHmmss>` (UTC, the newest 3 kept;
  `src/utils/UserFileBackup.swift`), and writes nothing if that copy fails.
