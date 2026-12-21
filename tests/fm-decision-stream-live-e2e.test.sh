#!/usr/bin/env bash
# Opt-in credentialed live guard for what a dispatcher decision ran
# (bin/fm-supervision-engine-lib.sh, FM_SUPERVISION_ENGINE_STREAM).
#
# The journal line of a killed decision attempt is read from the events Claude
# Code writes as they happen, so a release that changes them would leave the line
# empty without an error. Proves with the real installed Claude Code that a turn
# killed while a command runs leaves that command, marked cut off, that an
# earlier one is there unmarked and a read is left out, and that a turn that ends
# still gives a result the caller can read. Two short turns on a small model.
# tests/fm-dispatcher-recovery.test.sh covers the rest with a stub.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

fm_live_gate opt-in FM_DECISION_STREAM_LIVE_E2E claude jq perl

VERSION=$(claude --version 2>/dev/null | head -n 1)
LAB=$(fm_test_tmproot fm-decision-stream-live)
turn=
stop_lab() {
  [ -z "$turn" ] || kill -KILL "$turn" 2>/dev/null
  [ ! -s "$LAB/pid" ] || kill -KILL "$(head -n 1 "$LAB/pid")" 2>/dev/null
  fm_test_cleanup
}
trap stop_lab EXIT
mkdir -p "$LAB/state"
export FM_ROOT="$ROOT" FM_HOME="$LAB" STATE="$LAB/state" FM_SUPERVISION_ENGINE_STREAM="$LAB/stream"
unset FM_SUPERVISION_ENGINE_CLAUDE_BIN FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE
# shellcheck source=bin/fm-wake-lib.sh
. "$ROOT/bin/fm-wake-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$ROOT/bin/fm-timeout-lib.sh"
# shellcheck source=bin/fm-supervision-engine-lib.sh
. "$ROOT/bin/fm-supervision-engine-lib.sh"

ask() {  # <message>
  printf '%s\n' "$1" > "$LAB/message"
  fm_supervision_engine_turn claude "${FM_DECISION_STREAM_LIVE_MODEL:-haiku}" "$LAB/prompt" "$LAB/message" \
    "$(uuidgen 2>/dev/null || cat /proc/sys/kernel/random/uuid)" new 120 "$LAB/result" "$LAB/errors" "$LAB/pid"
}
printf 'You are a test. Do exactly what is asked with the Bash tool, one call for each command.\n' > "$LAB/prompt"

ask "Run \`ls $LAB\`, then \`touch $LAB/made\`. Then answer: finished." || fail "$VERSION: the turn failed: $(cat "$LAB/errors")"
[ -e "$LAB/made" ] || fail "$VERSION: the model did not run the command"
[ "$(jq -r .type "$LAB/result")" = result ] || fail "$VERSION: the last result event is not where the caller reads it"
ran=$(fm_supervision_engine_commands "$LAB/stream")
echo "# a turn that ended: $ran"
assert_equals "[\"touch $LAB/made\"]" "$ran" "$VERSION: what an ended turn ran was read wrongly"

: > "$LAB/stream"
ask "Run \`touch $LAB/second\`, then \`touch $LAB/third && sleep 50\`. Then answer: finished." &
turn=$!
i=0
until [ -e "$LAB/third" ]; do
  i=$((i + 1))
  [ "$i" -lt 900 ] || fail "$VERSION: the model never reached the long command: $(cat "$LAB/errors")"
  sleep 0.1
done
kill -KILL "$turn" "$(head -n 1 "$LAB/pid")" 2>/dev/null
wait "$turn" 2>/dev/null
turn=
ran=$(fm_supervision_engine_commands "$LAB/stream")
echo "# a turn that was killed: $ran"
assert_equals "[\"touch $LAB/second\",\"touch $LAB/third && sleep 50 (cut off, may have acted)\"]" "$ran" "$VERSION: what a killed turn ran was read wrongly"
pass "decision stream live ($VERSION): an ended and a killed turn both leave the commands they ran"
