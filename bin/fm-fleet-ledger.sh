#!/usr/bin/env bash
# fm-fleet-ledger.sh - append records to the opt-in fleet activity ledger.
#
# docs/fleet-ledger.md owns the public record contract (file, events, fields,
# limits). This header owns only the writer mechanics.
#
# Off by default. Every producer guards its call with one file test on the
# home's config/fleet-ledger flag, so while the flag is absent this script is
# never run. It repeats that test so a direct invocation writes nothing.
#
# Producers:
#   bin/fm-brief.sh              appended (in every worker's status command,
#                                right after its unchanged plain append)
#   bin/fm-spawn.sh              dispatched (fresh spawns only, never relaunch)
#   bin/fm-session-record.sh     session (every start, restart, and delayed
#                                session id discovery)
#   bin/fm-promote.sh            appended (the design-to-build status line)
#   bin/fm-watch.sh              capture, once per poll cycle (also triggers
#                                pending session-id backfill when any exist)
#   bin/fm-pr-check.sh           pr_ready (a PR registered for review, not the
#                                merge-time re-record from bin/fm-pr-merge.sh)
#   bin/fm-merge-outcome-lib.sh  merged ... pr (a recorded PR merge)
#   bin/fm-merge-local.sh        merged ... local (a local-only landing)
#   bin/fm-teardown.sh           cleaned_up
#   bin/fm-router.sh             router_verdicts
#   bin/fm-decision.sh           decision_made (the dispatcher's journal)
#   bin/fm-quarterdeck.sh        fyi_posted (author of each posted FYI notice)
#   bin/fm-procevent-quarterdeck.sh  notice_missed (notice marked needs-answer)
#                                and decision_made (quietly applied presses)
#
# Usage:
#   fm-fleet-ledger.sh dispatched <task> <kind> <project> <harness> <model>
#   fm-fleet-ledger.sh session <task> <spawn_gen> <relaunch:0|1> <kind> <project> <harness> <model> <session_id> <session_account>
#   fm-fleet-ledger.sh pr_ready <task> <url>
#   fm-fleet-ledger.sh merged <task> pr <url>
#   fm-fleet-ledger.sh merged <task> local
#   fm-fleet-ledger.sh cleaned_up <task>
#   fm-fleet-ledger.sh capture
#   fm-fleet-ledger.sh appended <config> <state>/<task>.status
#   fm-fleet-ledger.sh router_verdicts < <seq TAB task TAB kind TAB class TAB rule TAB actor TAB woke lines>
#   fm-fleet-ledger.sh decision_made <task>|- < <one JSON object>
#   fm-fleet-ledger.sh fyi_posted <key> <title> <author>
#   fm-fleet-ledger.sh notice_missed <key> <title> <author>
#
# decision_made appends one decision.made record holding the object's fields; a
# task of `-` becomes null. It refuses anything but an object with an `event`.
#
# router_verdicts appends one router.verdict record per well-formed stdin line;
# a task of `-` becomes null and a malformed line is skipped. `woke` is the epoch
# the notification was queued, null when the line does not give one.
#
# capture appends one task.status record for every complete (newline-ended)
# line added to a state/<task>.status log since that task's byte offset in
# state/.<task>.fleet-ledger-offset. An absent offset reads from byte 0, and a
# log shorter than its offset is re-read from byte 0. A partial last line waits
# for a later capture. Records are appended before the offset is saved, so an
# interrupted capture repeats records rather than losing them. Without any
# grown log, capture returns after one size listing and sources nothing.
# appended captures only that task, so a worker's status line is recorded as
# soon as the worker writes it; the byte offset keeps the per-poll capture from
# recording it again. Its arguments name the home, because a worker has no
# firstmate environment: the flag lives in <config> and the state directory is
# the status file's directory.
# pr_ready, merged, and cleaned_up first capture their own task, so its status
# records precede them. cleaned_up then deletes the task's offset, because teardown
# retires that status log right after. dispatched deletes any leftover offset
# so a reused task id starts at byte 0 of its fresh log.
# Every write holds state/.fleet-ledger.lock.
#
# Environment: FM_HOME, FM_STATE_OVERRIDE, and FM_CONFIG_OVERRIDE resolve the
# home exactly as the other bin/ scripts do.
#
# Exit status: 0 on success or when off, 2 on a usage error, 1 when a record
# could not be written. Producers ignore a failure so it never changes theirs.
set -u
# Byte semantics for offsets and lengths; jq still reads the text as UTF-8.
export LC_ALL=C

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
LEDGER="$STATE/fleet-ledger.jsonl"
LOCK="$STATE/.fleet-ledger.lock"
TEXT_MAX_CHARS=2000

