# Sourced by every test-*.sh: a closed sandbox under a temporary directory.
#
# These tests exercise scripts that drive systemd and edit Claude Code's own
# config, and they get run on machines where real bridges hold live sessions.
# So nothing here may reach the real thing, not even when a fake is missing:
# PATH holds only links to the tools listed below plus the fakes, HOME is
# temporary, and every variable that would lead back to the real config or the
# user's systemd is dropped.

set -u
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
tmp="$(mktemp -d)" && [[ -d "$tmp" ]] || exit 1
trap 'rm -rf "$tmp"' EXIT

mkdir "$tmp/bin"
for tool in awk basename bash cat chmod cmp cp cut date dirname env find git grep \
            head iconv id install jq ln ls mkdir mkfifo mktemp mv pgrep pwd python3 readlink rm \
            sed sha256sum sort stat tail timeout touch tr wc; do
    path="$(type -P "$tool")" || { echo "testlib: $tool is required" >&2; exit 1; }
    ln -s "$path" "$tmp/bin/$tool"
done
real_sleep="$(type -P sleep)"

# fake <name>: a command that only records how it was called.
fake() {
    printf '#!/bin/bash\necho "%s $*" >> "%s/calls"\n' "$1" "$tmp" > "$tmp/bin/$1"
    chmod +x "$tmp/bin/$1"
}
for tool in systemctl journalctl claude claude-sessions sleep; do fake "$tool"; done

# A fresh, empty home and call log for the next case. Homes are never emptied for
# reuse: the only thing these tests delete recursively is $tmp, at the very end.
new_home() {
    HOME="$(mktemp -d "$tmp/home.XXXXXX")" || exit 1
    : > "$tmp/calls"
}

export HOME PATH="$tmp/bin"
unset CLAUDE_CONFIG_DIR CLAUDE_SESSIONS_BIN WORKDIR RC_TRUST_WORKDIR \
      GIT_DIR GIT_WORK_TREE CDPATH XDG_CONFIG_HOME XDG_STATE_HOME XDG_RUNTIME_DIR DBUS_SESSION_BUS_ADDRESS
hash -r
for tool in systemctl journalctl claude claude-sessions; do
    [[ "$(type -P "$tool")" == "$tmp/bin/$tool" ]] \
        || { echo "testlib: $tool is not the fake, refusing to run" >&2; exit 1; }
done

new_home

fail=0
check() { if eval "$1"; then echo "ok   $2"; else echo "FAIL $2"; fail=1; fi; }
