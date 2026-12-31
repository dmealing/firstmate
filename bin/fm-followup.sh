#!/usr/bin/env bash
# fm-followup.sh - record what to look at again, and when, so no conversation
# has to stay open to remember it.
#
# Usage:
#   fm-followup.sh add --consider <text> (--when <task> <state> | --at <UTC time> [--task <task> [--unless <state>]]) [--id <id>]
#   fm-followup.sh import <id-prefix> [<task> [<status bytes> [<look-file>]]] < <JSON array>
#   fm-followup.sh note <text> [--task <task>]
#   fm-followup.sh list
#   fm-followup.sh match <task> <state>...
#   fm-followup.sh text <id>
#   fm-followup.sh drop <id>...
#   fm-followup.sh early <id>...
#   fm-followup.sh again <limit seconds> <id>...
#   fm-followup.sh defer <default seconds> <id>...
#   fm-followup.sh unbook <id>...
#   fm-followup.sh queue-due | queue-all
#
# add     "When <task> reaches <state>, consider <text>", or "at <UTC time>,
#         consider <text>". <state> is a status verb (done, failed, blocked,
#         needs-decision, ...), `merged`, `stopped` (its endpoint went quiet or
#         its turn ended), or `any`. The time is 2030-01-31T09:00Z or epoch
#         seconds. Prints the id; adding the same --id again changes nothing.
#         --unless <state> makes a timed follow-up lapse once its task has
#         reached that state (done, failed, blocked, needs-decision, merged);
#         `must-run` stores no end state, so it always runs at its time.
# note    Record a promise made to the captain that has no time or trigger, as a
#         line in the home's journal, so later decisions and catch-ups see it.
# import  Add what a decision asked for: each entry is {"task","state","consider"}
#         or {"at","task","unless","consider"}. An entry that is neither, such as
#         a bare sentence, is kept and comes back four hours later.
#         An entry that gives both a valid time and a task but no `unless`
#         defaults to `done` with `unless_defaulted: true` recorded; `must-run`
#         stores no end state, so it always runs at its time. No other entry has
#         an `unless` filled in.
#         <status bytes> is how much of <task>'s status log the decision was
#         shown: a state it was looking at when it asked is not what it waits
#         for, so only a later line fires that entry.
#         <look-file> holds the facts the decision's look at <task> started from
#         (bin/fm-look.sh). They are stored with each timed entry on <task> that
#         has an `unless`, which marks it as a check: `must-run` stores none so
#         it runs at its time whatever the task does.
# list    One line per waiting follow-up.
# match   Print the ids that <task> reaching any of <state>... fires.
# queue-due  Queue a `check followup:<task>:<id>` notification for each follow-up
#         whose time has come or whose task is already in its state (the last
#         status line says so, or the journal holds its merge). Adding such a
#         follow-up queues it the same way. A queued one is kept until its event is handled
#         (`drop`), or until its notification is gone from the queue.
# early   Put back a follow-up whose notification was queued before its time, as
#         queue-all does. Succeeds only when every id named was early.
# again   Put a queued follow-up with stored facts back to wait as long as it did
#         the first time, but not past <limit seconds> after a model last looked.
#         One that is not queued is left alone, so it is safe to repeat.
# defer   Put a queued timed follow-up back to wait for its original interval
#         (clamped to 60..3600 seconds) or <default seconds> when none applies,
#         recording defer_secs so repeated deferrals keep the same cadence. One
#         that is missing or not queued is left alone, so it is safe to repeat.
# unbook  Remove a follow-up unless its notification is already queued.
# queue-all  Queue every follow-up at once. Used when the dispatcher is switched
#         off, since nothing else watches for them.
#
# SAME AND OVERTAKEN. Both queue commands first tidy what waits, from the records
# alone and never from the words:
#   Follow-ups with the same task and the same trigger (state, or time and
#   `unless`) become one that holds every text, and keeps stored facts only when
#   all of them have the same.
#   A timed one is dropped once its task reached its `unless` state after the
#   follow-up was made: a later status line says so, or the journal holds the
#   merge, which also ends the wait for `done`.
#   One that waits for a state comes due when its task is cleaned up, because
#   nothing can fire it after that.
#   Anything else is kept.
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

# Whether the journal holds <event> for <task>, at or after <epoch> when given.
journal_has() {  # <event> <task> [<epoch>]
  grep -aF "\"event\":\"$1\"" "$STATE/fleet-ledger.jsonl" 2>/dev/null | grep -aF "\"task\":\"$2\"" \
    | LC_ALL=C tr -d '\000' \
    | jq -Rne --argjson since "${3:-0}" '[inputs | fromjson? | select(type == "object" and (.ts | type) == "number" and .ts >= $since)] | length > 0' >/dev/null
}

