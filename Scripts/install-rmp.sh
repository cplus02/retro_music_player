#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Portable macOS installer: symlink the app-bundled `rmp` CLI into a user
# bin directory and copy the agent Skill next to it. No sudo, no system
# paths, no shell-rc edits, and the installed target is never executed.
# Both destinations are fully preflighted before anything is written.
#
# Usage:
#   /bin/sh install.sh [--app APP] [--bin-dir DIR] [--skill-dir DIR]
#                      [--dry-run] [--force]
#
# Defaults: --bin-dir ~/.local/bin, --skill-dir ~/.agents/skills.
# --app defaults to a compatible Retro Music Player.app in
# /Applications, then ~/Applications.
set -eu
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export PATH

APP_ARG=""
BIN_DIR=""
SKILL_DIR=""
DRY_RUN=0
FORCE=0

usage() {
    cat <<'EOF'
Usage: /bin/sh install.sh [--app APP] [--bin-dir DIR] [--skill-dir DIR]
                           [--dry-run] [--force]

Install a user symlink to the app-bundled rmp CLI and copy the
retro-music-player agent Skill. No sudo, no shell-rc edits, and the
installed target is never executed.

  --app APP        Absolute path to Retro Music Player.app (its
                   Contents/MacOS/rmp is symlinked). Default: first
                   compatible app in /Applications, then
                   ~/Applications. Ephemeral mounted (/Volumes/...)
                   and AppTranslocation paths are refused.
  --bin-dir DIR    Absolute directory for the rmp symlink.
                   Default: ~/.local/bin
  --skill-dir DIR  Absolute skills parent directory; the Skill is
                   installed to DIR/retro-music-player/SKILL.md.
                   Default: ~/.agents/skills
  --dry-run        Preflight only; print intended paths, write nothing.
  --force          Replace a differing rmp *symlink* and overwrite an
                   existing regular SKILL.md. Never replaces a regular
                   file at the rmp path, and never follows or replaces
                   a symlinked Skill destination.
  -h, --help       Show this help.

Re-running with identical destinations succeeds without changes.
On success, stdout prints the installed rmp and SKILL.md paths.
Errors are printed to stderr with a non-zero exit status.
EOF
}

die() {
    printf 'error: %s\n' "$*" >&2
    exit 1
}

usage_die() {
    printf 'error: %s\n' "$*" >&2
    usage >&2
    exit 2
}

# --- argument parsing ---------------------------------------------------

while [ $# -gt 0 ]; do
    case "$1" in
        --app)
            [ $# -ge 2 ] || usage_die "--app requires a value"
            APP_ARG="$2"; shift 2 ;;
        --app=*)
            APP_ARG="${1#--app=}"; shift ;;
        --bin-dir)
            [ $# -ge 2 ] || usage_die "--bin-dir requires a value"
            BIN_DIR="$2"; shift 2 ;;
        --bin-dir=*)
            BIN_DIR="${1#--bin-dir=}"; shift ;;
        --skill-dir)
            [ $# -ge 2 ] || usage_die "--skill-dir requires a value"
            SKILL_DIR="$2"; shift 2 ;;
        --skill-dir=*)
            SKILL_DIR="${1#--skill-dir=}"; shift ;;
        --dry-run)
            DRY_RUN=1; shift ;;
        --force)
            FORCE=1; shift ;;
        -h|--help)
            usage; exit 0 ;;
        *)
            usage_die "unknown argument: $1" ;;
    esac
done

[ -n "$BIN_DIR" ] || {
    [ -n "${HOME:-}" ] || die "--bin-dir is required (HOME is unset)"
    BIN_DIR="$HOME/.local/bin"
}
[ -n "$SKILL_DIR" ] || {
    [ -n "${HOME:-}" ] || die "--skill-dir is required (HOME is unset)"
    SKILL_DIR="$HOME/.agents/skills"
}

# --- helpers ------------------------------------------------------------

