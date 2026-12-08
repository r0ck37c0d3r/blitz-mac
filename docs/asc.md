# App Store Connect in Blitz

Blitz reaches App Store Connect in two ways:

- **The app itself** calls the App Store Connect API from Swift
  (`ASCAPIClient`). Nothing else is bundled or launched for this.
- **Build uploads and agents** use the `asc` command line tool
  ([App Store Connect CLI](https://github.com/rudrankriyam/App-Store-Connect-CLI)).
  Blitz does not ship it. Installing it is pending (see "The `asc` CLI").

## Credentials

The API key entered in Blitz (issuer ID, key ID, `.p8` contents) is stored in
`~/.blitz/asc-credentials.json` (`ASCCredentials`). `ASCAuthBridge` mirrors it
for the CLI into `~/.blitz/asc-agent/config.json` and
`~/.blitz/asc-agent/AuthKey_BlitzKey.p8`. All three are written with
`PrivateFile` (0600 files, 0700 folders).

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
- **Retries.** GET and HEAD only: on 429, 500, 502, 503, 504 and on
  connection errors (lost connection, offline, host not found or unreachable,
  TLS failure). At most 3 retries, waiting 1, 2, 4 s (capped at 30 s) or the
  `Retry-After` header (seconds or HTTP date, capped at 30 s). No retry when
  the wait would pass the timeout. POST, PATCH, PUT and DELETE are never
  retried except for the single 401 re-sign.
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
    // throws ASCCLI.Error.notInstalled(searched:) or .timedOut(command:seconds:)
}
```

- **Resolution order** (`ASCCLI.candidates`), first executable wins:
  1. `~/.blitz/bin/asc-real`
  2. `/opt/homebrew/bin/asc`
  3. `/usr/local/bin/asc`

  PATH is not searched, because the shim `~/.blitz/bin/asc` is often first on
  it.
- **Environment:** the app's environment plus
  `ASC_CONFIG_PATH=~/.blitz/asc-agent/config.json` and
  `ASC_BYPASS_KEYCHAIN=1`. `run` refreshes that config from
  `asc-credentials.json` first. The shim sets the same two variables only when
  they are unset.
- **Run:** through `ProcessRunner.capture`. A non-zero exit is returned, not
  thrown. Past `timeout` the process gets SIGTERM and `run` throws `timedOut`.
- **Missing CLI:** `run` throws `notInstalled`; the shim prints
  `asc: the App Store Connect CLI is not installed. Looked in: ...` and exits
  127.

An installer only has to place a working `asc` at `~/.blitz/bin/asc-real`
(executable). That installer is pending. It must check that the release it
pins reads the
`ASC_CONFIG_PATH` config format `ASCAuthBridge.writeConfig` writes (`key_id`,
`issuer_id`, `private_key_path`, `default_key_name`, `keys`) and that
`asc builds upload --output json` still prints the fields
`BuildPipelineService.parseBuildUploadCLIResult` reads (`uploadId`, `fileId`,
`uploaded`).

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
  `src/services/SettingsService.swift`). Blitz appends a block to the end of
  `~/.zshrc` or `~/.bashrc` that sources `~/.blitz/shell/init.sh`, which
  prepends `~/.blitz/bin` unless it is already on PATH (`install`,
  `writeInitScript` and `managedBlock` in
  `src/services/ShellIntegrationService.swift`).

The `asc` commands quoted in `src/resources/rules/blitz-rules.md`,
`src/resources/CLAUDE.md.template` and `src/resources/skills/` were written
against the old bundled fork (upstream release 1.0.1); check them against
`asc <command> --help` of the installed release.
