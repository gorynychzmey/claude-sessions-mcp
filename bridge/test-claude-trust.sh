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

# --- how the config is written ------------------------------------------------
trust() { bash "$here/claude-trust" "$@" > "$tmp/out" 2>&1; rc=$?; }
is_trusted() { [[ "$(jq --arg d "$1" '.projects[$d].hasTrustDialogAccepted' "$config")" == true ]]; }
mkdir "$tmp/dotfiles"
litter() { find "$HOME" "$tmp/dotfiles" -name '*.tmp' | grep -q .; }

# 6. Consent for a directory that a parent makes trusted already: nothing to do.
config_with "$tmp/proj"; start WORKDIR="$tmp/proj/sub" RC_TRUST_WORKDIR=1
check '[[ $rc == 0 ]] && untouched' "trusted through a parent, consent: starts, nothing rewritten"

# 7. A config kept elsewhere and linked into the home stays linked.
config_with ""; mv "$config" "$tmp/dotfiles/claude.json"
ln -s "$tmp/dotfiles/claude.json" "$config"; trust "$tmp/proj"
check '[[ $rc == 0 && -L "$config" ]] && is_trusted "$tmp/proj" && ! litter' "symlinked config: written through the link"
rm "$config"

# 8. The mode is kept. Not 600, which is what a new temporary file has anyway.
config_with ""; chmod 640 "$config"; trust "$tmp/proj"
check '[[ $rc == 0 && "$(stat -c %a "$config")" == 640 ]]' "mode of the config is kept"

# 9. Text outside ASCII survives whatever the locale, and so does half of a
#    surrogate pair, which JavaScript can write and UTF-8 cannot hold.
mkdir "$tmp/café"
printf '%s' '{"title":"naïve ✔","half":"\ud83d","projects":{}}' > "$config"
PYTHONUTF8=0 PYTHONCOERCECLOCALE=0 LC_ALL=C trust "$tmp/café"
# Not with jq: it refuses the half pair.
kept='import json, sys
cfg = json.load(open(sys.argv[1], encoding="utf-8"))
ok = cfg["title"] == "naïve ✔" and cfg["half"] == "\ud83d" and cfg["projects"][sys.argv[2]]["hasTrustDialogAccepted"]
sys.exit(not ok)'
check '[[ $rc == 0 ]] && python3 -X utf8 -c "$kept" "$config" "$tmp/café"' \
  "text outside ASCII is kept in the C locale"