expand_tilde() {
    case "$1" in
        '~')
            [ -n "${HOME:-}" ] || die "cannot expand '~' (HOME is unset)"
            printf '%s' "$HOME" ;;
        '~/'*)
            [ -n "${HOME:-}" ] || die "cannot expand '$1' (HOME is unset)"
            printf '%s%s' "$HOME" "${1#\~}" ;;
        *)
            printf '%s' "$1" ;;
    esac
}

require_absolute() {
    # $1 = label, $2 = path
    case "$2" in
        /*) ;;
        *) die "$1 must be an absolute path: $2 (try an absolute path such as \"/Applications/Retro Music Player.app\" for --app)" ;;
    esac
}

strip_trailing_slashes() {
    _p="$1"
    while [ "$_p" != "/" ]; do
        case "$_p" in
            */) _p="${_p%/}" ;;
            *) break ;;
        esac
    done
    printf '%s' "$_p"
}

phys_dir() {
    # Physical absolute path of an existing directory, or failure.
    (CDPATH= cd -- "$1" 2>/dev/null && pwd -P)
}

is_ephemeral() {
    # $1 = path. Mounted-image (/Volumes/...) and Gatekeeper
    # AppTranslocation copies must never be symlinked to: they vanish
    # on unmount / reboot, leaving a dangling or wrong target.
    case "$1" in
        /Volumes/*) return 0 ;;
    esac
    case "/$1/" in
        */AppTranslocation/*) return 0 ;;
    esac
    return 1
}

APP_PHYS=""
RMP_SRC=""
APP_ERROR=""

validate_app() {
    # $1 = absolute app path. Sets APP_PHYS/RMP_SRC or APP_ERROR.
    APP_PHYS=""; RMP_SRC=""; APP_ERROR=""
    APP_LITERAL="$(strip_trailing_slashes "$1")"
    if is_ephemeral "$APP_LITERAL"; then
        APP_ERROR="refusing ephemeral/translocated app path: $1 — install the app in /Applications or ~/Applications and retry"
        return 1
    fi
    if [ ! -d "$APP_LITERAL" ]; then
        APP_ERROR="app not found or not a directory: $1"
        return 1
    fi
    _phys="$(phys_dir "$APP_LITERAL")" || {
        APP_ERROR="cannot resolve app path: $1"
        return 1
    }
    if is_ephemeral "$_phys"; then
        APP_ERROR="refusing ephemeral/translocated app path: $1 — install the app in /Applications or ~/Applications and retry"
        return 1
    fi
    case "${_phys##*/}" in
        *.app) ;;
        *)
            APP_ERROR="not an app bundle (name must end in .app): $_phys"
            return 1 ;;
    esac
    _rmp="$_phys/Contents/MacOS/rmp"
    if [ -L "$_rmp" ]; then
        APP_ERROR="rmp inside the app is a symlink, refusing it: $_rmp"
        return 1
    fi
    if [ ! -f "$_rmp" ]; then
        APP_ERROR="app contains no rmp CLI at $_rmp — is this a Retro Music Player.app built with the bundled CLI?"
        return 1
    fi
    if [ ! -x "$_rmp" ]; then
        APP_ERROR="rmp inside the app is not executable: $_rmp"
        return 1
    fi
    _plist="$_phys/Contents/Info.plist"
    _bid="$(/usr/bin/plutil -extract CFBundleIdentifier raw "$_plist" 2>/dev/null || true)"
    if [ "$_bid" != "org.midiplayer.app" ] || [ ! -x "$_phys/Contents/MacOS/MIDIPlayer" ]; then
        APP_ERROR="not a compatible Retro Music Player installation: $_phys"
        return 1
    fi
    APP_PHYS="$_phys"
    RMP_SRC="$_rmp"
    return 0
}

