#!/usr/bin/env bash
# fm-decision.sh - handle one dispatched event: decide it with one fresh
# conversation when it needs a decision, then settle what was decided.
#
# Usage:
#   fm-decision.sh run <event-id>
#   fm-decision.sh flush
#
# bin/fm-dispatcher.sh creates the event record and starts `run` for it;
# bin/fm-dispatcher-lib.sh owns the record's files. Nothing here is a loop or a
# service: every run either finishes the event or leaves it for the next start.
#
#   DECIDE. Runs only while the record has no outcome.json. It takes one of the
#   machine's decision slots and the task's lease, or leaves with nothing
#   changed; counts the attempt; drains the event's own rows; runs one engine
#   conversation; and writes outcome.json. A conversation that ends without a
#   usable DECISION line is started once more, and told what was wrong, on the
#   next run. Words for the captain must declare `kind` ("question", "action",
#   or "fyi"): question and action require `asks` with options and a
#   recommendation, fyi must carry no options/recommendation/requested action,
#   and a `no-fyi` event (a notice marked needs-answer) refuses fyi.
#   After the second the item is engineering work, not a card: the outcome is
#   `routine`, with no words for the captain, and hands the item and its last
#   line to the live firstmate in `hand_to_live`.
#   An alarm about a quiet or stopped worker that was stopped on purpose since
#   the alarm was queued is settled with no conversation (stopped_on_purpose).
#   Already-approved work that only the live session can run goes in
#   `hand_to_live` (with empty `captain`) and is handed to the live firstmate
#   with no card to the captain: as an instruction that rings its session until
#   read (bin/fm-dispatcher-lib.sh), and in the journal catch-up and outcome store.
#   A conversation stopped at its bound on model calls gets one more call, to
#   say what it did and what is left.
#   What a try did before it ended without a decision, or was killed, is
#   journaled from the engine's own event stream (fm_dispatch_journal_try in
#   bin/fm-dispatcher-lib.sh), by this worker or by whoever finds the record.
#   A decision that merged a change and did not say how it went live leaves a
#   follow-up to do so.
#   An event the router can settle needs no conversation: `record` changes
#   nothing beyond the acknowledgement, and `show` puts the line on Quarterdeck.
#   `script` runs bin/fm-deploy.sh for a deploy-ready wake and journals its answer
#   when that differs from the project's last one.
#   `look` books the next look at the task (bin/fm-look.sh).
#   A line tagged [for=captain] is told by this script in every class and after
#   every answer (fm_decision_tell_tagged in bin/fm-decision-lib.sh).
#
# SETTLE, in this order, each step safe to repeat after a crash:
#   follow-ups, the answer to each captain inbox note, news or a question for the
#   captain, the instruction for the live session, the outcome store, the
#   journal line (`decision.made` in the fleet ledger), the task's status cursor,
#   the queue acknowledgement, and last the removal of the record. The
#   acknowledgement is never reached without the journal line.
#   A note's answer is only the decision's `captain` text, its words for the
#   captain, published with `fm-inbox.sh reply`; then the note is acknowledged.
#   A decision without words for the captain never settles a note: when it has
#   no reply yet, a routing line with --more-coming marks the answer owed, and a
#   reply that already stands is left alone, so the recheck raises the note
#   again until words for the captain arrive. A reply the decision published
#   itself stands, and a --more-coming stub is settled by publishing the decision's words over it.
#   A note that cannot be answered keeps its event, which is tried again. Words
#   a reply already carries to the captain are not sent as news too.
#   Words that ask something are never news: this script holds the question with
#   its options, on the task it names, or as a captain item of its own when that
#   task is closed or already holds one, or none is named. A question the
#   conversation held itself is not held again, and one from the same origin as
#   an open call joins that call's card. A question that could not be held is
#   kept and tried again like undelivered news.
#
# flush  Send the news Quarterdeck has not taken yet and hold the questions not
#        held yet (state/dispatch/outbox/).
#
# Settings: FM_DISPATCHER_SLOTS (default 4) decisions at once on this machine,
# counted in FM_DISPATCHER_SLOT_DIR (default: this user's runtime directory);
# FM_DECISION_TIMEOUT seconds per conversation (default 1200);
# FM_DECISION_MAX_TURNS model calls per conversation (default 12);
# FM_DECISION_LEASE_BACKOFF_BASE (default 20) and FM_DECISION_LEASE_BACKOFF_MAX
# (default 300) seconds for bounded exponential backoff after a refused task
# lease claim (recorded in events/<id>/lease-refused and cleared by the
# dispatcher as soon as the lease is free).
#
# Exit: 0 the event is finished, 75 not started because a slot or the lease was
# taken, 1 anything else; the dispatcher starts it again.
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
# shellcheck source=bin/fm-decision-lib.sh
. "$SCRIPT_DIR/fm-decision-lib.sh"
# shellcheck source=bin/fm-supervision-engine-lib.sh
. "$SCRIPT_DIR/fm-supervision-engine-lib.sh"
# shellcheck source=bin/fm-dispatch-prefilter-lib.sh
. "$SCRIPT_DIR/fm-dispatch-prefilter-lib.sh"

MAX_ATTEMPTS=2
OUTBOX="$STATE/dispatch/outbox"
usage() { sed -n '2,/^set -u$/p' "${BASH_SOURCE[0]}" | sed '$d; s/^# \{0,1\}//'; }

