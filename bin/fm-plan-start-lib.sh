# shellcheck shell=bash
# fm-plan-start-lib.sh - ask the Plan whether a queued task may start.
#
# WHY. A home files and dispatches approved work only (AGENTS.md section 10):
# what the captain asked for, the pieces it breaks into, and bug fixes. An
# idea still waiting for the captain's yes, or one he stopped, must not start
# on its own. The Plan store answers that question with `work-axi may-start
# <key> --json`, which prints {"known":bool,"may_start":bool,"reason":"..."}
# and exits 0 for any readable answer. known:false means the Plan holds no
# such item; may_start:false carries a plain reason.
#
# WHAT RUNS. bin/fm-spawn.sh calls fm_plan_start_check on every FRESH ship or
# scout spawn, before any endpoint, worktree, or record exists, so the
# dispatcher and a person starting work both pass through one check. A
# relaunch of work already under way never asks and is never blocked, and a
# secondmate is not a Plan item, so neither ever asks.
# bin/fm-progress-sweep.sh asks the same question about Queued rows with
# FM_PLAN_START_NO_RECORD=1, which keeps that read from writing anything.
#
# VERDICT. fm_plan_start_check sets FM_PLAN_START_REASON to the plain reason
# behind its answer and returns 0 when the start may proceed (allowed or
# skipped) and 1 when refused; the verdict itself lives in the record line.
# Every answer the check cannot give - work-axi missing, a build without the
# may-start command, an item the Plan does not hold, a call that fails or
# times out - is a skip: the start proceeds exactly as before. The check never
# refuses on its own failure; only the Plan's own may_start:false refuses.
#
# SCOPE. Only an answer about an item this home holds in the Plan is honoured:
# the home's registered label and the item's owning home are compared through
# the Plan's own records. A home the Plan does not list, an item another home
# holds, or an item whose owning home cannot be read is a skip recorded with
# that reason, and the start proceeds exactly as before.
#
# RECORD. Refusals and skips append one JSON line to
# <state-dir>/plan-start-checks.jsonl:
# {"time":...,"task":...,"verdict":"refused"|"skipped","reason":...}. An
# allowed start records nothing. The fresh-spawn caller holds the home's
# task-set lock across the check, so appends need no lock of their own. A
# line that cannot be written is announced on stderr and the start proceeds;
# the record is never the reason work stops.
#
# FM_PLAN_START_UNAVAILABLE is 1 after a skip that would repeat for any other
# item (no Plan for this home, or a call that failed, timed out, or could not
# be read), so a caller asking about many items can stop asking.
#
# Requires bin/fm-timeout-lib.sh and bin/fm-plan-parent-lib.sh, sourced below.
# set -u / set -e safe.

# How long one Plan call may take before the check gives up and skips.
FM_PLAN_START_TIMEOUT=30

# Output global for the sourcing caller: the plain reason behind the answer.
# shellcheck disable=SC2034 # Output global, read by the sourcing caller.
FM_PLAN_START_REASON=
# shellcheck disable=SC2034 # Output global, read by the sourcing caller.
FM_PLAN_START_UNAVAILABLE=0

# shellcheck source=bin/fm-timeout-lib.sh disable=SC1091
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/fm-timeout-lib.sh"
# shellcheck source=bin/fm-plan-parent-lib.sh disable=SC1091
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/fm-plan-parent-lib.sh"

# Append one verdict line for <id> to <state-dir>/plan-start-checks.jsonl.
# Best effort: a line that cannot be written is announced and ignored.
fm_plan_start_record() {  # <state-dir> <task-id> <verdict> <reason>
  local state=$1 id=$2 verdict=$3 reason=$4 log entry now
  [ "${FM_PLAN_START_NO_RECORD:-0}" != 1 ] || return 0
  log="$state/plan-start-checks.jsonl"
  now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  entry=$(jq -cn --arg time "$now" --arg task "$id" --arg verdict "$verdict" \
    --arg reason "$reason" \
    '{time: $time, task: $task, verdict: $verdict, reason: $reason[0:300]}') || {
    echo "warning: the Plan start-check record for $id ($verdict) could not be written" >&2
    return 0
  }
  mkdir -p "$state" 2>/dev/null || {
    echo "warning: the Plan start-check record for $id ($verdict) has no state directory at $state" >&2
    return 0
  }
  if [ -L "$log" ]; then
    echo "warning: refusing to write the Plan start-check log through a symlink ($log)" >&2
    return 0
  fi
  printf '%s\n' "$entry" >> "$log" 2>/dev/null || {
    echo "warning: the Plan start-check record for $id ($verdict) could not be appended to $log" >&2
    return 0
  }
  return 0
}

# Record a skip verdict. fm_plan_start_check calls this and then returns 0,
# so a skipped check never stops the start.
fm_plan_start_skip() {  # <state-dir> <task-id> <reason>
  FM_PLAN_START_REASON=$3
  fm_plan_start_record "$1" "$2" skipped "$3"
}

