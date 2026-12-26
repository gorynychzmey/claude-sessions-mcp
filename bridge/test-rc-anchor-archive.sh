#!/bin/bash
# Run: bash bridge/test-rc-anchor-archive.sh
. "$(dirname "$0")/testlib.sh"
rm "$tmp/bin/sleep"; ln -s "$real_sleep" "$tmp/bin/sleep"   # the timing is the point here
export CLAUDE_CONFIG_DIR="$tmp/claude" WORKDIR="/home/u/dev/my_proj" RC_ANCHOR_WAIT_S=3 RC_ANCHOR_SETTLE_S=2
export RC_ANCHOR_STATE="$tmp/state" CLAUDE_SESSIONS_BIN="$tmp/cs"
ptr="$CLAUDE_CONFIG_DIR/projects/-home-u-dev-my-proj/bridge-pointer.json"
mkdir -p "$(dirname "$ptr")"
printf '#!/bin/bash\necho "$@" >> %s/calls\n' "$tmp" > "$tmp/cs"; chmod +x "$tmp/cs"
reset() { rm -f "$tmp/calls" "$ptr" "$RC_ANCHOR_STATE"; }

# 1. New anchor on this start: the pointer is rewritten with a different id -> archived.
reset; echo '{"sessionId":"session_OLD","environmentId":"env_1"}' > "$ptr"
bash "$here/rc-anchor-archive" save
( sleep 1; echo '{"sessionId":"session_NEW","environmentId":"env_2"}' > "$ptr" ) &
bash "$here/rc-anchor-archive" archive; wait
check '[[ "$(cat "$tmp/calls" 2>/dev/null)" == "archive cse_NEW" ]]' "new anchor is archived as cse_ id"

# 2. Normal restart: rewritten with the SAME id -> nothing archived.
reset; echo '{"sessionId":"session_OLD","environmentId":"env_1"}' > "$ptr"
bash "$here/rc-anchor-archive" save
( sleep 1; echo '{"sessionId":"session_OLD","environmentId":"env_1","pid":2}' > "$ptr" ) &
bash "$here/rc-anchor-archive" archive; wait
check '[[ ! -e "$tmp/calls" ]]' "same session id is left alone"

# 3. Pointer never rewritten -> gives up after the wait, archives nothing, exits 0.
reset; echo '{"sessionId":"session_OLD","environmentId":"env_1"}' > "$ptr"
bash "$here/rc-anchor-archive" save
bash "$here/rc-anchor-archive" archive; rc=$?
check '[[ $rc -eq 0 && ! -e "$tmp/calls" ]]' "no rewrite: exit 0, nothing archived"

# 4. First ever start: no pointer before, one appears with an anchor -> archived.
reset
bash "$here/rc-anchor-archive" save
( sleep 1; echo '{"sessionId":"session_FIRST","environmentId":"env_9"}' > "$ptr" ) &
bash "$here/rc-anchor-archive" archive; wait
check '[[ "$(cat "$tmp/calls" 2>/dev/null)" == "archive cse_FIRST" ]]' "first start archives its anchor"

# 5. Pointer with an empty sessionId (anchorless bridge) -> nothing archived.
reset
bash "$here/rc-anchor-archive" save
( sleep 1; echo '{"sessionId":"","environmentId":"env_9"}' > "$ptr" ) &
bash "$here/rc-anchor-archive" archive; wait
check '[[ ! -e "$tmp/calls" ]]' "empty sessionId is left alone"

# 6. No state file (save never ran, e.g. -ExecStartPre failed) + a pointer with
#    an id already present -> archive must not treat this as "first start".
reset; echo '{"sessionId":"session_EXISTING","environmentId":"env_1"}' > "$ptr"
bash "$here/rc-anchor-archive" archive; rc=$?
check '[[ $rc -eq 0 && ! -e "$tmp/calls" ]]' "missing state: nothing archived, exit 0"

# 7. Claude Code >= 2.1.355 with an archived anchor: the pointer is first
#    rewritten with the old id, a moment later with a new one -> archived.
reset; echo '{"sessionId":"session_OLD","environmentId":"env_1"}' > "$ptr"
bash "$here/rc-anchor-archive" save
( sleep 0.3; echo '{"sessionId":"session_OLD","environmentId":"env_1","pid":2}' > "$ptr"
  sleep 1.3; echo '{"sessionId":"session_NEW","environmentId":"env_1","pid":2}' > "$ptr" ) &
bash "$here/rc-anchor-archive" archive; wait
check '[[ "$(cat "$tmp/calls" 2>/dev/null)" == "archive cse_NEW" ]]' "anchor written after the old id is archived"
exit $fail