check_destination_dir() {
    # $1 = label, $2 = dir that will be created or used.
    # Rejects a symlinked/non-directory/unwritable final component and
    # a non-directory or unwritable nearest existing ancestor.
    _label="$1"; _dir="$2"
    if [ -L "$_dir" ]; then
        die "$_label is a symlink, refusing it: $_dir — remove the symlink or choose another directory"
    fi
    if [ -e "$_dir" ]; then
        [ -d "$_dir" ] || die "$_label exists and is not a directory: $_dir"
        [ -w "$_dir" ] || die "$_label is not writable: $_dir — choose a writable directory (no sudo is used)"
        return 0
    fi
    _p="$_dir"
    while [ ! -e "$_p" ] && [ ! -L "$_p" ]; do
        [ "$_p" = "/" ] && break
        _p="$(dirname -- "$_p")"
    done
    if [ -L "$_p" ] && [ ! -d "$_p" ]; then
        die "$_label parent is a dangling symlink, refusing it: $_p"
    fi
    [ -d "$_p" ] || die "$_label parent exists and is not a directory: $_p — choose another directory"
    [ -w "$_p" ] || die "$_label cannot be created under unwritable directory: $_p — choose a writable directory (no sudo is used)"
}

# --- resolve and validate all inputs ------------------------------------

BIN_DIR="$(strip_trailing_slashes "$(expand_tilde "$BIN_DIR")")"
SKILL_DIR="$(strip_trailing_slashes "$(expand_tilde "$SKILL_DIR")")"
require_absolute "--bin-dir" "$BIN_DIR"
require_absolute "--skill-dir" "$SKILL_DIR"

if [ -n "$APP_ARG" ]; then
    APP_ARG="$(expand_tilde "$APP_ARG")"
    require_absolute "--app" "$APP_ARG"
    validate_app "$APP_ARG" || die "$APP_ERROR"
else
    _found=0
    for _candidate in "/Applications/Retro Music Player.app" \
                      "${HOME:-}/Applications/Retro Music Player.app"; do
        if [ -d "$_candidate" ] && validate_app "$_candidate"; then
            _found=1
            break
        fi
    done
    [ "$_found" = 1 ] || die "no compatible Retro Music Player.app found in /Applications or ~/Applications — install the app there or pass --app <absolute path to the app>"
fi

# Skill source: neighboring retro-music-player/ when this script is
# copied standalone (ZIP root or the app's RMPInstaller resources),
# else ../Skills/retro-music-player/ when run from the repo's Scripts/.
_script_dir_raw="$(dirname -- "$0")"
SCRIPT_DIR="$(phys_dir "$_script_dir_raw")" || SCRIPT_DIR="$_script_dir_raw"
SKILL_SRC=""
for _candidate in \
    "$SCRIPT_DIR/retro-music-player/SKILL.md" \
    "$SCRIPT_DIR/../Skills/retro-music-player/SKILL.md"; do
    if [ -f "$_candidate" ]; then
        SKILL_SRC="$_candidate"
        break
    fi
done
[ -n "$SKILL_SRC" ] || die "Skill source not found: expected retro-music-player/SKILL.md next to this script or ../Skills/retro-music-player/SKILL.md (looked in $SCRIPT_DIR)"
# Normalize through its real directory so later copies are unambiguous.
_skill_src_dir="$(phys_dir "$(dirname -- "$SKILL_SRC")")" || die "cannot resolve Skill source directory: $(dirname -- "$SKILL_SRC")"
SKILL_SRC="$_skill_src_dir/$(basename -- "$SKILL_SRC")"

LINK="$BIN_DIR/rmp"
SKILL_DEST_DIR="$SKILL_DIR/retro-music-player"
SKILL_DEST="$SKILL_DEST_DIR/SKILL.md"

# --- preflight: every check below runs before any write ---------------

check_destination_dir "--bin-dir" "$BIN_DIR"
check_destination_dir "--skill-dir" "$SKILL_DIR"

