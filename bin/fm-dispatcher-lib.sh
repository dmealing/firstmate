#!/usr/bin/env bash
# fm-dispatcher-lib.sh - who owns a home's wake queue, and the dispatcher's
# on-disk records (one owner of both).
#
# Sourced after bin/fm-wake-lib.sh by the dispatcher (bin/fm-dispatcher.sh), its
# decision worker (bin/fm-decision.sh), and every script that must step aside
# while the dispatcher runs. docs/dispatcher.md owns the design and the runbook.
#
# OWNERSHIP. A home opts in with config/dispatcher (docs/configuration.md owns
# the file). The dispatcher owns the home's wakes only while all of these hold:
# the file is present, no away or quiet record (state/.afk) exists, its lock
# names a live process of the recorded identity, and its beat is fresh. Any
# other state is today's supervision, so a dead, hung, or switched-off
# dispatcher gives the wakes back without anyone telling the session.
# FM_DISPATCHER_STALE_SECS (default 120) is the beat's age limit.
#
# RECORDS, all under state/dispatch/:
#   beat                 the epoch of the last tick
#   running              the dispatcher took the queue; gone after the hand-back
#   watcher              the watcher child's pid and process identity
#   started-as           checksum of the code and settings the service runs with
#   starts               one epoch per service start (the crash-loop check)
#   events/<id>/         one event being handled:
#     rows               its wake sequence numbers, one a line
#     queue              those queue rows, verbatim
#     task class rule    single values ("-" when the event names no task)
#     group              what later rows must match to join this event
#     follow-ups         ids of the follow-ups this event fires
#     worker             the decision worker's pid and process identity
#     attempts           engine attempts started
#     engine-pid         the running engine's pid and identity; stopped before a retry
#     not-before         epoch before which no worker is started
#     cursor lines       the status span the decision was shown
#     outcome.json       what was decided; from here on no model is needed
#     message prompt closing result.json errors
#                        the conversation, rewritten by each try
#     try                the running or cut-off try's session id; gone once
#                        what it did is in the journal
#     stream             that try's events as they happened
#     tried              what earlier tries that decided nothing ran
#     unusable           what was wrong with the last try's DECISION line
#     lease-refused      last refused task lease claim: {at, task, holder, pid,
#                        since, age, count, error}; cleared once the lease clears
#     refused            starts the home's start limits refused, one JSON a line
#     done-<step>        a settle step already finished
#   outbox/<id>.json     news Quarterdeck has not accepted yet, or a question not
#                        filed yet: {title, body} with, for a question, asks,
#                        task (the event's) and, while it is being filed, target
#   followups/<id>.json  waiting follow-ups (bin/fm-followup.sh)
#   engine-failures      one byte per engine failure since the last success
#   stalled              news of a stuck event is out; gone once none is stuck
#   catch-up-seen        how much of the journal the session has been shown
#   parked               the session's Stop hook is waiting beside the dispatcher
#   list taken journaled snapshot, watcher.out, watcher.err, worker.log
#                        scratch and logs, rewritten or appended as it runs

# What a decision worker does with a router verdict, as awk rules over the class
# in $5 and the rule in $6. The router names a command for a `script` verdict but
# nothing runs it on its own, so a conversation does; a hold answered or parked is
# already recorded by the command that did it; a question for the captain goes to
# a conversation, which checks what already waits before it adds one; and so does a
# hold whose date arrived, because the captain may have settled it since.
# shellcheck disable=SC2034,SC2016 # Read by sourcing callers; the $ are awk's.
fm_dispatch_class_awk='
  $6 == "resolved-key" { $5 = "record" }
  $6 == "captain-question" || $6 == "hold-due" { $5 = "model" }
  $5 == "script" { $5 = "model" }'

_FM_DISPATCHER_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

fm_dispatcher_enabled() {  # <config-dir>
  [ -f "$1/dispatcher" ]
}

# The one line of config/dispatcher is the decision model; empty means opus.
fm_dispatcher_model() {  # <config-dir>
  local model=''
  read -r model _ < "$1/dispatcher" 2>/dev/null || true
  printf '%s\n' "${model:-opus}"
}

fm_dispatcher_owns() {  # <state-dir> <config-dir>
  local dir="$1/dispatch" lock="$1/.dispatcher.lock" pid recorded beat limit
  fm_dispatcher_enabled "$2" || return 1
  [ ! -e "$1/.afk" ] || return 1
  pid=$(cat "$lock/pid" 2>/dev/null) && fm_pid_alive "$pid" || return 1
  recorded=$(cat "$lock/pid-identity" 2>/dev/null) && [ -n "$recorded" ] || return 1
  [ "$(fm_pid_identity "$pid" 2>/dev/null)" = "$recorded" ] || return 1
  beat=$(cat "$dir/beat" 2>/dev/null) || return 1
  case "$beat" in ''|*[!0-9]*) return 1 ;; esac
  limit=${FM_DISPATCHER_STALE_SECS:-120}
  case "$limit" in ''|*[!0-9]*) limit=120 ;; esac
  [ $(( $(date +%s) - beat )) -le "$limit" ]
}

