#!/bin/bash
# Run: bash bridge/test-claude-rc-init.sh
. "$(dirname "$0")/testlib.sh"
# systemctl as the script needs it: records the call, and the unit runs from the
# moment it is started.
cat > "$tmp/bin/systemctl" <<FAKE
#!/bin/bash
echo "systemctl \$*" >> "$tmp/calls"
case " \$* " in
    *" --now "*)      touch "$tmp/running" ;;
    *" is-active "*)  [[ -e "$tmp/running" ]] && echo active || { echo inactive; exit 3; } ;;
    *" show "*)       [[ -e "$tmp/running" ]] && echo running || echo dead ;;
esac
exit 0
FAKE
printf '#!/bin/bash\necho "environment=env_123"\n' > "$tmp/bin/journalctl"

proj="$tmp/my_app"; mkdir "$proj"
home_trusting() {  # $1 = the directory Claude Code already trusts, or empty
    new_home; rm -f "$tmp/running"
    printf '{"projects":{"%s":{"hasTrustDialogAccepted":true}}}' "$1" > "$HOME/.claude.json"
    env_file="$HOME/.config/claude-rc/rc-my-app.env"
}
install_bridge() { bash "$here/install.sh" "$@" > /dev/null 2>&1; : > "$tmp/calls"; }
init() { bash "$HOME/.local/bin/claude-rc-init" "$@" > "$tmp/out" 2>&1; rc=$?; }

# 1. Not installed: a clear refusal instead of an env file nothing reads.
home_trusting "$proj"; bash "$here/claude-rc-init" "$proj" > "$tmp/out" 2>&1; rc=$?
check '[[ $rc != 0 && ! -s "$tmp/calls" ]] && grep -q "install.sh" "$tmp/out"' "unit not installed: refuses and says how to install"

# 2. The env file goes where the installed unit reads it.
home_trusting "$proj"; install_bridge; init "$proj"
check '[[ $rc == 0 && "$(grep "^WORKDIR=" "$env_file")" == "WORKDIR=$proj" ]]' "default directory"
check '[[ -e "$env_file" ]] && ! grep -q "^RC_TRUST_WORKDIR" "$env_file"' "no consent written unasked"
check '[[ "$(stat -c %a "$env_file")" == "$(printf %o $(( 0666 & ~$(umask) )))" ]]' "a new env file has the usual mode"
check 'grep -q "enable --now claude-rc@my-app.service" "$tmp/calls" && grep -q "environment=env_123" "$tmp/out"' "enabled, started, link printed"
home_trusting "$proj"; install_bridge --env-dir "$HOME/50% off/rc"; init "$proj" --no-start
check '[[ $rc == 0 && -e "$HOME/50% off/rc/rc-my-app.env" ]]' "directory taken from the unit, specifiers expanded"
check '[[ $rc == 0 ]] && ! grep -qE "enable --now|systemctl --user start" "$tmp/calls"' "--no-start does not start"

# 3. A unit whose directory cannot be read is not guessed at.
sed -i 's|^EnvironmentFile=.*|EnvironmentFile=%t/rc/rc-%i.env|' "$HOME/.config/systemd/user/claude-rc@.service"
init "$proj" --name other
check '[[ $rc != 0 ]] && grep -q "EnvironmentFile" "$tmp/out"' "unreadable directory: refuses"

# 4. Trust: refuse before anything is written, unless told to grant it.
home_trusting ""; install_bridge; init "$proj"
check '[[ $rc != 0 && ! -e "$env_file" && ! -s "$tmp/calls" ]] && grep -q -- "--trust" "$tmp/out"' \
  "untrusted directory: refuses, writes and enables nothing"
init "$proj" --trust
check '[[ $rc == 0 ]] && grep -qx "RC_TRUST_WORKDIR=1" "$env_file"' "--trust writes the consent"

# 5. One server per directory.
init "$proj" --trust --name second
check '[[ $rc != 0 ]] && grep -q "already serves" "$tmp/out"' "second instance for the same directory is refused"

# ...however the first one spells the directory. systemd takes the last WORKDIR=
# and drops quotes and trailing blanks.
home_trusting "$proj"; install_bridge; mkdir -p "$HOME/.config/claude-rc"; ln -s "$proj" "$tmp/link"
other="$HOME/.config/claude-rc/rc-first.env"
for line in "WORKDIR=\"$proj\"" "WORKDIR='$proj'" "WORKDIR=$proj  " "WORKDIR=$proj/" "WORKDIR=$tmp/link" "WORKDIR=/elsewhere"$'\n'"WORKDIR=$proj"; do
    printf '%s\n' "$line" > "$other"; init "$proj"
    check '[[ $rc != 0 && ! -e "$env_file" ]] && grep -q "first already serves" "$tmp/out"' "...recognised in: ${line//$'\n'/, }"
