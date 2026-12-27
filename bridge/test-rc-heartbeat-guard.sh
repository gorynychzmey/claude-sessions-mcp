#!/bin/bash
# Run: bash bridge/test-rc-heartbeat-guard.sh
#
# Drives rc-heartbeat-guard with a fake `claude` that prints banner frames the
# way `claude remote-control` does (ESC[nA ESC[J at the start of each repaint,
# OSC 8 hyperlinks in session lines), then goes silent or exits.
. "$(dirname "$0")/testlib.sh"
rm "$tmp/bin/sleep"; ln -s "$real_sleep" "$tmp/bin/sleep"   # the timing is the point here
export RC_SILENCE_LIMIT=2

cat > "$tmp/claude" <<'EOF'
#!/bin/bash
echo $$ > "${0%/*}/server.pid"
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
  # Session titles are free text and may read like the server's own lines.
  title_outage) for _ in 1 2 3; do frame 1 "$TITLE"; sleep 1; done; exit 0 ;;
  log_outage) for _ in 1 2 3; do frame 1 "S"; printf '[09:15:02] Session failed: %s\n' "$TITLE"; sleep 1; done; exit 0 ;;
  title_wedged) frame 1 "$TITLE"; sleep 30 ;;
  title_in_outage) frame 1 "S"; reconnecting 0s; frame 1 "$TITLE" | tail -n +2; sleep 30 ;;
  short_outage) frame 1 "S"; reconnecting 1s; sleep 0.3; frame 1 "S"; exit 0 ;;
  stubborn) trap "" TERM; frame 1 "S"; for _ in {1..300}; do sleep 0.1; done ;;
  steady)  for _ in 1 2 3; do frame 1 "S"; sleep 0.3; done; exit 0 ;;
  back_line)  frame 1 "S"; reconnecting 0s; printf '[09:15:02] Reconnected after 1s\n'; sleep 5; exit 0 ;;
  back_frame) frame 1 "S"; reconnecting 0s; frame 1 "S"; sleep 5; exit 0 ;;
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
for scenario in back_line back_frame; do
  RC_SILENCE_LIMIT=60 RC_OUTAGE_LIMIT=3 run $scenario
  check '[[ $(cat "$tmp/rc") == 0 ]] && ! grep -q "terminating" "$tmp/out"' "...by either line alone: $scenario"
done

# 10. Only the server's own lines count, never the title of a session, whichever
#     of them it resembles.
for TITLE in "Reconnecting bridge: disconnected 12m" "·|· Reconnecting · retrying in 2s · disconnected 12m 1s"; do
  export TITLE
  RC_SILENCE_LIMIT=60 run title_outage
  check '[[ $(cat "$tmp/rc") == 0 ]] && ! grep -q "terminating" "$tmp/out"' "title is no outage: $TITLE"
done
# The same without a link, in the middle of a log line of the server.
RC_SILENCE_LIMIT=60 run log_outage
check '[[ $(cat "$tmp/rc") == 0 ]] && ! grep -q "terminating" "$tmp/out"' "words inside a log line are no outage"
export TITLE="Capacity: 0/8 planning"; run title_wedged
check '[[ $(cat "$tmp/rc") == 75 ]] && grep -q "terminating wedged server" "$tmp/out"' "title is no capacity: $TITLE"
for TITLE in "Reconnected after 1s" "Wi-Fi Connected · notes"; do
  export TITLE
  RC_SILENCE_LIMIT=60 RC_OUTAGE_LIMIT=3 run title_in_outage
  check '[[ $(cat "$tmp/rc") == 75 ]] && grep -q "outage limit" "$tmp/out"' "title does not end an outage: $TITLE"
done

# 11. The user manager may run without a locale, where the glyphs of the status
#     line are several characters each.
LC_ALL=C RC_SILENCE_LIMIT=60 RC_OUTAGE_LIMIT=3 run outage
check '[[ $(cat "$tmp/rc") == 75 ]] && grep -q "outage limit" "$tmp/out"' "outage seen in the C locale"
LC_ALL=C RC_SILENCE_LIMIT=60 RC_OUTAGE_LIMIT=3 run recovered
check '[[ $(cat "$tmp/rc") == 0 ]] && ! grep -q "terminating" "$tmp/out"' "reconnect seen in the C locale"

