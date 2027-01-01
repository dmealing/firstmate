# shellcheck shell=bash
# fm-plan-merge-lib.sh - ask the Plan whether a task's work may be merged.
#
# WHY. In a project with document rules, a feature is not merged without the
# documents it needs, each in the version the captain approved. In many
# projects a merge is live at once, so the question comes before the merge.
# Quarterdeck owns the rule and answers it with
# `work-axi may-merge <key> --json`, which prints
# {"known":bool,"may_merge":bool,"reason":"..."} and exits 0 for any readable
# answer. A Plan whose projects have no rules always answers yes.
#
# WHAT RUNS. bin/fm-pr-merge.sh and bin/fm-merge-local.sh call
# fm_plan_merge_check once, right after the check for a captain's hold.
#
# VERDICT. fm_plan_merge_check returns 0 when the merge may go on and 1, with
# the reason on stderr, when it may not:
#   the Plan says yes                                         goes on
#   the Plan says no                                          stops
#   the Plan does not know this task, or this home has no Plan,
#   or work-axi is not installed or has no may-merge command  goes on
#   any other answer, or none in FM_PLAN_MERGE_TIMEOUT        stops
# The last line is the other way round from bin/fm-plan-start-lib.sh on
# purpose: work that started can still be stopped, a merge may be live at once.
#
# RECORD. Every answer but a yes appends one JSON line to
# <state-dir>/plan-merge-checks.jsonl:
# {"time":...,"task":...,"verdict":"refused"|"unread"|"skipped","reason":...}.
# A line that cannot be written is announced and never changes the verdict.
#
# Requires bin/fm-timeout-lib.sh and bin/fm-plan-parent-lib.sh, sourced below.
# set -u / set -e safe.

# How long the Plan may take to answer, in seconds.
FM_PLAN_MERGE_TIMEOUT=${FM_PLAN_MERGE_TIMEOUT:-30}

# shellcheck source=bin/fm-timeout-lib.sh disable=SC1091
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/fm-timeout-lib.sh"
# shellcheck source=bin/fm-plan-parent-lib.sh disable=SC1091
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/fm-plan-parent-lib.sh"

fm_plan_merge_record() {  # <state-dir> <task-id> <verdict> <reason>
  local log="$1/plan-merge-checks.jsonl" entry
  if [ ! -L "$log" ] \
    && entry=$(jq -cn --arg task "$2" --arg verdict "$3" --arg reason "$4" \
      '{time: (now | todate), task: $task, verdict: $verdict, reason: $reason[0:300]}' 2>/dev/null) \
    && printf '%s\n' "$entry" 2>/dev/null >> "$log"; then
    return 0
  fi
  printf 'warning: the Plan merge-check record for %s (%s) could not be written to %s\n' "$2" "$3" "$log" >&2
}

# Stop the merge because the Plan gave no answer that can be read.
fm_plan_merge_unread() {  # <state-dir> <task-id> <why>
  printf 'error: could not read the Plan; try again. Task %s was not merged (%s)\n' "$2" "$3" >&2
  fm_plan_merge_record "$1" "$2" unread "$3"
  return 1
}

fm_plan_merge_check() {  # <home> <data-dir> <state-dir> <task-id>
  local home=$1 data=$2 state=$3 id=$4 config out answer reason rc=0
  command -v work-axi >/dev/null 2>&1 || {
    fm_plan_merge_record "$state" "$id" skipped "the Plan tool (work-axi) is not installed"
    return 0
  }
  # Without jq, or with a config that cannot be read, fm_plan_home_label would
  # call a home that is in the Plan one that is not.
  config=${QUARTERDECK_HOME:-${XDG_DATA_HOME:-${HOME:-}/.local/share}/firstmate-quarterdeck}/config.json
  if [ -e "$config" ] && ! jq -e 'type == "object"' "$config" >/dev/null 2>&1; then
    fm_plan_merge_unread "$state" "$id" "Quarterdeck's config.json cannot be read"
    return 1
  fi
  if ! fm_plan_home_label "$home" "$data" >/dev/null; then
    fm_plan_merge_record "$state" "$id" skipped "this home is not in the Plan"
    return 0
  fi
  # work-axi prints its errors on stdout; stderr holds only runtime warnings.
  out=$(fm_run_timed "$FM_PLAN_MERGE_TIMEOUT" work-axi may-merge "$id" --json 2>/dev/null) || rc=$?
  case "$rc:$out" in
    0:*) ;;
    2:*'unknown command may-merge'*)
      fm_plan_merge_record "$state" "$id" skipped "this work-axi has no may-merge command"
      return 0
      ;;
    124:*)
      fm_plan_merge_unread "$state" "$id" "no answer in $FM_PLAN_MERGE_TIMEOUT seconds"
      return 1
      ;;
    *)
      fm_plan_merge_unread "$state" "$id" "work-axi may-merge failed: $(printf '%s' "$out" | head -n 1 | cut -c1-200)"
      return 1
      ;;
  esac
  answer=$(jq -rs 'if length == 1 and (.[0] | (.known | type) == "boolean" and (.may_merge | type) == "boolean")
    then .[0] | if .may_merge and .known then "yes" elif .known then "no" else "unknown" end
    else error("unreadable") end' <<<"$out" 2>/dev/null) || answer=
  reason=$(jq -r '.reason // "" | tostring' <<<"$out" 2>/dev/null) || reason=
  case "$answer" in
    yes) return 0 ;;
    unknown)
      fm_plan_merge_record "$state" "$id" skipped "the Plan does not hold this task"
      return 0
      ;;
    no)
      reason=${reason:-the Plan gave no reason}
      printf 'error: %s\n' "$reason" >&2
      fm_plan_merge_record "$state" "$id" refused "$reason"
      return 1
      ;;
  esac
  fm_plan_merge_unread "$state" "$id" "the answer of work-axi may-merge cannot be read"
}
