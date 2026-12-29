# shellcheck shell=bash
# fm-plan-start-lib.sh - ask the Plan whether a task may start or relaunch.
#
# WHY. A home files and dispatches approved work only (AGENTS.md section 10):
# what the captain asked for, the pieces it breaks into, and bug fixes. An
# idea still waiting for the captain's yes, work below the Later line, or work
# stopped by an open Plan hold on the task, its epic, or its initiative, must
# not start on its own; begun work below the Later line must not relaunch
# either.
# The Plan store answers approval and the Later line with
# `work-axi may-start <key> --json`, which prints
# {"known":bool,"may_start":bool,"reason":"..."} and exits 0 for any readable
# answer, and exposes open holds on the item (`.holds` with
# `released_at == null`) and its ancestors (`.holdsAbove`) in `work-axi show
# <key> --json`.
#
# HOLDS. fm_plan_show_hold_reason is the single owner of the Plan hold rule,
# shared by fm_plan_start_check (spawn/sweep) and fm_plan_ready_held_ids
# (bin/fm-tasks-axi.sh ready) so both always give one answer. Any open hold
# on the task, its epic, or its initiative whose kind is not `capacity` stops
# the start and leaves the task out of `ready`, naming what is on hold and its
# reason, provided the hold has no `until` date or its `until` date is strictly
# after today's local calendar date (YYYY-MM-DD, the same day rule `tasks-axi
# ready` uses: inactive on and after `until`). A `capacity` hold ("Waits its
# turn") never refuses a start and never hides a task from `ready`; a
# `capacity` hold paired with any other active open kind still stops it.
#
# WHAT RUNS. bin/fm-spawn.sh calls fm_plan_start_check on every FRESH ship or
# scout spawn, before any endpoint, worktree, or record exists, so the
# dispatcher and a person starting work both pass through one check.
# bin/fm-control.sh <id> relaunch calls fm_plan_relaunch_check on a ship or
# scout before anything is touched, and direct bin/fm-spawn.sh --relaunch calls
# it when not driven by bin/fm-control.sh (so a relaunch never asks a second
# time after its old worker was stopped). fm_plan_relaunch_check refuses ONLY
# a job below the line in the Plan: `work-axi may-start` answers
# `may_start: false` and either its `.reason` says `below the line in the Plan`
# (case-insensitively), or, because `may-start` gives another reason first,
# `work-axi show` puts it below the Plan's own line (fm_plan_item_is_later).
# A Plan hold or any other reason for a no never blocks a relaunch, and a
# secondmate is not a Plan item and never asks.
# bin/fm-progress-sweep.sh asks the same start question about Queued rows with
# FM_PLAN_START_NO_RECORD=1, which keeps that read from writing anything.
# bin/fm-tasks-axi.sh `ready` and the bin/fm-session-start.sh digest call
# fm_plan_ready_held_ids to omit tasks stopped by an open non-capacity Plan
# hold: one `work-axi list` finds ready rows whose `waiting_on` is `hold`,
# `person`, or `dependency`, or whose `stage` is `building`, `validating`, or
# `review`, and `work-axi show` + fm_plan_show_hold_reason decides each
# candidate. FM_PLAN_READY_TIMEOUT bounds that whole filter, in seconds.
#
# VERDICT. fm_plan_start_check and fm_plan_relaunch_check set
# FM_PLAN_START_REASON to the plain reason behind their answer and return 0
# when the start or relaunch may proceed (allowed or skipped) and 1 when
# refused; the verdict itself lives in the record line. Every answer the check
# cannot give - work-axi missing, a build without the may-start command, an
# item the Plan does not hold, a call that fails or times out - is a skip: the
# start or relaunch proceeds exactly as before. When the Plan cannot be read
# (failed, timed-out, or unreadable output), a warning goes to stderr while
# the start, relaunch, or row proceeds; only the Plan's own refusal or open
# non-capacity hold (start), or the Plan's Later-line refusal (relaunch), stops
# it.
#
# SCOPE. This home must be listed in the Plan (a home the Plan does not list
# skips the check with that reason). Once it is, the Plan's answer and open
# non-capacity holds are honoured whichever estate owns the item.
#
# RECORD. Refusals and skips from starts and relaunches append one JSON line to
# <state-dir>/plan-start-checks.jsonl:
# {"time":...,"task":...,"verdict":"refused"|"skipped","reason":...}. An
# allowed start or relaunch records nothing. Each line is short (reason capped
# at 300 chars) and written with a single O_APPEND write, so concurrent fresh
# starts and relaunches do not interleave bytes. A line that cannot be written
# is announced on stderr and the start or relaunch proceeds; the record is
# never the reason work stops.
#
# FM_PLAN_START_UNAVAILABLE is 1 after a skip that would repeat for any other
# item (no Plan for this home, or a call that failed, timed out, or could not
# be read), so a caller asking about many items can stop asking.
#
# Requires bin/fm-timeout-lib.sh and bin/fm-plan-parent-lib.sh, sourced below.
# set -u / set -e safe.

