# Launch And Install Performance Notes

Measured on April 11, 2026 from the local `blitz-macos` workspace.

Method:
- Warm-path timings used the current local `~/.blitz` installs.
- Cold-path timings downloaded the same artifacts used by the installer into `/tmp` and timed the real commands.
- Auto-update timings refer to the `.app.zip` path.

## Findings

### Legacy preinstall gating

- `preinstall` wall time in the measured environment: `23.48s`
- Almost all of that time came from the simulator runtime branch in `scripts/pkg-scripts/preinstall`:
  - `TIMING: simulator check took 23s`
- Fast-path command timings were negligible:
  - `xcode-select -p && xcodebuild -version`: `0.04s`
  - `xcrun clang` license probe: `0.01s`
  - `xcrun simctl list runtimes`: `0.08s`
  - `df -k /`: `0.00s`

Interpretation:
- Removing installer-time Xcode/simulator gating buys about `23.5s` in a broken or slow simulator-runtime environment.
- On a healthy machine where the runtime already exists, the steady-state savings are only about `0.1s` to `0.2s`.
- The stale disk-space threshold does not save runtime; it only changes whether install is blocked.

### Remaining postinstall and launch-time costs

Measured before the Node runtime and `iphone-mcp` were removed (both are gone now):

- Node runtime bootstrap in `postinstall`: warm `0.07s`, cold `44.33s` (removed).
- Launch-time `updateIphoneMCP()` npm refresh: warm `3.24s`, cold `38.64s` (removed).
- Python + `idb` bootstrap in `postinstall`: warm `0.69s`, cold `43.57s`. Auto-update skips it and only refreshes the idb companion.

## Decisions Applied

- `.app.zip` auto-updates no longer run `preinstall`.
- `iphone-mcp` is gone: the `device_*` tools on `blitz-macos` replaced it, so nothing installs, updates or launches it.
