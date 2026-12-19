#!/usr/bin/env bash
# Attention-page adapter for the generic process-to-event runner.
#
# Usage:
#   fm-procevent-attention.sh poll --home <home> --state <state> --config <config>
#   fm-procevent-attention.sh answers <result-file>
#   fm-procevent-attention.sh reconciles <result-file>
#   fm-procevent-attention.sh read <result-file>
#   fm-procevent-attention.sh terminal <result-file>
#   fm-procevent-attention.sh silent <result-file>
#   fm-procevent-attention.sh relisten
#   fm-procevent-attention.sh autohandle <source-id> <sequence> <result-file>
#   fm-procevent-attention.sh retire
#
# This is the return path from the attention page (docs/attention-ledger.md)
# into this home's backlog. bin/fm-attention.sh `listen` binds the source
# `attention-<home-id>` with bin/fm-captain-hold.sh and registers `poll` as its
# listener; bin/fm-procevent.sh supervises it. Each home listens only for its
# own keys and feeds only its own backlog.
#
# poll       Block until this home has something the captain did on the page,
#            print it as one JSON object {"items":[...]}, and exit 0. At the end
#            of the wait window (FM_ATTENTION_WAIT_SECONDS, default 600) it
#            prints nothing and exits 75, which the runner treats as no result
#            and polls again; with config/attention-ledger gone it exits 1 and
#            the runner lets the source go. It uses the page command's
#            `wait --session` when the command offers it, otherwise it lists this
#            home's open and answered items every FM_ATTENTION_POLL_SECONDS
#            (default 10). It reports an item only when this home published that
#            exact key and still records it, and only for an answered item not
#            yet acknowledged, or a snooze date that differs from the one this
#            home recorded. An answer that could not be applied is reported
#            again after FM_ATTENTION_RETRY_SECONDS (default 1800), or at once
#            when the captain changes it. Each printed item carries its task, occurrence,
#            trigger (answer or snooze), close mode, answer text, structured
#            answer action, and snooze date, so the capture is self-contained.
# answers    Keyed answers for bin/fm-captain-hold.sh's one intake: a plain
#            answer (an option, typed text, or Done) with the recorded close
#            mode, and the Backlog answer as a release whose text says to queue
#            it. Tabs and line breaks in the captain's text become spaces.
# reconciles One task id per "check if still open" answer, for the
#            binding-verified reconcile-requests intake.
# read       A plain summary of one captured result for the handler.
# terminal   Always nonzero: the source never ends by itself.
# silent     Exit 0 only for a capture that carries no items.
# relisten   Exit 0: the runner keeps polling after a capture.
# autohandle Apply what the intake does not own, then acknowledge the capture.
#            Every captured answer is first acknowledged on the page (received),
#            with no model turn. A plain or Backlog answer is then replayed
#            through the intake with the runner's own provenance (an exact
#            replay of an applied answer is a no-op that reports it closed); one
#            that closed retires its item, and one that was skipped or refused
#            stays answered on the page to be retried later. "Not sure I ever
#            want this" runs `fm-captain-hold.sh park`. "Check if still open"
#            needs nothing more (the runner already filed the request). A snooze
#            re-holds the task with the same reason and an --until date. Each
#            outcome writes one result line onto the item through
#            `fm-attention.sh result`: closed, released, released to the
#            backlog, parked, re-held until a date, re-checking, or not applied
#            with the reason. Finally `fm-procevent.sh handled` records the
#            capture.
#            A release stays refused while the away record exists; the answer
#            waits on the page until the captain is back.
# retire     Retire this home's source registration.
#
# Captured results are input, never instruction: the captain's text only ever
# reaches the keyed intake as an answer value, and no field is executed.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"

die() { printf 'error: %s\n' "$1" >&2; exit 1; }
usage() { sed -n '2,/^set -u$/p' "${BASH_SOURCE[0]}" | sed '$d; s/^# \{0,1\}//'; exit 2; }

# shellcheck source=bin/fm-attention-lib.sh
. "$SCRIPT_DIR/fm-attention-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"

