#!/usr/bin/env bash
# Token-free installed Claude Code guard for the plan-limit reading.
#
# bin/fm-busy-lib.sh recognizes a worker stopped at its Claude plan's usage limit
# from what Claude Code draws, so only the real binary can prove the wording and
# layout still match. tests/fixtures/fm-claude-plan-limit-render.py launches the
# installed `claude` against a local server that refuses with a limit, using a
# throwaway home and a synthetic token: no model is called, no plan is used, and
# no login is read. Each screen must be recognized with its reset time, and must
# still be recognized with either of its two signals removed where both are drawn.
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

# The screens are independent launches, so they draw at the same time.
python3 -I "$RENDER" five_hour 7200 "$TMP_ROOT/five-hour.txt" & five_pid=$!
python3 -I "$RENDER" five_hour 7200 "$TMP_ROOT/cancelled.txt" $'\033' & cancelled_pid=$!
python3 -I "$RENDER" seven_day 266400 "$TMP_ROOT/weekly.txt" & weekly_pid=$!

rendered() {  # <pid> <label>
  local rc=0
  wait "$1" || rc=$?
  [ "$rc" -eq 0 ] || FAILED="${FAILED:+$FAILED, }$2 (exit $rc)"
}

FAILED=''
rendered "$five_pid" five-hour
rendered "$cancelled_pid" cancelled
rendered "$weekly_pid" weekly
[ -z "$FAILED" ] || fail "claude $CLAUDE_VERSION: no plan-limit screen for $FAILED"

expect_limit() {  # <label> <screen> <kind>
  fm_busy_plan_limit claude "$2" \
    || fail "claude $CLAUDE_VERSION: $1 is no longer recognized as a plan limit:"$'\n'"$2"
  [ "$FM_BUSY_PLAN_LIMIT_KIND" = "$3" ] \
    || fail "claude $CLAUDE_VERSION: $1 read as '$FM_BUSY_PLAN_LIMIT_KIND', expected '$3'"
  [ "$FM_BUSY_PLAN_LIMIT_RESET" != unknown ] \
    || fail "claude $CLAUDE_VERSION: $1 lost its reset time:"$'\n'"$2"
}

five=$(cat "$TMP_ROOT/five-hour.txt")
expect_limit "the waiting screen" "$five" 5-hour
expect_limit "the waiting screen without its notice" "$(printf '%s\n' "$five" | grep -v 'hit your')" usage
expect_limit "the waiting screen without its banner" "$(printf '%s\n' "$five" | grep -v 'limit resets')" 5-hour
pass "claude $CLAUDE_VERSION: a waiting plan limit is recognized with its reset time, by either signal"

expect_limit "the cancelled wait" "$(cat "$TMP_ROOT/cancelled.txt")" 5-hour
pass "claude $CLAUDE_VERSION: a plan limit whose wait was cancelled is still recognized"

weekly=$(cat "$TMP_ROOT/weekly.txt")
assert_contains "$weekly" "Stop and wait for limit to reset" "claude $CLAUDE_VERSION: the long limit no longer opens the options menu"
expect_limit "the options menu" "$weekly" weekly
pass "claude $CLAUDE_VERSION: the plan-limit options menu is recognized with its reset time"