# Whether the process a two-line pid and identity record names is still running.
fm_dispatch_process_live() {  # <file>
  local pid='' identity=''
  [ -f "$1" ] || return 1
  { IFS= read -r pid && IFS= read -r identity; } < "$1" 2>/dev/null || return 1
  fm_pid_alive "$pid" && [ -n "$identity" ] && [ "$(fm_pid_identity "$pid" 2>/dev/null)" = "$identity" ]
}

fm_dispatch_worker_live() {  # <event-dir>
  fm_dispatch_process_live "$1/worker"
}

# Stop the engine a dead worker left running for an event, while it still
# answers to the identity bin/fm-supervision-engine-lib.sh recorded in
# <event-dir>/engine-pid.
fm_dispatch_stop_engine() {  # <event-dir>
  local pid='' identity='' tries=0
  IFS=$'\t' read -r pid identity < "$1/engine-pid" 2>/dev/null || true
  rm -f "$1/engine-pid"
  [ -n "$pid" ] && [ -n "$identity" ] || return 0
  while [ "$tries" -lt 100 ]; do
    fm_pid_alive "$pid" && [ "$(fm_pid_identity "$pid" 2>/dev/null | tr '\t\n' '  ' | sed 's/ *$//')" = "$identity" ] || return 0
    [ "$tries" -gt 0 ] || kill -TERM "$pid" 2>/dev/null || return 0
    sleep 0.1
    tries=$((tries + 1))
  done
  kill -KILL "$pid" 2>/dev/null || true
}

