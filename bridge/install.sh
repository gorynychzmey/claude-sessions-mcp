#!/usr/bin/env bash
# install.sh — install or update the Remote Control bridge unit and its scripts.
#
# Usage: bridge/install.sh [options]
#          --env-dir DIR    where the per-instance rc-<name>.env files live
#                           (default: the directory the installed unit uses, or
#                           ~/.config/claude-rc on a first installation)
#          --dest-home DIR  install under this home directory instead of $HOME
#                           and leave systemctl alone
#          --dry-run        say what would be done, change nothing
#
# Puts claude-rc@.service into ~/.config/systemd/user, the scripts into
# ~/.local/bin and a skill for Claude Code into ~/.claude/skills, then runs
# `systemctl --user daemon-reload`. Never enables, starts or restarts anything. Safe to run again; that is also how to update.
#
# A file that this installer did not write (or that was edited since) and that
# differs is copied to <file>.bak-<time> before it is replaced. What it did write
# is remembered as checksums in ~/.local/state/claude-rc/installed.sha256.

set -euo pipefail
unset CDPATH    # with it, cd may enter another directory, and prints where it went

src="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
UNIT="claude-rc@.service"
SCRIPTS=(claude-rc-init claude-trust rc-anchor-archive rc-heartbeat-guard)
SKILL="skills/new-project/SKILL.md"    # tells a session how to add a project

die() { echo "install.sh: $*" >&2; exit 1; }
usage() { sed -n '/^# Usage:/,/^$/p' "$0" | sed 's/^# \?//'; exit 0; }

env_dir="" dest_home="" dry=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        -h|--help)   usage ;;
        --env-dir)   [[ -n "${2:-}" ]] || die "--env-dir needs a directory";   env_dir="$2"; shift 2 ;;
        --dest-home) [[ -n "${2:-}" ]] || die "--dest-home needs a directory"; dest_home="$2"; shift 2 ;;
        --dry-run)   dry=1; shift ;;
        *) die "unknown argument: $1 (see --help)" ;;
    esac
done

home="${dest_home:-$HOME}"
[[ -d "$home" ]] || die "no such directory: $home"
home="$(cd "$home" && pwd)"
bin_dir="$home/.local/bin"
unit_file="$home/.config/systemd/user/$UNIT"
manifest="$home/.local/state/claude-rc/installed.sha256"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# --- where the env files live ------------------------------------------------
# The unit holds the directory in systemd's notation: %h for the home directory,
# %% for a percent sign.