status_size() {  # <task>
  { wc -c < "$STATE/$1.status"; } 2>/dev/null | tr -d ' ' | grep . || echo 0
}

# Whether <task> is in <state> now: its last status line says so, or the journal
# holds its merge (a PR or a local landing). Neither `any` nor `stopped` is a
# state that lasts, so only an event can fire those. A log still <seen> bytes
# long says nothing new.
reached_now() {  # <task> <state> [<seen>]
  local line verb
  case "$2" in
    ''|any|stopped) return 1 ;;
    merged) journal_has task.merged "$1" ;;
    *)
      [ -f "$STATE/$1.status" ] && [ "$(status_size "$1")" != "${3:-}" ] || return 1
      line=$(tail -n 1 "$STATE/$1.status")
      status_line_verb "$line" verb
      [ "$verb" = "$2" ]
      ;;
  esac
}

# Whether <task> came to <state> since a follow-up made at <epoch> with <seen>
# bytes of status log behind it. A log shorter than that is another one, and
# says nothing.
passed_since() {  # <task> <state> <epoch> <seen>
  local line verb
  case "$2" in merged|done) ! journal_has task.merged "$1" "$3" || return 0 ;; esac
  [ "$(status_size "$1")" -gt "$4" ] || return 1
  while IFS= read -r line; do
    status_line_verb "$line" verb
    [ "$verb" != "$2" ] || return 0
  done < <(tail -c "+$(($4 + 1))" "$STATE/$1.status")
  return 1
}

store() {  # <id> <task> <state> <at-epoch> <consider> [<unless> [<seen> [<look-json> [<unless-defaulted>]]]]
  local state=$3 at=$4 seen=${7:-} defaulted=${9:-}
  [ ! -e "$DIR/$1.json" ] || return 0
  mkdir -p "$DIR" || return 1
  if [ -n "$state" ] && reached_now "$2" "$state" "$seen"; then state='' at=$(date +%s); fi
  [ -n "$seen" ] || [ -z "$2" ] || seen=$(status_size "$2")
  jq -cn --arg id "$1" --arg task "$2" --arg state "$state" --arg at "$at" --arg consider "$5" --arg unless "${6:-}" --arg seen "$seen" --argjson look "${8:-null}" --arg defaulted "$defaulted" \
    '{id: $id, task: $task, state: $state, at: ($at | if . == "" then null else tonumber end), consider: $consider[0:500], created: (now | floor)}
      + (if $unless == "" then {} else {unless: $unless} end)
      + (if $defaulted == "1" then {unless_defaulted: true} else {} end)
      + (if $seen == "" then {} else {seen: ($seen | tonumber)} end)
      + (if $look == null then {} else {look: ($look + {every: (($at | tonumber) - (now | floor))})} end)' \
    > "$DIR/$1.tmp.$$" && mv -f "$DIR/$1.tmp.$$" "$DIR/$1.json"
}

