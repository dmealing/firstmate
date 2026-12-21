#!/usr/bin/env bash
# fm-followup.sh - record what to look at again, and when, so no conversation
# has to stay open to remember it.
#
# Usage:
#   fm-followup.sh add --consider <text> (--when <task> <state> | --at <UTC time> [--task <task>]) [--id <id>]
#   fm-followup.sh import <id-prefix> [<task>] < <JSON array>
#   fm-followup.sh note <text> [--task <task>]
#   fm-followup.sh list
#   fm-followup.sh match <task> <state>...
#   fm-followup.sh text <id>
#   fm-followup.sh drop <id>...
#   fm-followup.sh queue-due | queue-all
#
# add     "When <task> reaches <state>, consider <text>", or "at <UTC time>,
#         consider <text>". <state> is a status verb (done, failed, blocked,
#         needs-decision, ...), `merged`, `stopped` (its endpoint went quiet or
#         its turn ended), or `any`. The time is 2030-01-31T09:00Z or epoch
#         seconds. Prints the id; adding the same --id again changes nothing.
# note    Record a promise made to the captain that has no time or trigger, as a
#         line in the home's journal, so later decisions and catch-ups see it.
# import  Add what a decision asked for: each entry is {"task","state","consider"}
#         or {"at","task","consider"}. An entry that is neither, such as a bare
#         sentence, is kept and comes back four hours later.
# list    One line per waiting follow-up.
# match   Print the ids that <task> reaching any of <state>... fires.
# queue-due  Queue a `check followup:<task>:<id>` notification for each follow-up
#         whose time has come or whose task is already in its state (the last
#         status line says so, or the journal holds its merge). Adding such a
#         follow-up queues it the same way. A queued one is kept until its event is handled
#         (`drop`), or until its notification is gone from the queue.
# queue-all  Queue every follow-up at once. Used when the dispatcher is switched
#         off, since nothing else watches for them.
#
# One JSON file per follow-up under state/dispatch/followups/. The dispatcher
# (bin/fm-dispatcher.sh) attaches a follow-up to the event that fires it.
# add and note refuse unless config/dispatcher exists. Exit: 0 ok, 1 could not
# record, 2 usage.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
DIR="$STATE/dispatch/followups"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$SCRIPT_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-dispatcher-lib.sh
. "$SCRIPT_DIR/fm-dispatcher-lib.sh"

usage() { sed -n '2,/^set -u$/p' "${BASH_SOURCE[0]}" | sed '$d; s/^# \{0,1\}//'; }
bad() { printf 'fm-followup: %s\n' "$1" >&2; exit 2; }
fail() { printf 'fm-followup: %s\n' "$1" >&2; exit 1; }
id_ok() { case "$1" in ''|.*|*[!A-Za-z0-9._-]*) return 1 ;; esac; }
need_enabled() { fm_dispatcher_enabled "$CONFIG" || fail "this home has no dispatcher (config/dispatcher), so nothing would fire a follow-up"; }

epoch_of() {  # <UTC time or epoch>
  case "$1" in
    ''|*[!0-9]*) jq -rn --arg t "$1" '$t | sub("^(?<d>[0-9-]+T[0-9]+:[0-9]+)Z$"; "\(.d):00Z") | fromdateiso8601' 2>/dev/null ;;
    *) printf '%s\n' "$1" ;;
  esac
}

# Whether <task> is in <state> now: its last status line says so, or the journal
# holds its merge (a PR or a local landing). Neither `any` nor `stopped` is a
# state that lasts, so only an event can fire those.
reached_now() {  # <task> <state>
  local line verb
  case "$2" in
    ''|any|stopped) return 1 ;;
    merged) grep -F '"event":"task.merged"' "$STATE/fleet-ledger.jsonl" 2>/dev/null | grep -qF "\"task\":\"$1\"" ;;
    *)
      [ -f "$STATE/$1.status" ] || return 1
      line=$(tail -n 1 "$STATE/$1.status")
      status_line_verb "$line" verb
      [ "$verb" = "$2" ]
      ;;
  esac
}

store() {  # <id> <task> <state> <at-epoch> <consider>
  local state=$3 at=$4
  [ ! -e "$DIR/$1.json" ] || return 0
  mkdir -p "$DIR" || return 1
  if [ -n "$state" ] && reached_now "$2" "$state"; then state='' at=$(date +%s); fi
  jq -cn --arg id "$1" --arg task "$2" --arg state "$state" --arg at "$at" --arg consider "$5" \
    '{id: $id, task: $task, state: $state, at: ($at | if . == "" then null else tonumber end), consider: $consider[0:500], created: (now | floor)}' \
    > "$DIR/$1.tmp.$$" && mv -f "$DIR/$1.tmp.$$" "$DIR/$1.json"
}

queue_one() {  # <file>
  local id task consider
  id=$(jq -r .id "$1") task=$(jq -r .task "$1") consider=$(jq -r '.consider | gsub("[\\t\\n\\r]+"; " ")' "$1")
  [ -n "$id" ] || return 1
  # Queue first, then mark: a crash between them repeats the notice, never loses it.
  fm_wake_append check "followup:$task:$id" "follow-up due: $consider" \
    && jq -c '.queued = true' "$1" > "$1.tmp.$$" && mv -f "$1.tmp.$$" "$1"
}