# How long one Plan call may take before the check gives up and skips.
FM_PLAN_START_TIMEOUT=30
# How long all the Plan calls of one ready-list filter may take together.
FM_PLAN_READY_TIMEOUT=${FM_PLAN_READY_TIMEOUT:-20}

# Output global for the sourcing caller: the plain reason behind the answer.
# shellcheck disable=SC2034 # Output global, read by the sourcing caller.
FM_PLAN_START_REASON=
# shellcheck disable=SC2034 # Output global, read by the sourcing caller.
FM_PLAN_START_UNAVAILABLE=0
# Output global set by fm_plan_show_hold_reason when a blocking hold is found.
FM_PLAN_HOLD_REASON=

# shellcheck source=bin/fm-timeout-lib.sh disable=SC1091
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/fm-timeout-lib.sh"
# shellcheck source=bin/fm-plan-parent-lib.sh disable=SC1091
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/fm-plan-parent-lib.sh"

# Inspect a `work-axi show <id> --json` payload for an active non-capacity hold
# on the task itself (.holds with released_at == null) or any epic/initiative
# above it (.holdsAbove). Capacity holds ("Waits its turn") never block; any
# other open hold kind does, even alongside a capacity hold, while it has no
# `until` date or its `until` date is strictly after today's local calendar
# date (YYYY-MM-DD, matching `tasks-axi ready`: inactive on and after `until`).
#   0: blocking hold found; FM_PLAN_HOLD_REASON names what is held and why.
#   1: readable JSON with no blocking non-capacity hold.
#   2: payload could not be read as a valid show JSON object.
fm_plan_show_hold_reason() {  # <show-json> [<task-id>]
  local json=$1 id=${2:-} today out rc=0
  FM_PLAN_HOLD_REASON=
  today=$(date +%Y-%m-%d)
  out=$(jq -rs --arg id "$id" --arg today "$today" '
    def clean: tostring | gsub("[\r\n\t]+"; " ") | gsub("^ +| +$"; "");
    def active_hold:
      type == "object"
      and (.released_at // null) == null
      and ((.kind // "") != "capacity")
      and (
        (if (.until | type) == "string" then (.until | clean) else "" end) as $u
        | ($u == "")
          or (($u | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}$")) | not)
          or ($u > $today)
      );
    if length != 1 or (.[0] | type != "object")
      or (.[0].holds != null and (.[0].holds | type) != "array")
      or (.[0].holdsAbove != null and (.[0].holdsAbove | type) != "array")
    then
      error("unreadable show json")
    else
      .[0]
      | ((.item.key // $id) | clean) as $item_key
      | (
          [ (.holds // [])[]
            | select(active_hold)
            | {
                level: "task",
                key: $item_key,
                name: "",
                reason: ((.reason // "") | clean)
              }
          ]
          + [ (.holdsAbove // [])[]
            | select(active_hold)
            | {
                level: ((.level // "group") | clean),
                key: ((.key // "") | clean),
                name: ((.name // "") | clean),
                reason: ((.reason // "") | clean)
              }
          ]
        )
      | if length == 0 then empty
        else
          .[0]
          | (if .level == "task" then
               if .key != "" then "task " + .key else "task" end
             else
               if .name != "" and .key != "" and .name != .key then
                 .level + " " + .name + " (" + .key + ")"
               elif .name != "" then
                 .level + " " + .name
               elif .key != "" then
                 .level + " " + .key
               else
                 .level
               end
             end) as $subject
          | if .reason != "" then
              $subject + " is on hold: " + .reason
            else
              $subject + " is on hold (no reason given)"
            end
        end
    end
  ' <<<"$json" 2>/dev/null) || rc=$?
  [ "$rc" -eq 0 ] || return 2
  if [ -n "$out" ]; then
    FM_PLAN_HOLD_REASON=$out
    return 0
  fi
  return 1
}

# Run one Plan call within what is left before <deadline> (in $SECONDS).
# Returns 124 without running it when nothing is left.
fm_plan_run_by() {  # <deadline> <command...>
  local left=$(($1 - SECONDS))
  shift
  [ "$left" -gt 0 ] || return 124
  fm_run_timed "$left" "$@"
}

# Print newline-separated task ids from <ready-ids> that are stopped by an open
# non-capacity Plan hold on the task, its epic, or its initiative. Calls
# `work-axi list` once and runs `work-axi show` + fm_plan_show_hold_reason only
# on candidate ready rows (see the header). All calls share one
# FM_PLAN_READY_TIMEOUT deadline, with the home-name lookup capped at half of
# FM_PLAN_READY_TIMEOUT so `list` still gets its time. If the Plan cannot be
# read (list or show fails, times out, or is malformed), warns once on stderr
# and keeps the affected rows in the ready list; after a timeout no further
# `show` runs.
fm_plan_ready_held_ids() {  # <home> <data-dir> <ready-ids>
  local home=$1 data=$2 ready_ids=$3
  local label label_timeout list_out list_rc=0 candidates cid show_out show_rc show_home hold_rc why='' unread=''
  local deadline=$((SECONDS + FM_PLAN_READY_TIMEOUT))
  [ -n "$ready_ids" ] || return 0
  label_timeout=$((FM_PLAN_READY_TIMEOUT / 2))
  [ "$label_timeout" -ge 1 ] || label_timeout=1
  label=$(FM_PLAN_HOME_LABEL_TIMEOUT=$label_timeout fm_plan_home_label "$home" "$data") || return 0
  list_out=$(fm_plan_run_by "$deadline" work-axi list --home "$label" --level task --json 2>&1) || list_rc=$?
  case "$list_rc" in
    0)
      if ! candidates=$(jq -rs --arg ids "$ready_ids" '
        ($ids | split("\n") | map(select(length > 0)) | map({(.): true}) | add // {}) as $want
        | if length != 1 or (.[0] | type != "object" or (.items | type) != "array")
          then error("unreadable list json") else .[0].items[] end
        | select(type == "object"
            and (.key | type) == "string"
            and ($want[.key] == true)
            and (.waiting_on == "hold" or .waiting_on == "person" or .waiting_on == "dependency"
              or .stage == "building" or .stage == "validating" or .stage == "review"))
        | .key
      ' <<<"$list_out" 2>/dev/null); then
        why="the Plan's list answer could not be read"
      fi
      ;;
    124) why="the Plan did not answer in time" ;;
    *) why="work-axi list failed: $(printf '%s' "$list_out" | head -n 1 | cut -c1-200)" ;;
  esac
  if [ -n "$why" ]; then
    printf 'fm-tasks-axi: warning: could not read the Plan (%s); listing ready tasks without Plan hold filtering\n' "$why" >&2
    return 0
  fi
  while IFS= read -r cid; do
    [ -n "$cid" ] || continue
    show_rc=0
    show_out=$(fm_plan_run_by "$deadline" work-axi show "$cid" --json 2>&1) || show_rc=$?
    if [ "$show_rc" -eq 124 ]; then
      why="the Plan did not answer in time"
      unread="$unread $cid"
      break
    elif [ "$show_rc" -ne 0 ]; then
      why="work-axi show failed: $(printf '%s' "$show_out" | head -n 1 | cut -c1-200)"
      unread="$unread $cid"
      continue
    fi
    show_home=$(jq -r '.home.name // empty' <<<"$show_out" 2>/dev/null) || show_home=
    if [ -n "$show_home" ] && [ "$show_home" != "$label" ]; then
      continue
    fi
    hold_rc=0
    fm_plan_show_hold_reason "$show_out" "$cid" || hold_rc=$?
    case "$hold_rc" in
      0) printf '%s\n' "$cid" ;;
      1) ;;
      *)
        why="the Plan's show answer could not be read"
        unread="$unread $cid"
        ;;
    esac
  done <<<"$candidates"
  [ -z "$unread" ] ||
    printf 'fm-tasks-axi: warning: could not read the Plan for%s (%s); keeping unchecked rows in the ready list\n' "$unread" "$why" >&2
  return 0
}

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

# Record a skip because the Plan could not be read, and say so on stderr.
fm_plan_start_unread() {  # <state-dir> <task-id> <reason> [<action>]
  printf 'warning: could not read the Plan for %s (%s); proceeding with %s\n' "$2" "$3" "${4:-start}" >&2
  fm_plan_start_skip "$1" "$2" "$3"
}

# 0 when a `work-axi may-start` refusal reason says the item is below the
# Later line in the Plan. `may-start` owns ancestor line inheritance across
# task, epic, and initiative, so checking its refusal reason catches jobs
# placed below the line directly or through a Later epic or initiative without
# blocking on holds or other non-line refusals.
fm_plan_reason_is_below_line() {  # <reason>
  local lower
  lower=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')
  case "$lower" in
    *"below the line in the plan"*) return 0 ;;
  esac
  return 1
}

# Walk `work-axi show` from <task-id> up its parents, applying the Plan's own
# line: a job that is closed, landed (merged, accepted, live), or in group
# `next` and marked "Do this next" (priority 0) is not below it; otherwise any
# group but `next`, on the job or a parent, is below it. A dropped parent hands
# nothing down. All calls share one FM_PLAN_START_TIMEOUT deadline.
#   0: the job is below the line; FM_PLAN_START_REASON says why.
#   1: the job is not below the line.
#   2: the Plan could not be read, or the parents do not end.
#   124: the Plan did not answer in time.
fm_plan_item_is_later() {  # <task-id>
  local key=$1 out row place rc depth deadline=$((SECONDS + FM_PLAN_START_TIMEOUT))
  for depth in 1 2 3 4 5 6 7 8; do
    rc=0
    out=$(fm_plan_run_by "$deadline" work-axi show "$key" --json 2>/dev/null) || rc=$?
    [ "$rc" -ne 124 ] || return 124
    [ "$rc" -eq 0 ] || return 2
    row=$(jq -r --argjson depth "$depth" '
      ($depth == 1) as $job |
      if (.item.plan_group | type) != "string" or (.parent != null and (.parent.key | type) != "string")
      then error("unreadable show json")
      else
        [ (if $job and (.item.closed_as != null or (.item.stage | . == "merged" or . == "accepted" or . == "live")) then "above"
           elif ($job | not) and .item.closed_as == "dropped" then "above"
           elif .item.plan_group != "next" then "below"
           elif $job and .item.priority == 0 then "above"
           else "up" end),
          (.parent.key // "") ] | @tsv
      end' <<<"$out" 2>/dev/null) || return 2
    [ -n "$row" ] || return 2
    IFS=$'\t' read -r place key <<<"$row"
    [ "$place" != above ] || return 1
    if [ "$place" = below ]; then
      if [ "$depth" -eq 1 ]; then
        FM_PLAN_START_REASON="it is Later, below the line in the Plan"
      else
        FM_PLAN_START_REASON="it is in a Later group, below the line in the Plan"
      fi
      return 0
    fi
    [ -n "$key" ] || return 1
  done
  return 2
}

# Shared implementation for fm_plan_start_check (mode=start) and
# fm_plan_relaunch_check (mode=relaunch). Returns 0 when the action may proceed
# (allowed or skipped) and 1 when the Plan refuses it.
# shellcheck disable=SC2034 # Sets output globals read by the sourcing caller.
fm_plan_check() {  # <mode: start|relaunch> <home> <data-dir> <state-dir> <task-id>
  local mode=$1 home=$2 data=$3 state=$4 id=$5
  local out rc=0 parsed known may_start reason item show_rc=0 hold_rc=2 later_rc=0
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
  # A home the Plan does not list skips the check with its reason instead of
  # asking about a Plan store it does not belong to.
  if ! fm_plan_home_label "$home" "$data" >/dev/null; then
    fm_plan_start_skip "$state" "$id" "this home is not in the Plan"
    return 0
  fi
  out=$(fm_run_timed "$FM_PLAN_START_TIMEOUT" work-axi may-start "$id" --json 2>&1) || rc=$?
  case "$rc" in
    0) ;;
    124)
      fm_plan_start_unread "$state" "$id" "the Plan did not answer in time" "$mode"
      return 0
      ;;
    *)
      if printf '%s' "$out" | grep -Fq 'unknown command'; then
        fm_plan_start_skip "$state" "$id" "this work-axi build has no may-start command"
      else
        fm_plan_start_unread "$state" "$id" \
          "the Plan check failed: $(printf '%s' "$out" | head -n 1 | cut -c1-200)" "$mode"
      fi
      return 0
      ;;
  esac
  # The two load-bearing fields must both be booleans; anything else is a
  # failed check, never a verdict.
  if ! parsed=$(jq -r '[(.known | type), (.may_start | type)] | . == ["boolean", "boolean"]' \
    <<<"$out" 2>/dev/null) || [ "$parsed" != true ]; then
    fm_plan_start_unread "$state" "$id" "the Plan's may-start answer could not be read" "$mode"
    return 0
  fi
  known=$(jq -r '.known' <<<"$out" 2>/dev/null) || known=
  may_start=$(jq -r '.may_start' <<<"$out" 2>/dev/null) || may_start=
  reason=$(jq -r '.reason // empty' <<<"$out" 2>/dev/null) || reason=
  if [ "$known" != true ]; then
    FM_PLAN_START_UNAVAILABLE=0
    fm_plan_start_skip "$state" "$id" "the Plan holds no such item${reason:+ ($reason)}"
    return 0
  fi
  if [ "$mode" = relaunch ]; then
    FM_PLAN_START_UNAVAILABLE=0
    case "$may_start" in
      false)
        if fm_plan_reason_is_below_line "$reason"; then
          FM_PLAN_START_REASON=$reason
          fm_plan_start_record "$state" "$id" refused "$FM_PLAN_START_REASON"
          return 1
        fi
        fm_plan_item_is_later "$id" || later_rc=$?
        case "$later_rc" in
          0)
            fm_plan_start_record "$state" "$id" refused "$FM_PLAN_START_REASON"
            return 1
            ;;
          1) FM_PLAN_START_REASON=${reason:-the Plan allows the relaunch} ;;
          124) fm_plan_start_unread "$state" "$id" "the Plan did not answer in time" relaunch ;;
          *) fm_plan_start_unread "$state" "$id" "the Plan's show answer could not be read" relaunch ;;
        esac
        return 0
        ;;
      true)
        FM_PLAN_START_REASON=${reason:-the Plan allows the relaunch}
        return 0
        ;;
      *)
        fm_plan_start_unread "$state" "$id" "the Plan's may-start answer could not be read" relaunch
        return 0
        ;;
    esac
  fi
  # Fresh start: honour the Plan's answer and open non-capacity holds whichever
  # estate owns the item.
  case "$may_start" in
    true)
      item=$(fm_run_timed "$FM_PLAN_START_TIMEOUT" work-axi show "$id" --json 2>/dev/null) || {
        show_rc=$?
        item=
      }
      if [ "$show_rc" -eq 124 ]; then
        fm_plan_start_unread "$state" "$id" "the Plan did not answer in time" start
        return 0
      fi
      if [ "$show_rc" -ne 0 ] || [ -z "$item" ]; then
        fm_plan_start_unread "$state" "$id" "the Plan's show answer could not be read" start
        return 0
      fi
      FM_PLAN_START_UNAVAILABLE=0
      hold_rc=0
      fm_plan_show_hold_reason "$item" "$id" || hold_rc=$?
      case "$hold_rc" in
        0)
          FM_PLAN_START_REASON=$FM_PLAN_HOLD_REASON
          fm_plan_start_record "$state" "$id" refused "$FM_PLAN_START_REASON"
          return 1
          ;;
        1) ;;
        *)
          fm_plan_start_unread "$state" "$id" "the Plan's show answer could not be read" start
          return 0
          ;;
      esac
      FM_PLAN_START_REASON=${reason:-the Plan allows the start}
      return 0
      ;;
    false)
      FM_PLAN_START_UNAVAILABLE=0
      FM_PLAN_START_REASON=${reason:-the Plan gave no reason}
      fm_plan_start_record "$state" "$id" refused "$FM_PLAN_START_REASON"
      return 1
      ;;
    *)
      fm_plan_start_unread "$state" "$id" "the Plan's may-start answer could not be read" start
      return 0
      ;;
  esac
}

# Check one fresh start. Returns 0 when the start may proceed (allowed or
# skipped) and 1 when the Plan refuses it. See the header for the verdict
# globals.
fm_plan_start_check() {  # <home> <data-dir> <state-dir> <task-id>
  fm_plan_check start "$@"
}

# Check one relaunch. Refuses (returns 1) only when the Plan says the job is
# below the Later line; Plan holds and other non-line reasons allow the
# relaunch. See the header for the verdict globals.
fm_plan_relaunch_check() {  # <home> <data-dir> <state-dir> <task-id>
  fm_plan_check relaunch "$@"
}