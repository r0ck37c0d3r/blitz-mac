# idb and idb_companion

Simulator taps, swipes, text and key input go through Facebook/Meta's idb: the
Python client `fb-idb` talks gRPC to the native `idb_companion`, which injects
HID events through Xcode's private SimulatorKit framework.

## What is installed

`scripts/pkg-scripts/postinstall` installs both (function `install_idb_companion`
plus the Python + fb-idb step):

| Piece | Path | Version |
| --- | --- | --- |
| Python 3.12 | `~/.blitz/python` | python-build-standalone 20241206 |
| fb-idb client | `~/.blitz/python/bin/idb` | `FB_IDB_VERSION`, pinned to 1.1.7 |
| idb_companion, Apple silicon | `~/.blitz/idb-companion` | meta/idb v1.8.0 (`idb-companion.macos-arm64.tar.gz`) |
| idb_companion, Intel | `~/.blitz/idb-companion` | facebook/idb v1.1.8 (`idb-companion.universal.tar.gz`) |

`~/.blitz/idb-companion/.blitz-idb-companion-version` records the installed
build (`1.8.0` or `1.1.8`). An install without the marker that has
`Frameworks/FBControlCore.framework` counts as `1.1.8`.

## Why v1.8.0 on Apple silicon

Xcode 27 moved SimulatorKit from `Contents/Developer/Library/PrivateFrameworks`
to `Contents/SharedFrameworks`. The v1.1.8 companion from 2022 only looks in
the old place, so every HID call fails with "SimulatorKit is required for HID
interactions"; `ui describe-all` and screenshots still work. meta/idb v1.8.0
looks in both places. It ships for arm64 only, so Intel Macs keep v1.1.8, and
HID input does not work there with Xcode 27.

The fb-idb 1.1.7 client works with the v1.8.0 companion: tap, swipe,
`ui text`, `ui button`, `ui describe-all` and `idb shell --no-prompt` were
verified on Xcode 27.2 / iOS 26.5. PyPI's newest fb-idb is 1.7.7 and the v1.8.0
release ships its own client wheel; neither has been tested with Blitz.

## Stable entry point

`~/.blitz/idb-companion/bin/idb_companion` is the path every caller uses:

- the Blitz app: `src/services/simulator/IDBClient.swift`, path from
  `BlitzPaths.idbCompanionPath`
- `@blitzdev/iphone-mcp` (`dist/idb/idb-client.js`, installed under
  `~/.blitz/node-runtime`): tries `~/.blitz-iphone-mcp/idb-companion/...`, then
  this path
- scripts that run `~/.blitz/python/bin/idb --companion-path <this path> ...`

v1.1.8 ships the binary at that path, next to `Frameworks/`. v1.8.0 has a
flat layout (`idb_companion`, `Resources/`, `*.bundle` at the top level) and
finds them relative to its own location. For v1.8.0, `bin/idb_companion` is a
3-line bash script that `exec`s `../idb_companion`. The pid stays the same, so
idb's process tracking is unaffected.

## Install and upgrade behaviour

- The marker decides whether to download. A current build is left alone; a
  stale one is replaced, including during app auto-update
  (`BLITZ_UPDATE_CONTEXT=auto-update`). Auto-update otherwise skips the Python
  and fb-idb bootstrap.
- The download is checked against a pinned sha256 and extracted into
  `~/.blitz/.idb-companion-staging`. It replaces the old install only once
  complete. A failed download or bad checksum leaves the old build in place.
- The old build is kept as `~/.blitz/idb-companion-<version>.bak`.
- Companions running from the old build are killed and `idb kill` clears
  `/tmp/idb/state`. Otherwise idb would keep reusing the old process.

## Upgrading the pin

In `install_idb_companion` (postinstall), change `want`, `url` and `sha` for
the architecture. Use the release asset and its published `.sha256` from
https://github.com/meta/idb/releases, and set `strip` to match the tarball's
top-level folder. Check that the release still ships `idb_companion` at the
tarball root (`layout=flat`). Change `FB_IDB_VERSION` only after testing that
client with the companion. Then run the tap test below.

## Checking and resetting

```bash
U=<simulator udid>
~/.blitz/python/bin/idb --companion-path ~/.blitz/idb-companion/bin/idb_companion ui tap 100 100 --udid "$U"; echo "exit=$?"
```

Exit 0 and a change on screen means HID works. If idb reports "Connection
refused" or keeps using a dead companion:

```bash
pkill -f idb_companion
rm -f /tmp/idb/state /tmp/idb/<udid>_companion.sock
```

## Known issue: @blitzdev/iphone-mcp reports failed gestures as success

That package is not in this repo. It writes commands to a persistent
`idb shell --no-prompt` and never reads the answer. A failed tap still
returns "Tapped at (x, y)". `idb shell` answers each command with
`SUCCESS=1`, or with `SUCCESS=0` after the error text on stderr. Argument
errors and unexpected exceptions end the shell. The package should wait for
that line, as Blitz's own `IDBShellSession` does.