usage() {
  echo "usage: fm-fleet-ledger.sh dispatched <task> <kind> <project> <harness> <model> | session <task> <spawn_gen> <relaunch:0|1> <kind> <project> <harness> <model> <session_id> <session_account> | pr_ready <task> <url> | merged <task> pr <url> | merged <task> local | cleaned_up <task> | capture | appended <config> <state>/<task>.status | router_verdicts < <lines> | decision_made <task>|- < <json> | fyi_posted <key> <title> <author> | notice_missed <key> <title> <author>" >&2
  exit 2
}

task_ok() {
  case "$1" in ''|.*|*[!A-Za-z0-9._-]*) return 1 ;; esac
}

cmd=${1:-}
case "$cmd" in
  dispatched) { [ "$#" -eq 6 ] && task_ok "$2"; } || usage ;;
  session)
    { [ "$#" -eq 10 ] && task_ok "$2"; } || usage
    case "$4" in 0|1) ;; *) usage ;; esac
    ;;
  pr_ready) { [ "$#" -eq 3 ] && task_ok "$2" && [ -n "$3" ]; } || usage ;;
  merged)
    task_ok "${2:-}" || usage
    case "$#:${3:-}" in 4:pr) [ -n "$4" ] || usage ;; 3:local) ;; *) usage ;; esac
    ;;
  cleaned_up) { [ "$#" -eq 2 ] && task_ok "$2"; } || usage ;;
  decision_made) { [ "$#" -eq 2 ] && { [ "$2" = - ] || task_ok "$2"; }; } || usage ;;
  fyi_posted|notice_missed) { [ "$#" -eq 4 ] && [ -n "$2" ] && [ -n "$3" ] && [ -n "$4" ]; } || usage ;;
  capture|router_verdicts) [ "$#" -eq 1 ] || usage ;;
  appended)
    [ "$#" -eq 3 ] && [ -n "$2" ] || usage
    case "$3" in /*/*.status) ;; *) usage ;; esac
    APPENDED_TASK=${3##*/}
    APPENDED_TASK=${APPENDED_TASK%.status}
    task_ok "$APPENDED_TASK" || usage
    CONFIG=$2
    STATE=${3%/*}
    LEDGER="$STATE/fleet-ledger.jsonl"
    LOCK="$STATE/.fleet-ledger.lock"
    ;;
  *) usage ;;
esac

[ -e "$CONFIG/fleet-ledger" ] || exit 0
[ -d "$STATE" ] && [ ! -L "$STATE" ] || exit 1

offset_path() { printf '%s/.%s.fleet-ledger-offset' "$STATE" "$1"; }

read_offset() { # <task> <out-var>: saved byte offset, 0 when absent or malformed
  local value=0
  { IFS= read -r value < "$STATE/.$1.fleet-ledger-offset"; } 2>/dev/null || value=0
  case "$value" in ''|*[!0-9]*) value=0 ;; esac
  printf -v "$2" '%s' "$value"
}

# Print "<task>\t<size>" for every status log whose size differs from its
# saved offset, using one wc call for the whole state directory.
grown_logs() {
  local -a logs=()
  local f size path id saved
  for f in "$STATE"/*.status; do
    [ -f "$f" ] && [ ! -L "$f" ] || continue
    id=${f##*/}
    task_ok "${id%.status}" || continue
    logs+=("$f")
  done
  [ "${#logs[@]}" -gt 0 ] || return 0
  wc -c -- "${logs[@]}" 2>/dev/null | while read -r size path; do
    case "$path" in "$STATE"/*.status) ;; *) continue ;; esac
    id=${path##*/}
    id=${id%.status}
    read_offset "$id" saved
    [ "$size" = "$saved" ] || printf '%s\t%s\n' "$id" "$size"
  done
}

