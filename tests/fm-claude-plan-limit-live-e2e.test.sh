#!/usr/bin/env bash
# Token-free installed Claude Code guard for the plan-limit reading.
#
# bin/fm-busy-lib.sh recognizes a worker stopped at its Claude plan's usage limit
# from what Claude Code draws, so only the real binary can prove the wording and
# layout still match. tests/fixtures/fm-claude-plan-limit-render.py launches the
# installed `claude` against a local server that refuses with a limit, using a
# throwaway home and a synthetic token: no model is called, no plan is used, and
# no login is read. Each screen must be recognized by its notice, with a reset time
# that the library can place in the future.
#
# Enabled by default wherever claude and python3 are installed; an undrawn limit
# always fails, because a reworded screen looks the same as a missing one.
# FM_CLAUDE_PLAN_LIMIT_LIVE=1 also makes an absent tool a failure, and =0 skips.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

fm_live_gate default-on FM_CLAUDE_PLAN_LIMIT_LIVE claude python3

# shellcheck source=bin/fm-busy-lib.sh
. "$ROOT/bin/fm-busy-lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-claude-plan-limit)
CLAUDE_VERSION=$(claude --version 2>/dev/null | head -n 1)
RENDER="$ROOT/tests/fixtures/fm-claude-plan-limit-render.py"

NOW=$(date +%s)
# The screens are independent launches, so they draw at the same time.
python3 -I "$RENDER" five_hour 7200 "$TMP_ROOT/five-hour.txt" & five_pid=$!
python3 -I "$RENDER" --after-tool five_hour 7200 "$TMP_ROOT/after-tool.txt" & tool_pid=$!
python3 -I "$RENDER" five_hour 7200 "$TMP_ROOT/cancelled.txt" $'\033' & cancelled_pid=$!
python3 -I "$RENDER" seven_day 266400 "$TMP_ROOT/weekly.txt" & weekly_pid=$!

rendered() {  # <pid> <label>
  local rc=0
  wait "$1" || rc=$?
  [ "$rc" -eq 0 ] || FAILED="${FAILED:+$FAILED, }$2 (exit $rc)"
}

FAILED=''
rendered "$five_pid" five-hour
rendered "$tool_pid" after-tool
rendered "$cancelled_pid" cancelled
rendered "$weekly_pid" weekly
[ -z "$FAILED" ] || fail "claude $CLAUDE_VERSION: no plan-limit screen for $FAILED"

# A turn-end record written now, as Claude's StopFailure hook writes it.
gen=$("$ROOT/bin/fm-busy-event.sh" arm "$TMP_ROOT" worker)
"$ROOT/bin/fm-busy-event.sh" apply "$TMP_ROOT" worker idle --gen "$gen" --source claude-hook --event stop-failure

expect_limit() {  # <label> <screen> <kind>
  fm_busy_task_plan_limit "$TMP_ROOT" worker claude "$2" "$NOW" \
    || fail "claude $CLAUDE_VERSION: $1 is no longer recognized as a plan limit:"$'\n'"$2"
  [ "$FM_BUSY_PLAN_LIMIT_KIND" = "$3" ] \
    || fail "claude $CLAUDE_VERSION: $1 read as '$FM_BUSY_PLAN_LIMIT_KIND', expected '$3'"
  [ "$FM_BUSY_PLAN_LIMIT_RESET" != unknown ] \
    || fail "claude $CLAUDE_VERSION: $1 lost its reset time:"$'\n'"$2"
  ! fm_busy_task_plan_limit "$TMP_ROOT" worker claude "$2" "$((NOW + 5 * 86400))" \
    || fail "claude $CLAUDE_VERSION: $1 still reads as a plan limit after its reset"
}

expect_limit "the waiting screen" "$(cat "$TMP_ROOT/five-hour.txt")" 5-hour
pass "claude $CLAUDE_VERSION: a waiting plan limit is recognized until its reset time"

tool=$(cat "$TMP_ROOT/after-tool.txt")
assert_contains "$tool" "Wrote 1 line to" "claude $CLAUDE_VERSION: the stubbed tool call was not drawn"
expect_limit "a limit reached after a tool call" "$tool" 5-hour
pass "claude $CLAUDE_VERSION: a plan limit drawn under a tool's output is recognized"

expect_limit "the cancelled wait" "$(cat "$TMP_ROOT/cancelled.txt")" 5-hour
pass "claude $CLAUDE_VERSION: a plan limit whose wait was cancelled is still recognized"

weekly=$(cat "$TMP_ROOT/weekly.txt")
assert_contains "$weekly" "Stop and wait for limit to reset" "claude $CLAUDE_VERSION: the long limit no longer opens the options menu"
expect_limit "the options menu" "$weekly" weekly
pass "claude $CLAUDE_VERSION: the plan-limit options menu is recognized with its reset time"
