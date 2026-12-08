#!/bin/bash
# Installs Blitz (https://github.com/r0ck37c0d3r/blitz-mac) from the latest
# GitHub release of this fork:
#
#   curl -fsSL https://raw.githubusercontent.com/r0ck37c0d3r/blitz-mac/master/install.sh | bash
#
# Pass options after `bash -s --`:
#
#   curl -fsSL https://raw.githubusercontent.com/r0ck37c0d3r/blitz-mac/master/install.sh | bash -s -- --replace
#
# What it does: checks the Mac (macOS 14 or later, Apple silicon), resolves
# the latest release to its tag (or takes --version), downloads Blitz.app.zip
# and SHA256SUMS.txt from that tag, checks the checksum, bundle id, source
# repository, version (= tag) and code signature, installs the app to
# /Applications (or ~/Applications when /Applications is not writable), then
# runs the app's setup script (Contents/Resources/setup/setup.sh), which
# installs Blitz's simulator tools into ~/.blitz. It never uses sudo and
# never opens the app unless --open is given. One install at a time per
# folder: it holds <install dir>/.Blitz.app.lock while it runs.
#
# The in-app updater runs the copy of this script inside the app
# (Contents/Resources/install.sh) with --version v<new> --open, no terminal,
# a minimal environment with BLITZ_INSTALL_DIR set to the folder of the
# running app, BLITZ_APP_PID to its pid and BLITZ_UPDATE_CONTEXT=auto-update.
# Its output goes to ~/Library/Logs/Blitz/update.log.
#
# Environment:
#   BLITZ_INSTALL_DIR       folder to install Blitz.app into (default /Applications)
#   BLITZ_APP_PID           pid of the Blitz that started this update; treated as
#                           running from the destination even when it was launched
#                           through a symbolic link
#   BLITZ_UPDATE_CONTEXT    auto-update when run by the in-app updater
# Overrides for testing only:
#   BLITZ_RELEASE_BASE_URL  releases URL (default https://github.com/r0ck37c0d3r/blitz-mac/releases);
#                           <base>/latest must redirect to <base>/tag/<tag>; files are
#                           read from <base>/download/<tag>/<asset>. Allows http.
#   BLITZ_HOME              Blitz data folder (default ~/.blitz); passed to the setup script
#   BLITZ_SETUP_SCRIPT      setup script to run instead of the installed app's own

# System tools only: a Homebrew curl or GNU coreutils earlier on the user's
# PATH must not be used.
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export PATH

# State for cleanup(), which runs when the script exits, also on an interrupt
# or termination. Globals, because main's locals are gone when the EXIT trap
# runs after main returns. Each is set BEFORE the step it describes, and
# cleanup() decides what happened by looking at what exists, so a signal at
# any instant leaves a true message and, if possible, a working Blitz.app.
INSTALL_WORK=""      # download folder
INSTALL_LOCK=""      # <install dir>/.Blitz.app.lock, once this script holds it
INSTALL_STAGING=""   # new app being copied next to the destination
INSTALL_OLD=""       # where the previous app is (being) moved aside
INSTALL_DEST=""      # <install dir>/Blitz.app
INSTALL_MOVING=0     # 1 from just before the new app is moved into place
INSTALL_REOPEN=0     # 1 when this script quit Blitz and --open was given