send_news() {  # <outbox-file>
  local id title
  [ -e "$CONFIG/quarterdeck" ] || return 1
  id=${1##*/}; id=${id%.json}
  title=$(jq -r '.title' "$1") && [ -n "$title" ] || return 1
  jq -r '.body' "$1" | "$SCRIPT_DIR/fm-quarterdeck.sh" fyi --author dispatcher "$id" "$title" >/dev/null 2>&1 && rm -f "$1"
}

hold_tool() { "$SCRIPT_DIR/fm-captain-hold.sh" "$@"; }

# Set HOLD_ARGS to what holds the question in <json>, {title, body, kind, asks}.
question_args() {  # <json>
  local line needs=decision
  [ "$(jq -r '.kind // ""' <<< "$1")" != action ] || needs=action
  HOLD_ARGS=(--needs "$needs" --new-question
    --reason "$(jq -r '.asks.question as $q | if .body | contains($q) then .body else .body + "\n\n" + $q end' <<< "$1")"
    --recommend "$(jq -r '.asks.recommend' <<< "$1")")
  while IFS= read -r line; do HOLD_ARGS+=(--option "$line"); done < <(jq -r '.asks.options[] | .choice + " => " + .consequence' <<< "$1")
  while IFS= read -r line; do HOLD_ARGS+=(--document "$line"); done < <(jq -r '.asks.documents[]' <<< "$1")
}

# A notice marked needs-answer closes once its question is on the page, so its
# conversion record (bin/fm-procevent-quarterdeck.sh) names that question.
name_notice_question() {  # <event-id> <task>
  local record="$STATE/quarterdeck/notice-converted/${1#needs-answer-}"
  case "$1" in needs-answer-*) [ ! -f "$record" ] || printf 'asked\n%s\n' "$2" > "$record" ;; esac
}

# Hold one question of the outbox. `target` is on record while the hold runs, so
# a run killed in between repeats that hold and never opens a second one.
hold_question() {  # <outbox-file>
  local item id own task target origin error
  local -a more=()
  item=$(cat "$1") && [ -n "$item" ] || return 1
  id=${1##*/}; id=${id%.json}; own="ask-$id"
  task=$(jq -r '.asks.task' <<< "$item"); target=$(jq -r '.target // ""' <<< "$item")
  origin=$task
  [ -n "$origin" ] || origin=$(jq -r '.task | if . == "-" then "" else . end' <<< "$item")
  # A second mate asks about many things, so it is no question's origin.
  if [ -n "$origin" ] && grep -q '^kind=secondmate$' "$STATE/$origin.meta" 2>/dev/null; then
    [ "$task" != "$origin" ] || task=
    origin=
  fi
  if [ -z "$target" ]; then
    target=$own
    if [ -n "$task" ]; then
      hold_tool open "$task" --distinguish-absent >/dev/null 2>&1
      case "$?" in
        1) "$SCRIPT_DIR/fm-tasks-axi.sh" show "$task" 2>/dev/null | grep -q '^ *state: done$' || target=$task ;;
        0|3) ;;
        *) return 1 ;;
      esac
    fi
    item=$(jq -c --arg t "$target" '.target = $t' <<< "$item") \
      && printf '%s\n' "$item" > "$1.tmp" && mv -f "$1.tmp" "$1" || return 1
  fi
  question_args "$item"
  [ "$target" != "$own" ] || more+=(--title "$(jq -r '.title' <<< "$item")")
  # A page that cannot group refuses a second question from one origin, and a question must never be lost to that.
  [ -z "$origin" ] || more+=(--origin "$origin" --separate-question)
  error=$(hold_tool hold "$target" "${HOLD_ARGS[@]}" "${more[@]+"${more[@]}"}" 2>&1 >/dev/null) \
    && { name_notice_question "$id" "$target" && rm -f "$1"; return; }
  printf 'fm-decision: question %s was not held: %s\n' "$id" "$error" >&2
  jq -c 'del(.target)' <<< "$item" > "$1.tmp" && mv -f "$1.tmp" "$1"
  return 1
}

# Deliver one outbox file: news to Quarterdeck, a question to the hold tool.
deliver() {  # <outbox-file>
  local rc lock
  jq -e 'has("asks")' "$1" >/dev/null 2>&1 || { send_news "$1"; return; }
  lock="$OUTBOX/.${1##*/}.lock"
  fm_lock_try_acquire "$lock" || return 1
  if [ -f "$1" ]; then hold_question "$1"; rc=$?; else rc=0; fi
  fm_lock_release "$lock"
  return "$rc"
}

