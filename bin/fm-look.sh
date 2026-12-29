#!/usr/bin/env bash
# fm-look.sh - when a look at a task comes due and none of the recorded facts it
# waits on have changed, book the next look instead of starting a model.
#
# Usage:
#   fm-look.sh facts <task>
#   fm-look.sh unchanged <event-dir>
#   fm-look.sh book <event-dir>
#   fm-look.sh looked <event-dir>
#
# The dispatcher (bin/fm-dispatcher.sh) and its decision worker
# (bin/fm-decision.sh) call it; bin/fm-dispatcher-lib.sh owns the records.
#
# facts      Print {"looked": <epoch>, "facts": {...}} for a task as recorded now.
#            The facts are the last line of its status log, when its worker's
#            transcript last grew, the head and checks of its PRs as the
#            contribution poll recorded them, and its hold and dependencies.
#            For an agy worker the transcript fact is instead `active` while it
#            grew within the existing stall limit (FM_STALL_SECS, default
#            FM_BUSY_TURN_MAX_SECS, else 3600s; a value of 0 also means 3600s
#            here), and `quiet:<epoch>` past it.
#            Exits 1 when one cannot be read, and when the task has an open
#            question or blocker, has failed, or is a second mate: then only a
#            model may look.
# unchanged  Succeed when a script may answer this event: it holds only
#            follow-ups that came due, idle-item notices, quiet-worker notices,
#            and turns that ended without a report; no status line is unread; the
#            facts equal the stored ones; and a model looked within
#            FM_DISPATCHER_LOOK_LIMIT_SECS (bin/fm-dispatcher.sh).
# book       Book again what the event was about. A follow-up waits as long as it
#            did the first time. A notice becomes a follow-up at the limit. Neither
#            ever waits past the limit, which counts from the model's look.
# looked     Record that a model looked at the event's task, with the facts read
#            before its conversation started (the event's `look`), and drop the
#            follow-up an earlier `book` left for the limit.
#
# WHAT IS COMPARED. Only whether each recorded fact is the same as before, never
# what a line says. A notice that carries more than its task's name (the reason
# an item is idle, or why a worker is thought stuck) is a recorded fact too: a
# model must have looked at that same line, digits aside, since the facts last
# changed. A follow-up has stored facts only when bin/fm-followup.sh stored them.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
LOOKS="$STATE/dispatch/looks"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$SCRIPT_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-tasks-axi-lib.sh
. "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
# shellcheck source=bin/fm-backlog-transition-lib.sh
. "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
# shellcheck source=bin/fm-control-lib.sh
. "$SCRIPT_DIR/fm-control-lib.sh"
# shellcheck source=bin/fm-busy-lib.sh
. "$SCRIPT_DIR/fm-busy-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-dispatcher-lib.sh
. "$SCRIPT_DIR/fm-dispatcher-lib.sh"

usage() { sed -n '2,/^set -u$/p' "${BASH_SOURCE[0]}" | sed '$d; s/^# \{0,1\}//'; }
limit() {
  case "${FM_DISPATCHER_LOOK_LIMIT_SECS:-}" in ''|*[!0-9]*) echo 14400 ;; *) echo "$FM_DISPATCHER_LOOK_LIMIT_SECS" ;; esac
}
stall_limit() {
  local v=${FM_STALL_SECS:-${FM_BUSY_TURN_MAX_SECS:-3600}}
  case "$v" in ''|*[!0-9]*|0) echo 3600 ;; *) echo "$v" ;; esac
}

facts() {  # <task>
  local id=$1 meta="$STATE/$1.meta" status="$STATE/$1.status" looked line verb grew='' pr='' prs hold rc=0
  looked=$(date +%s)
  if [ -f "$meta" ]; then
    [ "$(fm_meta_get "$meta" kind)" != secondmate ] && [ -z "$(fm_meta_get "$meta" remote_host)" ] || return 1
    grew=$(fm_busy_transcript_grew_ts "$STATE" "$id" "$meta") || return 1
    if [ "$(fm_meta_get "$meta" harness)" = agy ]; then
      if [ $((looked - grew)) -lt "$(stall_limit)" ]; then
        grew=active
      else
        grew="quiet:$grew"
      fi
    fi
    pr=$(fm_meta_get "$meta" pr)
  fi

  [ ! -e "$status" ] || { [ -r "$status" ] && [ ! -L "$status" ]; } || return 1
  line=$(last_status_line "$status")
  status_line_verb "$line" verb
  case "$verb" in failed|blocked|needs-decision) return 1 ;; esac
  [ -z "$(status_open_decisions "$status")" ] || return 1

  prs=$("$SCRIPT_DIR/fm-contributions.sh" facts "$id" 2>/dev/null) || return 1
  jq -e --arg pr "$pr" '$pr == "" or any(.[]; .url == $pr)' <<< "$prs" >/dev/null || return 1

  ! fm_backlog_backend_manual "$CONFIG" || return 1
  "$SCRIPT_DIR/fm-captain-hold.sh" open "$id" --distinguish-absent >/dev/null 2>&1 || rc=$?
  case "$rc" in 1|3) ;; *) return 1 ;; esac
  if fm_backlog_row_probe "$DATA" "$id"; then
    hold=$(fm_backlog_row_show "$(fm_backlog_data_absolute "$DATA")" "$id") || return 1
    hold=$(grep -E '^  (state|blocked|blocked_by|held|hold_reason|hold_kind|hold_until):' <<< "$hold") || return 1
  else
    [ "$FM_BACKLOG_ROW_RESULT" = not_found ] || return 1
    hold=none
  fi
  jq -cnS --argjson looked "$looked" --arg status "$line" --arg grew "$grew" --argjson prs "$prs" --arg hold "$hold" \
    '{looked: $looked, facts: {status: $status, grew: $grew, prs: $prs, hold: $hold}}'
}