# 12. A limit the shell cannot count with must not take the server down in a
#     restart loop: the default applies, and the log says so.
for value in 0 5m 300s 08 -5 "" 99999999999999999999; do
  RC_SILENCE_LIMIT="$value" run steady
  check '[[ $(cat "$tmp/rc") == 0 ]] && grep -q "RC_SILENCE_LIMIT.*using 300" "$tmp/out"' "RC_SILENCE_LIMIT='$value': default, and said so"
  RC_SILENCE_LIMIT=60 RC_OUTAGE_LIMIT="$value" run short_outage
  check '[[ $(cat "$tmp/rc") == 0 ]] && grep -q "RC_OUTAGE_LIMIT.*using 600" "$tmp/out"' "RC_OUTAGE_LIMIT='$value': default, and said so"
done
RC_KEYFRAME_EVERY=1h run steady
check '[[ $(cat "$tmp/rc") == 0 ]] && grep -q "RC_KEYFRAME_EVERY.*using 3600" "$tmp/out"' "RC_KEYFRAME_EVERY='1h': default, and said so"
RC_SILENCE_LIMIT=999999999 RC_OUTAGE_LIMIT=600 run steady
check '[[ $(cat "$tmp/rc") == 0 ]] && ! grep -q "using" "$tmp/out"' "valid limits: nothing said"

# 13. The server is found by what it does, writing to the guard, and not by its
#     name: started through `env`, as an npm installation is, it is called
#     after its interpreter.
server_gone() { ! kill -0 "$(cat "$tmp/server.pid")" 2>/dev/null; }
stop() { kill -KILL "$(cat "$1")" 2>/dev/null; }
cp "$tmp/claude" "$tmp/claude.native"
sed -i '1s|.*|#!/usr/bin/env bash|' "$tmp/claude"
run wedged
check '[[ $(cat "$tmp/rc") == 75 ]] && server_gone' "server under the name of its interpreter -> killed, exit 75"
stop "$tmp/server.pid"
cp "$tmp/claude.native" "$tmp/claude"

# 14. Another claude below the same shell, as in a terminal, is not the server.
run_beside() {
  ( cd "$tmp" && SCENARIO=wedged timeout 20 bash -c 'set -o pipefail
      ./other/claude > /dev/null 2>&1 & echo $! > other.pid
      ./claude | "$0" test' "$here/rc-heartbeat-guard" ) > "$tmp/out" 2>&1
  echo $? > "$tmp/rc"
}
mkdir "$tmp/other"; printf '#!/bin/bash\nfor _ in {1..150}; do sleep 0.1; done\n' > "$tmp/other/claude"; chmod +x "$tmp/other/claude"
run_beside
check 'server_gone && kill -0 "$(cat "$tmp/other.pid")"' "a claude that does not write to the guard is left alone"
check '[[ $(cat "$tmp/rc") == 75 ]]' "...and the shell is not ended, as the server has gone"
stop "$tmp/other.pid"; stop "$tmp/server.pid"

# 15. A server that ignores SIGTERM still ends with the guard's own status.
run stubborn
check '[[ $(cat "$tmp/rc") == 75 ]] && server_gone' "server ignoring SIGTERM -> SIGKILL, exit 75"

# 16. The server cannot be found: the shell would wait for it for ever, so the
#     shell is ended, and with it the unit. 143 is SIGTERM; 124 would be the
#     timeout of this test.
mv "$tmp/bin/pgrep" "$tmp/pgrep"; printf '#!/bin/bash\nexit 1\n' > "$tmp/bin/pgrep"; chmod +x "$tmp/bin/pgrep"
run wedged
check '[[ $(cat "$tmp/rc") == 143 ]] && grep -q "ending the shell" "$tmp/out"' "server not found -> the unit's shell ends"
stop "$tmp/server.pid"
# ...but a parent that is not a shell, or not our parent any more, is never
# signalled: a guard whose shell has died is inherited by the user manager.
mkfifo "$tmp/pipe"
( cd "$tmp"; exec 3<> pipe; timeout 15 "$here/rc-heartbeat-guard" test < pipe > out 2>&1; echo $? > rc )
check '[[ $(cat "$tmp/rc") == 75 ]] && ! grep -q "ending the shell" "$tmp/out"' "a parent that is no shell is not signalled"
( cd "$tmp"; exec 3<> pipe
  bash -c '"$0" test < pipe > out 2>&1 & echo $! > guard.pid; sleep 1' "$here/rc-heartbeat-guard"
  for _ in {1..80}; do kill -0 "$(cat guard.pid)" 2>/dev/null || break; sleep 0.1; done )
check '! kill -0 "$(cat "$tmp/guard.pid")" 2>/dev/null && grep -q "no output" "$tmp/out" && ! grep -q "ending the shell" "$tmp/out"' \
  "an orphaned guard signals nobody and ends"
mv "$tmp/pgrep" "$tmp/bin/pgrep"

exit $fail