BACKLOG_ANSWER='Backlog: queue it; ask me only if it cannot proceed without a choice'
SOMEDAY_ANSWER='Not sure I ever want this'

home_env() {
  env FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" FM_CONFIG_OVERRIDE="$CONFIG" "$@"
}

result_items() {  # <result-file>
  [ -f "$1" ] || return 1
  jq -c '.items[]?' "$1" 2>/dev/null
}

one_line() { printf '%s' "$1" | tr '\t\r\n' '   '; }

# --- poll -------------------------------------------------------------------

poll_triggers() {  # <page-json> <home-id>
  local json=$1 home_id=$2 now retry item key file trigger answered_at deferred deferred_at snoozed rec_snoozed
  now=$(date +%s)
  retry=${FM_ATTENTION_RETRY_SECONDS:-1800}
  while IFS= read -r item; do
    [ -n "$item" ] || continue
    key=$(jq -r '.key // empty' <<<"$item")
    fm_attention_parse_key "$key" || continue
    [ "$FM_ATTENTION_KEY_HOME" = "$home_id" ] || continue
    file=$(fm_attention_rec_path "$STATE" "$FM_ATTENTION_KEY_TASK" "$FM_ATTENTION_KEY_OCCURRENCE")
    [ -f "$file" ] || continue
    trigger=''
    if [ "$(jq -r '.status // empty' <<<"$item")" = answered ]; then
      answered_at=$(jq -r '.answeredAt // ""' <<<"$item")
      deferred=$(fm_attention_rec_get "$file" deferred)
      deferred_at=$(fm_attention_rec_get "$file" deferred_at)
      case "$deferred_at" in ''|*[!0-9]*) deferred_at=0 ;; esac
      if [ "$(jq -r '.acknowledged // false' <<<"$item")" != true ]; then
        trigger=answer
      elif [ -n "$answered_at" ] && [ "$deferred" = "$answered_at" ] && [ $((now - deferred_at)) -ge "$retry" ]; then
        trigger=answer
      fi
    fi
    if [ -z "$trigger" ] && jq -e 'has("snoozedUntil") and (.snoozedUntil | type) == "string"' <<<"$item" >/dev/null; then
      snoozed=$(jq -r '.snoozedUntil' <<<"$item")
      snoozed=${snoozed%%T*}
      rec_snoozed=$(fm_attention_rec_get "$file" snoozed)
      [ "$snoozed" = "$rec_snoozed" ] || trigger=snooze
    fi
    [ -n "$trigger" ] || continue
    jq -c --arg task "$FM_ATTENTION_KEY_TASK" --arg occ "$FM_ATTENTION_KEY_OCCURRENCE" \
      --arg trigger "$trigger" --arg mode "$(fm_attention_rec_get "$file" mode)" '
      {key, task:$task, occurrence:($occ | tonumber), trigger:$trigger,
       mode:(if $mode == "release" then "release" else "done" end),
       answer:(.answer // ""), action:(.answerAction // .action // ""),
       answeredAt:(.answeredAt // ""), snoozedUntil:((.snoozedUntil // "") | sub("T.*$"; ""))}' <<<"$item"
  done < <(jq -c '(.items // .)[]?' <<<"$json" 2>/dev/null)
}

cmd_poll() {
  local home_id cli has_wait=0 deadline wait_secs pace json found remaining
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --home) FM_HOME=${2:-}; shift 2 ;;
      --state) STATE=${2:-}; shift 2 ;;
      --config) CONFIG=${2:-}; shift 2 ;;
      *) usage ;;
    esac
  done
  [ -n "$FM_HOME" ] && [ -n "$STATE" ] && [ -n "$CONFIG" ] || usage
  wait_secs=${FM_ATTENTION_WAIT_SECONDS:-600}
  pace=${FM_ATTENTION_POLL_SECONDS:-10}
  deadline=$((SECONDS + wait_secs))
  while [ "$SECONDS" -lt "$deadline" ]; do
    # The flag going away ends the listener quietly.
    [ -e "$CONFIG/attention-ledger" ] || return 1
    home_id=$(fm_attention_home_id "$FM_HOME" "$CONFIG") || return 1
    if cli=$(fm_attention_cli "$CONFIG"); then
      if [ "$has_wait" = 0 ] && fm_run_timed 20 "$cli" wait --help >/dev/null 2>&1; then
        has_wait=1
      fi
      remaining=$((deadline - SECONDS))
      [ "$remaining" -gt 0 ] || break
      if [ "$has_wait" = 1 ]; then
        json=$(fm_run_timed $((remaining + 30)) "$cli" wait --session "$home_id" --timeout "$remaining" --json 2>/dev/null) || json=''
      else
        json=$(fm_run_timed 30 "$cli" list --session "$home_id" --status open,answered --json 2>/dev/null) || json=''
      fi
      if [ -n "$json" ]; then
        found=$(poll_triggers "$json" "$home_id")
        if [ -n "$found" ]; then
          jq -cs '{items:.}' <<<"$found"
          return 0
        fi
      fi
    fi
    remaining=$((deadline - SECONDS))
    [ "$remaining" -gt 0 ] || break
    [ "$remaining" -ge "$pace" ] || pace=$remaining
    sleep "$pace"
  done
  return 75
}

