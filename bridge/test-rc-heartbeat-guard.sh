#!/bin/bash
# Run: bash bridge/test-rc-heartbeat-guard.sh
#
# Drives rc-heartbeat-guard with a fake `claude` that prints banner frames the
# way `claude remote-control` does (ESC[nA ESC[J at the start of each repaint,
# OSC 8 hyperlinks in session lines), then goes silent or exits.
. "$(dirname "$0")/testlib.sh"
rm "$tmp/bin/sleep"; ln -s "$real_sleep" "$tmp/bin/sleep"   # the timing is the point here
export RC_SILENCE_LIMIT=2

# The guard finds the server as a child of its parent named exactly "claude",
# so the fake must be an executable file called claude.
cat > "$tmp/claude" <<'EOF'
#!/bin/bash
frame() {  # $1 = capacity, $2 = session title (empty for none)
  printf '\e[7A\e[J·✔︎· Connected · proj · master\n'
  printf '    Capacity: %s/8 · New sessions will be created in the current directory\n' "$1"
  [[ -n $2 ]] && printf '    \e]8;;https://claude.ai/code/session_x?from=cli\a%s\e]8;;\a\n' "$2"
  printf 'Continue coding in the Claude mobile app\n'
  printf 'space to show QR code · w to toggle spawn mode\n'
}
reconnecting() { printf '·|· Reconnecting · retrying in 2.2s · disconnected %s\n' "$1"; }
[[ $SCENARIO == blank ]] && { printf '\n\e[0m\n'; frame 1 "S"; printf '\n'; exit 0; }
case $SCENARIO in
  wedged)  for _ in 1 2 3; do frame 1 "Some session"; sleep 0.1; done; sleep 30 ;;
  idle)    frame 1 "Anchor"; frame 0 ""; sleep 5; exit 0 ;;
  repeat)  for _ in 1 2 3 4 5; do frame 1 "Some session"; done
           frame 2 "Some session"; exit 0 ;;
  exitcode) frame 1 "S"; exit 3 ;;
  # Outage: one "Reconnecting" line per retry attempt, nothing in between
  # (measured 2026-10-31: gaps up to 165 s), until the client gives up.
  outage)  frame 1 "S"; reconnecting 0s; sleep 30 ;;
  outage_late) frame 0 ""; reconnecting "1m 58s"; sleep 30 ;;
  recovered) frame 1 "S"; reconnecting 0s; sleep 1
           printf '[09:15:02] Reconnected after 1s\n'; frame 1 "S"; sleep 5; exit 0 ;;
esac
EOF
chmod +x "$tmp/claude"

run() {  # $1 = scenario; prints guard output to $tmp/out, exit code to $tmp/rc
  ( cd "$tmp" && SCENARIO=$1 RC_KEYFRAME_EVERY=${RC_KEYFRAME_EVERY:-3600} timeout 20 bash -c \
      'set -o pipefail; ./claude | "$0" test' "$here/rc-heartbeat-guard" ) > "$tmp/out" 2>&1
  echo $? > "$tmp/rc"
}
count() { grep -c -- "$1" "$tmp/out"; }

# 1. Sessions attached, then silence: the original wedge. Must still be killed.
run wedged
check '[[ $(cat "$tmp/rc") == 75 ]] && grep -q "terminating wedged server" "$tmp/out"' \
  "silent with a session attached -> killed, exit 75"

# 2. Last frame says 0 sessions, then silence: an idle server. Must be left alone.
run idle
check '[[ $(cat "$tmp/rc") == 0 ]] && ! grep -q "terminating" "$tmp/out"' \
  "silent with 0 sessions -> not killed, server exit passes through"

# 3. Identical repaints reach the journal once; a changed line gets through.
run repeat
check '[[ $(count "Some session") == 1 ]]' "repeated session line printed once"
check '[[ $(count "Capacity: 1/8") == 1 && $(count "Capacity: 2/8") == 1 ]]' \
  "changed capacity line printed again"
check '[[ $(count "space to show QR code") == 1 ]]' "static footer printed once"

# 4. With a keyframe due, an unchanged banner is printed in full again.
RC_KEYFRAME_EVERY=0 run repeat
check '[[ $(count "Some session") == 6 ]]' "keyframe reprints the unchanged banner"

# 5. Blank lines (and lines that are only escapes) must not crash the guard.
run blank
check '[[ $(cat "$tmp/rc") == 0 ]] && grep -q "Capacity: 1/8" "$tmp/out"' "blank lines pass, guard survives"

# 6. The server's own exit status still reaches systemd through pipefail.
run exitcode
check '[[ $(cat "$tmp/rc") == 3 ]]' "server exit code passes through"

# 7. Outage: the client exits 0 after 12 min and drops its environment
#    so the guard must stop it first, by its own clock -- no line arrives at
#    the deadline. Silence limit kept out of the way.
RC_SILENCE_LIMIT=60 RC_OUTAGE_LIMIT=3 run outage
check '[[ $(cat "$tmp/rc") == 75 ]] && grep -q "outage" "$tmp/out"' \
  "outage past the limit -> killed, exit 75"

# 8. The outage start comes from the "disconnected" counter, not from when the
#    guard first saw it; and it is acted on with no session attached too.
start=$SECONDS
RC_SILENCE_LIMIT=60 RC_OUTAGE_LIMIT=120 run outage_late
check '[[ $(cat "$tmp/rc") == 75 ]] && (( SECONDS - start < 15 ))' \
  "outage start taken from 'disconnected 1m 58s', idle bridge too"

# 9. A reconnect ends the outage: no kill later on.
RC_SILENCE_LIMIT=60 RC_OUTAGE_LIMIT=3 run recovered
check '[[ $(cat "$tmp/rc") == 0 ]] && ! grep -q "terminating" "$tmp/out"' \
  "reconnected -> outage cleared, not killed"

exit $fail