# Puts the previous app back unless the new one is in place, removes the
# staging copy and downloads, releases the lock, and reopens Blitz after a
# failed update. Runs without -e: every step is attempted.
cleanup() {
    local status=$?
    set +e
    trap - EXIT INT TERM
    # The new app is in place once the move has started, the staging copy is
    # gone and the destination exists (mv within one folder is a rename).
    local swapped=0
    if [ "$INSTALL_MOVING" = 1 ] && [ -n "$INSTALL_STAGING" ] && [ ! -e "$INSTALL_STAGING" ] \
        && [ -e "$INSTALL_DEST" ]; then
        swapped=1
    fi
    if [ -n "$INSTALL_OLD" ] && [ -e "$INSTALL_OLD" ]; then
        if [ "$swapped" = 1 ]; then
            rm -rf "${INSTALL_OLD:?}" 2>/dev/null \
                || printf 'Warning: could not delete the previous app at %s; remove it yourself.\n' "$INSTALL_OLD" >&2
        elif [ ! -e "$INSTALL_DEST" ] && mv "$INSTALL_OLD" "$INSTALL_DEST"; then
            printf 'Restored the previous app at %s.\n' "$INSTALL_DEST" >&2
        else
            printf 'Warning: the previous app is at %s; move it back to %s yourself.\n' "$INSTALL_OLD" "$INSTALL_DEST" >&2
        fi
    fi
    if [ -n "$INSTALL_STAGING" ] && [ -e "$INSTALL_STAGING" ]; then
        rm -rf "${INSTALL_STAGING:?}" 2>/dev/null \
            || printf 'Warning: could not delete the unfinished copy at %s; remove it yourself.\n' "$INSTALL_STAGING" >&2
    fi
    if [ -n "$INSTALL_WORK" ]; then rm -rf "${INSTALL_WORK:?}" 2>/dev/null; fi
    if [ -n "$INSTALL_LOCK" ] && [ "$(cat "$INSTALL_LOCK/pid" 2>/dev/null)" = "$$" ]; then
        rm -rf "${INSTALL_LOCK:?}" 2>/dev/null
    fi
    if [ "$status" != 0 ] && [ "$INSTALL_REOPEN" = 1 ] && [ -d "$INSTALL_DEST" ]; then
        open "$INSTALL_DEST" 2>/dev/null
    fi
    exit "$status"
}