case "${1:-}:$#" in
  flush:1)
    # One that cannot be delivered does not keep the others back.
    rc=0
    for f in "$OUTBOX"/*.json; do [ ! -f "$f" ] || deliver "$f" || rc=1; done
    exit "$rc"
    ;;
  run:2) case "$2" in ''|.*|*[!A-Za-z0-9._-]*) usage >&2; exit 2 ;; esac ;;
  -h:*|--help:*) usage; exit 0 ;;
  *) usage >&2; exit 2 ;;
esac

ID=$2
DIR="$STATE/dispatch/events/$ID"
[ -d "$DIR" ] || exit 0
ME="${BASHPID:-$$}"
fm_dispatch_worker_live "$DIR" && exit 75
fm_dispatch_put "$DIR/worker" "$ME
$(fm_pid_identity "$ME")" || exit 1

export FM_HOME STATE
export FM_SUPERVISION_ACTOR=decision FM_LEASE_HOLDER_PID="$ME" FM_DECISION_ROWS_FILE="$DIR/rows"
# A service has no harness ancestry to detect; docs/dispatcher.md names the
# primaries a dispatcher home may run.
export FM_SUPERVISION_PRIMARY_HARNESS=claude

TASK=$(cat "$DIR/task" 2>/dev/null)
CLASS=$(cat "$DIR/class" 2>/dev/null)
RULE=$(cat "$DIR/rule" 2>/dev/null)
STATUS_FILE="$STATE/$TASK.status"
[ "$TASK" != - ] && [ -f "$STATUS_FILE" ] && [ ! -L "$STATUS_FILE" ] || STATUS_FILE=
LEASED=0 SLOT=
# Invoked by the trap below.
# shellcheck disable=SC2329
leave() {
  [ "$LEASED" = 0 ] || "$SCRIPT_DIR/fm-lease.sh" release "$TASK" >/dev/null 2>&1 || true
  [ -z "$SLOT" ] || fm_lock_release "$SLOT"
  if [ -d "$DIR" ]; then fm_dispatch_journal_try "$DIR" || true; rm -f "$DIR/worker"; fi
  # A dispatcher standing down leaves a running event to its worker, so one that
  # ends undecided then is forgotten here. Its rows are still queued. A no-fyi
  # notice-conversion event is owned by the Quarterdeck listener, not the
  # dispatcher, so keep it across retries.
  if [ ! -f "$DIR/no-fyi" ] && [ ! -s "$DIR/outcome.json" ] && { ! fm_dispatcher_enabled "$CONFIG" || [ -e "$STATE/.afk" ]; }; then fm_dispatch_forget "$DIR"; fi
  # A dispatcher that died meanwhile has already handed the queue back.
  fm_dispatch_reopen_rows "$STATE" || true
}
trap leave EXIT
trap 'exit 1' HUP INT TERM

done_step() { [ -e "$DIR/done-$1" ]; }
# FM_DECISION_CRASH_AFTER is a test seam: die, uncleaned, once a step is done.
crash_point() { [ "${FM_DECISION_CRASH_AFTER:-}" != "$1" ] || [ "${FM_TEST_SEAM:-}" != 1 ] || kill -KILL "$ME"; }
mark_step() { : > "$DIR/done-$1" || exit 1; crash_point "$1"; }
later() { fm_dispatch_put "$DIR/not-before" "$(( $(date +%s) + $1 ))"; exit 75; }
write_outcome() {  # one JSON object on stdin
  jq -c . > "$DIR/outcome.json.tmp" && [ -s "$DIR/outcome.json.tmp" ] && mv -f "$DIR/outcome.json.tmp" "$DIR/outcome.json"
}
outcome() { jq -r "$1" "$DIR/outcome.json"; }
# The acknowledgement removes the rows file with the rows.
rows_queued() { [ ! -f "$DIR/rows" ] || fm_wake_rows_queued "$(tr '\n' ' ' < "$DIR/rows")"; }

take_slot() {
  local dir=${FM_DISPATCHER_SLOT_DIR:-${XDG_RUNTIME_DIR:-/tmp}/firstmate-decisions-$(id -u)} n=1 max=${FM_DISPATCHER_SLOTS:-4}
  mkdir -p "$dir" 2>/dev/null && chmod 700 "$dir" 2>/dev/null || return 1
  case "$max" in ''|*[!0-9]*) max=4 ;; esac
  while [ "$n" -le "$max" ]; do
    if fm_lock_try_acquire "$dir/slot-$n"; then SLOT="$dir/slot-$n"; return 0; fi
    n=$((n + 1))
  done
  return 1
}

# The status span this event answers for: from the presented cursor to the
# file's size now. A line written later raises its own event.
# A model event takes the end afresh, since its message shows every line up to
# there; the others keep the end the router classed them at.
capture_lines() {
  local end
  : > "$DIR/lines"
  [ -n "$STATUS_FILE" ] || return 0
  if [ "$CLASS" = model ] || [ ! -s "$DIR/cursor" ]; then
    status_presentation_snapshot "$STATE" | awk -F '\t' -v t="$TASK" '$1 == t' > "$DIR/cursor" || return 1
  fi
  end=$(cut -f2 "$DIR/cursor")
  [ -n "$end" ] || return 1
  status_new_lines_since_cursor "$STATUS_FILE" "$end" > "$DIR/lines" 2>/dev/null || tail -n 1 "$STATUS_FILE" > "$DIR/lines"
}

# The captain inbox notes this event is about.
note_ids() { cut -f4 "$DIR/queue" | sed -n 's/^inbox:\([A-Za-z0-9-]*\)$/\1/p' | sort -u; }

event_text() {
  local id note
  cut -f3- "$DIR/queue" | awk -F '\t' '{ print "- " $1 " " $2 ": " $3 }' | fm_decision_lines 2000 "$DIR/queue"
  fm_decision_event_lines "$DIR/lines" "$STATUS_FILE"
  # A captain note's wake carries only its first words, so the note's body is
  # printed in full here. A handled note that still owes an answer is printed
  # too, so a later decision can carry the fuller answer.
  while IFS= read -r id; do
    note=""
    if [ -f "$STATE/inbox/$id.note" ]; then
      note="$STATE/inbox/$id.note"
    elif [ -f "$STATE/inbox/.replies/$id.owed" ] && [ -f "$STATE/inbox/handled/$id.note" ]; then
      note="$STATE/inbox/handled/$id.note"
    else
      continue
    fi
    printf 'Captain inbox note %s, in full. Your DECISION line is published as the reply to it, and the note is then acknowledged for you.\n' "$id"
    awk 'found { print; next } /^--$/ { found = 1 }' "$note" | fm_decision_lines 2000 "$note" '  '
    [ ! -f "$STATE/inbox/.replies/$id.owed" ] \
      || printf 'Note %s was taken up once before and is still unanswered: check what was done before you repeat anything, and do whatever is still left.\n' "$id"
  done < <(note_ids)
  if [ -s "$DIR/notice-body" ]; then
    # shellcheck disable=SC2016 # Literal backticks in prompt text.
    printf 'Notice marked "This needs my answer" by the captain. `fyi` is NOT allowed for this event: return `kind` "question" or "action" with real options and a recommendation in `asks`.\n'
    # shellcheck disable=SC2094 # $DIR/notice-body is passed as a label, not written.
    fm_decision_lines 2000 "$DIR/notice-body" '  ' < "$DIR/notice-body"
  fi
  while IFS= read -r id; do
    printf 'Follow-up left by an earlier decision, now due: %s\n' "$("$SCRIPT_DIR/fm-followup.sh" text "$id")"
  done < "$DIR/follow-ups"
  if [ "$ATTEMPT" -gt 1 ]; then
    printf 'This event was started once before and that conversation ended without a decision. It may already have acted: check before you repeat anything.\n'
  fi
  if [ -s "$DIR/unusable" ]; then
    printf 'Its DECISION line could not be used: %s\n' "$(cat "$DIR/unusable")"
  fi
  if [ -s "$DIR/tried" ]; then
    printf 'An earlier conversation on this event ran these commands and then ended without a decision. The journal has them; say in your summary what they left done:\n'
    tail -n 20 "$DIR/tried" | sed 's/^/- /'
  fi
  # One read a decision would otherwise spend a turn on.
  if [ "$TASK" != - ] && [ -f "$STATE/$TASK.meta" ]; then
    printf 'Current state: %s\n' "$("$SCRIPT_DIR/fm-crew-state.sh" "$TASK" 2>/dev/null | head -n 1 | fm_decision_lines 600 "the output of bin/fm-crew-state.sh $TASK")"
  fi
}

# The declared caps, read in their own shell because they need these libraries.
# shellcheck disable=SC1091 # Linted on their own.
start_limits() (
  . "$SCRIPT_DIR/fm-secondmate-registry-lib.sh"
  . "$SCRIPT_DIR/fm-backend.sh"
  . "$SCRIPT_DIR/fm-project-capacity-lib.sh"
  fm_project_capacity_report "$FM_HOME" "$CONFIG" "$STATE" "${FM_PROJECTS_OVERRIDE:-$FM_HOME/projects}"
)

build_message() {
  local seq kind key epoch limits
  IFS=$'\t' read -r epoch seq kind key _ < "$DIR/queue"
  fm_decision_home_rules "$CONFIG"
  printf '\n# STATE CARD\n\n%s\n' "$("$SCRIPT_DIR/fm-state-card.sh" --told 2>/dev/null || printf '(no state card)')"
  limits=$(start_limits 2>/dev/null) || limits='The declared project limits could not be read.'
  [ -z "$limits" ] || printf '\n# START LIMITS\n\n%s\n' "$limits"
  event_text | fm_decision_event "$seq" "$kind" "$key" "$epoch"
  [ "$TASK" = - ] || fm_decision_task_card "$FM_HOME" "$STATE" "$TASK" "${STATUS_FILE:-/dev/null}" '' "$DIR/lines"
}

log_turn() {  # <verdict> <rc>
  local usage
  usage=$(fm_supervision_engine_result claude "$DIR/result.json" 0 2>/dev/null) || usage=no-result
  printf '%s\t%s\tturn=%s-%s\tposture=dispatched\trc=%s\treports=1\t%s\n' "$(date +%s)" "$1" "$ID" "$ATTEMPT" "$2" "$usage" \
    >> "$STATE/.supervision-host.log" 2>/dev/null || true
}

# Pass a decision on. When it merged a change (a merge command in one of this
# event's tries, and the landing in the ledger since) and says nothing of its
# go-live step, add a follow-up for that step.
add_go_live() {
  local out ran merged since
  out=$(cat)
  [ -n "$out" ] || return 0
  if [ "$(jq -r '.go_live // ""' <<< "$out")" = "" ]; then
    ran=$({ cat "$DIR/tried" 2>/dev/null; fm_supervision_engine_commands "$DIR/stream" | jq -r '.[]'; } | grep -E 'fm-(pr-merge|merge-local)\.sh')
    since=$(head -n 1 "$DIR/queue" | cut -f1)
    if [ -n "$ran" ]; then
      merged=$(grep -aF '"event":"task.merged"' "$STATE/fleet-ledger.jsonl" 2>/dev/null \
        | LC_ALL=C tr -d '\000' \
        | jq -Rrn --argjson since "$since" --arg ran "$ran" '[inputs | fromjson? | select(type == "object" and (.ts | type) == "number" and .ts >= $since) | .task // empty] | unique[]
            | select(. as $t | $ran | [splits("[^A-Za-z0-9._-]+")] | index($t))')
      out=$(jq -c --arg merged "$merged" --argjson now "$(date +%s)" '.follow_ups += [$merged | split("\n")[] | select(. != "")
        | {at: $now, task: ., unless: "must-run", consider: "The change of \(.) was merged and no go-live step was recorded. Find how its project goes live (install, restart, check), do it or have it done, and check that it is live; if nothing is needed, say so."}]' <<< "$out") || return 1
    fi
  fi
  printf '%s\n' "$out"
}

# Whether the DECISION line can be used, leaving what is wrong in `unusable`.
usable() {
  local problem question no_fyi=0
  [ ! -f "$DIR/no-fyi" ] || no_fyi=1
  problem=$(FM_DECISION_NO_FYI=$no_fyi fm_decision_problem "$DIR/result.json")
  if [ -z "$problem" ]; then
    question=$(FM_DECISION_NO_FYI=$no_fyi fm_decision_parse "$DIR/result.json" | jq -c 'select(.asks | type == "object") | {body: .captain, kind: (.kind // "question"), asks}')
    [ -n "$question" ] || return 0
    question_args "$question"
    problem=$(hold_tool hold "ask-$ID" "${HOLD_ARGS[@]}" --check 2>&1 >/dev/null) && return 0
    problem="its question cannot be held as asked (local files go in \`asks.documents\`): $problem"
  fi
  printf '%s\n' "$problem" > "$DIR/unusable"
  return 1
}

# Record a refused task lease claim with its holder, pid, since, age, and
# consecutive refusal count, then back off exponentially up to the cap - only
# when a live lease was actually read. Any other claim failure keeps the plain
# 20s retry without writing lease-refused so the dispatcher never clears its
# not-before early or resets the count.
lease_refused() {  # <claim-error>
  local err=$1 now info='' holder='' pid='' since=0 liveness='' age=0 prev=0 count delay base max step=1
  now=$(date +%s)
  if ! info=$("$SCRIPT_DIR/fm-lease.sh" check "$TASK" 2>/dev/null); then
    printf '%s\tfm-decision: event %s (%s) lease claim failed (no live lease): %s\n' "$now" "$ID" "$TASK" "$err" >&2
    later 20
  fi
  read -r holder pid since liveness <<< "$info"
  if [ "$liveness" != live ]; then
    printf '%s\tfm-decision: event %s (%s) lease claim failed (lease %s): %s\n' "$now" "$ID" "$TASK" "${liveness:-unreadable}" "$err" >&2
    later 20
  fi
  case "$since" in ''|*[!0-9]*) since=0 ;; esac
  if [ "$since" -gt 0 ]; then
    age=$(( now - 10#$since ))
    [ "$age" -ge 0 ] || age=0
  fi
  if [ -f "$DIR/lease-refused" ]; then
    prev=$(jq -r '.count // 0' "$DIR/lease-refused" 2>/dev/null || echo 0)
    case "$prev" in ''|*[!0-9]*) prev=0 ;; esac
  fi
  count=$((prev + 1))
  base=${FM_DECISION_LEASE_BACKOFF_BASE:-20}
  max=${FM_DECISION_LEASE_BACKOFF_MAX:-300}
  case "$base" in ''|*[!0-9]*|0) base=20 ;; esac
  case "$max" in ''|*[!0-9]*|0) max=300 ;; esac
  delay=$base
  while [ "$step" -lt "$count" ] && [ "$delay" -lt "$max" ]; do
    delay=$((delay * 2))
    step=$((step + 1))
  done
  [ "$delay" -le "$max" ] || delay=$max
  if jq -cn --argjson at "$now" --arg task "$TASK" --arg holder "$holder" --arg pid "$pid" \
    --argjson since "$since" --argjson age "$age" --argjson count "$count" --arg error "$err" \
    '{at: $at, task: $task, holder: $holder, pid: $pid, since: $since, age: $age, count: $count, error: $error}' \
    > "$DIR/lease-refused.tmp.$$"; then
    mv -f "$DIR/lease-refused.tmp.$$" "$DIR/lease-refused" || rm -f "$DIR/lease-refused.tmp.$$"
  else
    rm -f "$DIR/lease-refused.tmp.$$"
  fi
  printf '%s\tfm-decision: event %s (%s) lease claim refused: holder=%s pid=%s since=%s age=%ss count=%s next=%ss (%s)\n' \
    "$now" "$ID" "$TASK" "$holder" "$pid" "$since" "$age" "$count" "$delay" "$liveness" >&2
  later "$delay"
}

decide() {
  local rc session model claim_err
  fm_dispatch_journal_try "$DIR" || exit 1
  ATTEMPT=$(cat "$DIR/attempts" 2>/dev/null) || ATTEMPT=0
  case "$ATTEMPT" in ''|*[!0-9]*) ATTEMPT=0 ;; esac
  if [ "$ATTEMPT" -ge "$MAX_ATTEMPTS" ]; then
    capture_lines || true
    local last notes needs_answer=''
    last=$({ cut -f5- "$DIR/queue"; cat "$DIR/lines"; } | grep . | tail -n 1 | cut -c1-300)
    notes=$(note_ids | tr '\n' ' ')
    [ ! -f "$DIR/no-fyi" ] || needs_answer="ask-$ID"
    : > "$DIR/gave-up" || exit 1
    jq -Rc --arg notes "${notes% }" --arg needs_answer "$needs_answer" '
      {verdict: "routine", summary: ("Not handled after two tries: " + .)[0:200], captain: "", started: [], follow_ups: [],
       hand_to_live: ("Two tries got no decision, so look at it and decide."
         + (if $notes == "" then "" else " Answer captain note " + $notes + " with bin/fm-inbox.sh reply." end)
         + (if $needs_answer == "" then "" else " The notice needs an answer: hold it as captain question " + $needs_answer + ". The notice stays open until that question is on the page." end)
         + " Last line: " + .)}' <<< "$last" | fm_decision_tell_tagged "$DIR/lines" | add_go_live | write_outcome
    return
  fi
  take_slot || later 5
  if [ "$TASK" != - ]; then
    if ! claim_err=$("$SCRIPT_DIR/fm-lease.sh" claim "$TASK" 2>&1 >/dev/null); then
      lease_refused "$claim_err"
    fi
    rm -f "$DIR/lease-refused"
    LEASED=1
  fi
  ATTEMPT=$((ATTEMPT + 1))
  if [ ! -f "$DIR/no-fyi" ]; then
    "$SCRIPT_DIR/fm-wake-drain.sh" > "$DIR/drain" 2>&1 || exit 1
  fi
  # Read before anything is shown, so a change made meanwhile counts as one.
  if [ "$TASK" != - ]; then
    "$SCRIPT_DIR/fm-look.sh" facts "$TASK" > "$DIR/look.tmp" 2>/dev/null && mv -f "$DIR/look.tmp" "$DIR/look"
    rm -f "$DIR/look.tmp"
  fi
  capture_lines || exit 1
  build_message > "$DIR/message" || exit 1
  "$SCRIPT_DIR/fm-branch-prompt.sh" --decision > "$DIR/prompt" || exit 1
  session=$(cat /proc/sys/kernel/random/uuid 2>/dev/null || uuidgen) || exit 1
  model=$(fm_dispatcher_model "$CONFIG")
  fm_decision_engine_limits
  fm_dispatch_put "$DIR/attempts" "$ATTEMPT" || exit 1
  rm -f "$DIR/unusable"
  export FM_SUPERVISION_ENGINE_STREAM="$DIR/stream"
  : > "$DIR/stream" && fm_dispatch_put "$DIR/try" "$session" || exit 1
  fm_supervision_engine_turn claude "$model" "$DIR/prompt" "$DIR/message" "$session" new \
    "${FM_DECISION_TIMEOUT:-1200}" "$DIR/result.json" "$DIR/errors" "$DIR/engine-pid"
  rc=$?
  if fm_decision_hit_limit "$DIR/result.json"; then
    log_turn capped "$rc"
    # shellcheck disable=SC2154 # Set by fm-decision-lib.sh.
    printf '%s\n' "$fm_decision_closing_message" > "$DIR/closing"
    FM_SUPERVISION_ENGINE_MAX_TURNS=1 fm_supervision_engine_turn claude "$model" "$DIR/prompt" "$DIR/closing" "$session" resume \
      "${FM_DECISION_TIMEOUT:-1200}" "$DIR/result.json" "$DIR/errors" "$DIR/engine-pid"
    rc=$?
  fi
  local no_fyi=0
  [ ! -f "$DIR/no-fyi" ] || no_fyi=1
  usable && if FM_DECISION_NO_FYI=$no_fyi fm_decision_parse "$DIR/result.json" | fm_decision_tell_tagged "$DIR/lines" | add_go_live | write_outcome; then
    rm -f "$STATE/dispatch/engine-failures"
    log_turn handled "$rc"
    return 0
  fi
  log_turn failed "$rc"
  fm_dispatch_put "$DIR/not-before" "$(( $(date +%s) + ${FM_DECISION_RETRY_SECS:-30} ))"
  # An engine that answered is up: only this event is the trouble, and it keeps
  # its try.
  if [ "$rc" = 0 ] && jq -e '.type == "result" and .is_error == false' "$DIR/result.json" >/dev/null 2>&1; then
    rm -f "$STATE/dispatch/engine-failures"
    exit 1
  fi
  printf '.' >> "$STATE/dispatch/engine-failures"
  # Failures in a row mean the engine is down, so this try is given back rather
  # than spending every queued event's two on an outage. A timed-out turn may
  # have acted, so it always counts.
  case "$rc" in
    124|137) ;;
    *) ! fm_dispatch_engine_down "$STATE" || fm_dispatch_put "$DIR/attempts" "$((ATTEMPT - 1))" ;;
  esac
  exit 1
}

show() {
  { fm_decision_captain_lines "$DIR/lines"; [ "$CLASS" != show ] || awk -F '\t' '$3 == "check" { sub(/^check: */, "", $5); print $5 }' "$DIR/queue"; } \
    | jq -Rsc '(split("\n") | map(select(. != "")) | join("\n")) as $t
      | {verdict: "captain", summary: $t[0:200] | gsub("[\\n\\t]+"; " "), captain: $t, started: [], follow_ups: []}' | write_outcome
}