CLI_ACTION="create"
if [ -L "$LINK" ]; then
    _target="$(readlink "$LINK" || true)"
    _identical=0
    if [ "$_target" = "$RMP_SRC" ]; then
        _identical=1
    else
        case "$_target" in
            /*) _abs="$_target" ;;
            *)  _abs="$BIN_DIR/$_target" ;;
        esac
        _abs_dir="$(phys_dir "$(dirname -- "$_abs")" || true)"
        if [ -n "$_abs_dir" ] && [ "$_abs_dir/$(basename -- "$_abs")" = "$RMP_SRC" ]; then
            _identical=1
        fi
    fi
    if [ "$_identical" = 1 ]; then
        CLI_ACTION="ok"
    elif [ "$FORCE" = 1 ]; then
        CLI_ACTION="replace"
    else
        die "refusing to replace existing symlink $LINK -> ${_target:-<unreadable>} (does not point to $RMP_SRC) — remove it manually or re-run with --force"
    fi
elif [ -e "$LINK" ]; then
    die "refusing to overwrite $LINK: it exists and is not a symlink — move it aside manually and re-run (--force does not override this)"
fi

SKILL_ACTION="create"
if [ -L "$SKILL_DEST_DIR" ]; then
    die "refusing Skill destination: $SKILL_DEST_DIR is a symlink — remove it manually or choose another --skill-dir (--force does not override this)"
fi
if [ -e "$SKILL_DEST_DIR" ] && [ ! -d "$SKILL_DEST_DIR" ]; then
    die "refusing Skill destination: $SKILL_DEST_DIR exists and is not a directory — remove it manually or choose another --skill-dir"
fi
check_destination_dir "Skill destination" "$SKILL_DEST_DIR"
if [ -L "$SKILL_DEST" ]; then
    die "refusing Skill destination: $SKILL_DEST is a symlink — remove it manually or choose another --skill-dir (--force does not override this)"
fi
if [ -e "$SKILL_DEST" ]; then
    if [ ! -f "$SKILL_DEST" ]; then
        die "refusing Skill destination: $SKILL_DEST exists and is not a regular file — remove it manually or choose another --skill-dir (--force does not override this)"
    fi
    if cmp -s "$SKILL_SRC" "$SKILL_DEST"; then
        SKILL_ACTION="ok"
    elif [ "$FORCE" = 1 ]; then
        SKILL_ACTION="overwrite"
    else
        die "refusing to overwrite differing $SKILL_DEST — back it up or remove it, or re-run with --force to replace this SKILL.md"
    fi
fi

# --- report / write ------------------------------------------------------

if [ "$DRY_RUN" = 1 ]; then
    printf 'dry-run: rmp: %s -> %s\n' "$LINK" "$RMP_SRC"
    printf 'dry-run: skill: %s\n' "$SKILL_DEST"
    printf 'dry-run: no changes made\n'
    exit 0
fi

mkdir -p -- "$BIN_DIR" || die "failed to create bin directory: $BIN_DIR"
mkdir -p -- "$SKILL_DEST_DIR" || die "failed to create Skill directory: $SKILL_DEST_DIR"

if [ "$CLI_ACTION" = "replace" ]; then
    rm -f -- "$LINK" || die "failed to remove existing rmp symlink: $LINK"
fi
if [ "$CLI_ACTION" != "ok" ]; then
    ln -s -- "$RMP_SRC" "$LINK" || die "failed to create symlink: $LINK -> $RMP_SRC"
fi

if [ "$SKILL_ACTION" != "ok" ]; then
    _tmp_skill="$(mktemp "$SKILL_DEST_DIR/.SKILL.md.XXXXXX")" || die "failed to create temporary file in: $SKILL_DEST_DIR"
    trap 'rm -f -- "$_tmp_skill"' EXIT INT TERM HUP
    cp -- "$SKILL_SRC" "$_tmp_skill" || { rm -f -- "$_tmp_skill"; die "failed to copy Skill to: $SKILL_DEST"; }
    chmod 644 "$_tmp_skill" || die "failed to set permissions on: $SKILL_DEST"
    # Rename within the same directory: replaces the destination
    # itself, never writes through a symlink that appeared since
    # preflight.
    mv -f -- "$_tmp_skill" "$SKILL_DEST" || { rm -f -- "$_tmp_skill"; die "failed to install Skill to: $SKILL_DEST"; }
    trap - EXIT INT TERM HUP
    _tmp_skill=""
fi

printf 'rmp: %s -> %s\n' "$LINK" "$RMP_SRC"
printf 'skill: %s\n' "$SKILL_DEST"
