#!/bin/bash
# Blitz setup script. Installs the tools Blitz uses for simulator taps, swipes
# and typing into ~/.blitz: Python 3 + fb-idb and the idb companion. Removes
# ~/.blitz/node-runtime, which older versions installed. Safe to run again:
# pieces already at the pinned version are left alone.
#
# Callers, always as the user (it refuses to run as root):
#   - install.sh, after installing or updating the app: from a terminal, or
#     for the in-app updater (which runs the install.sh inside the app);
#   - Contents/Resources/pkg-scripts/postinstall in the app, a shim that execs
#     this script for the install.sh of releases made before it moved here;
#   - people building from source, from a terminal.
#
# Usage: setup.sh [--help]
#   --no-launch is accepted and ignored (older install.sh versions pass it).
#
# Exit status: 0 when Python 3 + fb-idb and the idb companion are in place,
# 1 when one is not, ~/.blitz cannot be created, or it runs as root.
#
# Testing only: BLITZ_HOME sets the Blitz data folder (default ~/.blitz).
# The app itself always uses ~/.blitz. With BLITZ_HOME set, the script does
# not run `idb kill`, which would stop the real install's companions, and
# logs to $BLITZ_HOME/install.log.
#
# Output goes to the terminal (or, under the updater, to its log) and to
# ~/Library/Logs/Blitz/install.log.
#
# Downloads are pinned: Python by SHA-256 below, fb-idb and its dependencies
# by fb-idb-requirements.txt next to this script.

set -u  # Error on undefined variables (not -e: each step handles its own errors)

# System tools only (a Homebrew curl or GNU tar on the user's PATH is not
# used). Python is called by its path in the Blitz folder.
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export PATH

SCRIPT_DIR="$(cd "$(dirname "$0")" 2>/dev/null && pwd -P)"

for arg in "$@"; do
    case "$arg" in
        --no-launch) ;;
        -h|--help)
            sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *) echo "setup.sh: unknown argument $arg (see --help)" >&2; exit 2 ;;
    esac
done

if [ "$(id -u)" = "0" ]; then
    echo "setup.sh: run this as your own user, not as root; it installs into your ~/.blitz." >&2
    exit 1
fi

TARGET_HOME="${HOME:-}"
if [ -z "$TARGET_HOME" ] || [ ! -d "$TARGET_HOME" ]; then
    echo "ERROR: HOME is not set to an existing folder" >&2
    exit 1
fi

LOG="/dev/null"

# log: log file only. say: log file and stdout. warn: log file and stderr.
log() { echo "$*" >> "$LOG"; }
say() { echo "$*" >> "$LOG"; echo "$*"; }
warn() { echo "WARNING: $*" >> "$LOG"; echo "WARNING: $*" >&2; }

T_SETUP_START=$(date +%s)

# Opens the log in ~/Library/Logs/Blitz (or $BLITZ_HOME when testing), never
# through a symbolic link, owner-only. Falls back to no log.
open_log() {
    local dir
    if [ -n "${BLITZ_HOME:-}" ]; then
        dir="$BLITZ_HOME"
    else
        dir="$TARGET_HOME/Library/Logs/Blitz"
        if [ -L "$TARGET_HOME/Library" ] || [ -L "$TARGET_HOME/Library/Logs" ]; then return 1; fi
    fi
    [ -L "$dir" ] && return 1
    (umask 077; mkdir -p "$dir") 2>/dev/null || return 1
    [ -L "$dir" ] || [ -L "$dir/install.log" ] && return 1
    (umask 077; : >> "$dir/install.log") 2>/dev/null || return 1
    LOG="$dir/install.log"
}
open_log || LOG="/dev/null"
log ""
log "=== Blitz setup $(date) ==="

BLITZ_ROOT="${BLITZ_HOME:-$TARGET_HOME/.blitz}"
log "User: $(id -un) (UID $(id -u)), Blitz folder $BLITZ_ROOT, context ${BLITZ_UPDATE_CONTEXT:-terminal}"

fail() {
    log "FATAL: $1"
    echo "ERROR: $1" >&2
    log "=== Setup FAILED ==="
    exit 1
}