without_model() {
  capture_lines || exit 1
  if [ "$CLASS" = show ] || [ -n "$(fm_decision_captain_lines "$DIR/lines")" ]; then show; return; fi
  printf '{"verdict":"recorded","summary":"nothing to decide","captain":"","started":[],"follow_ups":[]}\n' | write_outcome
}

deploy_ready() {
  local project result
  project=$(awk -F '\t' '{ sub(/^deploy-ready:/, "", $4); print $4; exit }' "$DIR/queue")
  result=$("$SCRIPT_DIR/fm-deploy.sh" run "$project" --event "$ID") || return 1
  jq -c '{verdict: (if .changed then "routine" else "recorded" end), summary, captain: "",
    started: (if .verdict == "started" then [.summary] else [] end), follow_ups: []}' <<< "$result" | write_outcome
}

# Whether every row is a quiet or stopped alarm, and the exit record of
# bin/fm-control.sh shows a proven stop of this worker made since it was queued.
stopped_on_purpose() {
  local record
  [ "$TASK" != - ] && [ ! -s "$DIR/follow-ups" ] || return 1
  record=$(cat "$STATE/$TASK.control-parked" 2>/dev/null) || return 1
  [[ $record =~ ^parked_at=([0-9]+)\ outcome=stopped(\ |$) ]] || return 1
  awk -F '\t' -v at="${BASH_REMATCH[1]}" '$1 > at || !($3 == "stale" || ($3 == "signal" && $4 ~ /\.turn-ended$/)) { exit 1 }' "$DIR/queue"
}