LIBS_LOADED=0
load_libs() {
  [ "$LIBS_LOADED" = 1 ] && return 0
  # shellcheck source=bin/fm-wake-lib.sh
  . "$SCRIPT_DIR/fm-wake-lib.sh" || return 1
  # shellcheck source=bin/fm-classify-lib.sh
  . "$SCRIPT_DIR/fm-classify-lib.sh" || return 1
  LIBS_LOADED=1
}

# append <event> <task> <jq-object-of-extra-members> [jq --arg pairs...]
append() {
  local event=$1 task=$2 extra=$3 line
  shift 3
  line=$(jq -cn --arg event "$event" --arg task "$task" "$@" \
    "def n: if . == \"\" then null else . end; {v: 1, ts: (now | floor), event: \$event, task: \$task} + ($extra)") \
    || return 1
  printf '%s\n' "$line" >> "$LEDGER"
}

# The status-line grammar belongs to bin/fm-classify-lib.sh; this only projects it.
append_status() { # <task> <status-line>
  local task=$1 line=$2 verb key text
  status_line_verb "$line" verb
  case "$verb" in [a-z]*) case "$verb" in *[!a-z-]*) verb='' ;; esac ;; *) verb='' ;; esac
  key=$(_fm_decision_key "$line" 2>/dev/null) || key=''
  [ "$key" != default ] || key=''
  text=${line#*:}
  append task.status "$task" \
    "{state: (\$state | n), key: (\$key | n), text: \$text[0:$TEXT_MAX_CHARS]}" \
    --arg state "$verb" --arg key "$key" --arg text "$text"
}