# HTTPS only, give up on a stalled transfer (under 1 KB/s for 30 s).
download() { # url file
    curl -fsSL --proto '=https' --proto-redir '=https' --retry 2 --connect-timeout 20 \
        --speed-limit 1024 --speed-time 30 "$1" -o "$2"
}

# Required pieces that failed, reported at the end.
FAILED=()

# ============================================================================
# Create user directories
# ============================================================================

mkdir -p "$BLITZ_ROOT/projects" 2>> "$LOG" \
    || fail "Could not create $BLITZ_ROOT/projects. Check $LOG for details."

# ============================================================================
# Leftovers from older versions
# ============================================================================

# Versions before 1.0.36 installed Node.js and @blitzdev/iphone-mcp into
# ~/.blitz/node-runtime. Nothing uses it any more.
if [ -e "$BLITZ_ROOT/node-runtime" ] || [ -L "$BLITZ_ROOT/node-runtime" ]; then
    if rm -rf "${BLITZ_ROOT:?}/node-runtime" 2>> "$LOG"; then
        say "Removed $BLITZ_ROOT/node-runtime (Node.js runtime from an older Blitz; no longer used)"
    else
        warn "Could not remove $BLITZ_ROOT/node-runtime; it is no longer used and can be deleted"
    fi
fi
rm -f "${BLITZ_ROOT:?}/node-bin-path" 2>/dev/null || true

# ============================================================================
# Python 3 + fb-idb and the idb companion
# ============================================================================

# Install or upgrade idb_companion in ~/.blitz/idb-companion.
# See docs/idb-companion.md. bin/idb_companion is the stable entry point that
# Blitz and `idb --companion-path` call; the marker file records which pinned
# build is installed, so a stale build is replaced and a current one is left
# alone. The new build is staged and
# verified next to the old one and swapped in only once complete; the old
# build is kept as ~/.blitz/idb-companion-<version>.bak.
install_idb_companion() {
    local blitz_root="$BLITZ_ROOT"
    local dir="$blitz_root/idb-companion"
    local marker_name=".blitz-idb-companion-version"
    # meta/idb v1.8.0 (arm64) finds SimulatorKit in Xcode 27's SharedFrameworks.
    local want="1.8.0"
    local url="https://github.com/meta/idb/releases/download/v1.8.0/idb-companion.macos-arm64.tar.gz"
    local sha="0c6712efea15926e163160bce2295c02a01dd26b2e488089536e2f18028c4c3a"

    local have=""
    if [ -f "$dir/$marker_name" ]; then
        have=$(head -n 1 "$dir/$marker_name" 2>/dev/null)
    elif [ -x "$dir/bin/idb_companion" ] && [ -d "$dir/Frameworks/FBControlCore.framework" ]; then
        # Installs made before the marker existed were always v1.1.8 (replaced by $want).
        have="1.1.8"
    fi
    if [ "$have" = "$want" ] && [ -x "$dir/bin/idb_companion" ]; then
        say "OK: idb companion $want already installed at $dir"
        return 0
    fi

    say "==> Installing idb companion $want (found: ${have:-none})..."
    local stage="$blitz_root/.idb-companion-staging"
    local tgz="$blitz_root/.idb-companion-download.tar.gz"
    rm -rf "${stage:?}" "${tgz:?}"
    mkdir -p "$stage" || return 1

    if ! download "$url" "$tgz" 2>> "$LOG"; then
        warn "Failed to download idb companion from $url; keeping existing install"
        rm -rf "${stage:?}" "${tgz:?}"
        return 1
    fi
    local actual
    actual=$(shasum -a 256 "$tgz" | awk '{print $1}')
    if [ "$actual" != "$sha" ]; then
        warn "idb companion checksum mismatch (got $actual, want $sha); keeping existing install"
        rm -rf "${stage:?}" "${tgz:?}"
        return 1
    fi
    if ! tar -xzf "$tgz" -C "$stage" 2>> "$LOG"; then
        warn "Failed to extract idb companion; keeping existing install"
        rm -rf "${stage:?}" "${tgz:?}"
        return 1
    fi
    rm -f "${tgz:?}"

    # The flat build resolves Resources/ and its bundles relative to its
    # own location, so bin/idb_companion execs it in place (same pid).
    mkdir -p "$stage/bin"
    cat > "$stage/bin/idb_companion" <<'WRAPPER'
#!/bin/bash
# Stable entry point installed by Blitz. See docs/idb-companion.md in the Blitz repo.
exec "$(cd "$(dirname "$0")/.." && pwd -P)/idb_companion" "$@"
WRAPPER
    chmod 755 "$stage/bin/idb_companion"
    if [ ! -x "$stage/idb_companion" ]; then
        warn "idb companion archive has no idb_companion binary; keeping existing install"
        rm -rf "${stage:?}"
        return 1
    fi
    if [ ! -x "$stage/bin/idb_companion" ]; then
        warn "idb companion archive has no bin/idb_companion; keeping existing install"
        rm -rf "${stage:?}"
        return 1
    fi
    printf '%s\n' "$want" > "$stage/$marker_name"

    # Companions started from the old build keep serving the old (broken)
    # binary until they exit, and idb reuses them through /tmp/idb/state.
    pkill -f "^$dir/" 2>/dev/null || true

    local backup=""
    if [ -e "$dir" ]; then
        backup="$blitz_root/idb-companion-${have:-unknown}.bak"
        rm -rf "${backup:?}"
        if ! mv "$dir" "$backup"; then
            warn "Could not move old idb companion aside; keeping it"
            rm -rf "${stage:?}"
            return 1
        fi
    fi
    if ! mv "$stage" "$dir"; then
        warn "Could not move new idb companion into place; restoring old one"
        if [ -n "$backup" ]; then mv "$backup" "$dir"; fi
        rm -rf "${stage:?}"
        return 1
    fi

    # Forget companions recorded in /tmp/idb/state (now dead or stale).
    # `idb kill` clears the state first, then raises on already-dead pids;
    # that error is harmless, so its output is discarded. Skipped for a test
    # BLITZ_HOME: the companions in that state file belong to the real install.
    if [ -z "${BLITZ_HOME:-}" ] && [ -x "$blitz_root/python/bin/idb" ]; then
        "$blitz_root/python/bin/idb" kill > /dev/null 2>&1 || true
    fi
    say "idb companion $want installed to $dir${backup:+ (previous build kept at $backup)}"
}