settle_stopped() {
  rm -f "$DIR/attempts"
  : > "$DIR/cursor"  # No status line was read, so none counts as presented.
  printf '{"verdict":"routine","summary":"the worker was stopped on purpose after this alarm","captain":"","started":[],"follow_ups":[]}\n' | write_outcome
}

if [ ! -s "$DIR/outcome.json" ]; then
  if [ ! -f "$DIR/no-fyi" ] && [ -z "$(rows_queued)" ]; then fm_dispatch_forget "$DIR"; exit 0; fi
  rm -f "$DIR/look"
  case "$CLASS" in
    record|show) without_model ;;
    script) deploy_ready ;;
    look) printf '{"verdict":"routine","summary":"nothing recorded had changed, so a script booked the next look","captain":"","started":[],"follow_ups":[]}\n' | write_outcome ;;
    *) if stopped_on_purpose; then settle_stopped; elif fm_dispatch_prefilter; then :; else decide; fi ;;
  esac || exit 1
  crash_point outcome
fi

# --- settle -------------------------------------------------------------------
VERDICT=$(outcome .verdict)
PREFILTER=$(outcome '.prefilter // ""')

if ! done_step follow-ups; then
  own=$TASK; [ "$own" != - ] || own=
  if [ "$CLASS" = look ]; then
    "$SCRIPT_DIR/fm-look.sh" book "$DIR" || exit 1
  elif [ "$PREFILTER" = capacity-full ]; then
    # shellcheck disable=SC2046 # Ids are one word each.
    "$SCRIPT_DIR/fm-followup.sh" defer "$(fm_dispatch_capacity_defer_secs)" $(cat "$DIR/follow-ups" 2>/dev/null) || exit 1
  else
    # What the captain asked or was told may rest on a follow-up, so it is a
    # model's to keep.
    look="$DIR/look"
    if [ -n "$(outcome .captain)" ] || [ -n "$(note_ids)" ]; then look=; fi
    outcome '.follow_ups' | "$SCRIPT_DIR/fm-followup.sh" import "$ID" "$own" "$(cut -f2 "$DIR/cursor" 2>/dev/null)" "$look" || exit 1
    # shellcheck disable=SC2046 # Ids are one word each.
    "$SCRIPT_DIR/fm-followup.sh" drop $(cat "$DIR/follow-ups" 2>/dev/null)
    if [ "$CLASS" = model ] && [ -z "$PREFILTER" ]; then
      [ "$VERDICT" != failed ] || rm -f "$DIR/look"
      "$SCRIPT_DIR/fm-look.sh" looked "$DIR" || exit 1
    fi
  fi
  fm_dispatcher_enabled "$CONFIG" || "$SCRIPT_DIR/fm-followup.sh" queue-all || exit 1
  mark_step follow-ups
