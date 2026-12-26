#!/bin/bash
# Run: bash bridge/test-claude-trust.sh
#
# Drives the trust gate the way systemd does: through the unit's own
# ExecStartPre line, with the environment an env file would give it.
. "$(dirname "$0")/testlib.sh"
mkdir -p "$HOME/.local/bin" "$tmp/proj/sub"
ln -s "$here/claude-trust" "$HOME/.local/bin/claude-trust"
config="$HOME/.claude.json"
unit="$here/claude-rc@.service"

# Without a leading '-' only: a gate whose failure systemd ignores is none.
gate="$(sed -n '/^ExecStartPre=[^-].*claude-trust/s/^ExecStartPre=//p' "$unit")"
[[ -n "$gate" ]] || { echo "FAIL the unit has no trust gate that can fail the start"; exit 1; }

config_with() {  # $1 = trusted directory, or empty for none
    if [[ -n "$1" ]]; then printf '{"keep":1,"projects":{"%s":{"hasTrustDialogAccepted":true}}}' "$1"
    else printf '{"keep":1,"projects":{}}'; fi > "$config"
    cp "$config" "$tmp/config.before"
}
start() { ( cd "$HOME" && eval "env $* $gate" ) > "$tmp/out" 2>&1; rc=$?; }
untouched() { cmp -s "$config" "$tmp/config.before"; }

# 1. Untrusted, no consent: fail, say what to do, change nothing.
config_with ""; start WORKDIR="$tmp/proj"
check '[[ $rc != 0 ]] && untouched' "untrusted without consent: start fails, config untouched"
check 'grep -q "accept the trust dialog" "$tmp/out" && grep -q -- "--trust" "$tmp/out" && grep -qF "$tmp/proj" "$tmp/out"' \
  "...and the message names the directory and both ways out"
start WORKDIR="$tmp/proj" RC_TRUST_WORKDIR=0
check '[[ $rc != 0 ]] && untouched' "RC_TRUST_WORKDIR=0 is no consent"
start WORKDIR="$tmp/proj" RC_TRUST_WORKDIR=yes
check '[[ $rc != 0 ]] && untouched' "only the exact value 1 is consent"

# 2. Untrusted, consent: trusted from now on, the rest of the config kept.
start WORKDIR="$tmp/proj" RC_TRUST_WORKDIR=1
check '[[ $rc == 0 && "$(jq --arg d "$tmp/proj" ".projects[\$d].hasTrustDialogAccepted" "$config")" == true && "$(jq .keep "$config")" == 1 ]]' \
  "consent: the directory is marked trusted"

# 3. Already trusted, itself or through a parent: starts either way.
config_with "$tmp/proj"; start WORKDIR="$tmp/proj"
check '[[ $rc == 0 ]] && untouched' "already trusted, no consent: starts"
start WORKDIR="$tmp/proj" RC_TRUST_WORKDIR=1
check '[[ $rc == 0 ]] && untouched' "already trusted, consent: starts, nothing rewritten"
start WORKDIR="$tmp/proj/sub"
check '[[ $rc == 0 ]] && untouched' "trusted through a parent, no consent: starts"

# 4. An empty WORKDIR must not end up trusting whatever the current directory
#    is: under systemd that is the home directory, with everything beneath it.
config_with ""; start WORKDIR= RC_TRUST_WORKDIR=1
check '[[ $rc != 0 ]] && untouched' "empty WORKDIR is refused even with consent"
( cd "$HOME" && bash "$here/claude-trust" "" ) > "$tmp/out" 2>&1; rc=$?
check '[[ $rc != 0 ]] && untouched' "empty argument is refused"

# 5. The default has to sit before EnvironmentFile, or the env file could not
#    override it.
default_at="$(grep -n '^Environment=RC_TRUST_WORKDIR=0$' "$unit" | cut -d: -f1)"
env_file_at="$(grep -n '^EnvironmentFile=' "$unit" | cut -d: -f1)"
check '[[ -n "$default_at" ]] && (( default_at < env_file_at ))' "no consent by default, and the env file can give it"

bash "$here/claude-trust" --help > "$tmp/out"
check 'grep -q "^Usage:" "$tmp/out" && grep -q -- "--ensure" "$tmp/out" && ! grep -q "Equivalent" "$tmp/out"' "--help prints the usage"
exit $fail