done
printf 'WORKDIR=%s\nWORKDIR=/elsewhere\n' "$proj" > "$other"; init "$proj" --no-start
check '[[ $rc == 0 ]]' "...and an assignment overridden later does not count"

# 6. A start that fails shows the journal, not just systemctl's exit status.
home_trusting "$proj"; install_bridge
printf '#!/bin/bash\n[[ " $* " == *" --now "* ]] && exit 1\nexit 0\n' > "$tmp/bin/systemctl"
init "$proj"
check '[[ $rc != 0 ]] && grep -q "last journal lines" "$tmp/out"' "failed start prints the journal"

# --- env file already there ---------------------------------------------------
cat > "$tmp/bin/systemctl" <<FAKE
#!/bin/bash
echo "systemctl \$*" >> "$tmp/calls"
[[ " \$* " == *" show "* ]] && cat "$tmp/substate"
[[ " \$* " == *" is-active "* ]] && echo active
exit 0
FAKE
backups() { find "$(dirname "$env_file")" -name '*.bak-*' | wc -l; }

# 7. Without --force an existing file stays as it is.
home_trusting "$proj"; install_bridge; mkdir -p "$(dirname "$env_file")"; echo dead > "$tmp/substate"
printf 'WORKDIR=%s\nRC_SILENCE_LIMIT=900\n' "$proj" > "$env_file"; chmod 640 "$env_file"; cp "$env_file" "$tmp/env.before"
init "$proj"
check '[[ $rc != 0 ]] && cmp -s "$env_file" "$tmp/env.before" && [[ $(backups) == 0 && ! -s "$tmp/calls" ]] && grep -q "nothing to do" "$tmp/out"' \
  "existing env file: refuses, touches nothing"
printf 'WORKDIR=/elsewhere\n' > "$env_file"; init "$proj"
check '[[ $rc != 0 && "$(cat "$env_file")" == "WORKDIR=/elsewhere" ]] && grep -q "points at /elsewhere" "$tmp/out"' \
  "env file of another directory: refuses and names it"
cp "$tmp/env.before" "$env_file"

# 8. With --force the old one is kept as a copy, and the new one is renamed into
#    place, so that a hard link to the old file still shows the old content.
ln "$env_file" "$tmp/hardlink"; init "$proj" --force --capacity 3
check '[[ $rc == 0 ]] && grep -qx "RC_CAPACITY=3" "$env_file" && cmp -s "$env_file".bak-* "$tmp/env.before" && grep -q "\.bak-" "$tmp/out"' \
  "--force keeps a copy of the old file and names it"
check 'cmp -s "$tmp/hardlink" "$tmp/env.before" && [[ "$(stat -c %a "$env_file")" == 640 && -z "$(find "$HOME/.config/claude-rc" -name ".rc-*")" ]]' \
  "...replaces it by a rename, mode kept, nothing left behind"
init "$proj" --force --trust
check '[[ $rc == 0 && $(backups) == 2 ]]' "...and a second copy does not overwrite the first"
mv "$env_file" "$tmp/linked.env"; ln -s "$tmp/linked.env" "$env_file"; init "$proj" --force --capacity 4
check '[[ $rc == 0 && -L "$env_file" ]] && grep -qx "RC_CAPACITY=4" "$tmp/linked.env"' "...and a symlinked env file stays linked"

# 9. A bridge that is running keeps its old settings; "active" would hide that.
for substate in running start-post; do
    echo $substate > "$tmp/substate"; : > "$tmp/calls"; init "$proj" --force
    check '[[ $rc == 0 ]] && grep -q "systemctl --user restart claude-rc@my-app" "$tmp/out" && ! grep -q ": active" "$tmp/out" && ! grep -qE "restart|--now" "$tmp/calls"' \
      "running bridge ($substate): says it needs a restart, does not do it"
done

# --- what is refused before anything is written -------------------------------
refused() { [[ $rc != 0 && ! -e "$env_file" && ! -s "$tmp/calls" ]]; }

# 10. The unit gets the consent from the env file only, so a variable in the
#     caller's shell must not make the check here pass.
home_trusting ""; install_bridge; RC_TRUST_WORKDIR=1 init "$proj"
check 'refused && grep -q -- "--trust" "$tmp/out" && ! grep -q my_app "$HOME/.claude.json"' "RC_TRUST_WORKDIR=1 in the shell is no consent"