# Check one start. Returns 0 when the start may proceed (allowed or skipped)
# and 1 when the Plan refuses it. See the header for the verdict globals.
# shellcheck disable=SC2034 # Sets output globals read by the sourcing caller.
fm_plan_start_check() {  # <home> <data-dir> <state-dir> <task-id>
  local home=$1 data=$2 state=$3 id=$4
  local out rc=0 parsed known may_start reason label item item_home show_rc=0 wave_rc=0
  FM_PLAN_START_REASON=
  FM_PLAN_START_UNAVAILABLE=1
  command -v work-axi >/dev/null 2>&1 || {
    fm_plan_start_skip "$state" "$id" "the Plan tool (work-axi) is not installed"
    return 0
  }
  command -v jq >/dev/null 2>&1 || {
    fm_plan_start_skip "$state" "$id" "the Plan check needs jq, which is not installed"
    return 0
  }
  # Only this home's own items are honoured: a home the Plan does not list
  # skips the check with its reason instead of asking about anyone else's.
  if ! label=$(fm_plan_home_label "$home" "$data"); then
    fm_plan_start_skip "$state" "$id" "this home is not in the Plan"
    return 0
  fi
  out=$(fm_run_timed "$FM_PLAN_START_TIMEOUT" work-axi may-start "$id" --json 2>&1) || rc=$?
  case "$rc" in
    0) ;;
    124)
      fm_plan_start_skip "$state" "$id" "the Plan did not answer in time"
      return 0
      ;;
    *)
      if printf '%s' "$out" | grep -Fq 'unknown command'; then
        fm_plan_start_skip "$state" "$id" "this work-axi build has no may-start command"
      else
        fm_plan_start_skip "$state" "$id" \
          "the Plan check failed: $(printf '%s' "$out" | head -n 1 | cut -c1-200)"
      fi
      return 0
      ;;
  esac
  # The two load-bearing fields must both be booleans; anything else is a
  # failed check, never a verdict.
  if ! parsed=$(jq -r '[(.known | type), (.may_start | type)] | . == ["boolean", "boolean"]' \
    <<<"$out" 2>/dev/null) || [ "$parsed" != true ]; then
    fm_plan_start_skip "$state" "$id" "the Plan's may-start answer could not be read"
    return 0
  fi
  known=$(jq -r '.known' <<<"$out" 2>/dev/null)
  may_start=$(jq -r '.may_start' <<<"$out" 2>/dev/null)
  reason=$(jq -r '.reason // empty' <<<"$out" 2>/dev/null)
  if [ "$known" != true ]; then
    FM_PLAN_START_UNAVAILABLE=0
    fm_plan_start_skip "$state" "$id" "the Plan holds no such item${reason:+ ($reason)}"
    return 0
  fi
  # The item must belong to this home: another home's answer, or an answer
  # whose owning home cannot be read, is a skip, never this start's verdict.
  item=$(fm_run_timed "$FM_PLAN_START_TIMEOUT" work-axi show "$id" --json 2>/dev/null) || {
    show_rc=$?
    item=
  }
  item_home=$(jq -r '.home.name // empty' <<<"$item" 2>/dev/null)
  # An idea still waiting for the captain's yes, or stopped, is not an item yet:
  # `show` does not know it, and its owning home is on its wave entry.
  if [ -z "$item_home" ]; then
    item=$(fm_run_timed "$FM_PLAN_START_TIMEOUT" work-axi wave list --all --json 2>/dev/null) || {
      wave_rc=$?
      item=
    }
    item_home=$(jq -r --arg key "$id" 'first(.ideas[]? | select(.key == $key) | .home) // empty' \
      <<<"$item" 2>/dev/null) || wave_rc=1
  fi
  if [ -z "$item_home" ]; then
    # `show` exits nonzero for an item it does not hold, so only its timeout
    # counts as a failed call.
    [ "$show_rc" -eq 124 ] || [ "$wave_rc" -ne 0 ] || FM_PLAN_START_UNAVAILABLE=0
    fm_plan_start_skip "$state" "$id" "the Plan item's owning home could not be read"
    return 0
  fi
  FM_PLAN_START_UNAVAILABLE=0
  if [ "$item_home" != "$label" ]; then
    fm_plan_start_skip "$state" "$id" "the Plan item belongs to another home"
    return 0
  fi
  case "$may_start" in
    true)
      FM_PLAN_START_REASON=${reason:-the Plan allows the start}
      return 0
      ;;
    false)
      FM_PLAN_START_REASON=${reason:-the Plan gave no reason}
      fm_plan_start_record "$state" "$id" refused "$FM_PLAN_START_REASON"
      return 1
      ;;
    *)
      fm_plan_start_skip "$state" "$id" "the Plan's may-start answer could not be read"
      return 0
      ;;
  esac
}