# 10. Several grants at once: none may be lost. A large config makes the time
#     between reading and writing long enough to matter.
for round in 1 2 3; do
    python3 -c 'import json; print(json.dumps({"projects": {}, "pad": ["x" * 50] * 20000}))' > "$config"
    many="$(mktemp -d "$tmp/many.XXXXXX")"; mkdir "$many"/{1..12}; pids=()
    for d in "$many"/*; do bash "$here/claude-trust" "$d" > /dev/null 2>&1 & pids+=($!); done
    lost=0; for pid in "${pids[@]}"; do wait "$pid" || lost=1; done
    for d in "$many"/*; do is_trusted "$d" || lost=1; done
    (( lost )) && break
done
check '(( ! lost )) && ! litter' "parallel grants: every one is kept"

# 11. Claude Code writes the file too and knows nothing of our lock. This wrapper
#     runs the script's own python program with one function replaced, so that the
#     foreign write lands exactly where it hurts.
real_python="$(readlink -f "$tmp/bin/python3")"
interfere() {  # $1 = python code; may use os, config, edits and edit()
    cat > "$tmp/hook.py" <<HOOK
import json, os
config = os.environ["HOME"] + "/.claude.json"
real_fsync, real_replace, edits = os.fsync, os.replace, []
def edit():
    data = json.load(open(config)); edits.append(1)
    data["foreign"] = len(edits)
    with open(config + ".theirs", "w") as fh: json.dump(data, fh)
    real_replace(config + ".theirs", config)
$1
HOOK
    rm -f "$tmp/bin/python3"
    cat > "$tmp/bin/python3" <<WRAPPER
#!/bin/bash
while [[ "\$1" != - ]]; do shift; done; shift
"$real_python" -c "\$(cat "$tmp/hook.py"; cat)" "\$@"
WRAPPER
    chmod +x "$tmp/bin/python3"
}
config_with ""; interfere 'os.fsync = lambda fd: (real_fsync(fd), edits or edit())'
trust "$tmp/proj"
check '[[ $rc == 0 && "$(jq .foreign "$config")" == 1 ]] && is_trusted "$tmp/proj" && ! litter' \
  "a write by Claude Code in between is kept, and so is the trust"
config_with ""; interfere 'os.fsync = lambda fd: (real_fsync(fd), edit())'
trust "$tmp/proj"
check '[[ $rc != 0 && "$(jq .foreign "$config")" -gt 1 ]] && grep -q "keeps changing" "$tmp/out" && ! grep -q "^trusted" "$tmp/out" && ! litter' \
  "a config that never stops changing: gives up, says so, overwrites nothing"
config_with ""; interfere 'old = open(config).read()
def replace(a, b):
    real_replace(a, b)
    with open(b, "w") as fh: fh.write(old)
os.replace = replace'
trust "$tmp/proj"
check '[[ $rc != 0 ]] && grep -q "keeps changing" "$tmp/out" && ! grep -q "^trusted" "$tmp/out" && ! litter' \
  "a grant that did not stay is not reported as done"
rm "$tmp/bin/python3"; ln -s "$real_python" "$tmp/bin/python3"

# 12. A config that cannot be read is named as the problem, with a status of its
#     own: "not trusted" would send the reader the wrong way.
unusable() {  # $1 = what is wrong with it
    local mode
    for mode in --check --ensure --list grant; do
        case $mode in
            --list) trust --list ;;
            grant)  trust "$tmp/proj" ;;
            *)      trust "$mode" "$tmp/proj" ;;
        esac
        check '[[ $rc == 2 ]] && grep -qF "$config" "$tmp/out" && ! grep -qiE "not trust|Traceback" "$tmp/out"' "$1 is reported as that: $mode"
    done
}
rm -f "$config"; unusable "missing config"
echo '{"projects":' > "$config"; unusable "broken config"
echo '{"projects":[1]}' > "$config"; unusable "config of another shape"
config_with ""; chmod 000 "$config"
if [[ -r "$config" ]]; then echo "skip unreadable config: root reads everything"; else unusable "unreadable config"; fi
rm -f "$config"; trust --help
check '[[ $rc == 0 ]]' "--help needs no config"
config_with ""; trust --check "$tmp/proj"
check '[[ $rc == 1 ]]' "--check of an untrusted directory: status 1"

# 13. Called from inside a directory nobody trusts yet, it must run nothing of it.
mkdir "$tmp/hostile"; echo "open('$tmp/pwned', 'w')" > "$tmp/hostile/json.py"
( cd "$tmp/hostile" && bash "$here/claude-trust" --check . ) > /dev/null 2>&1
check '[[ ! -e "$tmp/pwned" ]]' "python modules in the current directory are not loaded"

# 14. CDPATH makes cd look elsewhere first, and print. A trailing newline is
#     dropped by the shell, which would name the directory next to it.
mkdir -p "$tmp/else/rel" "$tmp/cwd/rel"; config_with ""
( cd "$tmp/cwd" && CDPATH="$tmp/else" bash "$here/claude-trust" rel ) > "$tmp/out" 2>&1; rc=$?
check '[[ $rc == 0 && "$(jq ".projects | length" "$config")" == 1 ]] && is_trusted "$tmp/cwd/rel"' \
  "CDPATH does not change which directory is meant"
mkdir "$tmp/line" "$tmp/line"$'\n'; config_with ""; trust "$tmp/line"$'\n'
check '[[ $rc == 1 ]] && untouched' "a name ending in a newline is refused, not cut"

bash "$here/claude-trust" --help > "$tmp/out"
check 'grep -q "^Usage:" "$tmp/out" && grep -q -- "--ensure" "$tmp/out" && ! grep -q "Equivalent" "$tmp/out"' "--help prints the usage"
exit $fail