fi

note_file() {  # <note-id>
  local file
  for file in "$STATE/inbox/$1.note" "$STATE/inbox/handled/$1.note"; do
    [ ! -f "$file" ] || { printf '%s\n' "$file"; return 0; }
  done
  return 1
}

# The line published when a decision has no words for the captain: it routes the
# note back through the owed lane, never settling it with filler words.
OWED_REPLY='No answer yet; this note is still open and will be looked at again.'

answer_notes() {
  local id error captain
  captain=$(outcome .captain)
  while IFS= read -r id; do
    note_file "$id" >/dev/null || continue
    # A note is settled only by words for the captain, published as the note's
    # reply. A decision without them never settles it: a routing line with
    # --more-coming marks the answer owed when the note has no reply yet, and a
    # reply that already stands is left alone; either way the recheck raises the
    # note again until words for the captain arrive.
    if [ -n "$captain" ]; then
      if [ ! -f "$STATE/inbox/.replies/$id" ] || [ -f "$STATE/inbox/.replies/$id.owed" ]; then
        error=$(printf '%s\n' "$captain" | "$SCRIPT_DIR/fm-inbox.sh" reply "$id" - 2>&1 >/dev/null) \
          || { echo "fm-decision: note $id was not answered: $error" >&2; return 1; }
        crash_point replied
      fi
    elif [ ! -f "$STATE/inbox/.replies/$id" ]; then
      error=$(printf '%s\n' "$OWED_REPLY" | "$SCRIPT_DIR/fm-inbox.sh" reply --more-coming "$id" - 2>&1 >/dev/null) \
        || { echo "fm-decision: note $id was not marked owed: $error" >&2; return 1; }
      crash_point replied
    fi
    error=$("$SCRIPT_DIR/fm-inbox.sh" drain --ack "$id" 2>&1 >/dev/null) \
      || { echo "fm-decision: note $id was not acknowledged: $error" >&2; return 1; }
  done < <(note_ids)
}