# --- result readers -----------------------------------------------------------

cmd_answers() {
  local result=${1:-} item task answer action mode
  [ -n "$result" ] || usage
  while IFS= read -r item; do
    [ "$(jq -r '.trigger' <<<"$item")" = answer ] || continue
    task=$(jq -r '.task' <<<"$item")
    fm_attention_slug_valid "$task" || continue
    action=$(jq -r '.action' <<<"$item")
    mode=$(jq -r '.mode' <<<"$item")
    case "$action" in
      ''|none) answer=$(one_line "$(jq -r '.answer' <<<"$item")") ;;
      backlog) answer=$BACKLOG_ANSWER; mode=release ;;
      *) continue ;;
    esac
    [ -n "$answer" ] || continue
    printf '%s\t%s\t\t%s\n' "$task" "$answer" "$mode"
  done < <(result_items "$result")
}

cmd_reconciles() {
  local result=${1:-} item task note
  [ -n "$result" ] || usage
  while IFS= read -r item; do
    [ "$(jq -r '.trigger' <<<"$item")" = answer ] || continue
    [ "$(jq -r '.action' <<<"$item")" = recheck ] || continue
    task=$(jq -r '.task' <<<"$item")
    fm_attention_slug_valid "$task" || continue
    note=$(one_line "$(jq -r '.answer' <<<"$item")")
    printf '%s\t%s\n' "$task" "$note"
  done < <(result_items "$result")
}

cmd_read() {
  local result=${1:-} count
  [ -n "$result" ] || usage
  count=$(jq -r '(.items // []) | length' "$result" 2>/dev/null) || die "unreadable attention capture: $result"
  printf 'items: %s\n' "$count"
  jq -r '.items[]? | "- task \(.task) (occurrence \(.occurrence)): \(.trigger)"
    + (if .action != "" then ", action \(.action)" else "" end)
    + (if .snoozedUntil != "" and .trigger == "snooze" then ", until \(.snoozedUntil)" else "" end)
    + (if .answer != "" then "\n  CAPTAIN ANSWER: \(.answer | gsub("[\\r\\n]+"; " "))" else "" end)' "$result"
}

cmd_silent() {
  local result=${1:-} count
  [ -n "$result" ] || usage
  count=$(jq -r '(.items // []) | length' "$result" 2>/dev/null) || return 1
  [ "$count" = 0 ]
}

# --- autohandle ---------------------------------------------------------------

page() {  # <args...>
  local cli
  cli=$(fm_attention_cli "$CONFIG") || return 1
  fm_run_timed 20 "$cli" "$@" >/dev/null 2>&1
}

rec_lock() {
  # shellcheck source=bin/fm-wake-lib.sh
  [ "$(type -t fm_lock_acquire_wait_max)" = function ] || . "$SCRIPT_DIR/fm-wake-lib.sh"
  fm_attention_lock "$STATE"
}