cmd=${1:-}
[ "$#" -eq 0 ] || shift
case "$cmd" in
  add)
    need_enabled
    id='' task='' state='' at='' consider=''
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --consider) consider=${2:-}; shift 2 || bad "--consider needs text" ;;
        --when) task=${2:-} state=${3:-}; shift 3 || bad "--when needs a task and a state" ;;
        --at) at=$(epoch_of "${2:-}") && [ -n "$at" ] || bad "--at needs a UTC time such as 2030-01-31T09:00Z"; shift 2 ;;
        --task) task=${2:-}; shift 2 || bad "--task needs a task" ;;
        --id) id=${2:-}; shift 2 || bad "--id needs an id" ;;
        *) bad "unknown option $1" ;;
      esac
    done
    [ -n "$consider" ] || bad "--consider is required"
    [ -z "$task" ] || id_ok "$task" || bad "invalid task $task"
    if [ -n "$at" ]; then [ -z "$state" ] || bad "use --when or --at, not both"
    else [ -n "$task" ] && [ -n "$state" ] || bad "--when <task> <state> or --at <time> is required"; fi
    case "$state" in *[!a-z-]*) bad "invalid state $state" ;; esac
    [ -n "$id" ] || id="f$(date +%s)-$$"
    id_ok "$id" || bad "invalid id $id"
    store "$id" "$task" "$state" "$at" "$consider" || fail "could not record the follow-up"
    printf '%s\n' "$id"
    ;;
  note)
    need_enabled
    text=${1:-} task=-
    [ -n "$text" ] || bad "note needs text"
    case "$#:${2:-}" in 1:) ;; 3:--task) id_ok "$3" || bad "invalid task $3"; task=$3 ;; *) bad "note takes text and an optional --task <task>" ;; esac
    jq -cn --arg id "n$(date +%s)-$$" --arg text "$text" \
      '{event: $id, class: "note", verdict: "promise", summary: ($text | gsub("[\\t\\n\\r]+"; " "))[0:200], started: []}' \
      | "$SCRIPT_DIR/fm-fleet-ledger.sh" decision_made "$task" || fail "could not record the note"
    ;;
  import)
    prefix=${1:-} own=${2:-}
    id_ok "$prefix" || bad "import needs an id prefix"
    n=0
    while IFS= read -r entry; do
      [ -n "$entry" ] || continue
      n=$((n + 1))
      task=$(jq -r 'if type == "object" then .task // "" | tostring else "" end' <<< "$entry")
      state=$(jq -r 'if type == "object" then .state // "" | tostring else "" end' <<< "$entry")
      at=$(epoch_of "$(jq -r 'if type == "object" then .at // "" | tostring else "" end' <<< "$entry")") || at=''
      consider=$(jq -r 'if type == "object" then (.consider // tojson) | tostring else tostring end' <<< "$entry")
      id_ok "$task" || task=''
      case "$state" in *[!a-z-]*) state='' ;; esac
      if [ -n "$at" ]; then state=''
      elif [ -z "$task" ] || [ -z "$state" ]; then state='' at=$(( $(date +%s) + 14400 )); fi
      store "$prefix-$n" "${task:-$own}" "$state" "$at" "$consider" || fail "could not record follow-up $n"
    done < <(jq -c 'if type == "array" then .[] else empty end' 2>/dev/null)
    ;;
  list)
    for f in "$DIR"/*.json; do
      [ -f "$f" ] || continue
      jq -r '.id + "  " + (if .at then "at " + (.at | todateiso8601) + (if .task == "" then "" else " (" + .task + ")" end) else "when " + .task + " is " + .state end) + ": " + .consider' "$f"
    done
    ;;
  match)
    task=${1:-}
    [ "$#" -ge 2 ] || bad "match needs a task and a state"
    shift
    for f in "$DIR"/*.json; do
      [ -f "$f" ] || continue
      jq -r --arg t "$task" --arg s " $* " 'select(.at == null and .task == $t and (.state == "any" or (.state as $w | $s | contains(" " + $w + " ")))) | .id' "$f"
    done
    ;;
  text)
    id_ok "${1:-}" || bad "text needs an id"
    jq -r .consider "$DIR/$1.json" 2>/dev/null
    ;;
  drop)
    for id in "$@"; do id_ok "$id" || bad "invalid id $id"; rm -f "$DIR/$id.json"; done
    ;;
  queue-due|queue-all)
    now=$(date +%s) rc=0
    for f in "$DIR"/*.json; do
      [ -f "$f" ] || continue
      id=${f##*/}; id=${id%.json}
      if [ "$(jq -r '.queued // false' "$f")" = true ]; then
        # Its notification was handled elsewhere once no queue row or event names it.
        grep -qF ":$id	" "$STATE/.wake-queue" "$STATE"/dispatch/events/*/queue 2>/dev/null \
          || grep -qxF "$id" "$STATE"/dispatch/events/*/follow-ups 2>/dev/null || rm -f "$f"
      elif [ "$cmd" = queue-all ] || [ "$(jq -r --argjson now "$now" '.at != null and .at <= $now' "$f")" = true ] \
        || { reached_now "$(jq -r .task "$f")" "$(jq -r '.state // ""' "$f")" && ! grep -qxF "$id" "$STATE"/dispatch/events/*/follow-ups 2>/dev/null; }; then
        queue_one "$f" || rc=1
      fi
    done
    exit "$rc"
    ;;
  -h|--help) usage ;;
  *) usage >&2; exit 2 ;;
esac