# Whether replies already bring the captain's words to the captain: every row is
# a note, and one of its replies holds them. Only two kinds of reply are known
# to reach the captain: one to a note with no request id, which the Work screen
# shows, and one to a topic note, which that topic's session reads.
replies_tell_captain() {
  local id file request words rep told
  ! cut -f4 "$DIR/queue" | grep -qv '^inbox:[A-Za-z0-9-]*$' || return 1
  words=$(outcome .captain)
  while IFS= read -r id; do
    file=$(note_file "$id") && [ -f "$STATE/inbox/.replies/$id" ] || return 1
    request=$(sed -n '/^--$/q; s/^request_id=//p' "$file")
    case "$request" in ''|topic.*) ;; *) return 1 ;; esac
    # A note can carry several replies; the captain's words in any one of them
    # reach the captain.
    told=0
    for rep in "$STATE/inbox/.replies/$id" "$STATE/inbox/.replies/$id".r*; do
      [ -f "$rep" ] || continue
      case "$(sed '1,/^--$/d' "$rep")" in *"$words"*) told=1; break ;; esac
    done
    [ "$told" -eq 1 ] || return 1
  done < <(note_ids)
}

if ! done_step reply; then
  answer_notes || { fm_dispatch_put "$DIR/not-before" "$(( $(date +%s) + ${FM_DECISION_RETRY_SECS:-30} ))"; exit 1; }
  mark_step reply
fi