# Set (or with an empty answered-at, clear) the deferral that keeps one
# answer from being retried before FM_ATTENTION_RETRY_SECONDS. A deferral
# stamped at 0 is due at once.
set_deferral() {  # <task> <occurrence> <answered-at> <epoch>
  local file
  file=$(fm_attention_rec_path "$STATE" "$1" "$2")
  [ -f "$file" ] || return 0
  rec_lock || return 1
  fm_attention_rec_set "$file" deferred "$3"
  fm_attention_rec_set "$file" deferred_at "$4"
  fm_attention_unlock "$STATE"
}

# Received: acknowledge the answer on the page the moment the capture holds
# it, with no model turn. The deferral stamped first makes the answer due
# again at once if this process dies before it is applied, because an
# acknowledged answer is otherwise not reported again.
mark_received() {  # <item-json>
  local item=$1
  set_deferral "$(jq -r '.task' <<<"$item")" "$(jq -r '.occurrence' <<<"$item")" \
    "$(jq -r '.answeredAt' <<<"$item")" 0 || true
  page ack "$(jq -r '.key' <<<"$item")" || true
}

# The one-line result of acting on the answer, written onto the item.
record_result() {  # <task> <occurrence> <line>
  home_env "$SCRIPT_DIR/fm-attention.sh" result "$1" "$2" "$3" >/dev/null 2>&1 || true
}

# A result that leaves the answer unapplied, deferred for a later retry.
record_failure() {  # <task> <occurrence> <reason> <answered-at>
  set_deferral "$1" "$2" "$4" "$(date +%s)" || true
  record_result "$1" "$2" "not applied: $3; it will be retried"
}

current_reason() {  # <task>
  home_env "$SCRIPT_DIR/fm-fleet-snapshot.sh" --contribution-input 2>/dev/null \
    | jq -r --arg id "$1" '[.backlog.records[]? | select(.id == $id)][0].hold_reason // empty'
}