attached() { grep -qxF "$1" "$STATE"/dispatch/events/*/follow-ups 2>/dev/null; }

# One line per follow-up file: file, queued, task, state, at, unless, created,
# seen, and last what makes two of them the same; "-" for an absent one. One
# process for all of them, because the dispatcher asks every few seconds.
records() {  # <file>...
  jq -Rr 'fromjson? | select(type == "object")
    | [input_filename, .queued // false, (.task, .state, .at, .unless, .created, .seen | if . == null or . == "" then "-" else . end),
       ([.task, .state, .at, .unless // ""] | tojson)] | @tsv' "$@" /dev/null 2>/dev/null
}

# Whether its time has come, its task is in its state, or its task is gone.
is_due() {  # <task> <state> <at> <created> <seen>
  if [ "$3" != - ]; then [ "$3" -le "$(date +%s)" ]; return; fi
  reached_now "$1" "$2" "$5" || journal_has task.cleaned_up "$1" "$4"
}

# See SAME AND OVERTAKEN above. Only follow-ups no notification and no event
# holds yet are touched. The one kept has every text before the others go.
tidy() {
  local f queued task state at unless created seen key last='' first=''
  while IFS=$'\t' read -r f queued task state at unless created seen key; do
    [ "$queued" != true ] && [ "$task" != - ] || continue
    id=${f##*/}
    ! attached "${id%.json}" || continue
    if [ "$unless" != - ] && [ "$seen" != - ] && passed_since "$task" "$unless" "$created" "$seen"; then
      rm -f "$f"
    elif [ "$key" != "$last" ]; then
      last=$key first=$f
    else
      # The earlier start of the wait stands, so nothing reached since is missed.
      jq -cs '.[0] + {also: ([(.[0].also // [])[], .[1].consider, (.[1].also // [])[]] - [.[0].consider] | unique)}
          | if .look.facts == $later[0].look.facts and .look != null then .look.looked = ([.look.looked, $later[0].look.looked] | min) else del(.look) end' --slurpfile later "$f" "$first" "$f" > "$first.tmp.$$" \
        && mv -f "$first.tmp.$$" "$first" && rm -f "$f"
    fi
  done < <(records "$DIR"/*.json | LC_ALL=C sort -t "$(printf '\t')" -k9,9 -k7,7n)
}

all_text() { jq -r '[.consider, (.also // [])[]] | join(" Also: ") | gsub("[\\t\\n\\r]+"; " ")' "$1"; }

queue_one() {  # <file>
  local id task consider
  id=$(jq -r .id "$1") task=$(jq -r .task "$1") consider=$(all_text "$1")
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
    id='' task='' state='' at='' consider='' unless=''
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --consider) consider=${2:-}; shift 2 || bad "--consider needs text" ;;
        --when) task=${2:-} state=${3:-}; shift 3 || bad "--when needs a task and a state" ;;
        --at) at=$(epoch_of "${2:-}") && [ -n "$at" ] || bad "--at needs a UTC time such as 2030-01-31T09:00Z"; shift 2 ;;
        --task) task=${2:-}; shift 2 || bad "--task needs a task" ;;
        --unless) unless=${2:-}; shift 2 || bad "--unless needs a state" ;;
        --id) id=${2:-}; shift 2 || bad "--id needs an id" ;;
        *) bad "unknown option $1" ;;
      esac
    done
    [ -n "$consider" ] || bad "--consider is required"
    [ -z "$task" ] || id_ok "$task" || bad "invalid task $task"
    if [ -n "$at" ]; then [ -z "$state" ] || bad "use --when or --at, not both"
    else [ -n "$task" ] && [ -n "$state" ] || bad "--when <task> <state> or --at <time> is required"; fi
    case "$state$unless" in *[!a-z-]*) bad "invalid state $state$unless" ;; esac
    [ -z "$unless" ] || { [ -n "$at" ] && [ -n "$task" ]; } || bad "--unless goes with --at and --task"
    [ "$unless" != must-run ] || unless=''
    [ -n "$id" ] || id="f$(date +%s)-$$"
    id_ok "$id" || bad "invalid id $id"
    store "$id" "$task" "$state" "$at" "$consider" "$unless" || fail "could not record the follow-up"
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
    prefix=${1:-} own=${2:-} shown=${3:-} look_file=${4:-}
    case "$shown" in *[!0-9]*) shown='' ;; esac
    id_ok "$prefix" || bad "import needs an id prefix"
    n=0
    while IFS= read -r entry; do
      [ -n "$entry" ] || continue
      n=$((n + 1))
      task=$(jq -r 'if type == "object" then .task // "" | tostring else "" end' <<< "$entry")
      state=$(jq -r 'if type == "object" then .state // "" | tostring else "" end' <<< "$entry")
      at=$(epoch_of "$(jq -r 'if type == "object" then .at // "" | tostring else "" end' <<< "$entry")") || at=''
      consider=$(jq -r 'if type == "object" then (.consider // tojson) | tostring else tostring end' <<< "$entry")
      unless=$(jq -r 'if type == "object" then .unless // "" | tostring else "" end' <<< "$entry")
      id_ok "$task" || task=''
      timed_task=${at:+$task}
      case "$state" in *[!a-z-]*) state='' ;; esac
      case "$unless" in *[!a-z-]*) unless='' ;; esac
      if [ -n "$at" ]; then state=''
      elif [ -z "$task" ] || [ -z "$state" ]; then state='' at=$(( $(date +%s) + 14400 )); fi
      seen='' task=${task:-$own} unless_defaulted=''
      if [ "$unless" = must-run ] || [ -z "$at" ] || [ -z "$task" ]; then
        unless=''
      elif [ -z "$unless" ] && [ -n "$timed_task" ]; then
        unless='done'
        unless_defaulted=1
      fi
      [ -z "$task" ] || [ "$task" != "$own" ] || seen=$shown
      look=''
      if [ -s "$look_file" ] && [ -n "$own" ] && [ "$task" = "$own" ] && [ -n "$unless" ] && [ "${at:-0}" -gt "$(date +%s)" ]; then
        look=$(cat "$look_file")
      fi
      store "$prefix-$n" "$task" "$state" "$at" "$consider" "$unless" "$seen" "$look" "$unless_defaulted" || fail "could not record follow-up $n"
    done < <(jq -c 'if type == "array" then .[] else empty end' 2>/dev/null)
    ;;
  list)
    for f in "$DIR"/*.json; do
      [ -f "$f" ] || continue
      jq -r '.id + "  " + (if .at then "at " + (.at | todateiso8601) + (if .task == "" then "" else " (" + .task + (if .unless then " unless " + .unless else "" end) + ")" end) else "when " + .task + " is " + .state end) + ": " + ([.consider, (.also // [])[]] | join(" Also: "))' "$f"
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
    all_text "$DIR/$1.json" 2>/dev/null
    ;;
  drop)
    for id in "$@"; do id_ok "$id" || bad "invalid id $id"; rm -f "$DIR/$id.json"; done
    ;;
  unbook)
    for id in "$@"; do
      id_ok "$id" || bad "invalid id $id"
      [ ! -f "$DIR/$id.json" ] || jq -e '.queued == true' "$DIR/$id.json" >/dev/null 2>&1 || rm -f "$DIR/$id.json"
    done
    ;;
  again)
    case "${1:-}" in ''|*[!0-9]*) bad "again needs the limit in seconds" ;; esac
    limit=$1
    shift
    for id in "$@"; do
      id_ok "$id" || bad "invalid id $id"
      f="$DIR/$id.json"
      { [ -f "$f" ] && jq -e '.queued == true' "$f" >/dev/null 2>&1; } || continue
      if ! { jq -ce --argjson limit "$limit" 'select(.look.facts != null and .at != null)
        | .at = ([(now | floor) + .look.every, .look.looked + $limit] | min) | del(.queued)' "$f" > "$f.tmp.$$" \
        && mv -f "$f.tmp.$$" "$f"; }; then
        rm -f "$f.tmp.$$"
        fail "could not book $id again"
      fi
    done
    ;;
  defer)
    case "${1:-}" in ''|0|*[!0-9]*) bad "defer needs a positive number of seconds" ;; esac
    limit=$1
    shift
    for id in "$@"; do
      id_ok "$id" || bad "invalid id $id"
      f="$DIR/$id.json"
      { [ -f "$f" ] && jq -e '.queued == true' "$f" >/dev/null 2>&1; } || continue
      if ! { jq -ce --argjson fallback "$limit" --arg override "${FM_DISPATCHER_CAPACITY_DEFER_SECS:-}" '
        select(.at != null)
        | (if ($override | test("^[1-9][0-9]*$")) then ($override | tonumber)
           elif (.defer_secs | type) == "number" and .defer_secs >= 60 then .defer_secs
           elif (.created | type) == "number" and (.at - .created) >= 60 and (.at - .created) <= 3600 then (.at - .created)
           else $fallback end) as $delay
        | .defer_secs = $delay | .at = ((now | floor) + $delay) | del(.queued)' "$f" > "$f.tmp.$$" \
        && mv -f "$f.tmp.$$" "$f"; }; then
        rm -f "$f.tmp.$$"
        fail "could not defer $id"
      fi
    done
    ;;
  early)
    rc=0
    for id in "$@"; do
      id_ok "$id" || bad "invalid id $id"
      f="$DIR/$id.json"
      IFS=$'\t' read -r _ _ task state at _ created seen _ < <(records "$f") || { rc=1; continue; }
      # A crash after this queues it again at its time, so nothing is lost.
      ! is_due "$task" "$state" "$at" "$created" "$seen" && jq -c 'del(.queued)' "$f" > "$f.tmp.$$" && mv -f "$f.tmp.$$" "$f" || rc=1
    done
    exit "$rc"
    ;;
  queue-due|queue-all)
    rc=0
    tidy
    while IFS=$'\t' read -r f queued task state at _ created seen _; do
      id=${f##*/}; id=${id%.json}
      if [ "$queued" = true ]; then
        # Its notification was handled elsewhere once no queue row or event names it.
        grep -qF ":$id	" "$STATE/.wake-queue" "$STATE"/dispatch/events/*/queue 2>/dev/null || attached "$id" || rm -f "$f"
      elif [ "$cmd" = queue-all ] || { ! attached "$id" && is_due "$task" "$state" "$at" "$created" "$seen"; }; then
        queue_one "$f" || rc=1
      fi
    done < <(records "$DIR"/*.json)
    exit "$rc"
    ;;
  -h|--help) usage ;;
  *) usage >&2; exit 2 ;;
esac
