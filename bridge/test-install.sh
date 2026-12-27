#!/bin/bash
# Run: bash bridge/test-install.sh
. "$(dirname "$0")/testlib.sh"

unit_of() { echo "$1/.config/systemd/user/claude-rc@.service"; }
env_line() { grep '^EnvironmentFile=' "$(unit_of "${1:-$HOME}")"; }
snapshot() { ( cd "$1" && find . -type f -exec sha256sum {} + -o -type l -printf '%p -> %l\n' | sort ); }
backups() { find "$HOME" -name '*.bak-*' | wc -l; }
install_bridge() { bash "${src:-$here}/install.sh" "$@" > "$tmp/out" 2>&1; rc=$?; }
scripts_match() {
    local s
    for s in claude-rc-init claude-trust rc-anchor-archive rc-heartbeat-guard; do
        cmp -s "$here/$s" "$1/.local/bin/$s" && [[ -x "$1/.local/bin/$s" ]] || return 1
    done
}

# 1. A dry run names what it would do and touches nothing.
new_home; install_bridge --dry-run
check '[[ $rc == 0 && -z "$(ls -A "$HOME")" && ! -s "$tmp/calls" ]]' "dry run writes nothing, calls nothing"
check 'grep -qF "$HOME/.local/bin/claude-trust" "$tmp/out" && grep -qF "$(unit_of "$HOME")" "$tmp/out"' \
  "dry run names the files"

# 2. First installation.
new_home; install_bridge
check '[[ $rc == 0 ]] && scripts_match "$HOME"' "first installation: scripts in place and executable"
check '[[ "$(env_line)" == "EnvironmentFile=%h/.config/claude-rc/rc-%i.env" ]]' "default env dir"
check '[[ "$(cat "$tmp/calls")" == "systemctl --user daemon-reload"$'"'\\n'"'"systemctl --user show-environment" ]]' \
  "daemon-reload and a look at the environment: nothing enabled, started or restarted"
check 'grep -qi "next restart" "$tmp/out"' "says when running bridges take the new version"

skill=.claude/skills/new-project/SKILL.md
check 'cmp -s "$here/skills/new-project/SKILL.md" "$HOME/$skill"' "the skill for new projects is in place"

# 3. A repeated run changes nothing and keeps no copies.
before="$(snapshot "$HOME")"; install_bridge
check '[[ $rc == 0 && "$(snapshot "$HOME")" == "$before" ]]' "repeated run changes nothing"

# 4. --env-dir ends up in the unit, relative to the home where it is inside it,
#    and survives an update that does not name it.
new_home; install_bridge --env-dir "$HOME/conf/bridges/"
check '[[ "$(env_line)" == "EnvironmentFile=%h/conf/bridges/rc-%i.env" ]]' "env dir written into the unit"
install_bridge
check '[[ $rc == 0 && "$(env_line)" == "EnvironmentFile=%h/conf/bridges/rc-%i.env" ]]' "update keeps the env dir"
check '[[ $(backups) == 0 ]]' "own unit is replaced without a copy"
new_home; install_bridge --env-dir "/srv/50% off/claude rc"
check '[[ "$(env_line)" == "EnvironmentFile=/srv/50%% off/claude rc/rc-%i.env" ]]' "percent sign escaped for systemd"
check '[[ "$(grep -v "^EnvironmentFile=" "$(unit_of "$HOME")")" == "$(grep -v "^EnvironmentFile=" "$here/claude-rc@.service")" ]]' \
  "nothing else in the unit is changed"

# 5. The same for a unit this installer has never seen: the env dir is kept,
#    and so is a copy of the unit.
foreign_unit() {
    new_home; mkdir -p "$(dirname "$(unit_of "$HOME")")"
    printf '[Service]\n%s\nExecStart=/bin/true\n' "$1" > "$(unit_of "$HOME")"
}
foreign_unit 'EnvironmentFile=%h/elsewhere/rc-%i.env'
cp "$(unit_of "$HOME")" "$tmp/original"
install_bridge
check '[[ $rc == 0 && "$(env_line)" == "EnvironmentFile=%h/elsewhere/rc-%i.env" ]]' "env dir of a foreign unit is kept"
copy="$(find "$HOME" -name 'claude-rc@.service.bak-*')"
check '[[ -n "$copy" ]] && cmp -s "$copy" "$tmp/original" && grep -qF "$copy" "$tmp/out"' "foreign unit copied and the copy named"

# 6. An env dir that cannot be read off the installed unit is not guessed.
foreign_unit 'EnvironmentFile=%h/elsewhere/%i/settings'
before="$(snapshot "$HOME")"; install_bridge
check '[[ $rc != 0 && "$(snapshot "$HOME")" == "$before" ]] && grep -q -- "--env-dir" "$tmp/out"' \
  "unreadable env dir: refuses and changes nothing"