capture_task() { # <task>; caller holds the lock
  local task=$1 log offset data complete tail line saved
  log="$STATE/$task.status"
  saved=$(offset_path "$task")
  [ -f "$log" ] && [ ! -L "$log" ] || return 0
  read_offset "$task" offset
  data=$(wc -c < "$log") || return 1
  data=${data//[[:space:]]/}
  [ "$data" -ge "$offset" ] || offset=0
  [ "$data" -gt "$offset" ] || return 0
  # The trailing x keeps a final newline that command substitution would strip.
  data=$(tail -c "+$((offset + 1))" "$log"; printf x) || return 1
  data=${data%x}
  tail=${data##*$'\n'}
  complete=${data%"$tail"}
  [ -n "$complete" ] || return 0
  while IFS= read -r line; do
    [ -n "${line//[[:space:]]/}" ] || continue
    append_status "$task" "$line" || return 1
  done <<< "${complete%$'\n'}"
  offset=$((offset + ${#complete}))
  printf '%s\n' "$offset" > "$saved.tmp" && mv -f "$saved.tmp" "$saved"
}

if [ "$cmd" = capture ]; then
  for _pending in "$STATE"/.*.session-pending; do
    if [ -f "$_pending" ] && [ ! -L "$_pending" ]; then
      FM_HOME=$FM_HOME FM_STATE_OVERRIDE=$STATE FM_CONFIG_OVERRIDE=$CONFIG \
        "$SCRIPT_DIR/fm-session-record.sh" backfill >/dev/null 2>&1 || true
      break
    fi
  done
  grown=$(grown_logs) || exit 1
  [ -n "$grown" ] || exit 0
fi
if [ "$cmd" = router_verdicts ]; then
  VERDICTS=$(cat) || exit 1
  [ -n "$VERDICTS" ] || exit 0
fi

if [ "$cmd" = decision_made ]; then
  DECISION=$(jq -ce 'select(type == "object" and (.event | type) == "string")' 2>/dev/null) \
    || { echo "fm-fleet-ledger: decision_made needs one JSON object with an event id on stdin" >&2; exit 2; }
fi

load_libs || exit 1
fm_lock_acquire_wait "$LOCK" || exit 1
trap 'fm_lock_release "$LOCK"' EXIT
rc=0
# shellcheck disable=SC2016 # $names below are jq variables, not shell ones.
case "$cmd" in
  capture)
    while IFS=$'\t' read -r task _; do
      capture_task "$task" || rc=1
    done <<< "$grown"
    ;;
  appended)
    capture_task "$APPENDED_TASK" || rc=1
    # shellcheck source=bin/fm-watch-doorbell.sh
    . "$SCRIPT_DIR/fm-watch-doorbell.sh"
    fm_watcher_ring_doorbell "$STATE" "$CONFIG" >/dev/null 2>&1 || true
    ;;
  dispatched)
    rm -f -- "$(offset_path "$2")"
    append task.dispatched "$2" \
      '{kind: ($kind | n), project: ($project | n), harness: ($harness | n), model: ($model | n)}' \
      --arg kind "$3" --arg project "$4" --arg harness "$5" --arg model "$6" || rc=1
    ;;
  session)
    session_started=null
    case "$3" in
      s[0-9]*)
        session_started=${3#s}
        session_started=${session_started%%.*}
        case "$session_started" in ''|*[!0-9]*) session_started=null ;; esac
        ;;
    esac
    session_relaunch=false
    [ "$4" != 1 ] || session_relaunch=true
    session_model=$8
    [ "$session_model" != default ] || session_model=''
    append task.session "$2" \
      '{spawn_gen: ($spawn_gen | n), started: $started, relaunch: $relaunch, kind: ($kind | n), project: ($project | n), harness: ($harness | n), model: ($model | n), session_id: $session_id, session_account: $session_account}' \
      --arg spawn_gen "$3" --argjson started "$session_started" --argjson relaunch "$session_relaunch" \
      --arg kind "$5" --arg project "$6" --arg harness "$7" --arg model "$session_model" \
      --arg session_id "$9" --arg session_account "${10}" || rc=1
    ;;
  pr_ready)
    capture_task "$2" || rc=1
    append task.pr_ready "$2" '{pr: $pr}' --arg pr "$3" || rc=1
    ;;
  merged)
    capture_task "$2" || rc=1
    if [ "$3" = pr ]; then
      append task.merged "$2" '{via: "pr", pr: $pr}' --arg pr "$4" || rc=1
    else
      append task.merged "$2" '{via: "local"}' || rc=1
    fi
    ;;
  router_verdicts)
    while IFS=$'\t' read -r seq task kind class rule actor woke; do
      case "$seq" in ''|*[!0-9]*) continue ;; esac
      [ "$task" != - ] || task=''
      [ -z "$task" ] || task_ok "$task" || continue
      case "$kind:$class:$rule:$actor" in *[!a-z0-9:_-]*) continue ;; esac
      case "$woke" in ''|*[!0-9]*) woke=null ;; esac
      append router.verdict "$task" \
        '{task: ($task | n), seq: ($seq | tonumber), kind: $kind, class: $class, rule: $rule, actor: $actor, woke: $woke}' \
        --arg seq "$seq" --arg kind "$kind" --arg class "$class" --arg rule "$rule" --arg actor "$actor" --argjson woke "$woke" || rc=1
    done <<< "$VERDICTS"
    ;;
  decision_made)
    task=$2
    [ "$task" != - ] || task=''
    append decision.made "$task" '{task: ($task | n)} + ($decision | {decision: .event} + del(.event, .v, .ts, .task))' \
      --argjson decision "$DECISION" || rc=1
    ;;
  fyi_posted)
    append fyi.posted "" '{task: null, key: $key, title: $title[0:200], author: $author}' \
      --arg key "$2" --arg title "$3" --arg author "$4" || rc=1
    ;;
  notice_missed)
    append notice.missed "" '{task: null, key: $key, title: $title[0:200], author: $author}' \
      --arg key "$2" --arg title "$3" --arg author "$4" || rc=1
    ;;
  cleaned_up)
    capture_task "$2" || rc=1
    append task.cleaned_up "$2" '{}' || rc=1
    [ "$rc" -ne 0 ] || rm -f -- "$(offset_path "$2")"
    ;;
esac
[ "$rc" -eq 0 ] || echo "fm-fleet-ledger: could not record $cmd${2:+ for $2}; the ledger may be missing records" >&2
exit "$rc"