# The directory for the unit's EnvironmentFile=, from a path given by hand.
to_unit_notation() {
    local path="$1" prefix=""
    while [[ "$path" == */ && "$path" != / ]]; do path="${path%/}"; done
    # Inside the target home it is written relative to it, so that a home
    # prepared under another path (--dest-home) does not end up in the unit.
    case "$path" in
        "$home"|"$home"/*) prefix="%h"; path="${path#"$home"}" ;;
        %h|%h/*)           prefix="%h"; path="${path#%h}" ;;
        /*) ;;
        *) die "--env-dir must be an absolute path (got: $1)" ;;
    esac
    # systemd expands wildcards in EnvironmentFile= and treats a backslash as an
    # escape; a directory with such a name would silently mean something else.
    [[ "$path" == *[\*\?\[\\[:cntrl:]]* ]] && die "--env-dir contains characters systemd would interpret: $1"
    printf '%s' "$prefix${path//%/%%}"
}

# The directory an installed unit uses, still in unit notation. Fails when there
# is not exactly one EnvironmentFile= of the expected form.
env_dir_of_unit() {
    [[ "$(grep -c '^EnvironmentFile=' "$1")" == 1 ]] || return 1
    sed -n 's|^EnvironmentFile=-\{0,1\}\(.*\)/rc-%i\.env[[:space:]]*$|\1|p' "$1" | grep .
}

installed_dir=""
[[ -f "$unit_file" ]] && installed_dir="$(env_dir_of_unit "$unit_file" || true)"

if [[ -n "$env_dir" ]]; then
    unit_dir="$(to_unit_notation "$env_dir")"
elif [[ -n "$installed_dir" ]]; then
    unit_dir="$installed_dir"
elif [[ -e "$unit_file" ]]; then
    # Falling back to the default here would detach every existing instance from
    # its env file.
    die "cannot tell from $unit_file where the env files live (expected one EnvironmentFile=<dir>/rc-%i.env); name the directory with --env-dir"
else
    unit_dir="$(env_dir_of_unit "$src/$UNIT")"
fi

UNIT_DIR="$unit_dir" awk '
    /^EnvironmentFile=/ { print "EnvironmentFile=" ENVIRON["UNIT_DIR"] "/rc-%i.env"; next }
    { print }' "$src/$UNIT" > "$work/$UNIT"

# --- files -------------------------------------------------------------------
: > "$work/manifest"
sum_of() { sha256sum < "$1" | cut -d' ' -f1; }
written_by_us() {  # $1 = path relative to the home
    [[ ! -L "$home/$1" && -f "$manifest" ]] && grep -qxF "$(sum_of "$home/$1")  $1" "$manifest"
}

# Rename, never write in place: the running rc-heartbeat-guard is read by its
# bash as it goes and must keep its old file, and a symlink here must be
# replaced rather than followed into somebody's checkout.
replace() {  # $1 = new content, $2 = destination, $3 = mode
    local tmp
    mkdir -p "$(dirname "$2")"
    tmp="$(mktemp "$(dirname "$2")/.claude-rc-install.XXXXXX")"
    if ! { cat "$1" > "$tmp" && chmod "$3" "$tmp" && mv -fT "$tmp" "$2"; }; then
        rm -f "$tmp"; die "cannot write $2"
    fi
}

# Add a line to the manifest before the file itself is put in place, so that a
# run that breaks off at any point leaves no file of ours that the next one takes
# for foreign. The lines of the versions before stay until this run is through.
remember() {  # $1 = checksum and path
    [[ -f "$manifest" ]] && grep -qxF "$1" "$manifest" && return
    { [[ ! -f "$manifest" ]] || cat "$manifest"; echo "$1"; } > "$work/remembered"
    replace "$work/remembered" "$manifest" 644
}

put() {  # $1 = new content, $2 = destination, $3 = mode
    local new="$1" dest="$2" mode="$3" rel="${2#"$home"/}" base copy n=0 line
    [[ -d "$dest" ]] && die "$dest is a directory"
    line="$(sum_of "$new")  $rel"
    echo "$line" >> "$work/manifest"
    (( dry )) || remember "$line"
    if [[ -f "$dest" && ! -L "$dest" ]] && cmp -s "$new" "$dest" && [[ "$(stat -c %a "$dest")" == "$mode" ]]; then
        echo "unchanged: $dest"
        return
    fi
    if [[ -e "$dest" ]] && ! cmp -s "$new" "$dest" && ! written_by_us "$rel"; then
        base="$dest.bak-$(date +%Y%m%d-%H%M%S)" copy="$base"
        while [[ -e "$copy" ]]; do n=$(( n + 1 )); copy="$base-$n"; done
        if (( dry )); then echo "would keep a copy: $copy"
        else cp -pL "$dest" "$copy"; echo "not written by this installer, copy kept: $copy"; fi
    fi
    if (( dry )); then echo "would install: $dest"; return; fi
    replace "$new" "$dest" "$mode"
    echo "installed: $dest"
}

for script in "${SCRIPTS[@]}"; do put "$src/$script" "$bin_dir/$script" 755; done
put "$src/$SKILL" "$home/.claude/$SKILL" 644
put "$work/$UNIT" "$unit_file" 644
(( dry )) || replace "$work/manifest" "$manifest" 644

# --- what the owner should know ----------------------------------------------
echo "env files: $unit_dir/rc-<name>.env (%h is $home)"

# In unit notation back to a path; only %h and %% are understood.
to_path() {
    local rest="${1//%%/}"
    [[ "${rest#%h}" == *%* ]] && return 1
    rest="$1"; [[ "$rest" == %h* ]] && rest="$home${rest#%h}"
    printf '%s' "${rest//%%/%}"
}
if [[ -n "$installed_dir" && "$installed_dir" != "$unit_dir" ]] \
    && old="$(to_path "$installed_dir")" && new="$(to_path "$unit_dir")"; then
    for f in "$old"/rc-*.env; do
        [[ -e "$f" && ! -e "$new/${f##*/}" ]] || continue
        echo "WARNING: $f is not in $new; move it, or its bridge will not start again" >&2
    done
fi

for tool in jq pgrep python3; do
    command -v "$tool" >/dev/null || echo "note: $tool is not installed, and the bridge scripts need it" >&2
done
for tool in claude claude-sessions; do
    [[ -x "$bin_dir/$tool" ]] || echo "note: the unit runs $bin_dir/$tool, which is not there yet" >&2
done

# claude-sessions starts through `env node`, and a unit gets the PATH of the user
# manager. Fails only when that PATH is known and has no node.
manager_finds_node() {
    local path dir dirs
    path="$(systemctl --user show-environment 2>/dev/null | sed -n 's/^PATH=//p')" || return 0
    # $'...' is how a value with special characters is printed; not decoded here.
    [[ -n "$path" && "$path" != \$* ]] || return 0
    IFS=: read -ra dirs <<< "$path"
    for dir in "${dirs[@]}"; do [[ -f "$dir/node" && -x "$dir/node" ]] && return 0; done
    return 1
}

if [[ -n "$dest_home" ]]; then
    echo "systemctl not called; that user has to run: systemctl --user daemon-reload"
elif (( dry )); then
    echo "would run: systemctl --user daemon-reload"
else
    systemctl --user daemon-reload \
        || die "the files are in place, but \`systemctl --user daemon-reload\` failed; run it in the session of this user"
    manager_finds_node \
        || echo "note: node is not on the PATH of the systemd user manager, so the unit cannot run claude-sessions; see \"Install\" in the README" >&2
fi
echo "Nothing was started or restarted. A running bridge takes the new version at its next restart."
