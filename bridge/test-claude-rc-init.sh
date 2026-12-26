#!/bin/bash
# Run: bash bridge/test-claude-rc-init.sh
. "$(dirname "$0")/testlib.sh"
# systemctl as the script needs it: records the call, reports the unit active.
printf '#!/bin/bash\necho "systemctl $*" >> "%s/calls"\n[[ " $* " == *" is-active "* ]] && echo active\nexit 0\n' "$tmp" > "$tmp/bin/systemctl"
printf '#!/bin/bash\necho "environment=env_123"\n' > "$tmp/bin/journalctl"

proj="$tmp/my_app"; mkdir "$proj"
home_trusting() {  # $1 = the directory Claude Code already trusts, or empty
    new_home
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

# 6. A start that fails shows the journal, not just systemctl's exit status.
home_trusting "$proj"; install_bridge
printf '#!/bin/bash\n[[ " $* " == *" --now "* ]] && exit 1\nexit 0\n' > "$tmp/bin/systemctl"
init "$proj"
check '[[ $rc != 0 ]] && grep -q "last journal lines" "$tmp/out"' "failed start prints the journal"

init --help
check '[[ $rc == 0 ]] && grep -q -- "--trust" "$tmp/out" && ! grep -q "set -euo" "$tmp/out"' "--help prints the usage"
exit $fail
