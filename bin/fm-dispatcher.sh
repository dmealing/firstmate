#!/usr/bin/env bash
# fm-dispatcher.sh - the small always-on process that gives each of a home's
# wakes to a script or to one fresh decision conversation. It runs no model.
#
# Usage:
#   fm-dispatcher.sh run          run until stopped (what the service runs)
#   fm-dispatcher.sh once         one pass in the foreground, then exit
#   fm-dispatcher.sh status       say what it is doing; exit 0 while it owns the
#                                 home's wakes, 1 otherwise
#   fm-dispatcher.sh unit         print a systemd user unit for this home
#   fm-dispatcher.sh restart-if-changed
#                                 restart its service when the code or a setting
#                                 changed since it started, or it is not running
#   fm-dispatcher.sh lookout      wait until a running dispatcher is lost, then
#                                 tell the captain
#   fm-dispatcher.sh notice-lost  tell the captain that it is lost
#   fm-dispatcher.sh planned-test <minutes>|off
#                                 say a planned test is running
#
# planned-test: run it before stopping, killing, or starving a dispatcher on
# purpose. Until the time is up (1 to 240 minutes), or `off`, every notice this
# script raises about its own health has a title that starts "Planned test:".
# The time limit keeps a forgotten test from mislabelling a real failure.
#
# docs/dispatcher.md owns the design and the switch-on, check, and switch-back
# steps; bin/fm-dispatcher-lib.sh owns the opt-in, the ownership rule, and the
# records. `run` refuses to start unless the home has config/dispatcher,
# config/fleet-ledger (the journal) and config/quarterdeck (Quarterdeck;
# legacy config/attention-ledger is also accepted for one release).
#
# EACH PASS: write the beat; keep bin/fm-watch.sh running; have bin/fm-router.sh
# log and class the queue; queue the follow-ups that are due; make news of an
# instruction the live session left unread; send news still waiting; make events of
# the queued rows; start what can start.
#   An event is all queued rows of one task, or one row that names no task, or
#   every heartbeat. A task has one event at a time: rows that arrive before it
#   starts join it, later ones wait for it to finish. A row waits
#   FM_DISPATCHER_SETTLE_SECS (default 10) so a burst becomes one event.
#   A row a live session has drained but not acknowledged is left to it for
#   FM_DISPATCHER_CLAIM_SECS (default 900).
#   A repeat look whose recorded facts have not changed starts no conversation: it
#   is booked again (bin/fm-look.sh). A model still looks once a task has gone
#   FM_DISPATCHER_LOOK_LIMIT_SECS (default 14400, four hours; 0 for a model every
#   time) without one.
# At most FM_DISPATCHER_MAX (default 2) decisions run at once in the home;
# bin/fm-decision.sh owns the machine-wide cap and everything after the start.
# A script's event (deploy-ready) starts beside them: it runs no conversation, so
# neither that limit nor an engine outage counts it.
#
# While state/.afk exists it stands down and today's away supervision runs.
# After three engine failures in a row it starts one decision every
# FM_DISPATCHER_OUTAGE_SECS (default 600) until one works. An event no
# conversation has taken for half an hour is news for the captain.
#
# `run` exits 78 when it must not be restarted: a setting is missing, the home
# was switched off, or it has started five times in ten minutes.
#
# `restart-if-changed` is what the self-update runs for each home. A running
# dispatcher keeps the code and settings it started with, so it records a
# checksum of both; this compares that with what is on disk. It restarts only the
# systemd user unit that runs this home's dispatcher, never a session. The queue
# and the events are files, and a decision under way outlives the restart, so
# nothing is lost. Silent in a home that is not switched on; otherwise one
# `dispatcher: ...` line. Exit 1 when a restart was due and did not happen. It
# waits FM_DISPATCHER_RESTART_WAIT seconds (default 120) for the new one.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$SCRIPT_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-dispatcher-lib.sh
. "$SCRIPT_DIR/fm-dispatcher-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-lease-lib.sh
. "$SCRIPT_DIR/fm-lease-lib.sh"

DISPATCH="$STATE/dispatch"
EVENTS="$DISPATCH/events"
LOCK="$STATE/.dispatcher.lock"
LOG="$STATE/.dispatcher.log"
HELD=0 WATCHER='' WATCHER_STARTED=0 WATCHER_NEXT=0 WATCHER_FAILS=0