# Journal what a try that decided nothing had already done: whatever ended it,
# each effect then has a line. The line's event is `<event>.<session>` and its
# verdict `interrupted`; it lists no wakes, which stay with the event. A try that
# ran nothing but reads leaves none. Nothing is removed until the line is written.
fm_dispatch_journal_try() {  # <event-dir>
  local dir=$1 state id try did line rc=0
  fm_dispatch_stop_engine "$dir"
  [ -s "$dir/try" ] || return 0
  # What was decided gets the event's own line.
  [ ! -s "$dir/outcome.json" ] || return 0
  state=${dir%/dispatch/events/*} id=${dir##*/} try=$(cat "$dir/try")
  # shellcheck source=bin/fm-supervision-engine-lib.sh
  did=$( . "$_FM_DISPATCHER_LIB_DIR/fm-supervision-engine-lib.sh"; fm_supervision_engine_commands "$dir/stream") && [ -n "$did" ] || did=null
  if [ "$did" != '[]' ] && ! fm_dispatch_journaled "$state" "$id.$try"; then
    line=$(jq -cn --arg id "$id.$try" --arg class "$(cat "$dir/class" 2>/dev/null)" --arg rule "$(cat "$dir/rule" 2>/dev/null)" \
      --argjson attempts "$(cat "$dir/attempts" 2>/dev/null || echo 0)" --argjson did "$did" '
      {event: $id, class: $class, rule: $rule, attempts: $attempts, verdict: "interrupted",
       summary: (if $did == null then "A decision was cut off and left no record of what it ran; it may have acted"
         else "A decision was cut off after it ran: " + ($did | join("; ") | gsub("[\\n\\t]+"; " ")) end)[0:200],
       started: [$did // [] | .[] | .[0:300]]}') || return 1
    printf '%s\n' "$line" | FM_STATE_OVERRIDE=$state "$_FM_DISPATCHER_LIB_DIR/fm-fleet-ledger.sh" decision_made "$(cat "$dir/task" 2>/dev/null || echo -)" || return 1
  fi
  if [ "$did" = null ]; then echo '(no record of what it ran)' >> "$dir/tried"
  else jq -r '.[] | gsub("[\\n\\t]+"; " ")[0:300]' <<< "$did" >> "$dir/tried"; fi || rc=1
  [ "$rc" != 0 ] || rm -f "$dir/try"
  return "$rc"
}

# Remove an undecided event's record, once what its last try did is journaled.
fm_dispatch_forget() {  # <event-dir>
  fm_dispatch_journal_try "$1" || return 1
  rm -rf "$1"
}

# Three engine failures in a row: the engine, not the event, is the trouble.
fm_dispatch_engine_down() {  # <state-dir>
  [ -f "$1/dispatch/engine-failures" ] && [ "$(wc -c < "$1/dispatch/engine-failures")" -ge 3 ]
}

# Queue one item for Quarterdeck; `fm-decision.sh flush` delivers it.
fm_dispatch_news() {  # <state-dir> <id> <title> <body> [<question-fields-json>]
  local out="$1/dispatch/outbox"
  mkdir -p "$out" || return 1
  jq -cn --arg title "$3" --arg body "$4" --argjson more "${5:-{\}}" \
    '{title: ($title | if length > 120 then .[:117] + "..." else . end), body: $body} + $more' > "$out/$2.tmp" \
    && mv -f "$out/$2.tmp" "$out/$2.json"
}

# Space-separated sequence numbers of rows a live decision worker is handling.
fm_dispatch_held_rows() {  # <state-dir>
  local dir
  [ -d "$1/dispatch/events" ] || return 0
  for dir in "$1/dispatch/events"/*/; do
    [ -f "${dir}rows" ] || continue
    fm_dispatch_worker_live "${dir%/}" || continue
    tr '\n' ' ' < "${dir}rows"
  done
}

# Write one small record in place of the old one.
fm_dispatch_put() {  # <file> <text>
  printf '%s\n' "$2" > "$1.tmp.$$" && mv -f "$1.tmp.$$" "$1"
}

# End the watcher a dispatcher started, whichever process that was.
fm_dispatch_stop_watcher() {  # <state-dir>
  local record="$1/dispatch/watcher" pid tries=0
  if fm_dispatch_process_live "$record"; then
    pid=$(head -n 1 "$record")
    kill "$pid" 2>/dev/null || true
    while fm_dispatch_process_live "$record" && [ "$tries" -lt 50 ]; do
      sleep 0.1
      tries=$((tries + 1))
    done
  fi
  rm -f "$record"
}

# Clear up after a dispatcher that is gone, so today's supervision sees every
# row it left: its watcher reports to nobody, and a decision it had started may
# have left the recovery marker saying the queue is being handled. Costs one
# file test in a home where no dispatcher ran since the last call.
fm_dispatcher_hand_back() {  # <state-dir> <config-dir>
  [ -e "$1/dispatch/running" ] || return 0
  ! fm_dispatcher_owns "$1" "$2" || return 0
  fm_dispatch_stop_watcher "$1"
  # Nothing watches follow-ups once the home is switched off.
  fm_dispatcher_enabled "$2" || FM_STATE_OVERRIDE=$1 FM_CONFIG_OVERRIDE=$2 "$_FM_DISPATCHER_LIB_DIR/fm-followup.sh" queue-all >/dev/null 2>&1 || true
  # The session that takes over must see what a killed decision already did.
  local dir
  for dir in "$1/dispatch/events"/*/; do
    if [ -s "${dir}try" ] && ! fm_dispatch_worker_live "${dir%/}"; then
      FM_CONFIG_OVERRIDE=$2 fm_dispatch_journal_try "${dir%/}" || true
    fi
  done
  # Under the queue lock, so that a decision's drain falls wholly before this,
  # and is undone by it, or wholly after, and leaves the marker alone.
  # Gone before the marker is set: a decision that ends after this does the same.
  local rc=0
  fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || return 1
  rm -f "$1/dispatch/running"
  fm_dispatch_reopen_rows "$1" || { : > "$1/dispatch/running"; rc=1; }
  fm_lock_release "$FM_WAKE_QUEUE_LOCK"
  return "$rc"
}

# Have the next look at the queue surface the rows in it, unless a dispatcher
# is there to take them.
fm_dispatch_reopen_rows() {  # <state-dir>
  [ ! -e "$1/dispatch/running" ] && [ -s "$1/.wake-queue" ] || return 0
  fm_recovery_marker_publish "$1/.watcher-down" downtime
}

# Wait while the dispatcher owns the home. One waiter per home: the newest names
# itself in state/dispatch/parked and older ones leave. Two misses in a row are
# needed, so a service restart is not a loss.
# Returns 0 when ownership is gone, 1 when a newer waiter took over, 2 when
# <seconds> passed first.
fm_dispatcher_park() {  # <state-dir> <config-dir> <seconds>
  local parked="$1/dispatch/parked" me="${BASHPID:-$$}" misses=0 poll=${FM_DISPATCHER_PARK_POLL:-15} end
  end=$(( $(date +%s) + $3 ))
  fm_dispatch_put "$parked" "$me" || return 1
  while :; do
    [ "$(cat "$parked" 2>/dev/null)" = "$me" ] || return 1
    if fm_dispatcher_owns "$1" "$2"; then
      misses=0
    else
      misses=$((misses + 1))
      [ "$misses" -lt 2 ] || return 0
    fi
    [ "$(date +%s)" -lt "$end" ] || return 2
    sleep "$poll" &
    wait "$!" 2>/dev/null || true
  done
}

# Whether the journal already holds a decision naming <id>: an event id, or one
# wake row as <epoch>-<seq>.
fm_dispatch_journaled() {  # <state-dir> <id>
  grep -F '"event":"decision.made"' "$1/fleet-ledger.jsonl" 2>/dev/null | grep -qF "\"$2\""
}