install_bridge --env-dir "$HOME/elsewhere"
check '[[ $rc == 0 ]]' "...and goes on once --env-dir is given"

# 7. Moving to another directory leaves the env files behind: say so.
new_home; install_bridge --env-dir "$HOME/old"; mkdir "$HOME/old"; touch "$HOME/old/rc-alpha.env"
install_bridge --env-dir "$HOME/new"
check '[[ $rc == 0 ]] && grep -q "rc-alpha.env" "$tmp/out"' "warns about env files the new directory lacks"

# 8. Files are replaced, never written through: a link into somebody's checkout
#    must not change the checkout.
new_home; mkdir -p "$HOME/.local/bin" "$HOME/checkout"
echo "theirs" > "$HOME/checkout/claude-trust"
ln -s "$HOME/checkout/claude-trust" "$HOME/.local/bin/claude-trust"
install_bridge
check '[[ "$(cat "$HOME/checkout/claude-trust")" == theirs && ! -L "$HOME/.local/bin/claude-trust" ]]' \
  "symlink replaced, its target untouched"
check '[[ "$(cat "$HOME"/.local/bin/claude-trust.bak-*)" == theirs ]]' "content behind the symlink is kept"
check 'scripts_match "$HOME"' "...and the script installed"

# 9. A local edit of an installed file is not ours either; copies do not
#    overwrite one another.
echo "edit 1" >> "$HOME/.local/bin/claude-trust"; install_bridge
echo "edit 2" >> "$HOME/.local/bin/claude-trust"; install_bridge
check '[[ $(backups) == 3 ]] && grep -qx "edit 1" "$HOME"/.local/bin/*.bak-* && grep -qx "edit 2" "$HOME"/.local/bin/*.bak-*' \
  "every foreign version has its own copy"

# 10. Our own older version is replaced without a copy.
new_home; cp -r "$here" "$tmp/older"; echo "# older" >> "$tmp/older/rc-heartbeat-guard"
src="$tmp/older" install_bridge
check 'tail -1 "$HOME/.local/bin/rc-heartbeat-guard" | grep -qx "# older"' "older version installed"
install_bridge
check '[[ $(backups) == 0 ]] && scripts_match "$HOME"' "update of an own older version keeps no copy"

# ...also after a run that broke off half-way: what it had put in place is ours,
#     and so is what it had not come to yet. Three versions, or the files of the
#     broken run would count as unchanged.
version() {  # $1 = name; the bridge directory with that version of every file
    local f; cp -r "$here" "$tmp/$1"
    for f in claude-rc-init claude-trust rc-anchor-archive rc-heartbeat-guard claude-rc@.service skills/new-project/SKILL.md; do
        echo "# $1" >> "$tmp/$1/$f"
    done
}
version first; version second
broken_run() {  # a directory where a script belongs stops the installer there
    mv "$HOME/.local/bin/rc-anchor-archive" "$tmp/aside" 2>/dev/null; mkdir -p "$HOME/.local/bin/rc-anchor-archive"
    src="$tmp/second" install_bridge; broken=$rc
    rm -d "$HOME/.local/bin/rc-anchor-archive"; mv "$tmp/aside" "$HOME/.local/bin/rc-anchor-archive" 2>/dev/null
}
new_home; broken_run
check '[[ $broken != 0 ]] && grep -qx "# second" "$HOME/.local/bin/claude-trust" && [[ ! -e "$(unit_of "$HOME")" ]]' "a run that breaks off half-way"
install_bridge
check '[[ $rc == 0 && $(backups) == 0 ]] && scripts_match "$HOME"' "...on a first installation: the next one keeps no copy"
new_home; src="$tmp/first" install_bridge; broken_run; install_bridge
check '[[ $broken != 0 && $rc == 0 && $(backups) == 0 ]] && scripts_match "$HOME"' "...on an update: neither"
new_home; install_bridge; cp "$HOME/.local/state/claude-rc/installed.sha256" "$tmp/manifest"
new_home; src="$tmp/first" install_bridge; broken_run; install_bridge
check 'cmp -s "$tmp/manifest" "$HOME/.local/state/claude-rc/installed.sha256"' "...and only the last version is remembered"
new_home; broken_run; echo "edit" >> "$HOME/.local/bin/claude-trust"; echo "theirs" > "$HOME/.local/bin/rc-heartbeat-guard"; install_bridge
check '[[ $rc == 0 && $(backups) == 2 && "$(cat "$HOME"/.local/bin/rc-heartbeat-guard.bak-*)" == theirs ]] && grep -qx edit "$HOME"/.local/bin/claude-trust.bak-*' \
  "...while an edited and a foreign file are still copied"