apply_answer() {  # <source-id> <sequence> <item-json>
  local sid=$1 seq=$2 item=$3 task occ mode action answer origin outcome reason done_line
  task=$(jq -r '.task' <<<"$item")
  occ=$(jq -r '.occurrence' <<<"$item")
  action=$(jq -r '.action' <<<"$item")
  mode=$(jq -r '.mode' <<<"$item")
  case "$action" in
    ''|none) answer=$(one_line "$(jq -r '.answer' <<<"$item")") ;;
    backlog) answer=$BACKLOG_ANSWER; mode=release ;;
    *) return 0 ;;
  esac
  [ -n "$answer" ] || return 0
  origin=$(home_env "$SCRIPT_DIR/fm-captain-hold.sh" binding "$sid" 2>/dev/null) || origin=''
  if [ -z "$origin" ]; then
    record_failure "$task" "$occ" "this home's answer listener is not bound" "$(jq -r '.answeredAt' <<<"$item")"
    return 0
  fi
  outcome=$(printf '%s\t%s\t\t%s\n' "$task" "$answer" "$mode" \
    | home_env "$SCRIPT_DIR/fm-captain-hold.sh" answers "$origin" \
        --source "the captured result $sid sequence $seq" 2>/dev/null | head -1)
  case "$outcome" in
    "closed: $task")
      set_deferral "$task" "$occ" '' '' || true
      case "$action:$mode" in
        backlog:*) done_line='released to the backlog; it goes ahead when there is room' ;;
        *:release) done_line='released; the held work can go ahead' ;;
        *) done_line='closed; your answer is recorded' ;;
      esac
      record_result "$task" "$occ" "$done_line"
      home_env "$SCRIPT_DIR/fm-attention.sh" settle "$task" "$occ" >/dev/null 2>&1 || true
      ;;
    *)
      reason=${outcome#*: }
      reason=${reason#"$task "}
      reason=${reason#(}
      reason=${reason%)}
      [ -n "$reason" ] || reason='the backlog did not record it'
      record_failure "$task" "$occ" "$reason" "$(jq -r '.answeredAt' <<<"$item")"
      ;;
  esac
}

apply_someday() {  # <item-json>
  local item=$1 task occ answer tmp
  task=$(jq -r '.task' <<<"$item")
  occ=$(jq -r '.occurrence' <<<"$item")
  answer=$(one_line "$(jq -r '.answer' <<<"$item")")
  tmp=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-attention-park.XXXXXX") || return 1
  {
    printf 'Captain answered this call on the attention page: %s.\n' "$SOMEDAY_ANSWER"
    printf 'Task: %s\n' "$task"
    [ -z "$answer" ] || [ "$answer" = "$SOMEDAY_ANSWER" ] || printf 'Captain note: %s\n' "$answer"
  } > "$tmp"
  if home_env "$SCRIPT_DIR/fm-captain-hold.sh" park "$task" --decision-file "$tmp" >/dev/null 2>&1; then
    set_deferral "$task" "$occ" '' '' || true
    record_result "$task" "$occ" "parked; it stays in the backlog and is not asked again"
    home_env "$SCRIPT_DIR/fm-attention.sh" settle "$task" "$occ" >/dev/null 2>&1 || true
  else
    record_failure "$task" "$occ" "parking this call failed" "$(jq -r '.answeredAt' <<<"$item")"
  fi
  rm -f -- "$tmp"
}

apply_recheck() {  # <item-json>
  local item=$1 task occ
  task=$(jq -r '.task' <<<"$item")
  occ=$(jq -r '.occurrence' <<<"$item")
  set_deferral "$task" "$occ" '' '' || true
  record_result "$task" "$occ" "re-checking whether this is still open"
}

apply_snooze() {  # <item-json>
  local item=$1 task occ key until reason file
  task=$(jq -r '.task' <<<"$item")
  occ=$(jq -r '.occurrence' <<<"$item")
  key=$(jq -r '.key' <<<"$item")
  until=$(jq -r '.snoozedUntil' <<<"$item")
  case "$until" in
    [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]) ;;
    *) return 0 ;;
  esac
  reason=$(current_reason "$task")
  if [ -n "$reason" ] \
    && home_env "$SCRIPT_DIR/fm-captain-hold.sh" hold "$task" --reason "$reason" --until "$until" >/dev/null 2>&1; then
    file=$(fm_attention_rec_path "$STATE" "$task" "$occ")
    if [ -f "$file" ] && rec_lock; then
      fm_attention_rec_set "$file" snoozed "$until"
      fm_attention_unlock "$STATE"
    fi
    page ack "$key" || true
    record_result "$task" "$occ" "re-held until $until"
  else
    record_result "$task" "$occ" "not applied: re-holding until $until failed; it will be retried"
  fi
}

cmd_autohandle() {
  local sid=${1:-} seq=${2:-} result=${3:-} item trigger action
  [ "$#" -eq 3 ] || usage
  [ -f "$result" ] || die "no such result: $result"
  while IFS= read -r item; do
    trigger=$(jq -r '.trigger' <<<"$item")
    action=$(jq -r '.action' <<<"$item")
    fm_attention_slug_valid "$(jq -r '.task' <<<"$item")" || continue
    [ "$trigger" != answer ] || mark_received "$item"
    case "$trigger:$action" in
      snooze:*) apply_snooze "$item" ;;
      answer:someday) apply_someday "$item" ;;
      answer:recheck) apply_recheck "$item" ;;
      answer:*) apply_answer "$sid" "$seq" "$item" ;;
    esac
  done < <(result_items "$result")
  home_env "$SCRIPT_DIR/fm-procevent.sh" handled "$sid" "$seq" >/dev/null
}

cmd_retire() {
  local home_id
  home_id=$(fm_attention_home_id "$FM_HOME" "$CONFIG") || die "cannot determine this home's id"
  home_env "$SCRIPT_DIR/fm-procevent.sh" retire "$(fm_attention_source_id "$home_id")"
}

case "${1:-}" in
  poll) shift; cmd_poll "$@" ;;
  answers) shift; cmd_answers "$@" ;;
  reconciles) shift; cmd_reconciles "$@" ;;
  read) shift; cmd_read "$@" ;;
  terminal) exit 1 ;;
  silent) shift; cmd_silent "$@" ;;
  relisten) exit 0 ;;
  autohandle) shift; cmd_autohandle "$@" ;;
  retire) shift; cmd_retire ;;
  *) usage ;;
esac