T_STEP=$(date +%s)
BLITZ_PYTHON_DIR="$BLITZ_ROOT/python"
IDB_CLI_PATH="$BLITZ_PYTHON_DIR/bin/idb"
# fb-idb client version verified against the companion builds above.
FB_IDB_VERSION="1.1.7"

# python-build-standalone CPython, pinned by SHA-256 (cross-checked against
# the release's SHA256SUMS).
PYTHON_RELEASE="20241206"
PYTHON_VERSION="3.12.8"
PYTHON_TRIPLE="aarch64-apple-darwin"
PYTHON_SHA256="e3c4aa607717b23903ca2650d5c3ee24f89b97543e2db2b0f463bddc7a9e92f3"
PYTHON_URL="https://github.com/astral-sh/python-build-standalone/releases/download/$PYTHON_RELEASE/cpython-$PYTHON_VERSION+$PYTHON_RELEASE-$PYTHON_TRIPLE-install_only.tar.gz"

# Every Python call is isolated (-I): no PYTHON* variables, no user site
# folder, and not the current folder first on sys.path (under `curl | bash`
# that is wherever the user's shell is).
python_works() {
    [ -x "$1/bin/python3" ] && "$1/bin/python3" -I -m pip --version > /dev/null 2>&1
}

# Installs Python into $BLITZ_PYTHON_DIR unless a working one is there (one
# whose pip runs: an interrupted extract by an older version can leave a
# python3 that does not). The download is checked, extracted next to the
# destination and moved into place.
install_python() {
    if python_works "$BLITZ_PYTHON_DIR"; then
        log "OK: Python 3 already installed at $BLITZ_PYTHON_DIR"
        return 0
    fi
    local stage="$BLITZ_ROOT/.python-staging"
    local tgz="$BLITZ_ROOT/.python-download.tar.gz"
    rm -rf "${stage:?}" "${tgz:?}"
    mkdir -p "$stage" || { warn "Could not create $stage"; return 1; }
    if ! download "$PYTHON_URL" "$tgz" 2>> "$LOG"; then
        warn "Failed to download Python 3 from $PYTHON_URL"
        rm -rf "${stage:?}" "${tgz:?}"
        return 1
    fi
    local actual
    actual=$(shasum -a 256 "$tgz" | awk '{print $1}')
    if [ "$actual" != "$PYTHON_SHA256" ]; then
        warn "Python 3 checksum mismatch (got $actual, want $PYTHON_SHA256)"
        rm -rf "${stage:?}" "${tgz:?}"
        return 1
    fi
    if ! tar -xzf "$tgz" -C "$stage" --strip-components=1 2>> "$LOG" || ! python_works "$stage"; then
        warn "Failed to unpack Python 3 from $PYTHON_URL"
        rm -rf "${stage:?}" "${tgz:?}"
        return 1
    fi
    rm -f "${tgz:?}"
    if [ -e "$BLITZ_PYTHON_DIR" ] || [ -L "$BLITZ_PYTHON_DIR" ]; then
        log "Removing the unusable Python at $BLITZ_PYTHON_DIR"
        rm -rf "${BLITZ_PYTHON_DIR:?}"
    fi
    if ! mv "$stage" "$BLITZ_PYTHON_DIR"; then
        warn "Could not move Python 3 into $BLITZ_PYTHON_DIR"
        rm -rf "${stage:?}"
        return 1
    fi
    say "Python 3 installed to $BLITZ_PYTHON_DIR ($("$BLITZ_PYTHON_DIR/bin/python3" -I --version 2>/dev/null))"
}