# 11. Trouble with Claude Code's config is not a question of trust.
for args in "" "--trust"; do
    for config in missing broken; do
        home_trusting "$proj"; install_bridge
        if [[ $config == missing ]]; then rm "$HOME/.claude.json"; else echo '{' > "$HOME/.claude.json"; fi
        init "$proj" $args
        check 'refused && grep -qF "$HOME/.claude.json" "$tmp/out" && ! grep -q "once the directory is trusted" "$tmp/out"' "$config config, options '$args': reported, nothing enabled"
    done
done

# 12. --spawn worktree needs a repository.
home_trusting "$proj"; install_bridge; init "$proj" --spawn worktree
check 'refused && grep -q "needs a git repository" "$tmp/out"' "--spawn worktree outside a repository is refused"
git init -q "$proj"; init "$proj" --spawn worktree --no-start
check '[[ $rc == 0 ]] && grep -qx "RC_SPAWN=worktree" "$env_file"' "...and accepted inside one"

# 13. A directory whose name systemd would read as another one from the env file.
home_trusting "$tmp"; install_bridge
for suffix in $'\nWORKDIR=_' $'\t.' 'back\slash' 'blank ' $'newline\n'; do
    mkdir "$tmp/odd$suffix"; init "$tmp/odd$suffix" --name my-app
    check 'refused && grep -q "directory name" "$tmp/out"' "directory name refused: $(printf %q "odd$suffix")"
done
mkdir "$tmp/it's a \$dir"; init "$tmp/it's a \$dir" --name my-app --no-start
check '[[ $rc == 0 ]] && grep -qxF "WORKDIR=$tmp/it'"'"'s a \$dir" "$env_file"' "blanks, quotes and dollars inside a name are fine"

# 14. CDPATH does not lead to another directory.
mkdir -p "$tmp/else/rel" "$tmp/cwd/rel"; home_trusting "$tmp"; install_bridge
( cd "$tmp/cwd" && CDPATH="$tmp/else" bash "$HOME/.local/bin/claude-rc-init" rel --name my-app --no-start ) > "$tmp/out" 2>&1
check '[[ "$(grep "^WORKDIR=" "$env_file")" == "WORKDIR=$tmp/cwd/rel" ]]' "CDPATH does not change which directory is meant"

# 15. Claude Code's config may live elsewhere. The unit does not see the shell's
#     CLAUDE_CONFIG_DIR, so without it in the env file the start would look for
#     the trust in another file than the check here did, and fail over and over.
home_trusting ""; install_bridge; conf="$HOME/other conf"; mkdir "$conf"
printf '{"projects":{"%s":{"hasTrustDialogAccepted":true}}}' "$proj" > "$conf/.claude.json"
unit_start() {  # the unit's ExecStartPre=, with the settings of the env file and no others
    local settings; mapfile -t settings < <(grep '^[A-Z_]*=' "$env_file")
    env -u CLAUDE_CONFIG_DIR "${settings[@]}" "$HOME/.local/bin/claude-trust" --ensure "$proj" > /dev/null 2>&1
}
CLAUDE_CONFIG_DIR="$conf" init "$proj"
check '[[ $rc == 0 ]] && grep -qxF "CLAUDE_CONFIG_DIR=$conf" "$env_file" && grep -qF "$conf" "$tmp/out"' "CLAUDE_CONFIG_DIR of the shell goes into the env file, and it says so"
check 'unit_start' "...so the unit finds the trust where it was checked"
printf '{}' > "$conf/.claude.json"; CLAUDE_CONFIG_DIR="$conf" init "$proj" --force --trust
check '[[ $rc == 0 ]] && unit_start && grep -q my_app "$conf/.claude.json" && ! grep -q my_app "$HOME/.claude.json"' "...and grants it there"
init "$proj" --force --trust
check '[[ $rc == 0 ]] && ! grep -q "^CLAUDE_CONFIG_DIR" "$env_file" && grep -qF "$conf" "$tmp/out"' "--force without the variable drops it, and says so"
for value in "other conf" "~/conf" "$conf"$'\nRC_TRUST_WORKDIR=1' "$conf " "$conf"$'\xff'; do
    home_trusting "$proj"; install_bridge; CLAUDE_CONFIG_DIR="$value" init "$proj"
    check 'refused && grep -q "CLAUDE_CONFIG_DIR" "$tmp/out"' "CLAUDE_CONFIG_DIR refused: $(printf %q "$value")"
done
home_trusting "$proj"; install_bridge; CLAUDE_CONFIG_DIR="" init "$proj"
check '[[ $rc == 0 ]] && ! grep -q "^CLAUDE_CONFIG_DIR" "$env_file"' "an empty CLAUDE_CONFIG_DIR counts as none"

init --help
check '[[ $rc == 0 ]] && grep -q -- "--trust" "$tmp/out" && ! grep -q "set -euo" "$tmp/out"' "--help prints the usage"
exit $fail
