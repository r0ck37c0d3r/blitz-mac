#!/bin/bash
# Build and launch Blitz from this checkout. See usage() below.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd -P)"

usage() {
    cat <<'EOF'
Usage: ./run.sh [debug|release|stop]
  debug    (default) build .build/Blitz Dev.app, quit the running copy, open the new one
  release  same with .build/Blitz.app
  stop     quit the .build debug and release apps if running
Never touches /Applications/Blitz.app.
EOF
}

app_path() {
    if [ "$1" = "debug" ]; then echo "$ROOT/.build/Blitz Dev.app"; else echo "$ROOT/.build/Blitz.app"; fi
}

# "pid path" for every running process; comm is the full executable path on macOS.
procs() { ps -axww -o pid= -o comm= | sed 's/^ *//'; }

# Pids running the given executable. Matching by path, not bundle id, because
# .build/Blitz.app shares com.blitz.macos with /Applications/Blitz.app.
pids_for_exe() { procs | awk -v exe="$1" '{ pid = $1; sub(/^[0-9]+ /, "") } $0 == exe { print pid }'; }

# Quit the app at the given bundle path, if running. Returns 1 if it is still running after ~10 s.
quit_app() {
    local exe="$1/Contents/MacOS/Blitz" pid pids i
    pids="$(pids_for_exe "$exe")"
    [ -n "$pids" ] || return 0
    for pid in $pids; do
        echo "Quitting $1 (pid $pid)..."
        # Sends the standard Quit Apple event to this pid only; falls back to SIGTERM
        # for a process LaunchServices does not know (e.g. the binary started directly).
        if ! osascript -l JavaScript -e "ObjC.import('AppKit');
            var a = \$.NSRunningApplication.runningApplicationWithProcessIdentifier($pid);
            if (a.isNil() || !a.terminate) throw 'no app';" >/dev/null 2>&1; then
            kill -TERM "$pid" 2>/dev/null || true
        fi
    done
    for i in $(seq 20); do
        [ -n "$(pids_for_exe "$exe")" ] || return 0
        sleep 0.5
    done
    echo "error: $1 did not quit within 10 s (pid $(pids_for_exe "$exe" | paste -sd ' ' -)); quit it and run again." >&2
    return 1
}

warn_other_blitz() {
    local exe="$1/Contents/MacOS/Blitz" others
    others="$(procs | awk -v exe="$exe" '{ pid = $1; sub(/^[0-9]+ /, "") }
        /\/Blitz( Dev)?\.app\/Contents\/MacOS\/Blitz$/ && $0 != exe { printf "%s (pid %s); ", $0, pid }')"
    if [ -n "$others" ]; then
        echo "warning: another Blitz is running: ${others%; }. The app launched last takes the MCP socket." >&2
    fi
}

run() {
    local config="$1" app
    app="$(app_path "$config")"
    cd "$ROOT"
    # Compile first, with the same commands bundle.sh runs: a build error stops
    # here and the running app keeps running. bundle.sh deletes and rewrites the
    # bundle, so it runs only after the app quit; its own swift build is then a no-op.
    swift build -c "$config" --product Blitz
    swift build -c "$config" --product blitz-macos-mcp
    quit_app "$app"
    bash scripts/bundle.sh "$config"
    warn_other_blitz "$app"
    # -n: without it, open may just activate another running app with the same
    # bundle id (an installed /Applications/Blitz.app) instead of launching this bundle.
    open -n "$app"
}

[ $# -le 1 ] || { usage >&2; exit 2; }

case "${1:-debug}" in
    debug|release) run "${1:-debug}" ;;
    stop)
        rc=0
        quit_app "$(app_path debug)" || rc=1
        quit_app "$(app_path release)" || rc=1
        exit "$rc" ;;
    -h|--help) usage ;;
    *) usage >&2; exit 2 ;;
esac