usage() { sed -n '2,/^set -u$/p' "${BASH_SOURCE[0]}" | sed '$d; s/^# \{0,1\}//'; }
now() { date +%s; }
fmt_utc() {  # <epoch>
  date -u -d "@$1" '+%Y-%m-%dT%H:%MZ' 2>/dev/null \
    || date -u -r "$1" '+%Y-%m-%dT%H:%MZ' 2>/dev/null \
    || printf '%s' "$1"
}
say() { printf 'fm-dispatcher: %s\n' "$1" >&2; }
log() {
  printf '%s\t%s\n' "$(now)" "$1" >> "$LOG" 2>/dev/null || return 0
  [ "$(wc -l < "$LOG" 2>/dev/null || echo 0)" -le 600 ] || { tail -n 400 "$LOG" > "$LOG.tmp" && mv -f "$LOG.tmp" "$LOG"; }
}
number() { case "$1" in ''|*[!0-9]*) printf '%s\n' "$2" ;; *) printf '%s\n' "$1" ;; esac; }
beat() {
  [ -e "$DISPATCH/running" ] || : > "$DISPATCH/running"
  fm_dispatch_put "$DISPATCH/beat" "$(now)"
}

# What a running dispatcher cannot pick up by itself: the scripts it and its
# watcher loaded, and the settings that switch it on.
fingerprint() {
  local name
  {
    cat "$SCRIPT_DIR"/*.sh "$SCRIPT_DIR"/backends/*.sh 2>/dev/null
    for name in dispatcher fleet-ledger quarterdeck attention-ledger; do
      [ ! -e "$CONFIG/$name" ] || { printf '%s\n' "$name"; cat "$CONFIG/$name" 2>/dev/null; }
    done
  } | cksum
}

# A notice about the dispatcher's own health, marked when a test caused it.
own_news() {  # <id> <title> <body>
  local until title=$2 body=$3
  until=$(number "$(cat "$DISPATCH/planned-test" 2>/dev/null)" 0)
  if [ "$until" -gt "$(now)" ]; then
    title="Planned test: $title"
    body="A planned test of the dispatcher was running when this was raised, so it probably needs nothing from you. $body"
  fi
  fm_dispatch_news "$STATE" "$1" "$title" "$body"
}

planned_test() {  # <minutes>|off
  if [ "$1" = off ]; then
    rm -f "$DISPATCH/planned-test"
    return
  fi
  case "$1" in ''|*[!0-9]*|0*|????*) usage >&2; exit 2 ;; esac
  [ "$1" -le 240 ] || { usage >&2; exit 2; }
  mkdir -p "$DISPATCH" && fm_dispatch_put "$DISPATCH/planned-test" "$(($(now) + $1 * 60))"
}

missing_setting() {
  fm_dispatcher_enabled "$CONFIG" || { printf 'config/dispatcher is absent'; return 0; }
  [ -e "$CONFIG/fleet-ledger" ] || { printf 'config/fleet-ledger is absent, so there is no journal'; return 0; }
  [ -e "$CONFIG/quarterdeck" ] || [ -e "$CONFIG/attention-ledger" ] || { printf 'config/quarterdeck is absent, so news has nowhere to go'; return 0; }
  return 1
}

# --- the watcher child --------------------------------------------------------
stop_watcher() {
  fm_dispatch_stop_watcher "$STATE"
  [ -z "$WATCHER" ] || wait "$WATCHER" 2>/dev/null || true
  WATCHER=''
}

# It ends with every wake it queues, so it is started again each time. One that
# cannot run, or finds another watcher already here, is tried less often.
keep_watcher() {
  local rc
  if [ -n "$WATCHER" ]; then
    kill -0 "$WATCHER" 2>/dev/null && return 0
    wait "$WATCHER"; rc=$?
    WATCHER=''
    if [ "$rc" -eq 0 ] && grep -Eq '^(signal:|stale:|check:|needs-decision:|heartbeat)' "$DISPATCH/watcher.out"; then
      WATCHER_FAILS=0 WATCHER_NEXT=0
    else
      WATCHER_FAILS=$((WATCHER_FAILS + 1))
      [ "$WATCHER_FAILS" -le 6 ] || WATCHER_FAILS=6
      WATCHER_NEXT=$(( $(now) + WATCHER_FAILS * 10 ))
      log "watcher ended rc=$rc after $(( $(now) - WATCHER_STARTED ))s: $(head -n 1 "$DISPATCH/watcher.out" | cut -c1-200)"
    fi
  fi
  [ "$(now)" -ge "$WATCHER_NEXT" ] || return 0
  # The home's watcher settings are read at each start and stay in the child.
  # As a handling successor: rows already queued are this process's own work, so
  # they must not end it again at once.
  : > "$DISPATCH/watcher.loading"
  (
    fm_watch_load_settings "$CONFIG"
    rm -f "$DISPATCH/watcher.loading"
    FM_WATCH_HANDLING_SUCCESSOR=1 exec "$SCRIPT_DIR/fm-watch.sh"
  ) > "$DISPATCH/watcher.out" 2>> "$DISPATCH/watcher.err" &
  WATCHER=$! WATCHER_STARTED=$(now)
  # The recorded identity includes the command line, so take it after the exec.
  local tries=0
  while [ -e "$DISPATCH/watcher.loading" ] && kill -0 "$WATCHER" 2>/dev/null && [ "$tries" -lt 100 ]; do
    sleep 0.1
    tries=$((tries + 1))
  done
  sleep 0.2
  fm_dispatch_put "$DISPATCH/watcher" "$WATCHER
$(fm_pid_identity "$WATCHER" 2>/dev/null)"
}

# --- events -------------------------------------------------------------------
# epoch seq task kind class rule, one row a line, for every row free to take.
# fm_dispatch_class_awk owns what a decision worker does with each verdict.
free_rows() {
  local taken="$DISPATCH/taken" age limit mark
  cat "$EVENTS"/*/rows > "$taken" 2>/dev/null
  if [ -f "$STATE/.main-eligible-rows" ]; then
    limit=$(number "${FM_DISPATCHER_CLAIM_SECS:-}" 900)
    age=$(( $(now) - $(fm_path_mtime "$STATE/.main-eligible-rows") ))
    [ "$age" -ge "$limit" ] || cat "$STATE/.main-eligible-rows" >> "$taken"
  fi
  if fm_wake_branch_grant_live "$STATE/.branch-eligible-rows" "$STATE/.branch-eligible-owner"; then
    cat "$STATE/.branch-eligible-rows" >> "$taken"
  fi
  grep -aF '"event":"decision.made"' "$STATE/fleet-ledger.jsonl" 2>/dev/null \
    | LC_ALL=C tr -d '\000' \
    | jq -Rr 'fromjson? | select(type == "object") | .wakes[]? // empty' 2>/dev/null > "$DISPATCH/journaled"
  mark=$(number "$(cat "$STATE/.router-verdict-seq" 2>/dev/null)" 0)
  # shellcheck disable=SC2154 # Set by fm-dispatcher-lib.sh.
  awk -F '\t' -v OFS='\t' -v taken="$taken" -v journaled="$DISPATCH/journaled" -v mark="$mark" '
    BEGIN { while ((getline line < taken) > 0) busy[line] = 1; while ((getline line < journaled) > 0) told[line] = 1 }
    ($2 in busy) { next }
    # Queued again after its decision was journaled: acknowledge it, no more.
    (($1 "-" $2) in told) { $5 = "record"; $6 = "journaled" }
    '"$fm_dispatch_class_awk"'
    # A row that leaves no journal line leaves once its verdict is in the ledger.
    $5 == "record" && $6 != "journaled" && $2 > mark { next }
    { print }
  ' < "$DISPATCH/list"
}

rank() { case "$1" in model) echo 3 ;; show) echo 2 ;; *) echo 1 ;; esac; }

