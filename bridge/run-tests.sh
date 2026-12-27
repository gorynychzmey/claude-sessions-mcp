#!/bin/bash
# Run: npm run test:bridge   (or: bash bridge/run-tests.sh)
#
# Syntax check of every bridge script, then every test-*.sh. Needs neither
# systemd nor claude; see testlib.sh for how the tests are kept off the real ones.
set -u
here="$(cd "$(dirname "$0")" && pwd)"
failed=()

for script in "$here"/*; do
    [[ -f "$script" ]] || continue
    [[ "$(head -c 2 "$script")" == '#!' || "$script" == *.sh ]] || continue
    bash -n "$script" || failed+=("bash -n $(basename "$script")")
done
for test in "$here"/test-*.sh; do
    echo "== $(basename "$test")"
    bash "$test" || failed+=("$(basename "$test")")
done

if (( ${#failed[@]} )); then
    printf 'FAILED: %s\n' "${failed[@]}" >&2
    exit 1
fi
echo "all bridge tests passed"