# Installs fb-idb and its dependencies from the hashed requirements file next
# to this script, every file checked against its hash.
install_fb_idb() {
    local reqs="$SCRIPT_DIR/fb-idb-requirements.txt"
    if [ ! -f "$reqs" ]; then
        warn "$reqs not found; cannot install fb-idb"
        return 1
    fi
    if ! grep -q "^fb-idb==$FB_IDB_VERSION " "$reqs"; then
        warn "$reqs does not pin fb-idb $FB_IDB_VERSION"
        return 1
    fi
    if "$BLITZ_PYTHON_DIR/bin/python3" -I -m pip install --disable-pip-version-check \
        --require-hashes --only-binary=:all: -r "$reqs" > /dev/null 2>> "$LOG"; then
        log "fb-idb $FB_IDB_VERSION installed via pip from $reqs"
    else
        warn "pip install of fb-idb $FB_IDB_VERSION (hashed requirements) failed"
        return 1
    fi
}

installed_fb_idb() {
    if [ -x "$BLITZ_PYTHON_DIR/bin/python3" ]; then
        "$BLITZ_PYTHON_DIR/bin/python3" -I -c 'import importlib.metadata as m; print(m.version("fb-idb"))' 2>/dev/null || true
    fi
}

INSTALLED_FB_IDB=$(installed_fb_idb)
if [ -x "$IDB_CLI_PATH" ] && [ "$INSTALLED_FB_IDB" = "$FB_IDB_VERSION" ]; then
    say "OK: fb-idb $FB_IDB_VERSION already installed at $IDB_CLI_PATH"
else
    say "==> Installing Python 3 + fb-idb $FB_IDB_VERSION (found: ${INSTALLED_FB_IDB:-none})..."

    # [1] Pre-built Python 3, then [2] the pinned fb-idb client
    if install_python; then
        install_fb_idb || true
    fi

    if [ -x "$IDB_CLI_PATH" ] && [ "$(installed_fb_idb)" = "$FB_IDB_VERSION" ]; then
        say "OK: fb-idb $FB_IDB_VERSION ready at $IDB_CLI_PATH"
    else
        FAILED+=("Python 3 + fb-idb $FB_IDB_VERSION")
    fi
fi

# Independent of whether the idb CLI was already present.
install_idb_companion || FAILED+=("idb companion")
log "TIMING: python + idb took $(( $(date +%s) - T_STEP ))s"
log "TIMING: setup total took $(( $(date +%s) - T_SETUP_START ))s"

if [ "${#FAILED[@]}" -gt 0 ]; then
    log "FATAL: could not install: ${FAILED[*]}"
    echo "ERROR: Blitz setup could not install: ${FAILED[*]}. Simulator taps, swipes and typing need these. Run the setup again later; details are in $LOG." >&2
    log "=== Setup FAILED ==="
    exit 1
fi
say "Blitz setup complete. Log: $LOG"
log "=== Setup completed ==="
exit 0