# The states these rows say <task> has reached, for its follow-ups.
reached() {  # <task> <kinds and rules>
  local line verb
  case " $2 " in *' stale '* | *' turn-ended-peek '*) printf 'stopped ' ;; esac
  case " $2 " in *' merged-refresh '*) printf 'merged ' ;; esac
  case " $2 " in *' signal '*) ;; *) return 0 ;; esac
  [ -f "$STATE/$1.status" ] || return 0
  status_new_lines_since_cursor "$STATE/$1.status" 2>/dev/null | while IFS= read -r line; do
    status_line_verb "$line" verb
    printf '%s ' "$verb"
  done
}

# Make, or add to, the event for one group of rows.
take_group() {  # <group> <task> <rows: epoch seq class rule kind lines>
  local group=$1 task=$2 rows=$3 dir='' d first class rule words fired early
  for d in "$EVENTS"/*/; do
    [ -d "$d" ] && [ "$(cat "${d}group" 2>/dev/null)" = "$group" ] || continue
    dir=${d%/}
    [ ! -e "$dir/attempts" ] && [ ! -e "$dir/outcome.json" ] && ! fm_dispatch_worker_live "$dir" || return 0
  done
  if [ -z "$dir" ]; then
    first=$(head -n 1 <<< "$rows")
    # A burst settles first: its other half is usually seconds behind.
    [ $(( $(now) - $(cut -f1 <<< "$first") )) -ge "$(number "${FM_DISPATCHER_SETTLE_SECS:-}" 10)" ] || return 0
    dir="$EVENTS/e$(cut -f1,2 <<< "$first" | tr '\t' '-')"
  fi
  d="$EVENTS/.new"
  rm -rf "$d"
  if [ -d "$dir" ]; then cp -R "$dir" "$d"; else mkdir -p "$d"; fi || return 1
  class=$(cat "$d/class" 2>/dev/null) rule=$(cat "$d/rule" 2>/dev/null)
  # More rows joined it, so it is compared again below.
  [ "$class" != look ] || class=model rule=look-due
  while IFS=$'\t' read -r _ seq row_class row_rule _; do
    printf '%s\n' "$seq" >> "$d/rows"
    awk -F '\t' -v s="$seq" '$2 == s' "$STATE/.wake-queue" >> "$d/queue"
    if [ -z "$class" ] || [ "$(rank "$row_class")" -gt "$(rank "$class")" ]; then class=$row_class rule=$row_rule; fi
  done <<< "$rows"
  touch "$d/follow-ups"
  if [ "$task" != - ]; then
    awk -F '\t' -v t="$task" '$1 == t' "$DISPATCH/snapshot" > "$d/cursor"
    words=$(reached "$task" "$(cut -f4,5 <<< "$rows" | tr '\t\n' '  ')")
    # shellcheck disable=SC2086 # One word per state.
    fired=$([ -z "$words" ] || "$SCRIPT_DIR/fm-followup.sh" match "$task" $words)
  fi
  fired="${fired:-}
$(awk -F '\t' '$4 ~ /^followup:/ { n = split($4, part, ":"); print part[n] }' "$d/queue")"
  # Notifications queued before their time, as switching off does, and nothing
  # else: put the follow-ups back to wait, and spend no conversation.
  if [ -z "${words:-}" ] && ! awk -F '\t' '$4 !~ /^followup:/ { found = 1 } END { exit !found }' "$d/queue"; then
    early=$(grep . <<< "$fired")
    # shellcheck disable=SC2086 # Ids are one word each.
    if [ -n "$early" ] && "$SCRIPT_DIR/fm-followup.sh" early $early; then fired='' class=record rule=follow-up-early; fi
  fi
  if [ -n "${fired//$'\n'/}" ]; then
    printf '%s\n' "$fired" | cat - "$d/follow-ups" | grep . | sort -u > "$d/follow-ups.new"
    mv -f "$d/follow-ups.new" "$d/follow-ups"
    [ "$class" = model ] || { class=model rule=follow-up-due; }
  fi
  printf '%s\n' "$group" > "$d/group"
  printf '%s\n' "$task" > "$d/task"
  if [ "$class" = model ] && "$SCRIPT_DIR/fm-look.sh" unchanged "$d" 2>/dev/null; then class=look rule=facts-unchanged; fi
  beat
  printf '%s\n' "$class" > "$d/class"
  printf '%s\n' "$rule" > "$d/rule"
  # A crash between these two leaves the rows in the queue to be taken again.
  rm -rf "$dir"
  mv "$d" "$dir"
}

make_events() {
  local rows group task
  # The status ends are taken before the lines are classed, so a line written
  # in between stays new for its own event.
  status_presentation_snapshot "$STATE" > "$DISPATCH/snapshot" 2>/dev/null || return 0
  "$SCRIPT_DIR/fm-router.sh" list-queue > "$DISPATCH/list" 2>/dev/null || return 0
  [ -s "$DISPATCH/list" ] || return 0
  rows=$(free_rows | awk -F '\t' -v OFS='\t' '{
    group = $3 != "-" ? "task " $3 : ($4 == "heartbeat" ? "heartbeat" : "row " $2)
    print group, $3, $1, $2, $5, $6, $4 }')
  [ -n "$rows" ] || return 0
  while IFS=$'\t' read -r group task; do
    take_group "$group" "$task" "$(awk -F '\t' -v g="$group" '$1 == g' <<< "$rows" | cut -f3-)" || log "could not record an event for $group"
  done < <(cut -f1,2 <<< "$rows" | awk '!seen[$0]++')
}

# Event ids in the order to start them: a message from the captain, then oldest.
event_order() {
  local d rule
  for d in "$EVENTS"/*/; do
    [ -f "${d}rule" ] && [ ! -f "${d}no-fyi" ] || continue
    d=${d%/}
    rule=$(cat "$d/rule" 2>/dev/null) || continue
    if [ "$rule" = captain-message ]; then printf '0 %s\n' "${d##*/}"; else printf '1 %s\n' "${d##*/}"; fi
  done | sort -k1,1n -k2,2V | cut -d' ' -f2
}