main() {
    set -euo pipefail
    trap cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    if [ "${BLITZ_UPDATE_CONTEXT:-}" = "auto-update" ]; then
        # Started by the app it replaces, which quits halfway through.
        trap '' HUP PIPE
    fi

    local REPO="r0ck37c0d3r/blitz-mac"
    local BUNDLE_ID="com.blitz.macos"
    local README_URL="https://github.com/$REPO#build-from-source"
    local INSTALL_URL="https://raw.githubusercontent.com/$REPO/master/install.sh"
    local BASE_URL="${BLITZ_RELEASE_BASE_URL:-https://github.com/$REPO/releases}"
    local BLITZ_DATA="${BLITZ_HOME:-$HOME/.blitz}"

    local opt_replace=0 opt_open=0 opt_skip_setup=0 opt_uninstall=0 opt_purge=0 opt_version=""

    # ---------------------------------------------------------------- output
    local BOLD="" RESET=""
    if [ -t 1 ]; then BOLD=$(printf '\033[1m'); RESET=$(printf '\033[0m'); fi
    step() { printf '%s==> %s%s\n' "$BOLD" "$1" "$RESET"; }
    info() { printf '    %s\n' "$1"; }
    warn() { printf 'Warning: %s\n' "$1" >&2; }
    die() { printf 'Error: %s\n' "$1" >&2; exit 1; }

    usage() {
        cat <<EOF
Install Blitz from the GitHub releases of $REPO.

Usage:
  curl -fsSL $INSTALL_URL | bash
  curl -fsSL $INSTALL_URL | bash -s -- [options]
  bash install.sh [options]

Options:
  --version vX.Y.Z  Install this release instead of the latest one.
  --replace         Replace an existing Blitz.app that is not a build of this fork.
  --open            Open Blitz when the install is done.
  --skip-setup      Do not run the setup script (Python + fb-idb, idb companion) after installing.
  --uninstall       Remove Blitz.app. Keeps your data in ~/.blitz.
  --purge           With --uninstall: also remove ~/.blitz, after showing what it holds and
                    asking for confirmation in the terminal.
  -h, --help        Show this help.
EOF
    }

    while [ $# -gt 0 ]; do
        case "$1" in
            --replace) opt_replace=1 ;;
            --open) opt_open=1 ;;
            --skip-setup) opt_skip_setup=1 ;;
            --uninstall) opt_uninstall=1 ;;
            --purge) opt_purge=1 ;;
            --version)
                [ $# -ge 2 ] || die "--version needs a value, for example --version v1.0.36"
                opt_version="$2"; shift ;;
            --version=*) opt_version="${1#--version=}" ;;
            -h|--help) usage; exit 0 ;;
            *) usage >&2; die "unknown option: $1" ;;
        esac
        shift
    done
    if [ "$opt_purge" = 1 ] && [ "$opt_uninstall" = 0 ]; then
        die "--purge only works together with --uninstall"
    fi
    if [ -n "$opt_version" ]; then
        case "$opt_version" in v*) ;; *) opt_version="v$opt_version" ;; esac
        grep -Eq '^v[0-9]+\.[0-9]+\.[0-9]+$' <<< "$opt_version" \
            || die "--version must look like v1.2.3, got $opt_version"
    fi

    # ------------------------------------------------------- helper functions
    plist_value() { /usr/libexec/PlistBuddy -c "Print :$2" "$1/Contents/Info.plist" 2>/dev/null || true; }

    # Prints one line describing who signed an app.
    signer_of() {
        local details team
        details=$(codesign -dv "$1" 2>&1 || true)
        team=$(printf '%s\n' "$details" | awk -F= '/^TeamIdentifier=/ {print $2}')
        if grep -q '^Signature=adhoc' <<< "$details"; then
            echo "ad-hoc signature, no team"
        elif [ -n "$team" ] && [ "$team" != "not set" ]; then
            echo "signed by Apple Developer team $team"
        else
            echo "unsigned or unreadable signature"
        fi
    }

    # A build of this fork carries BlitzSourceRepository in its Info.plist
    # (written by scripts/bundle.sh).
    is_fork_build() {
        [ "$(plist_value "$1" CFBundleIdentifier)" = "$BUNDLE_ID" ] \
            && [ "$(plist_value "$1" BlitzSourceRepository)" = "$REPO" ]
    }

    # Pids of processes running an executable inside the app at $1 (the path is
    # matched literally: regex characters in it are escaped), plus, for the
    # destination, BLITZ_APP_PID while it still runs a Blitz executable: the
    # updater's own app may have been launched through a symbolic link, which
    # the path match does not see.
    app_pids() {
        local pattern app_pid="${BLITZ_APP_PID:-}"
        pattern=$(printf '%s' "$1/Contents/MacOS/" | sed 's/[][\\.*^$+?(){}|]/\\&/g')
        pgrep -f "^$pattern" 2>/dev/null || true
        case "$app_pid" in ""|*[!0-9]*) return 0 ;; esac
        [ "$1" = "${INSTALL_DEST:-}" ] || return 0
        case "$(ps -o args= -p "$app_pid" 2>/dev/null)" in
            */Blitz.app/Contents/MacOS/*)
                pgrep -f "^$pattern" 2>/dev/null | grep -qx "$app_pid" || echo "$app_pid" ;;
        esac
    }
    app_running() { [ -n "$(app_pids "$1")" ]; }

    # Quits the Blitz running from $1, if any. Returns non-zero if it is still running.
    # Asks each process by pid, not by bundle id: another copy (for example a
    # build in .build) can share the bundle id.
    quit_app() {
        local app="$1" pid
        app_running "$app" || return 0
        step "Quitting Blitz (running from $app)"
        for pid in $(app_pids "$app"); do
            osascript -l JavaScript -e "ObjC.import('AppKit');
                var a = \$.NSRunningApplication.runningApplicationWithProcessIdentifier($pid);
                if (!a.isNil()) a.terminate;" > /dev/null 2>&1 || true
        done
        for _ in $(seq 1 30); do
            app_running "$app" || { info "Blitz quit."; return 0; }
            sleep 1
        done
        return 1
    }

    # curl options for every request: give up on a stalled transfer (under 1 KB/s
    # for 30 s) and use HTTPS only, also after redirects (http is allowed only
    # for the testing override of the release URL).
    local PROTO="=https"
    [ -n "${BLITZ_RELEASE_BASE_URL:-}" ] && PROTO="=http,https"
    curl_get() {
        curl -sS --proto "$PROTO" --proto-redir "$PROTO" --connect-timeout 20 \
            --speed-limit 1024 --speed-time 30 "$@"
    }

    # Downloads $1 to $2. Returns 0, or 4 for HTTP 404, or 1 for other errors
    # with the reason in FETCH_ERROR (curl's own message when curl failed).
    FETCH_ERROR=""
    fetch() {
        local code rc=0 errfile="$work/curl.err"
        code=$(curl_get -L --retry 2 -w '%{http_code}' -o "$2" "$1" 2> "$errfile") || rc=$?
        if [ "$rc" != 0 ]; then
            FETCH_ERROR=$(tail -n 1 "$errfile" 2>/dev/null)
            FETCH_ERROR="${FETCH_ERROR:-curl exit $rc}"
            return 1
        fi
        case "$code" in
            200) return 0 ;;
            404) return 4 ;;
            *) FETCH_ERROR="HTTP $code"; return 1 ;;
        esac
    }

    # Prints the tag that <base>/latest redirects to (<base>/tag/vX.Y.Z), without
    # following the redirect. Returns 4 when there is no published release
    # (404, or a redirect without a tag), 1 for other errors (FETCH_ERROR).
    resolve_latest_tag() {
        local out rc=0 errfile="$work/curl.err" code location tag
        out=$(curl_get --retry 2 -o /dev/null -w '%{http_code} %{redirect_url}' "$BASE_URL/latest" 2> "$errfile") || rc=$?
        if [ "$rc" != 0 ]; then
            FETCH_ERROR=$(tail -n 1 "$errfile" 2>/dev/null)
            FETCH_ERROR="${FETCH_ERROR:-curl exit $rc}"
            return 1
        fi
        code="${out%% *}"; location="${out#* }"
        case "$code" in
            301|302|303|307|308) ;;
            404) return 4 ;;
            *) FETCH_ERROR="HTTP $code from $BASE_URL/latest"; return 1 ;;
        esac
        case "$location" in
            "$BASE_URL"/tag/*) tag="${location#"$BASE_URL"/tag/}" ;;
            *) return 4 ;;
        esac
        grep -Eq '^v[0-9]+\.[0-9]+\.[0-9]+$' <<< "$tag" || { FETCH_ERROR="the latest release has tag '$tag', not vX.Y.Z"; return 1; }
        echo "$tag"
    }

    # Takes <install dir>/.Blitz.app.lock (mkdir is atomic) and records this
    # script's pid in it. A lock whose pid no longer runs, or older than one
    # hour, is stale and taken over; one held by a running install stops this one.
    take_lock() {
        local lock="$1" pid age attempt
        for attempt in 1 2 3; do
            if mkdir "$lock" 2>/dev/null; then
                INSTALL_LOCK="$lock"
                echo "$$" > "$lock/pid" || die "could not write $lock/pid."
                return 0
            fi
            [ -d "$lock" ] && [ ! -L "$lock" ] || die "$lock exists and is not a folder; remove it and run this again."
            pid=$(cat "$lock/pid" 2>/dev/null || true)
            age=$(( $(date +%s) - $(stat -f %m "$lock" 2>/dev/null || date +%s) ))
            case "$pid" in ""|*[!0-9]*) pid="" ;; esac
            if [ "$age" -lt 3600 ] && { [ -z "$pid" ] || ps -p "$pid" > /dev/null 2>&1; }; then
                die "another Blitz install${pid:+ (pid $pid)} is running in $(dirname "$lock"). Try again when it has finished."
            fi
            # Stale. Re-read just before removing, so a lock another install
            # took over in the meantime is left alone.
            [ "$(cat "$lock/pid" 2>/dev/null || true)" = "$pid" ] || continue
            info "Taking over a stale install lock${pid:+ (pid $pid)}."
            rm -rf "${lock:?}"
        done
        die "could not take the install lock $lock."
    }

    # ---------------------------------------------------------- uninstall
    if [ "$opt_uninstall" = 1 ]; then
        local found=0 dir app
        for dir in "${BLITZ_INSTALL_DIR:-/Applications}" "$HOME/Applications"; do
            app="$dir/Blitz.app"
            [ -d "$app" ] || continue
            found=1
            if ! is_fork_build "$app"; then
                warn "$app is not a build of $REPO; leaving it alone. Remove it yourself with: rm -rf \"$app\""
                continue
            fi
            quit_app "$app" || die "Blitz is still running from $app. Quit it and run this again."
            step "Removing $app"
            rm -rf "${app:?}"
        done
        [ "$found" = 1 ] || info "No Blitz.app found in ${BLITZ_INSTALL_DIR:-/Applications} or $HOME/Applications."
        if [ "$opt_purge" = 1 ]; then
            if [ ! -d "$BLITZ_DATA" ]; then
                info "$BLITZ_DATA does not exist."
            else
                step "$BLITZ_DATA holds:"
                (cd "$BLITZ_DATA" && du -sh -- * .[!.]* 2>/dev/null | sed 's/^/    /') || true
                info "This includes your App Store Connect credentials and, in projects/, the projects created in Blitz."
                local answer=""
                if { exec 3</dev/tty; } 2>/dev/null; then
                    printf 'Type "delete" to remove %s: ' "$BLITZ_DATA" > /dev/tty
                    read -r answer <&3 || true
                    exec 3<&-
                fi
                if [ "$answer" = "delete" ]; then
                    rm -rf "${BLITZ_DATA:?}"
                    info "Removed $BLITZ_DATA."
                else
                    info "Kept $BLITZ_DATA. To remove it yourself: rm -rf \"$BLITZ_DATA\""
                fi
            fi
        else
            info "Your data in $BLITZ_DATA is kept. Remove it too with --uninstall --purge."
        fi
        exit 0
    fi

    # ---------------------------------------------------------- checks
    step "Checking this Mac"
    [ "$(uname -s)" = "Darwin" ] || die "Blitz runs on macOS only."
    local macos major
    macos=$(sw_vers -productVersion)
    major="${macos%%.*}"
    [ "$major" -ge 14 ] 2>/dev/null || die "Blitz needs macOS 14 or later; this Mac has macOS $macos."

    # hw.optional.arm64 is 1 on Apple silicon, also in a Rosetta shell (where uname -m says x86_64).
    [ "$(sysctl -n hw.optional.arm64 2>/dev/null)" = "1" ] || die "Blitz needs a Mac with Apple silicon."
    local asset="Blitz.app.zip"
    info "macOS $macos, Apple silicon"

    local tool
    for tool in curl ditto shasum codesign osascript pgrep; do
        command -v "$tool" > /dev/null 2>&1 || die "$tool is required but was not found."
    done

    local devdir
    devdir=$(xcode-select -p 2>/dev/null || true)
    case "$devdir" in
        "") warn "Xcode was not found. Blitz installs, but simulators need Xcode 16 or later from the App Store." ;;
        */CommandLineTools*) warn "only the Command Line Tools are selected ($devdir). Simulators need full Xcode 16 or later; after installing it, run: sudo xcode-select -s /Applications/Xcode.app" ;;
        *) info "Xcode: $devdir" ;;
    esac

    # ---------------------------------------------------------- destination
    local install_dir="${BLITZ_INSTALL_DIR:-/Applications}"
    if [ ! -d "$install_dir" ] || [ ! -w "$install_dir" ]; then
        if [ -z "${BLITZ_INSTALL_DIR:-}" ]; then
            install_dir="$HOME/Applications"
            mkdir -p "$install_dir"
            info "/Applications is not writable for $(id -un); installing to $install_dir instead."
        else
            die "$install_dir is not a writable folder."
        fi
    fi
    local dest="$install_dir/Blitz.app"
    INSTALL_DEST="$dest"
    take_lock "$install_dir/.Blitz.app.lock"

    # Leftovers of an install that was killed between its two moves. Literal
    # names in the install folder only; skipped while their install still runs.
    # (The lock, .Blitz.app.lock, is handled by take_lock above.)
    local leftover leftover_pid
    for leftover in "$install_dir"/.Blitz.app.installing.* "$install_dir"/.Blitz.app.old.*; do
        [ -e "$leftover" ] || continue
        leftover_pid="${leftover##*.}"
        case "$leftover_pid" in ""|*[!0-9]*) continue ;; esac
        if [ "$leftover_pid" = "$$" ] || kill -0 "$leftover_pid" 2>/dev/null; then continue; fi
        case "$leftover" in
            */.Blitz.app.old.*)
                if [ ! -e "$dest" ] && is_fork_build "$leftover" && mv "$leftover" "$dest"; then
                    info "Restored $dest, which an interrupted install had moved aside."
                    continue
                fi ;;
        esac
        rm -rf "${leftover:?}" && info "Removed $leftover, left by an interrupted install."
    done

    local upgrade=0
    if [ -e "$dest" ]; then
        if is_fork_build "$dest"; then
            upgrade=1
            info "Found Blitz $(plist_value "$dest" CFBundleShortVersionString) from $REPO at $dest; upgrading it in place."
        elif [ "$opt_replace" = 1 ]; then
            info "Replacing $dest (not a build of $REPO; --replace given)."
        else
            local other_id other_version other_signer
            other_id=$(plist_value "$dest" CFBundleIdentifier)
            other_version=$(plist_value "$dest" CFBundleShortVersionString)
            other_signer=$(signer_of "$dest")
            {
                echo
                echo "Error: $dest is not a build of $REPO."
                echo "  Bundle id ${other_id:-unknown}, version ${other_version:-unknown}, $other_signer."
                if [ "$other_signer" = "ad-hoc signature, no team" ]; then
                    echo "  It may be a build from source made before builds were marked, or of another source."
                else
                    echo "  It is probably the original Blitz or another distribution."
                fi
                echo "Nothing has been changed. To install this fork:"
                echo "  1. Quit Blitz."
                echo "  2. Remove the existing app:  rm -rf \"$dest\""
                echo "  3. Run the installer again:  curl -fsSL $INSTALL_URL | bash"
                echo "Or let the installer replace it:"
                echo "  curl -fsSL $INSTALL_URL | bash -s -- --replace"
                echo "Your data in ~/.blitz is kept either way."
            } >&2
            exit 1
        fi
    fi

    # ---------------------------------------------------------- download
    local work
    work=$(mktemp -d "${TMPDIR:-/tmp}/blitz-install.XXXXXX")
    INSTALL_WORK="$work"

    # Both files come from one tag: two requests to latest/download could
    # straddle a new release and pair one release's zip with another's sums.
    local rc=0
    if [ -z "$opt_version" ]; then
        step "Finding the latest release"
        opt_version=$(resolve_latest_tag) || rc=$?
        if [ "$rc" = 4 ]; then
            die "$REPO has no published release with downloads yet. Build Blitz from source instead: $README_URL"
        elif [ "$rc" != 0 ]; then
            die "could not find the latest release ($FETCH_ERROR). Check your connection and try again."
        fi
        info "Latest release: $opt_version"
    fi
    local base="$BASE_URL/download/$opt_version" what="release $opt_version"

    step "Downloading $asset from $what"
    rc=0
    fetch "$base/SHA256SUMS.txt" "$work/SHA256SUMS.txt" || rc=$?
    if [ "$rc" = 4 ]; then
        die "$REPO has no published release $opt_version with downloads. Build Blitz from source instead: $README_URL"
    elif [ "$rc" != 0 ]; then
        die "could not download SHA256SUMS.txt from $base ($FETCH_ERROR). Check your connection and try again."
    fi
    rc=0
    fetch "$base/$asset" "$work/$asset" || rc=$?
    if [ "$rc" = 4 ]; then
        die "$what has no $asset. Build Blitz from source instead: $README_URL"
    elif [ "$rc" != 0 ]; then
        die "could not download $asset from $base ($FETCH_ERROR). Nothing was installed. Check your connection and try again."
    fi

    step "Checking the download"
    local want_sha got_sha
    want_sha=$(awk -v f="$asset" '{name=$2; sub(/^\*/, "", name)} name == f {print $1; exit}' "$work/SHA256SUMS.txt")
    [ -n "$want_sha" ] || die "SHA256SUMS.txt has no entry for $asset."
    got_sha=$(shasum -a 256 "$work/$asset" | awk '{print $1}')
    if [ "$got_sha" != "$want_sha" ]; then
        die "checksum mismatch for $asset (expected $want_sha, got $got_sha). Nothing was installed."
    fi
    info "SHA-256 $got_sha matches SHA256SUMS.txt"

    mkdir "$work/unpacked"
    ditto -x -k "$work/$asset" "$work/unpacked" || die "could not unpack $asset."
    local new_app="$work/unpacked/Blitz.app"
    [ -d "$new_app" ] || die "$asset does not contain Blitz.app."
    [ "$(plist_value "$new_app" CFBundleIdentifier)" = "$BUNDLE_ID" ] \
        || die "unexpected bundle id '$(plist_value "$new_app" CFBundleIdentifier)' in $asset."
    [ -x "$new_app/Contents/MacOS/Blitz" ] || die "the app in $asset has no executable."
    codesign --verify --deep --strict "$new_app" 2> "$work/codesign.err" \
        || die "the code signature of the downloaded app is invalid: $(cat "$work/codesign.err")"
    [ "$(plist_value "$new_app" BlitzSourceRepository)" = "$REPO" ] \
        || die "the app in $asset is not a build of $REPO (BlitzSourceRepository is '$(plist_value "$new_app" BlitzSourceRepository)')."
    local new_version
    new_version=$(plist_value "$new_app" CFBundleShortVersionString)
    if [ -n "$opt_version" ] && [ "v$new_version" != "$opt_version" ]; then
        die "the app in release $opt_version has version $new_version."
    fi
    info "Blitz $new_version, bundle id $BUNDLE_ID, $(signer_of "$new_app"), signature valid"

    # ---------------------------------------------------------- install
    step "Installing to $dest"
    # Copy first, so Blitz is quit only once the new app is ready next to it.
    local staging="$install_dir/.Blitz.app.installing.$$"
    local old="$install_dir/.Blitz.app.old.$$"
    INSTALL_STAGING="$staging"
    ditto "$new_app" "$staging" || die "could not copy Blitz.app into $install_dir. Nothing was changed."

    if app_running "$dest"; then
        [ "$opt_open" = 1 ] && INSTALL_REOPEN=1
        quit_app "$dest" || die "Blitz is still running from $dest and did not quit. Quit it and run this again. Nothing was changed."
    fi

    # On failure or interrupt from here on, cleanup() puts the previous app back
    # unless the new one is in place.
    if [ -e "$dest" ]; then
        INSTALL_OLD="$old"
        mv "$dest" "$old" || die "could not move the existing $dest aside."
    fi
    # Moving onto an existing folder would put the new app inside it.
    [ ! -e "$dest" ] || die "$dest appeared while installing; another program changed it."
    INSTALL_MOVING=1
    mv "$staging" "$dest" || die "could not move Blitz.app into place."
    INSTALL_STAGING=""
    if [ -n "$INSTALL_OLD" ]; then
        rm -rf "${old:?}" 2>/dev/null || warn "could not delete the previous app at $old; remove it yourself."
        INSTALL_OLD=""
    fi

    # curl does not set com.apple.quarantine, so Gatekeeper does not check
    # this ad-hoc signed app. Remove the flag if something else added it.
    if grep -q 'com.apple.quarantine' <<< "$(xattr -r "$dest" 2>/dev/null)"; then
        xattr -dr com.apple.quarantine "$dest"
        info "Removed the com.apple.quarantine flag from $dest."
    fi
    if [ "$upgrade" = 1 ]; then
        info "Upgraded to Blitz $new_version."
    else
        info "Installed Blitz $new_version."
    fi

    # ---------------------------------------------------------- setup
    local setup_ok=1
    # Releases made before the setup script moved (installed with --version) have
    # it at Contents/Resources/pkg-scripts/postinstall, which needs --no-launch
    # so that it does not quit Blitz and open /Applications/Blitz.app.
    local setup_rel="Contents/Resources/setup/setup.sh" setup_args=""
    if [ ! -f "$dest/$setup_rel" ]; then
        setup_rel="Contents/Resources/pkg-scripts/postinstall"; setup_args="--no-launch"
    fi
    local setup="${BLITZ_SETUP_SCRIPT:-$dest/$setup_rel}"
    local setup_cmd="bash \"$dest/$setup_rel\"${setup_args:+ $setup_args}"
    if [ "$opt_skip_setup" = 1 ]; then
        setup_ok=2
    else
        step "Setting up simulator tools in $BLITZ_DATA (Python + fb-idb, idb companion)"
        info "This downloads about 60 MB the first time and can take a few minutes."
        if ! bash "$setup" $setup_args < /dev/null; then
            setup_ok=0
        fi
    fi

    # ---------------------------------------------------------- summary
    echo
    step "Done"
    info "Blitz $new_version: $dest"
    case "$setup_ok" in
        1) info "Simulator tools: $BLITZ_DATA" ;;
        2) info "Setup skipped. Run it later with: $setup_cmd" ;;
        0)
            warn "Blitz $new_version is installed, but the simulator tools setup did not finish (see the setup errors above). Simulator taps, swipes and typing need it."
            info "Details: ${BLITZ_HOME:-$HOME/Library/Logs/Blitz}/install.log. Run it again with: $setup_cmd" ;;
    esac
    echo
    if [ "$dest" = "/Applications/Blitz.app" ]; then
        info "Open it:      open -a Blitz"
    else
        info "Open it:      open \"$dest\""
    fi
    info "First launch: the app is ad-hoc signed and not notarized. Installed this way it opens"
    info "              without a Gatekeeper prompt. macOS asks for Screen Recording permission,"
    info "              which Blitz needs to show the simulator; updates may ask again."
    info "Uninstall:    curl -fsSL $INSTALL_URL | bash -s -- --uninstall"
    if [ "$opt_open" = 1 ]; then
        INSTALL_REOPEN=0
        open "$dest"
    fi
    if [ "$setup_ok" = 0 ]; then
        exit 1
    fi
}

main "$@"