new_home; src="$tmp/second" install_bridge; rm "$HOME/.local/state/claude-rc/installed.sha256"; broken_run; install_bridge
check '[[ $rc == 0 && -z "$(find "$HOME" -name "claude-trust.bak-*")" ]]' "...and a file that it found in place already is ours too"

# Killed right before or right after a file is put in place.
real_mv="$(readlink "$tmp/bin/mv")"
for moment in before after; do
    new_home; src="$tmp/first" install_bridge; echo "theirs" > "$HOME/.local/bin/rc-heartbeat-guard"
    { printf '#!/bin/bash\n'
      printf '[[ "${!#}" == */claude-trust && %s == before ]] && { kill -KILL $PPID; exit; }\n' $moment
      printf '"%s" "$@"\n[[ "${!#}" == */claude-trust ]] && kill -KILL $PPID\nexit 0\n' "$real_mv"; } > "$tmp/mv"
    chmod +x "$tmp/mv"; ln -sfn "$tmp/mv" "$tmp/bin/mv"
    src="$tmp/second" install_bridge; broken=$rc
    ln -sfn "$real_mv" "$tmp/bin/mv"; install_bridge
    check '[[ $broken == 137 && $rc == 0 && $(backups) == 1 && "$(cat "$HOME"/.local/bin/rc-heartbeat-guard.bak-*)" == theirs ]] && scripts_match "$HOME"' \
      "killed $moment the rename: only the foreign file is copied"
done

# 11. For another home: everything goes there, systemctl stays out of it.
new_home; other="$(mktemp -d "$tmp/other.XXXXXX")"
install_bridge --dest-home "$other" --env-dir "$other/conf"
check '[[ $rc == 0 && "$(env_line "$other")" == "EnvironmentFile=%h/conf/rc-%i.env" ]] && scripts_match "$other"' \
  "--dest-home installs there, env dir relative to that home"
check '[[ -z "$(ls -A "$HOME")" && ! -s "$tmp/calls" ]]' "...without touching the caller's home or systemctl"
install_bridge --dest-home "$other"
check '[[ "$(env_line "$other")" == "EnvironmentFile=%h/conf/rc-%i.env" ]]' "...and keeps that home's env dir on update"
other="$(mktemp -d "$tmp/other.XXXXXX")"; install_bridge --dest-home "$other" --env-dir '%h/conf' --dry-run
check '[[ $rc == 0 && -z "$(ls -A "$other")" ]]' "--dest-home with --dry-run writes nothing"

# 12. Bad arguments stop it before anything is written.
for args in "--env-dir relative/dir" "--env-dir" "--env-dir /a[b" "--dest-home $tmp/missing" "--dest-home" "--frob" "extra"; do
    new_home; install_bridge $args
    check '[[ $rc != 0 && $rc != 127 && -z "$(ls -A "$HOME")" ]]' "refused: $args"
done

# 13. The CLI starts through `env node`, with the PATH of the user manager, which
#     is not the one of the shell this runs in.
mkdir -p "$tmp/node bin" "$tmp/no-node"
printf '#!/bin/bash\n' > "$tmp/node bin/node"; chmod +x "$tmp/node bin/node"
manager_env() { printf '#!/bin/bash\n[[ "$*" == *show-environment* ]] && cat "%s/manager-env"\nexit 0\n' "$tmp" > "$tmp/bin/systemctl"; printf '%s\n' "$@" > "$tmp/manager-env"; }
noted() { grep -q "note: node is not on the PATH" "$tmp/out"; }
manager_env "LANG=C" "PATH=$tmp/no-node:/nonexistent"; new_home; install_bridge
check '[[ $rc == 0 ]] && noted' "node missing from the manager's PATH: note"
manager_env "PATH=$tmp/no-node:$tmp/node bin"; new_home; install_bridge
check '[[ $rc == 0 ]] && ! noted' "node on it: no note"
for line in "LANG=C" "PATH=\$'/odd\\tdir'"; do
    manager_env "$line"; new_home; install_bridge
    check '[[ $rc == 0 ]] && ! noted' "cannot tell from '$line': no note"
done

# 14. CDPATH does not lead to another directory.
new_home; mkdir -p "$tmp/cd/$(basename "$here")"
( cd "$here/.." && CDPATH="$tmp/cd" bash "$(basename "$here")/install.sh" ) > "$tmp/out" 2>&1; rc=$?
check '[[ $rc == 0 ]] && scripts_match "$HOME"' "CDPATH does not change what is installed"

# 15. No user systemd to talk to: the files are in place, the failure is not hidden.
new_home; printf '#!/bin/bash\nexit 1\n' > "$tmp/bin/systemctl"
install_bridge
check '[[ $rc != 0 ]] && scripts_match "$HOME" && grep -q "daemon-reload" "$tmp/out"' "failed daemon-reload is reported"
exit $fail