# Whether this event's conversation held the question itself: a hold it ran is
# open, on the task the question names when it names one.
question_held() {
  local named id
  named=$(outcome .asks.task)
  while IFS= read -r id; do
    if { [ -z "$named" ] || [ "$named" = "$id" ]; } && hold_tool open "$id" >/dev/null 2>&1; then
      name_notice_question "$ID" "$id"
      return 0
    fi
  done < <({ cat "$DIR/tried" 2>/dev/null; fm_supervision_engine_commands "$DIR/stream" | jq -r '.[] | gsub("\n"; " ")'; } \
    | grep -v '(ended with an error)$' | grep -oE 'fm-captain-hold\.sh["'\'']? +hold +["'\'']?[A-Za-z0-9._-]+' | sed 's/.*[^A-Za-z0-9._-]//' | sort -u)
  return 1
}

if ! done_step news; then
  if [ "$(outcome '.asks | type')" = object ]; then
    if ! question_held; then
      fm_dispatch_news "$STATE" "$ID" "$(outcome .asks.question)" "$(outcome .captain)" \
        "$(jq -c --arg task "$TASK" '{kind: (.kind // "question"), asks, task: $task}' "$DIR/outcome.json")" || exit 1
    elif [ -n "$(outcome '.tagged // ""')" ]; then
      fm_dispatch_news "$STATE" "$ID" "$(outcome .summary)" "$(outcome .tagged)" || exit 1
    fi
  elif [ -n "$(outcome .captain)" ] && ! replies_tell_captain; then
    fm_dispatch_news "$STATE" "$ID" "$(outcome '.title // .summary')" "$(outcome .captain)" || exit 1
  fi
  mark_step news
fi
[ ! -f "$OUTBOX/$ID.json" ] || deliver "$OUTBOX/$ID.json" || true

if [ "$VERDICT" != recorded ]; then
  hand_live=$(outcome '.hand_to_live // ""')
  if ! done_step hand-live; then
    [ -z "$hand_live" ] || fm_dispatch_live_hand "$STATE" "About ${TASK/#-/the fleet}: $hand_live" || exit 1
    mark_step hand-live
  fi
  if ! done_step store; then
    if [ -n "$hand_live" ]; then
      "$SCRIPT_DIR/fm-branch-outcome.sh" append --task "${TASK/#-/fleet}" --verdict captain --silent false \
        --wake "$ID" --summary "Handed to live firstmate: $hand_live" >/dev/null 2>&1 || true
    elif [ "$TASK" != - ] && [ "$CLASS" != look ]; then
      # Silent: main is told through the journal, never through this store.
      "$SCRIPT_DIR/fm-branch-outcome.sh" append --task "$TASK" --verdict routine --silent true \
        --wake "$ID" --summary "$(outcome .summary)" >/dev/null 2>&1 || true
    fi
    mark_step store
  fi
  if ! done_step journal; then
    if [ ! -f "$DIR/no-fyi" ] || [ -e "$CONFIG/fleet-ledger" ]; then
      if ! fm_dispatch_journaled "$STATE" "$ID"; then
        journal_class=$CLASS
        [ -z "$PREFILTER" ] || journal_class=script
        jq -c --arg id "$ID" --arg class "$journal_class" --arg rule "$RULE" --argjson attempts "$(cat "$DIR/attempts" 2>/dev/null || echo 0)" \
          --arg wakes "$(cut -f1,2 "$DIR/queue" | tr '\t' '-' | tr '\n' ' ')" \
          --argjson woke "$(head -n 1 "$DIR/queue" | cut -f1)" \
          --argjson refused "$(cat "$DIR/refused" 2>/dev/null | jq -Rnc '[inputs | fromjson?]')" \
          '{event: $id, woke: $woke, wakes: ($wakes | split(" ") | map(select(. != ""))), class: $class, rule: $rule, attempts: $attempts, verdict, summary, started}
            + (if (.kind // "") == "" then {} else {kind} end)
            + (if (.go_live // "") == "" then {} else {go_live} end)
            + (if (.hand_to_live // "") == "" then {} else {hand_to_live} end)
            + ($refused | if . == [] then {} else {refused: .} end)
            + (if .captain == "" then {} else {captain: .captain[0:600]} end)' \
          "$DIR/outcome.json" | "$SCRIPT_DIR/fm-fleet-ledger.sh" decision_made "$TASK" || exit 1
        fm_dispatch_journaled "$STATE" "$ID" || exit 1
      fi
    fi
    mark_step journal
  fi
fi

# Move only this task's cursor: every other task keeps the one it has.
commit_cursor() {
  local lock="$STATE/.status-presentation-lock" snapshot task size ident end rc=0
  [ -s "$DIR/cursor" ] || return 0
  end=$(cut -f2 "$DIR/cursor")
  fm_lock_acquire_wait_bounded "$lock" 10 || return 1
  snapshot=$(status_presentation_snapshot "$STATE" | while IFS=$'\t' read -r task size ident; do
    if [ "$task" = "$TASK" ]; then
      [ "$(cut -f3 "$DIR/cursor")" != "$ident" ] || size=$end
    else
      size=$(status_presentation_cursor_offset "$STATE/$task.status") || size=0
    fi
    printf '%s\t%s\t%s\n' "$task" "$size" "$ident"
  done)
  status_commit_presentation_snapshot "$STATE" "$snapshot" || rc=1
  fm_lock_release "$lock"
  return "$rc"
}
if ! done_step cursor; then
  # A cursor that cannot move only means the next event shows the lines again.
  commit_cursor || true
  mark_step cursor
fi

if ! done_step done-reviewed; then
  if [ "$CLASS" = model ] && [ -z "$PREFILTER" ] && [ ! -f "$DIR/gave-up" ] \
    && [ "$TASK" != - ] && [ -s "$DIR/cursor" ] \
    && { [ "$VERDICT" = routine ] || [ "$VERDICT" = captain ]; }; then
    fm_dispatch_record_done_review "$STATE" "$TASK" "$ID" "$DIR/cursor" || exit 1
  fi
  mark_step done-reviewed
fi

if [ -n "$(rows_queued)" ]; then
  # Drained again for the recovery episode current now, not when it started.
  "$SCRIPT_DIR/fm-wake-drain.sh" > "$DIR/drain" 2>&1 || exit 1
  ack=$(sed -n 's/.*WAKE_ACK_REQUIRED: .*--ack-through \([0-9]*\) --recovery-generation \([A-Za-z0-9._-]*\).*/\1 \2/p' "$DIR/drain" | tail -n 1)
  [ -n "$ack" ] || exit 1
  "$SCRIPT_DIR/fm-wake-drain.sh" --ack-through "${ack% *}" --recovery-generation "${ack#* }" >> "$DIR/drain" 2>&1 || true
  [ -z "$(rows_queued)" ] || exit 1
  crash_point ack
fi
rm -rf "$DIR"