# What the event's notices say beyond the task's name, digits aside, one a line.
notice_lines() {  # <event-dir>
  awk -F '\t' '$3 == "stale" && $5 != "stale: " $4 || $4 ~ /^progress-orphan:/ { gsub(/[0-9]+/, "0", $5); print $5 }' "$1/queue" | sort -u
}

has_notices() { awk -F '\t' '$4 !~ /^followup:/ { found = 1 } END { exit !found }' "$1/queue"; }

# Whether <stored> ({looked, facts} in a file) still holds against <now>.
same() {  # <stored-json> <now-json>
  jq -en --argjson stored "$1" --argjson now "$2" --argjson limit "$(limit)" \
    '$stored.facts != null and $stored.facts == $now.facts and $now.looked >= $stored.looked and $now.looked < $stored.looked + $limit' >/dev/null 2>&1
}

unchanged() {  # <event-dir>
  local dir=$1 task now stored id
  task=$(cat "$dir/task" 2>/dev/null)
  case "$task" in ''|-) return 1 ;; esac
  awk -F '\t' '!($3 == "stale" || ($3 == "signal" && $4 ~ /\.turn-ended$/) || ($3 == "check" && $4 ~ /^(followup|progress-orphan):/)) { other = 1 }
    END { exit other || !NR }' "$dir/queue" || return 1
  # Cheap reads first: most events stop here or at the stored facts.
  while IFS= read -r id; do
    jq -e --arg task "$task" '.task == $task and .state == "" and .look.facts != null' "$STATE/dispatch/followups/$id.json" >/dev/null 2>&1 || return 1
  done < "$dir/follow-ups"
  if has_notices "$dir"; then
    stored=$(cat "$LOOKS/$task.json" 2>/dev/null) && [ -n "$stored" ] || return 1
    jq -Rsne --argjson stored "$stored" '[inputs | split("\n")[] | select(. != "")] - $stored.notices == []' < <(notice_lines "$dir") >/dev/null 2>&1 || return 1
  fi
  stored=$(status_new_lines_since_cursor "$STATE/$task.status" 2>/dev/null) && [ -z "$stored" ] || return 1
  now=$(facts "$task") || return 1
  while IFS= read -r id; do
    same "$(jq -c .look "$STATE/dispatch/followups/$id.json")" "$now" || return 1
  done < "$dir/follow-ups"
  ! has_notices "$dir" || same "$(cat "$LOOKS/$task.json")" "$now"
}

book() {  # <event-dir>
  local dir=$1 task looked
  task=$(cat "$dir/task") || return 1
  # shellcheck disable=SC2046 # Ids are one word each.
  "$SCRIPT_DIR/fm-followup.sh" again "$(limit)" $(cat "$dir/follow-ups") || return 1
  has_notices "$dir" || return 0
  looked=$(jq -re .looked "$LOOKS/$task.json") || return 1
  "$SCRIPT_DIR/fm-followup.sh" add --id "look-$task" --task "$task" --at "$((looked + $(limit)))" --unless 'done' \
    --consider "No model has looked at this task for some hours, because a script saw notices about it and nothing recorded had changed. Check where it stands and what it needs." >/dev/null
}

looked() {  # <event-dir>
  local dir=$1 task before=null
  task=$(cat "$dir/task") || return 1
  case "$task" in ''|-) return 0 ;; esac
  if [ ! -s "$dir/look" ]; then rm -f "$LOOKS/$task.json"; return 0; fi
  mkdir -p "$LOOKS" || return 1
  # A record past the limit is no use to anyone, and its task may be gone.
  find "$LOOKS" -name '*.json' -mmin "+$(($(limit) / 60))" -exec rm -f {} + 2>/dev/null
  [ ! -s "$LOOKS/$task.json" ] || before=$(cat "$LOOKS/$task.json")
  # The notices already looked at count only while the facts stay the same.
  fm_dispatch_put "$LOOKS/$task.json" "$(notice_lines "$dir" | jq -Rsc --slurpfile look "$dir/look" --argjson before "$before" '
    (split("\n") | map(select(. != ""))) as $new
    | $look[0] + {notices: ($new + (if $before.facts == $look[0].facts then $before.notices else [] end) | unique)}')" || return 1
  "$SCRIPT_DIR/fm-followup.sh" unbook "look-$task"
}

[ "$#" -eq 2 ] || { case "${1:-}" in -h|--help) usage; exit 0 ;; esac; usage >&2; exit 2; }
case "$1" in
  facts)
    case "$2" in ''|.*|*[!A-Za-z0-9._-]*) exit 1 ;; esac
    facts "$2" ;;
  unchanged|book|looked) "$1" "$2" ;;
  *) usage >&2; exit 2 ;;
esac