start_events() {
  local id dir live=0 max tries pid down=0 overdue=0 waited=0 queued_at class task claimed_count=0 claimed_reasons='' reason unclaimed body
  max=$(number "${FM_DISPATCHER_MAX:-}" 2)
  for dir in "$EVENTS"/*/; do
    [ -d "$dir" ] || continue
    fm_dispatch_worker_live "${dir%/}" && [ "$(cat "${dir}class" 2>/dev/null)" != script ] && live=$((live + 1))
  done
  if fm_dispatch_engine_down "$STATE"; then
    down=1 max=1
    [ $(( $(now) - $(fm_path_mtime "$DISPATCH/engine-failures") )) -ge "$(number "${FM_DISPATCHER_OUTAGE_SECS:-}" 600)" ] || max=0
  fi
  for id in $(event_order); do
    dir="$EVENTS/$id"
    [ -d "$dir" ] || continue
    fm_dispatch_worker_live "$dir" && continue
    [ -d "$dir" ] || continue
    # A task whose lease was previously refused runs promptly once the lease clears.
    if [ -f "$dir/lease-refused" ]; then
      task=$(cat "$dir/task" 2>/dev/null)
      if [ -n "$task" ] && [ "$task" != - ] && ! fm_lease_live "$task"; then
        rm -f "$dir/lease-refused" "$dir/not-before"
      fi
    fi
    [ "$(now)" -ge "$(number "$(cat "$dir/not-before" 2>/dev/null)" 0)" ] || continue
    class=$(cat "$dir/class" 2>/dev/null)
    if [ -s "$dir/outcome.json" ] || { [ "$class" != model ] && [ "$class" != script ]; }; then
      [ -d "$dir" ] || continue
      # No conversation to wait for: finish it here.
      beat
      fm_dispatch_put "$dir/not-before" "$(( $(now) + 30 ))" 2>/dev/null || continue
      "$SCRIPT_DIR/fm-decision.sh" run "$id" >> "$DISPATCH/worker.log" 2>&1 || log "event $id is not finished yet"
      continue
    fi
    # A script runs no conversation, so the conversation limits do not count it.
    [ "$class" = script ] || [ "$live" -lt "$max" ] || continue
    fm_dispatch_put "$dir/not-before" "$(( $(now) + 30 ))" 2>/dev/null || continue
    # Its own process group: a decision outlives a restart of this service.
    set -m 2>/dev/null || true
    nohup "$SCRIPT_DIR/fm-decision.sh" run "$id" >> "$DISPATCH/worker.log" 2>&1 < /dev/null &
    pid=$!
    set +m 2>/dev/null || true
    log "event $id started ($(cat "$dir/rule" 2>/dev/null), $(cat "$dir/task" 2>/dev/null))"
    [ "$class" = script ] || live=$((live + 1))
    tries=0
    while [ "$tries" -lt 50 ] && kill -0 "$pid" 2>/dev/null && ! fm_dispatch_worker_live "$dir"; do
      sleep 0.1
      tries=$((tries + 1))
    done
    [ "$down" = 0 ] || [ "$class" = script ] || break
  done
  for id in $(event_order); do
    dir="$EVENTS/$id"
    [ -d "$dir" ] && [ ! -s "$dir/outcome.json" ] || continue
    queued_at=$(number "$(head -n 1 "$dir/queue" 2>/dev/null | cut -f1)" 0)
    if [ "$queued_at" -gt 0 ] && [ $(( $(now) - 10#$queued_at )) -ge 1800 ]; then
      overdue=$((overdue + 1))
      fm_dispatch_worker_live "$dir" && continue
      waited=$((waited + 1))
      task=$(cat "$dir/task" 2>/dev/null)
      if [ -n "$task" ] && [ "$task" != - ] && fm_lease_live "$task"; then
        claimed_count=$((claimed_count + 1))
        case "${FM_LEASE_EPOCH:-}" in
          ''|*[!0-9]*|0) reason="$task: claimed by $FM_LEASE_ACTOR (pid $FM_LEASE_PID)" ;;
          *) reason="$task: claimed by $FM_LEASE_ACTOR (pid $FM_LEASE_PID) since $(fmt_utc "$FM_LEASE_EPOCH")" ;;
        esac
        claimed_reasons="${claimed_reasons:+$claimed_reasons; }$reason"
      fi
    fi
  done
  if [ "$overdue" = 0 ]; then
    rm -f "$DISPATCH/stalled"
  elif [ "$waited" -gt 0 ] && [ ! -e "$DISPATCH/stalled" ]; then
    unclaimed=$((waited - claimed_count))
    if [ "$down" = 1 ]; then
      if [ "$claimed_count" -gt 0 ]; then
        body="Decision conversations are failing (the decision engine has not answered the last three tries; the usual cause is that the model's usage limit is reached). Waiting tasks are also claimed: $claimed_reasons. They start again on their own once it works."
      else
        body="Decision conversations are failing (the decision engine has not answered the last three tries). The usual cause is that the model's usage limit is reached. They start again on their own once it works."
      fi
    elif [ "$claimed_count" -gt 0 ]; then
      if [ "$unclaimed" -gt 0 ]; then
        body="Waiting on held task leases ($claimed_reasons); $unclaimed other event(s) are waiting for a free decision slot or retry. The decision engine is not down."
      else
        body="Waiting because the task lease is held: $claimed_reasons. The decision engine is running normally; each event starts once its lease is released."
      fi
    else
      body="No decision conversation has finished for these events yet, although the decision engine is not down (check decision slots, concurrency limits, or state/dispatch/worker.log). They start again on their own once unblocked."
    fi
    own_news "stalled-$(now)" "Firstmate has not looked at $waited events for over half an hour" "$body" \
      && : > "$DISPATCH/stalled"
  fi
}

maybe_daily_deploy_card() {
  local pending='' ts today hour daily_hour
  for pending in "$STATE"/deploy/*/pending-ask.json; do
    [ -f "$pending" ] || continue
    ts=$(number "${FM_DEPLOY_NOW:-}" "$(now)")
    daily_hour=$(number "${FM_DEPLOY_DAILY_HOUR:-}" 13)
    today=$(date -u -d "@$ts" '+%Y-%m-%d' 2>/dev/null || date -u -r "$ts" '+%Y-%m-%d' 2>/dev/null || date -u '+%Y-%m-%d')
    hour=$(date -u -d "@$ts" '+%H' 2>/dev/null || date -u -r "$ts" '+%H' 2>/dev/null || date -u '+%H')
    if [ $((10#$hour)) -ge $((10#$daily_hour)) ] && [ "$(cat "$STATE/deploy/daily-card-last" 2>/dev/null)" != "$today" ]; then
      "$SCRIPT_DIR/fm-deploy.sh" daily-card >/dev/null 2>> "$DISPATCH/worker.log" || log "daily deploy card could not be published"
    fi
    break
  done
}

pass() {
  beat
  "$SCRIPT_DIR/fm-router.sh" log-queue >/dev/null 2>&1 || true
  "$SCRIPT_DIR/fm-followup.sh" queue-due 2>> "$DISPATCH/worker.log" || log "a due follow-up could not be queued"
  fm_dispatch_live_overdue "$STATE" 2>> "$DISPATCH/worker.log" || log "an unread instruction could not be reported"
  "$SCRIPT_DIR/fm-decision.sh" flush 2>/dev/null || true
  make_events
  beat
  start_events
  maybe_daily_deploy_card
  beat
  [ "$(wc -c < "$DISPATCH/worker.log" 2>/dev/null || echo 0)" -le 1000000 ] || : > "$DISPATCH/worker.log"
}

# Hand the wakes back: finish what is already decided and forget what is not.
# Its rows are still queued, so today's supervision finds them. A decision under
# way finishes by itself.
stand_down() {
  local dir
  rm -f "$DISPATCH/beat"
  stop_watcher
  for dir in "$EVENTS"/*/; do
    dir=${dir%/}
    [ -d "$dir" ] && [ ! -f "$dir/no-fyi" ] || continue
    ! fm_dispatch_worker_live "$dir" || continue
    if [ -s "$dir/outcome.json" ]; then
      "$SCRIPT_DIR/fm-decision.sh" run "${dir##*/}" >> "$DISPATCH/worker.log" 2>&1 || log "event ${dir##*/} is not finished yet"
    else
      fm_dispatch_forget "$dir"
    fi
  done
}

# Invoked by the trap in take_lock.
# shellcheck disable=SC2329
leave() {
  [ "$HELD" = 1 ] || return 0
  rm -f "$DISPATCH/beat"
  stop_watcher
  fm_lock_release "$LOCK"
}

take_lock() {
  mkdir -p "$EVENTS" "$DISPATCH/outbox" "$DISPATCH/followups" || { say "cannot write $DISPATCH"; exit 1; }
  fm_lock_try_acquire "$LOCK" || { say "a dispatcher already runs for this home"; exit 1; }
  HELD=1
  trap leave EXIT
  trap 'exit 0' HUP INT TERM
  fm_pid_identity "${BASHPID:-$$}" > "$LOCK/pid-identity"
  # A predecessor that was killed leaves its watcher behind.
  stop_watcher
  beat
}

run() {
  local reason starts as away=0
  if reason=$(missing_setting); then say "$reason; not starting"; exit 78; fi
  as=$(fingerprint)
  take_lock
  { cat "$DISPATCH/starts" 2>/dev/null; now; } | awk -v since="$(( $(now) - 600 ))" '$1 >= since' > "$DISPATCH/starts.new"
  mv -f "$DISPATCH/starts.new" "$DISPATCH/starts"
  starts=$(wc -l < "$DISPATCH/starts")
  if [ "$starts" -ge 5 ]; then
    rm -f "$DISPATCH/starts"
    own_news "crash-loop-$(now)" "The dispatcher keeps failing and has stopped" \
      "It started five times in ten minutes, so it will not start again on its own. Supervision goes back to the live session." || true
    "$SCRIPT_DIR/fm-followup.sh" queue-all || say "some follow-ups could not be queued; see fm-followup.sh list"
    "$SCRIPT_DIR/fm-decision.sh" flush 2>/dev/null || true
    say "started five times in ten minutes; giving up"
    exit 78
  fi
  fm_dispatch_put "$DISPATCH/started-as" "$as"
  log "started"
  while :; do
    if reason=$(missing_setting); then
      log "stopping: $reason"
      stand_down
      "$SCRIPT_DIR/fm-followup.sh" queue-all || say "some follow-ups could not be queued; see fm-followup.sh list"
      say "$reason; stopped"
      exit 78
    fi
    if [ -e "$STATE/.afk" ]; then
      if [ "$away" = 0 ]; then log "standing down for the away record"; stand_down; away=1; fi
      "$SCRIPT_DIR/fm-followup.sh" queue-due 2>> "$DISPATCH/worker.log" || log "a due follow-up could not be queued"
    else
      [ "$away" = 0 ] || log "resuming"
      away=0
      keep_watcher
      pass
    fi
    sleep "${FM_DISPATCHER_TICK:-5}" &
    wait "$!" 2>/dev/null || true
  done
}

once() {
  local reason dir busy=1
  if reason=$(missing_setting); then say "$reason"; exit 78; fi
  [ ! -e "$STATE/.afk" ] || { say "an away record exists"; exit 1; }
  take_lock
  pass
  while [ "$busy" = 1 ]; do
    busy=0
    for dir in "$EVENTS"/*/; do
      [ -d "$dir" ] && fm_dispatch_worker_live "${dir%/}" && busy=1
    done
    beat
    [ "$busy" = 0 ] || sleep "${FM_DISPATCHER_TICK:-1}"
  done
}

status() {
  local reason dir events=0 live=0 waiting=0
  if fm_dispatcher_owns "$STATE" "$CONFIG"; then
    printf 'dispatcher: owns this home'\''s wakes (pid %s)\n' "$(cat "$LOCK/pid")"
  elif reason=$(missing_setting); then
    printf 'dispatcher: off (%s)\n' "$reason"
  elif [ -e "$STATE/.afk" ]; then
    printf 'dispatcher: standing down for the away record\n'
  else
    printf 'dispatcher: not running; the live session supervises\n'
  fi
  for dir in "$EVENTS"/*/; do
    [ -d "$dir" ] || continue
    events=$((events + 1))
    if fm_dispatch_worker_live "${dir%/}"; then live=$((live + 1)); fi
  done
  for dir in "$DISPATCH/outbox"/*.json; do [ ! -f "$dir" ] || waiting=$((waiting + 1)); done
  printf 'watcher: %s\n' "$(if fm_dispatch_process_live "$DISPATCH/watcher"; then echo running; else echo 'not running'; fi)"
  printf 'events: %s, decisions running: %s, queued wakes: %s\n' "$events" "$live" "$(grep -c . "$STATE/.wake-queue" 2>/dev/null || true)"
  printf 'news or questions not delivered yet: %s, follow-ups waiting: %s\n' "$waiting" "$("$SCRIPT_DIR/fm-followup.sh" list | grep -c . || true)"
  ! fm_dispatch_engine_down "$STATE" || printf 'decisions are failing: the engine has not answered the last three tries\n'
  fm_dispatcher_owns "$STATE" "$CONFIG"
}

notice_lost() {
  fm_dispatcher_enabled "$CONFIG" && [ ! -e "$STATE/.afk" ] || return 0
  mkdir -p "$DISPATCH" || return 1
  own_news "lost-$(date -u +%Y%m%d%H)" "The dispatcher has stopped" \
    "The live session takes supervision back when it next ends a turn. If that session is idle, type anything in it." || return 1
  "$SCRIPT_DIR/fm-decision.sh" flush 2>/dev/null || true
}

# The user unit that runs this home's dispatcher, whatever it is named.
own_unit() {
  local file home
  for file in "${XDG_CONFIG_HOME:-$HOME/.config}"/systemd/user/*.service; do
    grep -Eq '^ExecStart=.*fm-dispatcher\.sh"? run *$' "$file" 2>/dev/null || continue
    home=$(sed -n 's/^Environment=\(.* \)\{0,1\}"\{0,1\}FM_HOME=\([^"]*\).*/\2/p' "$file" | tail -1)
    [ -n "$home" ] && [ "$home" -ef "$FM_HOME" ] || continue
    printf '%s\n' "${file##*/}"
    return 0
  done
  return 1
}

service_live() {
  local pid
  pid=$(cat "$LOCK/pid" 2>/dev/null) && fm_pid_alive "$pid" \
    && [ "$(cat "$LOCK/pid-identity" 2>/dev/null)" = "$(fm_pid_identity "$pid" 2>/dev/null)" ]
}

restart_if_changed() {
  local reason name as deadline
  fm_dispatcher_enabled "$CONFIG" || return 0
  if reason=$(missing_setting); then
    printf 'dispatcher: not restarted: %s\n' "$reason"
    return 1
  fi
  as=$(fingerprint)
  if service_live && [ "$(cat "$DISPATCH/started-as" 2>/dev/null)" = "$as" ]; then
    printf 'dispatcher: already current\n'
    return 0
  fi
  if ! name=$(own_unit); then
    printf 'dispatcher: not restarted: no user service runs it; restart it by hand\n'
    return 1
  fi
  if ! command -v systemctl >/dev/null 2>&1; then
    printf 'dispatcher: not restarted: systemctl is not installed; restart %s by hand\n' "$name"
    return 1
  fi
  mkdir -p "$DISPATCH" || return 1
  # A restart on purpose is not a crash, and the new one must say it started.
  rm -f "$DISPATCH/starts" "$DISPATCH/started-as"
  # Over ssh the variable that finds the user's service manager can be unset.
  export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
  fm_run_timed 5 systemctl --user daemon-reload >/dev/null 2>&1 || true
  # --no-block: the old one ends after the pass it is in.
  if ! fm_run_timed 10 systemctl --user --no-block restart "$name" >/dev/null 2>&1; then
    printf 'dispatcher: not restarted: systemctl refused to restart %s; restart it by hand\n' "$name"
    return 1
  fi
  deadline=$(( $(now) + $(number "${FM_DISPATCHER_RESTART_WAIT:-}" 120) ))
  while :; do
    if [ -s "$DISPATCH/started-as" ] && service_live; then
      printf 'dispatcher: restarted (%s)\n' "$name"
      return 0
    fi
    [ "$(now)" -lt "$deadline" ] || break
    sleep 0.5
  done
  printf 'dispatcher: not running after a restart of %s; look at it with systemctl --user status\n' "$name"
  return 1
}

unit() {
  local login=''
  # A login kept outside the default directory is found only by its variable.
  [ -z "${CLAUDE_CONFIG_DIR:-}" ] || login=" \"CLAUDE_CONFIG_DIR=$CLAUDE_CONFIG_DIR\""
  cat <<UNIT
[Unit]
Description=Firstmate dispatcher
StartLimitIntervalSec=0

[Service]
ExecStart="$SCRIPT_DIR/fm-dispatcher.sh" run
Environment="FM_HOME=$FM_HOME" "PATH=$PATH"$login
Restart=always
RestartSec=5
RestartPreventExitStatus=78
KillMode=process

[Install]
WantedBy=default.target
UNIT
}

[ "$#" -eq 1 ] || { [ "$#" -eq 2 ] && [ "$1" = planned-test ]; } || { usage >&2; exit 2; }
case "$1" in
  planned-test) [ "$#" -eq 2 ] || { usage >&2; exit 2; }; planned_test "$2" ;;
  run) run ;;
  once) once ;;
  status) status ;;
  unit) unit ;;
  restart-if-changed) restart_if_changed ;;
  notice-lost) notice_lost ;;
  lookout)
    # The newest waiter takes over, so a session's next hook ends this one.
    fm_dispatcher_park "$STATE" "$CONFIG" 1000000000 && notice_lost
    ;;
  -h|--help) usage ;;
  *) usage >&2; exit 2 ;;
esac
