#!/usr/bin/env bash
# Quarterdeck adapter for the generic process-to-event runner.
#
# Usage:
#   fm-procevent-quarterdeck.sh poll --home <home> --state <state> --config <config>
#   fm-procevent-quarterdeck.sh answers <result-file>
#   fm-procevent-quarterdeck.sh reconciles <result-file>
#   fm-procevent-quarterdeck.sh read <result-file>
#   fm-procevent-quarterdeck.sh terminal <result-file>
#   fm-procevent-quarterdeck.sh silent <result-file>
#   fm-procevent-quarterdeck.sh relisten
#   fm-procevent-quarterdeck.sh self-announcing
#   fm-procevent-quarterdeck.sh autohandle <source-id> <sequence> <result-file>
#   fm-procevent-quarterdeck.sh retire
#
# This is the return path from Quarterdeck (docs/quarterdeck.md) into this
# home's backlog. bin/fm-quarterdeck.sh `listen` binds the source
# `quarterdeck-<home-id>` with bin/fm-captain-hold.sh and registers `poll` as
# its listener; bin/fm-procevent.sh supervises it. Each home listens only for
# its own keys and feeds only its own backlog.
#
# poll       Block until this home has something the captain did on Quarterdeck,
#            print it as one JSON object {"items":[...]}, and exit 0. At the end
#            of the wait window (FM_QUARTERDECK_WAIT_SECONDS, default 600) it
#            prints nothing and exits 75, which the runner treats as no result and polls again;
#            with config/quarterdeck gone
#            it prints {"items":[],"off":true} and exits 0, which `silent` and
#            `terminal` turn into a quiet retirement of the source, as does an
#            id that another home owns on this ledger (fm_quarterdeck_claim). It lists
#            this home's items with `--status all` (`.items` or a bare array),
#            dropping closed ones; that list is where a due retry is found.
#            Then, when the page command offers `wait --session`, blocks on it
#            for at most 60 seconds (reading its `events` payload where each
#            event carries `item` plus event-level trigger fields). It pauses
#            FM_QUARTERDECK_POLL_SECONDS (default 10) before the next round. It
#            reports this home's own notices (`fm-news:` keys) and captain
#            calls, including unacknowledged answers, re-check requests, human
#            snoozes, and `reopen` triggers (Overrule of a supervisor-closed
#            card) even when the local item record was removed; a notice has no
#            such record. An answer or snooze that could not be applied is
#            reported again after FM_QUARTERDECK_RETRY_SECONDS (default 1800), or
#            at once when the captain changes it. A Later the page reports as not yet
#            acknowledged is always reported, also when it repeats the date
#            already held. Each printed item carries its key, task,
#            occurrence, trigger (answer, snooze, or reopen), close mode,
#            answer text, structured answer action, and snooze date,
#            whether the page kept the card open (`keptOpen`), and whether it
#            is a `comment`: words with no action and no pick on a card the page
#            kept open, which is how Quarterdeck sends a question or a comment
#            on any card; or, on an answered to-do (action) card, words that are
#            neither one of its options nor the Done button's own text. So the
#            capture is self-contained. A
#            notice carries its notice id, title, and body instead of a task and
#            occurrence, so the intakes below skip it.
#            An item published with a topic also carries topic and topicTitle.
#            While other questions of a reported topic are on record but not
#            reported, it looks once more after
#            FM_QUARTERDECK_TOPIC_SETTLE_SECONDS (default 2), so one reply to a
#            whole card is one capture, one wake, and one decision.
# answers    Keyed answers for bin/fm-captain-hold.sh's one intake, never a
#            comment: a plain
#            answer (an option, typed text, or Done) with the recorded close
#            mode; the Backlog, Do it now, and Next answers as a release whose
#            text says how to queue it. Drop is left to autohandle, which must
#            first check that dropping it is allowed. Already done always
#            closes the task as done, whatever its recorded close mode.
#            Backlog, Do it now, Next, Drop, and Already done keep any words the
#            captain typed with them as a trailing `Captain note:`; the page's
#            own text for that button is never kept as a note. Tabs and line
#            breaks in the captain's text become spaces.
# reconciles One task id per "check if still open" answer, for the
#            binding-verified reconcile-requests intake.
# read       A plain summary of one captured result for the handler. It names
#            the questions one card reply settled together.
# terminal   Exit 0 only for the capture `poll` prints once the flag is gone.
# silent     Exit 0 only for a capture that carries no items.
# relisten   Exit 0: the runner keeps polling after a capture.
# self-announcing
#            Exit 0: the runner applies a capture before deciding whether to
#            announce it. A capture whose items were all applied and need
#            nobody is journaled and queues no wake in open, dispatcher, or
#            closed homes; a capture with any item that leaves work, was
#            refused, or could not finish queues one deduplicated wake in an
#            open or dispatcher home. A closed home queues no wake for a capture
#            that is acknowledged; `autohandle` below says what it tells the
#            main home. A capture left unacknowledged still gets the runner's
#            ordinary wake.
# autohandle Apply what the intake does not own, then acknowledge the capture.
#            Every captured answer or snooze is first acknowledged on
#            Quarterdeck (received), with no model turn. A plain or Backlog
#            answer is then replayed through the intake with the runner's own
#            provenance (an exact replay of an applied answer is a no-op that
#            reports it closed); one that closed retires its item, and one that
#            was skipped or refused stays answered on Quarterdeck to be retried
#            later. Once the intake has recorded a Do it now or Next release,
#            and only then, the task's backlog priority is set through
#            `fm-tasks-axi.sh update --priority` (0 for Do it now, 1 for Next)
#            and the task is placed in data/queue-order via
#            fm_queue_order_promote (position 1 for Do it now; right after
#            leading priority-0 items for Next), so firstmate's ready list and
#            dispatch take it ahead of other queued work even when an explicit
#            queue order already exists; a refused, superseded, or skipped
#            answer never touches the priority or queue order, a replay is
#            idempotent, and a priority or queue-order update that could not be
#            applied is named in the result line and queued to firstmate as a
#            check wake to set by hand, because the recorded release has
#            already retired the item. Drop is refused, leaving the
#            call held and not retried, while another open task is blocked by
#            this one, while the task is in flight with a worker record
#            (state/<task>.meta), or while it has a pull
#            request (a PR link on its backlog row or a `pr=` in its task
#            record); the result line names the reason. "Not sure I ever want
#            this" runs `fm-captain-hold.sh park`. "Check if still open"
#            succeeds once the runner's re-check request is on file. An answer
#            this home does not know, or one with no text, records nothing: the
#            call stays held, the result line says so, and it is not retried
#            until the captain answers again. A snooze
#            moves only the hold date, through `fm-captain-hold.sh defer`. A
#            comment is recorded through `fm-captain-hold.sh comment`: the task
#            stays held with its date, and the capture wakes the owner once to
#            answer it. The card stays up, gets no result line while the page
#            keeps it open, and is marked in its record as owed an answer
#            (`owed`) and as never to be published again; `fm-quarterdeck.sh
#            reply` puts the answer on it, and only a new question makes a new
#            card. A
#            `reopen` trigger (captain overruled a supervisor close) restores
#            the captain call on that task through `fm-captain-hold.sh reopen`
#            with the captain's words recorded as his, acknowledges the reopen,
#            records a result line, and wakes the owner (or tells the main home
#            when this home is closed); a declined reopen acknowledges the
#            response, sends the words to the owner (marking the capture
#            NOT APPLIED in an open home or notifying main when closed), and
#            closes the old card again. An unacknowledged answer, re-check, or
#            human snooze on a card with no local record (including an answered
#            reopened card) hands the latest response and any earlier overrule
#            words to the owner, acknowledges the exact response, records a
#            result, and closes an answered card so it leaves Waiting; a
#            comment on a still-held call's open card gets its record back and
#            is handled as above. An
#            item whose task now carries a newer captain call is never applied,
#            here or through `answers` and `reconciles`. Each outcome writes
#            one result line onto the item through `fm-quarterdeck.sh result`:
#            closed, closed as already done, released, released to the backlog,
#            released to start now, released to go next, dropped, parked,
#            re-held until a date, re-checking, the team has your answer, or not
#            applied with the reason. When Quarterdeck sends a response id with an answer or snooze, ack and result pass
#            it as --response wherever the installed page command declares that
#            flag, and otherwise use the forms above. Finally `fm-procevent.sh
#            handled` records the capture.
#            A reply, re-check, or snooze on a notice settles no task: it is
#            handed to firstmate as one deduplicated inbox note (`fm-inbox.sh
#            note`) that carries what the captain did and the notice's title
#            and body, then acknowledged, given a result line, and closed, with
#            no second `procevent` wake. Already done with no typed words asks
#            for nothing, so it closes quietly with one journal line and hands
#            no note over in open or closed homes; typed words are handed over
#            as that note, and so are words typed with `needs-answer`. A
#            structured `action` of
#            `needs-answer` on a notice acts on that field only: it logs one
#            `notice.missed` ledger event with key, title, and author, runs a
#            decision on that notice in which `fyi` is disallowed to hold a
#            question with real options, and resolves the old notice once the
#            new question is on the page (idempotent across repeated
#            deliveries), staying quiet with no extra wake once recorded. A
#            decision that ends unasked hands the live firstmate
#            the question's id, and the notice stays open until that question
#            is on the page; an ask that fails is handed over too. One that did
#            not get that far is reported again after
#            FM_QUARTERDECK_RETRY_SECONDS, or as soon as that question shows,
#            and handing the same one over twice makes one note.
#            A release stays refused while the away record exists; the answer
#            waits on Quarterdeck until the captain is back.
#            A fully applied Backlog, Drop, Already done, structured Done
#            (`action: "done"`), "Not sure I ever want this", Snooze, notice
#            Already done, or notice `needs-answer` with no typed words needs
#            nobody: it queues no wake and leaves one `decision.made` journal
#            line (when config/fleet-ledger is enabled), which for
#            `needs-answer` is the conversion decision's own record. Words are
#            typed when the answer is neither empty nor the page's own text for
#            the recorded action; Snooze carries none. Do it now,
#            Next, an offered option, typed text (including unmarked "done"
#            and a comment),
#            a re-check, Overrule/reopen, an orphan response, and any press
#            that was refused or could not finish (including a refused Drop)
#            need a model; a capture mixing quiet and non-quiet presses also
#            starts a model. In an open or dispatcher home that capture queues
#            one wake (deduplicated per press and queued row). While this
#            home's session is closed on purpose, applied work, an unknown
#            answer, a refused Drop, a declined reopen, and a handed-over notice
#            each become one inbox note in the main home, which decides whether
#            to open this one; in an acknowledged capture, a failed or
#            superseded press there queues no wake and sends no note.
#            The note is keyed by the response, so a replay adds no second one.
#            A capture left unacknowledged - a reopen or orphan response that
#            could not be applied, or an answer the main home could not be told
#            about - still gets the runner's ordinary wake, which opens this
#            home.
# retire     Retire this home's source registration (`quarterdeck-<home-id>`).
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

# shellcheck source=bin/fm-quarterdeck-lib.sh
. "$SCRIPT_DIR/fm-quarterdeck-lib.sh"
# shellcheck source=bin/fm-queue-order-lib.sh
. "$SCRIPT_DIR/fm-queue-order-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-parent-channel-lib.sh
. "$SCRIPT_DIR/fm-parent-channel-lib.sh"
# shellcheck source=bin/fm-plan-questions-lib.sh
. "$SCRIPT_DIR/fm-plan-questions-lib.sh"

BACKLOG_ANSWER='Backlog: queue it; ask me only if it cannot proceed without a choice'
SOMEDAY_ANSWER='Not sure I ever want this'
NOW_ANSWER='Do it now: start it next, ahead of everything else queued'
NEXT_ANSWER='Next: queue it at the top, ahead of other queued work'
DROP_ANSWER='Drop: close it; this will not be done'
ALREADY_DONE_ANSWER='Already done: close it as finished'

# Quarterdeck's own answer text for each button, taken from Quarterdeck's
# src/page-logic.ts ACTION_META (label and default text when the box is empty),
# plus this home's own recorded sentence where it differs. Answer text from the
# set for the recorded action is the page speaking, never words the captain
# typed. The page's current label for Next is "Next up"; "Next" is the older
# label, kept so its text stays suppressed too. Done applies only when the
# structured action "done" is recorded; unmarked "Done" still starts a model.
BACKLOG_PAGE_TEXTS="Backlog
$BACKLOG_ANSWER"
SOMEDAY_PAGE_TEXTS="Not sure
$SOMEDAY_ANSWER"
NOW_PAGE_TEXTS="Do it now
$NOW_ANSWER"
NEXT_PAGE_TEXTS="Next
Next up
Next up: do it after what is running
$NEXT_ANSWER"
DROP_PAGE_TEXTS="Drop
Drop it: I do not want this done
$DROP_ANSWER"
ALREADY_DONE_PAGE_TEXTS="Already done
Already done: this work is already finished
$ALREADY_DONE_ANSWER"
DONE_PAGE_TEXTS='Done'
NEEDS_ANSWER_PAGE_TEXTS='This needs my answer'

home_env() {
  env FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" FM_CONFIG_OVERRIDE="$CONFIG" "$@"
}

result_items() {  # <result-file>
  [ -f "$1" ] || return 1
  jq -c '.items[]?' "$1" 2>/dev/null
}

one_line() { printf '%s' "$1" | tr '\t\r\n' '   '; }

# --- poll -------------------------------------------------------------------

deferred_since() {  # <rec-file> <field>
  local at
  at=$(fm_quarterdeck_rec_get "$1" "$2")
  case "$at" in ''|*[!0-9]*) at=0 ;; esac
  printf '%s\n' "$at"
}

# Normalize wait --json (`{events:[{trigger,...,item:{...}}]}`), list --json
# (`{items:[...]}`), or a bare array into one JSON item per line, letting event
# fields take precedence over nested item fields when present.
poll_entries() {  # <page-json>
  jq -c '
    (if type == "object" and (.events | type) == "array" then .events
     elif type == "object" and (.items | type) == "array" then .items
     elif type == "array" then .
     else [] end)[]
    | select(type == "object")
    | . as $e
    | (($e.item | type) == "object" or ($e.trigger | type) == "string") as $is_event
    | (if ($e.item | type) == "object" then $e.item else $e end)
    + (if $e.key != null then {key: $e.key} else {} end)
    + (if ($e.trigger | type) == "string" then {_eventTrigger: $e.trigger} else {} end)
    + (if $is_event and $e.responseId != null then {_eventResponseId: $e.responseId, responseId: $e.responseId} else {} end)
    + (if $e.answer != null then {answer: $e.answer}
       elif $e.trigger == "recheck" and $e.text != null then {answer: $e.text}
       elif $e.trigger == "reopen" and $e.text != null then {answer: $e.text, reopenedText: $e.text}
       else {} end)
    + (if $e.action != null then {answerAction: $e.action} else {} end)
    + (if $e.picks != null then {picks: $e.picks} else {} end)
    + (if $e.answeredAt != null then {answeredAt: $e.answeredAt}
       elif $e.trigger == "recheck" and $e.recheckRequestedAt != null then {answeredAt: $e.recheckRequestedAt}
       else {} end)
    + (if $e.snoozedUntil != null then {snoozedUntil: $e.snoozedUntil}
       elif $e.until != null then {snoozedUntil: $e.until}
       else {} end)
    + (if $e.snoozedAt != null then {snoozedAt: $e.snoozedAt} else {} end)
    + (if $e.text != null then {recheckText: $e.text} else {} end)
    + (if $e.recheckRequestedAt != null then {recheckRequestedAt: $e.recheckRequestedAt} else {} end)
    + (if $e.reopenedAt != null then {reopenedAt: $e.reopenedAt} else {} end)
    | select(.status != "closed")
  ' <<<"$1" 2>/dev/null
}

# A notice that is not closed yet: when it was last tried, the response, and
# `told` once its inbox note was delivered or `unasked` while the question it
# became is not on the page. notice_told_file records the response id whose
# needs-answer typed note was already sent, separately so unasked/converted
# retry writes never clear it.
notice_retry_file() { printf '%s/quarterdeck/notice-retry/%s\n' "$STATE" "$1"; }
notice_told_file() { printf '%s/quarterdeck/notice-told/%s\n' "$STATE" "$1"; }
notice_retry_write() {  # <file> <epoch> <response-id> <told>
  (umask 077; mkdir -p "${1%/*}") && printf '%s\n%s\n%s\n' "$2" "$3" "$4" > "$1"
}

# Print one captured item for a notice the captain replied to, asked to have
# re-checked, or snoozed. Anything already acknowledged is done with, unless a
# retry is on file because the notice did not get as far as being closed.
poll_notice() {  # <item-json> <notice-id>
  local item=$1 out cli shown file retry=''
  file=$(notice_retry_file "$2")
  [ ! -f "$file" ] || retry=$(sed -n 2p "$file")
  out=$(jq -c --arg notice "$2" --arg retry "$retry" '
    def text: if type == "string" then . else "" end;
    (._eventTrigger // "") as $event
    | (if $event != "" then $event
       elif .status == "answered" and (.acknowledged != true or $retry != "") then "answer"
       elif (.recheckRequestedAt | text) != "" and (.recheckAcknowledged != true or $retry != "") then "recheck"
       elif (.snoozedUntil | text) != "" and .snoozedBy != "session" then "snooze"
       else "" end) as $did
    | select($did == "snooze" or ($did == "answer" and (.acknowledged != true or $retry != ""))
        or ($did == "recheck" and (.recheckAcknowledged != true or $retry != "")))
    | {key, notice: $notice, task: "", title: (.title | text), body: (.body | text),
       trigger: (if $did == "snooze" then "snooze" else "answer" end),
       answer: (if $did == "answer" then (.answer // "") elif $did == "recheck" then (.answer // .recheckText // "") else "" end),
       action: (if $did == "answer" then (.answerAction // "") elif $did == "recheck" then "recheck" else "" end),
       snoozedUntil: (if $did == "snooze" then (.snoozedUntil | text | sub("T.*$"; "")) else "" end),
       responseId: ((._eventResponseId
         // (if $did == "recheck" then .recheckRequestedAt elif $did == "snooze" then .snoozedAt else null end)
         // .responseId // .answeredAt // "") | tostring)}' <<<"$item") || return 0
  [ -n "$out" ] || return 0
  if [ -n "$retry" ]; then
    [ "$retry" != "$(jq -r '.responseId' <<<"$out")" ] \
      || [ $(($(date +%s) - $(head -n 1 "$file"))) -ge "${FM_QUARTERDECK_RETRY_SECONDS:-1800}" ] \
      || { [ "$(sed -n 3p "$file")" = unasked ] && fm_quarterdeck_card_open "$STATE" "ask-needs-answer-$2"; } || return 0
  fi
  if cli=$(fm_quarterdeck_cli "$CONFIG") && shown=$(fm_run_timed 20 "$cli" show "$(jq -r '.key' <<<"$out")" --full --json 2>/dev/null); then
    out=$(jq -c --argjson shown "$shown" '.title = ($shown.item.title // .title) | .body = ($shown.item.body // .body)' <<<"$out" 2>/dev/null) || return 0
  fi
  printf '%s\n' "$out"
}

# 0 when a Later still has to be applied. A press the page reports as not yet
# acknowledged is always due, also when it repeats the date already held;
# otherwise a refused date waits for its retry, also when it is the one held, and
# any other held date is done with.
snooze_due() {  # <item-json> <rec-file> <now> <retry-seconds>
  local date
  ! jq -e '.snoozeAcknowledged == false' <<<"$1" >/dev/null || return 0
  date=$(jq -r '.snoozedUntil | sub("T.*$"; "")' <<<"$1")
  if [ "$date" = "$(fm_quarterdeck_rec_get "$2" snooze_deferred)" ]; then
    [ $(($3 - $(deferred_since "$2" snooze_deferred_at))) -ge "$4" ]
  else
    [ "$date" != "$(fm_quarterdeck_rec_get "$2" snoozed)" ]
  fi
}

poll_triggers() {  # <page-json> <home-id>
  local json=$1 home_id=$2 now retry item key file event_trigger status trigger
  local answered_at recheck_at is_recheck
  now=$(date +%s)
  retry=${FM_QUARTERDECK_RETRY_SECONDS:-1800}
  while IFS= read -r item; do
    [ -n "$item" ] || continue
    key=$(jq -r '.key // empty' <<<"$item")
    if fm_quarterdeck_parse_notice "$key"; then
      [ "$FM_QUARTERDECK_KEY_HOME" != "$home_id" ] || poll_notice "$item" "$FM_QUARTERDECK_NOTICE_ID"
      continue
    fi
    fm_quarterdeck_parse_key "$key" || continue
    [ "$FM_QUARTERDECK_KEY_HOME" = "$home_id" ] || continue
    file=$(fm_quarterdeck_rec_path "$STATE" "$key")
    event_trigger=$(jq -r '._eventTrigger // empty' <<<"$item")
    # An answer this home wrote to the Plan itself is recorded here already.
    case "$event_trigger" in
      ''|answer) ! fm_plan_own_answer "$STATE" "$key" "$(jq -r '.answer // empty' <<<"$item")" "$(jq -r '.answeredAt // empty' <<<"$item")" || continue ;;
    esac
    status=$(jq -r '.status // empty' <<<"$item")
    trigger=''
    is_recheck=0
    local is_orphan=0
    if [ ! -f "$file" ]; then
      case "$event_trigger" in
        answer)
          if [ "$(jq -r '.acknowledged // false' <<<"$item")" != true ]; then
            trigger=answer
            is_orphan=1
          fi
          ;;
        recheck)
          if [ "$(jq -r '.recheckAcknowledged // false' <<<"$item")" != true ]; then
            trigger=answer
            is_recheck=1
            is_orphan=1
          fi
          ;;
        snooze)
          if jq -e '(.snoozedUntil | type) == "string" and (.snoozedUntil | length) > 0 and (.snoozeAcknowledged // false) != true' <<<"$item" >/dev/null; then
            trigger=snooze
            is_orphan=1
          fi
          ;;
        reopen)
          if [ "$(jq -r '.reopenedAcknowledged // false' <<<"$item")" != true ]; then
            trigger=reopen
          fi
          ;;
        '')
          if [ "$status" = answered ] && [ "$(jq -r '.acknowledged // false' <<<"$item")" != true ]; then
            trigger=answer
            is_orphan=1
          elif jq -e '(.recheckRequestedAt | type) == "string" and (.recheckRequestedAt | length) > 0 and (.recheckAcknowledged // false) != true' <<<"$item" >/dev/null; then
            trigger=answer
            is_recheck=1
            is_orphan=1
          elif jq -e '.snoozedBy != "session" and (.snoozedUntil | type) == "string" and (.snoozedUntil | length) > 0 and (.snoozeAcknowledged // false) != true' <<<"$item" >/dev/null; then
            trigger=snooze
            is_orphan=1
          elif [ "$status" = open ] \
            && jq -e '(.reopenedAt | type) == "string" and (.reopenedAt | length) > 0 and (.reopenedAcknowledged // false) != true' <<<"$item" >/dev/null; then
            trigger=reopen
          fi
          ;;
        *) continue ;;
      esac
    elif [ "$event_trigger" = reopen ] \
      || { [ -z "$event_trigger" ] && [ "$status" = open ] \
        && jq -e '(.reopenedAt | type) == "string" and (.reopenedAt | length) > 0 and (.reopenedAcknowledged // false) != true' <<<"$item" >/dev/null; }; then
      if [ "$(jq -r '.reopenedAcknowledged // false' <<<"$item")" != true ]; then
        trigger=reopen
      fi
    else
      case "$event_trigger" in
        answer)
          answered_at=$(jq -r '.answeredAt // ""' <<<"$item")
          if [ "$(jq -r '.acknowledged // false' <<<"$item")" != true ]; then
            trigger=answer
          elif [ -n "$answered_at" ] && [ "$(fm_quarterdeck_rec_get "$file" deferred)" = "$answered_at" ] \
            && [ $((now - $(deferred_since "$file" deferred_at))) -ge "$retry" ]; then
            trigger=answer
          fi
          ;;
        recheck)
          recheck_at=$(jq -r '.answeredAt // .recheckRequestedAt // ""' <<<"$item")
          if [ "$(jq -r '.recheckAcknowledged // false' <<<"$item")" != true ]; then
            trigger=answer
            is_recheck=1
          elif [ -n "$recheck_at" ] && [ "$(fm_quarterdeck_rec_get "$file" deferred)" = "$recheck_at" ] \
            && [ $((now - $(deferred_since "$file" deferred_at))) -ge "$retry" ]; then
            trigger=answer
            is_recheck=1
          fi
          ;;
        snooze)
          if jq -e '(.snoozedUntil | type) == "string" and (.snoozedUntil | length) > 0' <<<"$item" >/dev/null; then
            ! snooze_due "$item" "$file" "$now" "$retry" || trigger=snooze
          fi
          ;;
        '')
          if [ "$status" = answered ]; then
            answered_at=$(jq -r '.answeredAt // ""' <<<"$item")
            if [ "$(jq -r '.acknowledged // false' <<<"$item")" != true ]; then
              trigger=answer
            elif [ -n "$answered_at" ] && [ "$(fm_quarterdeck_rec_get "$file" deferred)" = "$answered_at" ] \
              && [ $((now - $(deferred_since "$file" deferred_at))) -ge "$retry" ]; then
              trigger=answer
            fi
          fi
          if [ -z "$trigger" ] && jq -e '(.recheckRequestedAt | type) == "string" and (.recheckRequestedAt | length) > 0' <<<"$item" >/dev/null; then
            recheck_at=$(jq -r '.recheckRequestedAt' <<<"$item")
            if [ "$(jq -r '.recheckAcknowledged // false' <<<"$item")" != true ]; then
              trigger=answer
              is_recheck=1
            elif [ "$(fm_quarterdeck_rec_get "$file" deferred)" = "$recheck_at" ] \
              && [ $((now - $(deferred_since "$file" deferred_at))) -ge "$retry" ]; then
              trigger=answer
              is_recheck=1
            fi
          fi
          # A comment on a card that stayed open is retried like an answer.
          if [ -z "$trigger" ] && [ "$status" = open ]; then
            answered_at=$(jq -r '.answeredAt // ""' <<<"$item")
            if [ -n "$answered_at" ] && [ "$(fm_quarterdeck_rec_get "$file" deferred)" = "$answered_at" ] \
              && [ $((now - $(deferred_since "$file" deferred_at))) -ge "$retry" ]; then
              trigger=answer
            fi
          fi
          if [ -z "$trigger" ] && jq -e '.snoozedBy != "session" and (.snoozedUntil | type) == "string" and (.snoozedUntil | length) > 0' <<<"$item" >/dev/null; then
            ! snooze_due "$item" "$file" "$now" "$retry" || trigger=snooze
          fi
          ;;
        *) continue ;;
      esac
    fi
    [ -n "$trigger" ] || continue
    jq -c --arg task "$FM_QUARTERDECK_KEY_TASK" --arg occ "$(fm_quarterdeck_call_occurrence "$FM_QUARTERDECK_KEY_OCCURRENCE")" \
      --arg trigger "$trigger" --arg mode "$(fm_quarterdeck_rec_get "$file" mode)" \
      --arg topic "$(fm_quarterdeck_rec_get "$file" topic)" \
      --arg topic_title "$(fm_quarterdeck_rec_get "$file" topic_title)" \
      --argjson recheck "$is_recheck" --argjson orphan "$is_orphan" '
      def words: tostring | gsub("^\\s+|\\s+$"; "");
      # The page answers a card for every real answer or choice, and keeps it open
      # for a question or a comment. On an answered to-do card, words that match
      # no choice are a comment too; Done is a choice of every such card.
      ($trigger == "answer" and $recheck == 0 and .status == "open") as $kept
      | ($trigger == "answer" and $recheck == 0 and $orphan == 0
       and ($kept or .kind == "action" or .needs == "action")
       and ((.answerAction // .action // "none") | . == "" or . == "none")
       and ((.picks // []) | length) == 0
       and ((.answer // "") | words) as $said
         | $said != "" and ($kept or (["Done", (.options[]? | words)] | index([$said])) == null)) as $comment
      | {key, task:$task, title:(.title // ""), occurrence:($occ | tonumber), trigger:$trigger,
       comment:$comment, keptOpen:$kept,
       mode:(if $mode == "release" then "release" else "done" end),
       orphan:($orphan == 1),
       answer:(if $trigger == "snooze" then ""
               elif $trigger == "reopen" then (.reopenedText // .answer // .text // "")
               elif $recheck == 1 then (.answer // .recheckText // .text // "")
               else (.answer // "") end),
       action:(if $trigger == "snooze" or $trigger == "reopen" then ""
               elif $recheck == 1 then "recheck"
               else (.answerAction // .action // "") end),
       answeredAt:(if $trigger == "snooze" then ""
                   elif $trigger == "reopen" then (.reopenedAt // "")
                   elif $recheck == 1 then (.answeredAt // .recheckRequestedAt // "")
                   else (.answeredAt // "") end),
       snoozedUntil:(if $trigger == "snooze" then ((.snoozedUntil // "") | sub("T.*$"; "")) else "" end),
       reopenedAt:(if $trigger != "reopen" and (.reopenedAt | type) == "string" and (.reopenedAt | length) > 0 and (.reopenedAcknowledged // false) != true then .reopenedAt else "" end),
       reopenedText:(if $trigger != "reopen" and (.reopenedAt | type) == "string" and (.reopenedAt | length) > 0 and (.reopenedAcknowledged // false) != true then (.reopenedText // "") else "" end),
       responseId:(if $trigger == "reopen" then ((._eventResponseId // .reopenedAt // .responseId // .response.id // "") | tostring)
                   elif $recheck == 1 then ((._eventResponseId // .recheckRequestedAt // .responseId // .response.id // "") | tostring)
                   elif $trigger == "snooze" then ((._eventResponseId // .snoozedAt // .responseId // .response.id // "") | tostring)
                   else ((._eventResponseId // .responseId // .response.id // .answeredAt // "") | tostring) end)}
      + (if $topic == "" then {} else {topic:$topic, topicTitle:$topic_title} end)' <<<"$item"
  done < <(poll_entries "$json")
}

# True when a topic among the found items has a question on record that is not
# among them, so the rest of one card reply may still be on its way.
topic_incomplete() {  # <found-items>
  local topics keys file topic
  topics=$(jq -r 'select(.trigger == "answer") | .topic // empty' <<<"$1")
  [ -n "$topics" ] || return 1
  keys=$(jq -r '.key' <<<"$1")
  for file in "$(fm_quarterdeck_items_dir "$STATE")"/*.rec; do
    [ -f "$file" ] || continue
    topic=$(fm_quarterdeck_rec_get "$file" topic)
    if [ -n "$topic" ] && grep -Fxq -- "$topic" <<<"$topics"; then
      grep -Fxq -- "$(fm_quarterdeck_rec_get "$file" key)" <<<"$keys" || return 0
    fi
  done
  return 1
}

cmd_poll() {
  local home_id claimed cli has_wait=0 deadline wait_secs wait_for pace json found remaining
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --home) FM_HOME=${2:-}; shift 2 ;;
      --state) STATE=${2:-}; shift 2 ;;
      --config) CONFIG=${2:-}; shift 2 ;;
      *) usage ;;
    esac
  done
  [ -n "$FM_HOME" ] && [ -n "$STATE" ] && [ -n "$CONFIG" ] || usage
  wait_secs=${FM_QUARTERDECK_WAIT_SECONDS:-600}
  pace=${FM_QUARTERDECK_POLL_SECONDS:-10}
  deadline=$((SECONDS + wait_secs))
  while [ "$SECONDS" -lt "$deadline" ]; do
    if ! fm_quarterdeck_enabled "$CONFIG"; then
      printf '{"items":[],"off":true}\n'
      return 0
    fi
    if [ -d "$STATE/attention/items" ]; then
      rec_lock && fm_quarterdeck_unlock "$STATE" || true
    fi
    home_id=$(fm_quarterdeck_home_id "$FM_HOME" "$CONFIG") || return 1
    claimed=0
    ( wake_lib; fm_quarterdeck_claim "$FM_HOME" "$home_id" ) || claimed=$?
    if [ "$claimed" -eq 1 ]; then
      printf '{"items":[],"off":true}\n'
      return 0
    fi
    if [ "$claimed" -eq 0 ] && cli=$(fm_quarterdeck_cli "$CONFIG"); then
      if [ "$has_wait" = 0 ] && fm_run_timed 20 "$cli" wait --help >/dev/null 2>&1; then
        has_wait=1
      fi
      json=$(fm_run_timed 30 "$cli" list --session "$home_id" --status all --json 2>/dev/null) || json=''
      found=$(poll_triggers "$json" "$home_id")
      remaining=$((deadline - SECONDS))
      if [ -z "$found" ] && [ "$has_wait" = 1 ] && [ "$remaining" -gt 0 ]; then
        wait_for=$((remaining < 60 ? remaining : 60))
        json=$(fm_run_timed $((wait_for + 30)) "$cli" wait --session "$home_id" --timeout "$wait_for" --json 2>/dev/null) || json=''
        found=$(poll_triggers "$json" "$home_id")
      fi
      if [ -n "$found" ]; then
        if topic_incomplete "$found"; then
          sleep "${FM_QUARTERDECK_TOPIC_SETTLE_SECONDS:-2}"
          json=$(fm_run_timed 30 "$cli" list --session "$home_id" --status all --json 2>/dev/null) || json=''
          found="$found
$(poll_triggers "$json" "$home_id")"
        fi
        jq -cs '
          reduce .[] as $it (
            {order: [], by: {}};
            ($it.key) as $k
            | if .by[$k] == null then
                .order += [$k] | .by[$k] = [$it]
              elif any(.by[$k][]; .trigger == $it.trigger) then
                .
              else
                .by[$k] += [$it]
              end
          )
          | [ .order[] as $k | .by[$k]
              | (map(select(.trigger != "reopen"))) as $non
              | (map(select(.trigger == "reopen")) | .[0]) as $reopen
              | if ($non | length) > 0 and $reopen != null then
                  ($non[0] + {
                    reopenedAt: (if ($non[0].reopenedAt // "") != "" then $non[0].reopenedAt else ($reopen.answeredAt // $reopen.responseId // "") end),
                    reopenedText: (if ($non[0].reopenedText // "") != "" then $non[0].reopenedText else ($reopen.answer // "") end)
                  }),
                  ($non[1:][])
                else .[] end
            ]
          | {items:.}' <<<"$found"
        return 0
      fi
    fi
    remaining=$((deadline - SECONDS))
    [ "$remaining" -gt 0 ] || break
    [ "$remaining" -ge "$pace" ] || pace=$remaining
    sleep "$pace"
  done
  return 75
}

# --- currency ---------------------------------------------------------------

# 0 when the item's task now carries a different open captain call than the one
# the item was published for, 1 when it does not, 2 when the backlog cannot be
# read. A task with no open call is not superseded: the intake decides that one,
# which is how an exact replay of an applied answer still reports it closed.
superseded() {  # <key>
  local records record current
  fm_quarterdeck_parse_key "$1" || return 2
  records=$(home_env "$SCRIPT_DIR/fm-fleet-snapshot.sh" --contribution-input 2>/dev/null) || return 2
  record=$(jq -c --arg id "$FM_QUARTERDECK_KEY_TASK" \
    '[.backlog.records[] | select(.id == $id and .hold_kind == "captain" and .state != "done")][0] // empty' \
    <<<"$records" 2>/dev/null) || return 2
  [ -n "$record" ] || return 1
  # An answer or park interrupted after its resolution record keeps its item
  # record on disk under the same stamp, so fm_quarterdeck_call_generation
  # returns this key and lets the retry finish; a new lifecycle or an in-place
  # replacement advances the call generation so an old answer is never applied.
  current=$(fm_quarterdeck_call_generation "$STATE" "$record") || return 2
  [ "$FM_QUARTERDECK_KEY_OCCURRENCE:$FM_QUARTERDECK_KEY_STAMP" != "$current" ]
}

current_item() {  # <item-json>
  local rc=0
  superseded "$(jq -r '.key' <<<"$1")" || rc=$?
  [ "$rc" -eq 1 ]
}

# --- result readers -----------------------------------------------------------

# The words the captain typed with a press, on one line, or nothing when the
# answer is empty or the page's own text for the recorded action.
typed_words() {  # <action> <answer>
  local typed texts='' line
  typed=$(one_line "$2")
  case "$1" in
    backlog) texts=$BACKLOG_PAGE_TEXTS ;;
    someday) texts=$SOMEDAY_PAGE_TEXTS ;;
    now) texts=$NOW_PAGE_TEXTS ;;
    next) texts=$NEXT_PAGE_TEXTS ;;
    drop) texts=$DROP_PAGE_TEXTS ;;
    already_done) texts=$ALREADY_DONE_PAGE_TEXTS ;;
    done) texts=$DONE_PAGE_TEXTS ;;
    needs-answer) texts=$NEEDS_ANSWER_PAGE_TEXTS ;;
  esac
  while IFS= read -r line; do
    [ "$line" != "$typed" ] || return 0
  done <<<"$texts"
  printf '%s' "$typed"
}

# The keyed answer text and close mode an answer item feeds the intake, in
# KEYED_ANSWER and KEYED_MODE. Returns 1 for an action the intake does not own
# (someday, recheck, or one this home does not know) or an empty answer. The
# same item always maps to the same line, so a replay matches the record.
keyed_answer() {  # <item-json>
  local action typed note fixed=''
  action=$(jq -r '.action' <<<"$1")
  typed=$(one_line "$(jq -r '.answer' <<<"$1")")
  KEYED_MODE=$(jq -r '.mode' <<<"$1")
  case "$action" in
    ''|none) KEYED_ANSWER=$typed ;;
    done) KEYED_ANSWER=${typed:-Done} ;;
    backlog) fixed=$BACKLOG_ANSWER; KEYED_MODE=release ;;
    now) fixed=$NOW_ANSWER; KEYED_MODE=release ;;
    next) fixed=$NEXT_ANSWER; KEYED_MODE=release ;;
    drop) fixed=$DROP_ANSWER; KEYED_MODE='done' ;;
    already_done) fixed=$ALREADY_DONE_ANSWER; KEYED_MODE='done' ;;
    *) return 1 ;;
  esac
  if [ -n "$fixed" ]; then
    KEYED_ANSWER=$fixed
    note=$(typed_words "$action" "$typed")
    if [ -n "$note" ]; then
      # The page puts this label in front of a typed Already done note.
      [ "$action" != already_done ] || note=${note#'Already done: '}
      KEYED_ANSWER="$fixed. Captain note: $note"
    fi
  fi
  [ -n "$KEYED_ANSWER" ]
}

cmd_answers() {
  local result=${1:-} item task
  [ -n "$result" ] || usage
  while IFS= read -r item; do
    [ "$(jq -r '.trigger' <<<"$item")" = answer ] || continue
    [ "$(jq -r '.orphan // false' <<<"$item")" != true ] || continue
    [ "$(jq -r '.comment // false' <<<"$item")" != true ] || continue
    task=$(jq -r '.task' <<<"$item")
    fm_quarterdeck_slug_valid "$task" || continue
    current_item "$item" || continue
    [ "$(jq -r '.action' <<<"$item")" != drop ] || continue
    keyed_answer "$item" || continue
    printf '%s\t%s\t\t%s\n' "$task" "$KEYED_ANSWER" "$KEYED_MODE"
  done < <(result_items "$result")
}

cmd_reconciles() {
  local result=${1:-} item task note
  [ -n "$result" ] || usage
  while IFS= read -r item; do
    [ "$(jq -r '.trigger' <<<"$item")" = answer ] || continue
    [ "$(jq -r '.orphan // false' <<<"$item")" != true ] || continue
    [ "$(jq -r '.action' <<<"$item")" = recheck ] || continue
    task=$(jq -r '.task' <<<"$item")
    fm_quarterdeck_slug_valid "$task" || continue
    current_item "$item" || continue
    note=$(one_line "$(jq -r '.answer' <<<"$item")")
    printf '%s\t%s\n' "$task" "$note"
  done < <(result_items "$result")
}

# What the team must know about a comment, in every message that carries one.
COMMENT_NEXT='The card stays up and waits on us, not on the captain. Answer on that same card with bin/fm-quarterdeck.sh reply <task-id> "<answer>"; do not ask the same question again, and do not close the task before you answered.'

cmd_read() {
  local result=${1:-} count
  [ -n "$result" ] || usage
  count=$(jq -r '(.items // []) | length' "$result" 2>/dev/null) || die "unreadable Quarterdeck capture: $result"
  printf 'items: %s\n' "$count"
  jq -r --arg comment_next "$COMMENT_NEXT" '.items[]? | (if .notice and .action == "needs-answer" then "- notice \(.notice) (converting notice to a held question): \(.trigger)"
      elif .notice then "- notice \(.notice) (handed over as an inbox note; act on that note, not on this summary): \(.trigger)"
      elif .declined == true then "- task \(.task) (occurrence \(.occurrence)): \(.trigger) (NOT APPLIED: \(.declinedReason // "declined"); review the captain\u0027s words below)"
      elif .orphan == true and (.reopenedAt // "") != "" then "- task \(.task) (occurrence \(.occurrence)): \(.trigger) + earlier reopen (no local card record; act on the latest answer first, then the earlier overrule words)"
      elif .orphan == true then "- task \(.task) (occurrence \(.occurrence)): \(.trigger) (no local card record; review the captain\u0027s words below)"
      elif .trigger == "reopen" then "- task \(.task) (occurrence \(.occurrence)): reopen (captain overruled supervisor close; act on the captain\u0027s words and ask again only when they do not settle it)"
      elif .comment == true then "- task \(.task) (occurrence \(.occurrence)): comment (not an answer; the task stays held). \($comment_next)"
      else "- task \(.task) (occurrence \(.occurrence)): \(.trigger)" end)
    + (if .action != "" then ", action \(.action)" else "" end)
    + (if .snoozedUntil != "" and .trigger == "snooze" then ", until \(.snoozedUntil)" else "" end)
    + (if .answer != "" then "\n  CAPTAIN ANSWER: \(.answer | gsub("[\\r\\n]+"; " "))" else "" end)
    + (if (.reopenedText // "") != "" and .trigger != "reopen" then "\n  EARLIER OVERRULE: \(.reopenedText | gsub("[\\r\\n]+"; " "))" else "" end)' "$result"
  jq -r '[.items[]? | select(.trigger == "answer" and (.topic // "") != "")] | group_by([.topic, .answer, .action])[] | select(length > 1)
    | "SAME TOPIC, SAME ANSWER: tasks \(map(.task) | join(", ")) are on one card about \(.[0].topicTitle) (origin \(.[0].topic))."' "$result"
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
  cli=$(fm_quarterdeck_cli "$CONFIG") || return 1
  fm_run_timed 20 "$cli" "$@" >/dev/null 2>&1
}

# The id of the Quarterdeck response being handled, when Quarterdeck sends one;
# ack and result carry it only where the installed page command declares
# --response.
RESPONSE_ID=''
ACK_TAKES_RESPONSE=''
page_resolve() {  # <key> [<reason>] [<by>]
  local cli
  cli=$(fm_quarterdeck_cli "$CONFIG") || return 1
  fm_quarterdeck_resolve "$cli" 20 "$@"
}

page_ack() {  # <key>
  local cli
  if [ -z "$ACK_TAKES_RESPONSE" ]; then
    ACK_TAKES_RESPONSE=0
    if cli=$(fm_quarterdeck_cli "$CONFIG"); then
      case "$(fm_run_timed 20 "$cli" ack --help 2>/dev/null)" in *'--response'*) ACK_TAKES_RESPONSE=1 ;; esac
    fi
  fi
  if [ "$ACK_TAKES_RESPONSE" = 1 ] && [ -n "$RESPONSE_ID" ]; then
    page ack "$1" --response "$RESPONSE_ID"
  else
    page ack "$1"
  fi
}

wake_lib() {
  # shellcheck source=bin/fm-wake-lib.sh
  [ "$(type -t fm_lock_acquire_wait_max)" = function ] || . "$SCRIPT_DIR/fm-wake-lib.sh"
}

rec_lock() {
  wake_lib
  fm_quarterdeck_lock "$STATE"
}

# Set (or with an empty value, clear) one deferral, which keeps an answer
# (`deferred`) or a snooze (`snooze_deferred`) from being retried before
# FM_QUARTERDECK_RETRY_SECONDS. A deferral stamped at 0 is due at once.
set_deferral() {  # <key> <field> <value> <epoch>
  local file
  file=$(fm_quarterdeck_rec_path "$STATE" "$1") || return 1
  rec_lock || return 1
  if [ -f "$file" ]; then
    fm_quarterdeck_rec_set "$file" "$2" "$3"
    fm_quarterdeck_rec_set "$file" "$2_at" "$4"
  fi
  fm_quarterdeck_unlock "$STATE"
}

# Received: acknowledge the answer or snooze on Quarterdeck the moment the
# capture holds it, with no model turn. For an answer the deferral stamped
# first makes it due again at once if this process dies before it is applied,
# because an acknowledged answer is otherwise not reported again.
mark_received() {  # <item-json>
  local key
  key=$(jq -r '.key' <<<"$1")
  [ "$(jq -r '.trigger' <<<"$1")" != answer ] \
    || set_deferral "$key" deferred "$(jq -r '.answeredAt' <<<"$1")" 0 || true
  page_ack "$key" || true
}

# The one-line result of acting on the answer, written onto the item. Best
# effort by design: the answer is already applied, so a result Quarterdeck does
# not take is reported on stderr and never fails the capture, but it is never
# swallowed either, so a future break stays visible where the write is rerun.
record_result() {  # <key> <line>
  local err rc=0
  if [ -n "$RESPONSE_ID" ]; then
    err=$(home_env "$SCRIPT_DIR/fm-quarterdeck.sh" result --response "$RESPONSE_ID" "$1" "$2" 2>&1 >/dev/null) || rc=$?
  else
    err=$(home_env "$SCRIPT_DIR/fm-quarterdeck.sh" result "$1" "$2" 2>&1 >/dev/null) || rc=$?
  fi
  if [ "$rc" -ne 0 ]; then
    printf 'fm-procevent-quarterdeck: the result line for %s did not reach Quarterdeck: %s\n' \
      "$1" "${err:-the page command failed (exit $rc)}" >&2
  fi
  return 0
}

# A result that leaves the answer or snooze unapplied, deferred for a later retry.
record_failure() {  # <item-json> <reason>
  local key
  key=$(jq -r '.key' <<<"$1")
  if [ "$(jq -r '.trigger' <<<"$1")" = snooze ]; then
    set_deferral "$key" snooze_deferred "$(jq -r '.snoozedUntil' <<<"$1")" "$(date +%s)" || true
  else
    set_deferral "$key" deferred "$(jq -r '.answeredAt' <<<"$1")" "$(date +%s)" || true
  fi
  record_result "$key" "not applied: $2; it will be retried"
}

# The reason a refused hold-tool call printed, as one short line.
refusal_reason() {  # <stderr-text>
  local reason
  reason=$(one_line "$1" | sed 's/fm-captain-hold: //g' | cut -c1-300)
  printf '%s\n' "${reason:-the backlog did not record it}"
}

# Why Drop must not close this task, as one line Quarterdeck shows, or nothing
# when it may. Drop records the call as finished work, so it is refused while
# another open task waits on this one or while live work could still land. An item
# marked in flight with no worker record has no live work.
# Exit 2 when the backlog cannot be read.
drop_refusal() {  # <task>
  local task=$1 records record dependents pr=''
  records=$(home_env "$SCRIPT_DIR/fm-fleet-snapshot.sh" --contribution-input 2>/dev/null) || return 2
  record=$(jq -c --arg id "$task" '[.backlog.records[]? | select(.id == $id)][0] // empty' <<<"$records" 2>/dev/null) \
    || return 2
  dependents=$(jq -r --arg id "$task" '[.backlog.records[]? | select(.state != "done"
      and ((.blocked_by_ids // []) | index($id) != null)) | .id] | join(", ")' <<<"$records" 2>/dev/null) || return 2
  if [ -n "$dependents" ]; then
    printf 'Another task depends on this (%s); park it instead\n' "$dependents"
  elif [ "$(jq -r '.state // ""' <<<"$record")" = in_flight ] && [ -f "$STATE/$task.meta" ]; then
    printf 'This work is in flight; stop it first, or park it instead\n'
  else
    pr=$(jq -r '.pr_url // ""' <<<"$record")
    [ -n "$pr" ] || [ ! -f "$STATE/$task.meta" ] || pr=$(sed -n 's/^pr=//p' "$STATE/$task.meta" | tail -n 1)
    [ -z "$pr" ] || printf 'This has a pull request (%s); close it first, or park it instead\n' "$pr"
  fi
}

# Hand one inbox note to the session that can act on it: this home's own, or the
# main home's while this one is closed. The note carries the machine field:
# it is a machine-written notice, and the acknowledgement refusal exempts it.
inbox_note() {  # <request-id> <text>
  local request
  local -a target=(home_env)
  request=$(printf '%s' "$1" | tr -c 'A-Za-z0-9._:-' '-' | cut -c1-128)
  if fm_parent_channel_session_closed "$FM_HOME"; then
    target=(env FM_HOME="$FM_PARENT_CHANNEL_HOME" FM_STATE_OVERRIDE="$FM_PARENT_CHANNEL_HOME/state"
      FM_DATA_OVERRIDE="$FM_PARENT_CHANNEL_HOME/data" FM_CONFIG_OVERRIDE="$FM_PARENT_CHANNEL_HOME/config")
    set -- "$1" "This is for the second mate $FM_PARENT_CHANNEL_ID ($FM_HOME), whose session is closed because it was idle. Its session has not been started: decide whether to open it. A steer that carries the captain's words (bin/fm-send.sh fm-$FM_PARENT_CHANNEL_ID ...) opens it and hands it the work. If nothing needs doing now, leave it closed.

$2"
  fi
  printf '%s\n' "$2" | "${target[@]}" "$SCRIPT_DIR/fm-inbox.sh" note --machine --request-id "$request" - >/dev/null 2>&1
}

# Tell the main home about an applied answer that needs work, when this home is
# closed and so cannot take it up itself.
MAIN_NOTES=''
MAIN_UNTOLD=''
tell_main() {  # <item-json> <what-the-captain-did> [<extra-line>]
  fm_parent_channel_session_closed "$FM_HOME" || return 0
  MAIN_NOTES="$MAIN_NOTES$(jq -c --arg response "$RESPONSE_ID" --arg text "$2" --arg extra "${3:-}" \
    '{task, title:((.title // "") | gsub("[\\r\\n\\t]+"; " ")), topic:(.topic // ""), topicTitle:(.topicTitle // ""),
      response:$response, text:$text, extra:$extra}' <<<"$1")
"
}

# Send one closed-home note immediately when the caller needs delivery status
# before writing the item's close line.
tell_main_now() {  # <item-json> <what-the-captain-did> [<extra-line>]
  local task title
  fm_parent_channel_session_closed "$FM_HOME" || return 0
  task=$(jq -r '.task' <<<"$1")
  title=$(one_line "$(jq -r '.title // ""' <<<"$1")")
  inbox_note "answer.$RESPONSE_ID.$FM_PARENT_CHANNEL_ID.$task" "$2

Task: $task${title:+ - $title}${3:+
$3}"
}

# Send the collected notes: the questions of one topic that got the same words
# arrive as one note.
send_main_notes() {
  local group rc=0
  while IFS= read -r group; do
    [ -n "$group" ] || continue
    inbox_note "answer.$(jq -r '.[0].response' <<<"$group").$FM_PARENT_CHANNEL_ID.$(jq -r '.[0].task' <<<"$group")" \
      "$(jq -r '.[0].text + "\n\n"
        + (if length > 1 then "Same topic, same answer: \(length) questions about \(.[0].topicTitle).\n" else "" end)
        + (map("Task: " + .task + (if .title == "" then "" else " - " + .title end)
            + (if .extra == "" then "" else "\n" + .extra end)) | join("\n"))' <<<"$group")" || rc=1
  done < <(jq -cs 'reduce .[] as $n ([];
      (map(.[0].topic != "" and .[0].topic == $n.topic and .[0].text == $n.text) | index(true)) as $at
      | if $at == null then . + [[$n]] else .[$at] += [$n] end) | .[]' <<<"$MAIN_NOTES")
  return "$rc"
}

# A retry reports an already-applied item as replayed and tells nobody, so the
# notes collected for earlier items are sent before giving up on a later one.
die_after_notes() {  # <message>
  send_main_notes || true
  die "$1"
}

# True for an answer that leaves work to do once it is recorded.
# Decided strictly from the recorded structured action, never from words.
answer_needs_work() {  # <action>
  case "$1" in
    backlog|drop|already_done|done) return 1 ;;
    *) return 0 ;;
  esac
}

# True when settling the question on this task left the task itself open.
work_left_open() {  # <task>
  fm_quarterdeck_questions_in_plan "$CONFIG" || return 1
  home_env "$SCRIPT_DIR/fm-tasks-axi.sh" show "$1" 2>/dev/null | grep -Eq '^  state: *"?(queued|in_flight|blocked)'
}

# Stable 24-hex identity for one captured press, used to deduplicate journal
# entries and wakes when the same press is read more than once.
press_hash() {  # <item-json>
  local spec
  spec=$(jq -r '[.key // "", .trigger // "",
    (if (.responseId // "") != "" then .responseId
     elif .trigger == "snooze" then (.snoozedUntil // "")
     else ((.answeredAt // "") + "\u001f" + (.action // "") + "\u001f" + (.answer // "")) end),
    .reopenedAt // ""] | join("\u001f")' <<<"$1")
  printf '%s' "$spec" | { sha256sum 2>/dev/null || shasum -a 256 2>/dev/null; } | awk '{print substr($1, 1, 24)}'
}

# Identity of the underlying press without any merged Overrule timestamp, so
# an already-applied press whose acknowledgement was lost is still recognized
# as already applied when a later Overrule arrives alongside it.
applied_press_hash() {  # <item-json>
  press_hash "$(jq -c '.reopenedAt = ""' <<<"$1")"
}

# Append one decision.made journal line (attempts: 0) for a press carried out
# without starting a model. Idempotent per event id so a repeat read adds none.
journal_quiet_press() {  # <task-or-dash> <event-id> <summary>
  local task=$1 ev_id=$2 summary=$3 now
  [ -e "$CONFIG/fleet-ledger" ] || return 0
  if [ -f "$STATE/fleet-ledger.jsonl" ] \
    && grep -aF '"event":"decision.made"' "$STATE/fleet-ledger.jsonl" 2>/dev/null \
      | grep -aqF "\"decision\":\"$ev_id\""; then
    return 0
  fi
  now=$(date +%s)
  jq -cn --arg id "$ev_id" --argjson woke "$now" --arg summary "$summary" \
    '{event: $id, woke: $woke, wakes: [], class: "script", rule: "quarterdeck-applied", attempts: 0, verdict: "routine", summary: ($summary | gsub("[\\t\\n\\r]+"; " "))[0:200], started: []}' \
    | home_env "$SCRIPT_DIR/fm-fleet-ledger.sh" decision_made "$task" >/dev/null 2>&1 || true
}

NEEDS_WAKE=0
WAKE_ANNOUNCE_MARKS=()

announced_file() { printf '%s/quarterdeck/announced/%s.%s\n' "$STATE" "$1" "$2"; }
applied_file() { printf '%s/quarterdeck/applied/%s\n' "$STATE" "$1"; }
applied_pair_file() { printf '%s/quarterdeck/applied/with-reopen-%s\n' "$STATE" "$1"; }

# Record that this exact press was applied, so a repeat read arriving after
# settle removed the item's .rec file is recognized as already applied instead
# of being treated as a fresh orphan response. When a press arrived merged
# with an earlier Overrule and both were applied together, also record the
# combined pair so a later Overrule stays distinguishable from a replay.
mark_press_applied() {  # <item-json>
  local h mark reopened_at pair_h pair_mark
  h=$(applied_press_hash "$1")
  if [ -n "$h" ]; then
    mark=$(applied_file "$h")
    (umask 077; mkdir -p "${mark%/*}" && : > "$mark") || true
  fi
  reopened_at=$(jq -r '.reopenedAt // ""' <<<"$1")
  if [ -n "$reopened_at" ]; then
    pair_h=$(press_hash "$1")
    if [ -n "$pair_h" ]; then
      pair_mark=$(applied_pair_file "$pair_h")
      (umask 077; mkdir -p "${pair_mark%/*}" && : > "$pair_mark") || true
    fi
  fi
}

press_already_applied() {  # <item-json>
  local h
  h=$(applied_press_hash "$1")
  [ -n "$h" ] && [ -f "$(applied_file "$h")" ]
}

press_reopen_pair_applied() {  # <item-json>
  local h
  h=$(press_hash "$1")
  [ -n "$h" ] && [ -f "$(applied_pair_file "$h")" ]
}

# Mark that this capture needs a model wake in an open or dispatcher home,
# unless this exact press and outcome state was already announced.
mark_needs_wake() {  # <item-json> <applied|not-applied>
  local h mark
  ! fm_parent_channel_session_closed "$FM_HOME" || return 0
  h=$(press_hash "$1")
  [ -n "$h" ] || { NEEDS_WAKE=1; return 0; }
  mark=$(announced_file "$h" "$2")
  [ ! -f "$mark" ] || return 0
  NEEDS_WAKE=1
  WAKE_ANNOUNCE_MARKS+=("$mark")
}

# Publish one check wake for this captured result, deduplicated under the
# wake-queue lock (the same check config/procevent-publish-once uses).
publish_capture_wake() {  # <source-id> <sequence> <result-file>
  local sid=$1 seq=$2 result=$3 adapter=quarterdeck adapter_file key payload
  adapter_file="${result%.result}.adapter"
  if [ -f "$adapter_file" ] && [ ! -L "$adapter_file" ]; then
    IFS= read -r adapter < "$adapter_file" 2>/dev/null || adapter=quarterdeck
    [ -n "$adapter" ] || adapter=quarterdeck
  fi
  key="procevent:$sid:$seq"
  payload="check: procevent $adapter $sid $seq"
  wake_lib
  fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || return 1
  if awk -F '\t' -v key="$key" -v payload="$payload" '
    $3 == "check" && $4 == key && $5 == payload { found=1 }
    END { exit !found }
  ' "$FM_WAKE_QUEUE" 2>/dev/null \
    || fm_wake_append_locked check "$key" "$payload"; then
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
    return 0
  fi
  fm_lock_release "$FM_WAKE_QUEUE_LOCK"
  return 1
}

# An answer that maps to nothing this home can record: say so on the item and
# leave the call held. Not retried, until the captain answers again.
refuse_answer() {  # <item-json>
  local key action reason
  key=$(jq -r '.key' <<<"$1")
  action=$(one_line "$(jq -r '.action' <<<"$1")" | cut -c1-40)
  case "$action" in
    ''|none) reason='the answer has no text' ;;
    *) reason="this home does not know the answer \"$action\"" ;;
  esac
  set_deferral "$key" deferred '' '' || true
  tell_main "$1" "The captain answered on Quarterdeck, but nothing was recorded and the question is still held: $reason. The captain's words: $(one_line "$(jq -r '.answer' <<<"$1")")"
  record_result "$key" "not applied: $reason; it stays held"
  mark_needs_wake "$1" not-applied
}

apply_answer() {  # <source-id> <sequence> <item-json> <result-file>
  local sid=$1 seq=$2 item=$3 result_file=$4 task occ key mode action answer origin outcome reason done_line press_label priority='' err='' refusal rc pending owed typed left_open
  task=$(jq -r '.task' <<<"$item")
  occ=$(jq -r '.occurrence' <<<"$item")
  key=$(jq -r '.key' <<<"$item")
  action=$(jq -r '.action' <<<"$item")
  if ! keyed_answer "$item"; then
    refuse_answer "$item"
    return 0
  fi
  answer=$KEYED_ANSWER
  mode=$KEYED_MODE
  typed=$(typed_words "$action" "$(jq -r '.answer' <<<"$item")")
  case "$action" in
    now) priority=0 ;;
    next) priority=1 ;;
  esac
  origin=$(home_env "$SCRIPT_DIR/fm-captain-hold.sh" binding "$sid" 2>/dev/null) || origin=''
  if [ -z "$origin" ]; then
    record_failure "$item" "this home's answer listener is not bound"
    mark_needs_wake "$item" not-applied
    return 0
  fi
  if [ "$action" = drop ]; then
    rc=0
    refusal=$(drop_refusal "$task") || rc=$?
    if [ "$rc" -ne 0 ]; then
      record_failure "$item" "this home's backlog could not be read"
      mark_needs_wake "$item" not-applied
      return 0
    fi
    if [ -n "$refusal" ]; then
      # A standing refusal: not retried, until the captain answers again.
      set_deferral "$key" deferred '' '' || true
      mark_result_item_declined "$result_file" "$key" "$RESPONSE_ID" "$refusal" || true
      tell_main "$item" "The captain pressed Drop on Quarterdeck, but it was not applied ($refusal) and the question stays held.${typed:+ The words typed with it: $typed}"
      record_result "$key" "not applied: $refusal; it stays held"
      mark_needs_wake "$item" not-applied
      return 0
    fi
  fi
  outcome=$(printf '%s\t%s\t\t%s\n' "$task" "$answer" "$mode" \
    | home_env "$SCRIPT_DIR/fm-captain-hold.sh" answers "$origin" \
        --source "the captured result $sid sequence $seq" 2>/dev/null | head -1)
  case "$outcome" in
    "closed: $task")
      set_deferral "$key" deferred '' '' || true
      # Only after the release is recorded, so a refused or skipped answer
      # never leaves a priority behind. A failed priority write does not skip
      # the queue-order placement.
      pending='' owed=''
      if [ -n "$priority" ]; then
        if ! err=$(home_env "$SCRIPT_DIR/fm-tasks-axi.sh" update "$task" --priority "$priority" 2>&1 >/dev/null); then
          pending="queue priority could not be set ($(refusal_reason "$err"))"
          owed="Its queue priority is not set. That home sets it with: fm-tasks-axi.sh update $task --priority $priority"
          if ! fm_parent_channel_session_closed "$FM_HOME"; then
            wake_lib
            fm_wake_append check "quarterdeck-priority:$task" \
              "check: quarterdeck-priority $task: the captain's release is recorded but its queue priority is not set; run fm-tasks-axi.sh update $task --priority $priority" \
              >/dev/null || die_after_notes "cannot queue the priority notice for $task"
          fi
        fi
        if ! err=$(fm_queue_order_promote "$FM_HOME" "$DATA" "$CONFIG" "$task" "$action" 2>&1 >/dev/null); then
          pending="${pending:+$pending and its }queue order could not be updated ($(refusal_reason "$err"))"
          owed="${owed:+$owed
}Its queue order is not set. That home places $task with: fm-settings.sh set queue-order"
          if ! fm_parent_channel_session_closed "$FM_HOME"; then
            wake_lib
            fm_wake_append check "quarterdeck-queue-order:$task" \
              "check: quarterdeck-queue-order $task: the captain's release is recorded but data/queue-order could not be updated; place $task in data/queue-order via fm-settings.sh set queue-order" \
              >/dev/null || die_after_notes "cannot queue the queue-order notice for $task"
          fi
        fi
      fi
      if [ -n "$pending" ]; then
        mark_press_applied "$item"
        tell_main "$item" "The captain answered on Quarterdeck, and the answer is recorded: $answer" "$owed"
        mark_needs_wake "$item" applied
        record_result "$key" "released, but its $pending; firstmate will set it"
        home_env "$SCRIPT_DIR/fm-quarterdeck.sh" settle "$task" "$occ" --reason "captain released on Quarterdeck (queue placement pending)" --by captain --decision "$answer" >/dev/null 2>&1 || true
        return 0
      fi
      mark_press_applied "$item"
      case "$action:$mode" in
        backlog:*) done_line='released to the backlog; it goes ahead when there is room' ;;
        now:*) done_line='released to start now; it is first in the queue' ;;
        next:*) done_line='released to go next; it is at the top of the queue' ;;
        drop:*) done_line='dropped; closed as will not do, with your words recorded' ;;
        already_done:*) done_line='closed as already done; your answer is recorded' ;;
        *:release) done_line='released; the held work can go ahead' ;;
        *) done_line='closed; your answer is recorded' ;;
      esac
      # Work a question sat on stays open when questions are in the Plan, so an
      # answer that ends it needs firstmate to do that.
      left_open=0
      if [ "$mode" != release ] && work_left_open "$task"; then
        left_open=1
        done_line='your answer is recorded; the work stays open until firstmate acts on it'
      fi
      if [ "$left_open" = 1 ] || answer_needs_work "$action" || [ -n "$typed" ]; then
        tell_main "$item" "The captain answered on Quarterdeck, and the answer is recorded: $answer"
        mark_needs_wake "$item" applied
      else
        case "$action" in
          backlog) press_label='Backlog' ;;
          drop) press_label='Drop' ;;
          already_done) press_label='Already done' ;;
          done) press_label='Done' ;;
          *) press_label=$action ;;
        esac
        journal_quiet_press "$task" "qd-$(press_hash "$item")" "Quarterdeck $press_label: $done_line"
      fi
      record_result "$key" "$done_line"
      home_env "$SCRIPT_DIR/fm-quarterdeck.sh" settle "$task" "$occ" --reason "$done_line" --by captain --decision "$answer" >/dev/null 2>&1 || true
      ;;
    *)
      reason=${outcome#*: }
      reason=${reason#"$task "}
      reason=${reason#(}
      reason=${reason%)}
      [ -n "$reason" ] || reason='the backlog did not record it'
      case "$reason" in
        'the answer exceeds '*)
          # A standing refusal: not retried, until the captain answers again.
          set_deferral "$key" deferred '' '' || true
          record_result "$key" "not applied: $reason; it stays held"
          ;;
        *) record_failure "$item" "$reason" ;;
      esac
      mark_needs_wake "$item" not-applied
      ;;
  esac
}

apply_someday() {  # <item-json>
  local item=$1 task occ key answer typed tmp err
  task=$(jq -r '.task' <<<"$item")
  occ=$(jq -r '.occurrence' <<<"$item")
  key=$(jq -r '.key' <<<"$item")
  answer=$(one_line "$(jq -r '.answer' <<<"$item")")
  typed=$(typed_words someday "$answer")
  tmp=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-quarterdeck-park.XXXXXX") || return 1
  {
    printf 'Captain answered this call on Quarterdeck: %s.\n' "$SOMEDAY_ANSWER"
    printf 'Task: %s\n' "$task"
    printf 'Occurrence: %s\n' "$occ"
    [ -z "$typed" ] || printf 'Captain note: %s\n' "$typed"
  } > "$tmp"
  if err=$(home_env "$SCRIPT_DIR/fm-captain-hold.sh" park "$task" --decision-file "$tmp" --source "Quarterdeck" 2>&1 >/dev/null); then
    set_deferral "$key" deferred '' '' || true
    mark_press_applied "$item"
    if [ -n "$typed" ]; then
      tell_main "$item" "The captain answered $SOMEDAY_ANSWER on Quarterdeck and the task is parked. The words typed with it: $typed"
      mark_needs_wake "$item" applied
    else
      journal_quiet_press "$task" "qd-$(press_hash "$item")" "Quarterdeck $SOMEDAY_ANSWER: parked; it stays in the backlog and is not asked again"
    fi
    record_result "$key" "parked; it stays in the backlog and is not asked again"
    home_env "$SCRIPT_DIR/fm-quarterdeck.sh" settle "$task" "$occ" --reason "parked by captain on Quarterdeck" --by captain --decision "${answer:-$SOMEDAY_ANSWER}" >/dev/null 2>&1 || true
  else
    record_failure "$item" "$(refusal_reason "$err")"
    mark_needs_wake "$item" not-applied
  fi
  rm -f -- "$tmp"
}

# The comment is on the task, so its card waits on this home: `owed` names the
# response an answer goes to, and the marked card is never published again.
# Only bin/fm-quarterdeck.sh `reply`, or the card's end, clears `owed`.
mark_card_owed() {  # <item-json>
  local file rc=0
  file=$(fm_quarterdeck_rec_path "$STATE" "$(jq -r '.key' <<<"$1")") || return 1
  rec_lock || return 1
  if [ -f "$file" ]; then
    fm_quarterdeck_rec_set "$file" captain_replied 1 \
      && fm_quarterdeck_rec_set "$file" owed_reported '' \
      && fm_quarterdeck_rec_set "$file" owed "${RESPONSE_ID:-unnamed}" || rc=1
  fi
  fm_quarterdeck_unlock "$STATE"
  return "$rc"
}

# Words that choose nothing: recorded on the task, which stays held with its
# date, and on the card, which stays up and waits on this home. The press is
# marked applied last, so a cut-off run finishes on its retry, and a repeat that
# arrives after the team answered never marks the card owed again.
apply_comment() {  # <item-json>
  local item=$1 task key tmp kept err='' rc=0
  task=$(jq -r '.task' <<<"$item")
  key=$(jq -r '.key' <<<"$item")
  if ! press_already_applied "$item"; then
    tmp=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-quarterdeck-comment.XXXXXX") || return 1
    jq -r '.answer' <<<"$item" > "$tmp"
    err=$(home_env "$SCRIPT_DIR/fm-captain-hold.sh" comment "$task" --words-file "$tmp" \
      --source Quarterdeck --comment-id "$RESPONSE_ID" 2>&1 >/dev/null) || rc=$?
    rm -f -- "$tmp"
    kept=$(jq -r '.keptOpen // false' <<<"$item")
    # A result on a card the page kept open would read as the team's answer, so
    # that card gets none here, also when the words must be retried.
    if [ "$rc" -ne 0 ]; then
      if [ "$kept" = true ]; then
        set_deferral "$key" deferred "$(jq -r '.answeredAt' <<<"$item")" "$(date +%s)" || true
        printf 'fm-procevent-quarterdeck: the comment on %s is not on the task yet; will retry: %s\n' \
          "$task" "$(refusal_reason "$err")" >&2
      else
        record_failure "$item" "$(refusal_reason "$err")"
      fi
      mark_needs_wake "$item" not-applied
      return 0
    fi
    [ "$kept" = true ] || record_result "$key" 'the team has your answer'
    if mark_card_owed "$item"; then
      mark_press_applied "$item"
    else
      rc=1
      set_deferral "$key" deferred "$(jq -r '.answeredAt' <<<"$item")" "$(date +%s)" || true
      printf 'fm-procevent-quarterdeck: the card for %s is not marked as owed an answer yet; will retry\n' "$task" >&2
    fi
  fi
  tell_main "$item" "The captain wrote on a card on Quarterdeck. It is not an answer: the words are recorded and the task stays held. $COMMENT_NEXT The captain's words: $(one_line "$(jq -r '.answer' <<<"$item")")"
  mark_needs_wake "$item" applied
  [ "$rc" -ne 0 ] || set_deferral "$key" deferred '' '' || true
}

# A comment on an open card whose local record is gone: publishing the call
# again writes the record back for the same key and updates that card in place.
# 0 when the card has its record again, so the comment is handled like any other.
restore_commented_card() {  # <item-json>
  local file
  [ "$(jq -r '.keptOpen // false' <<<"$1")" = true ] || return 1
  case "$(jq -r '.action // ""' <<<"$1")" in ''|none) ;; *) return 1 ;; esac
  home_env "$SCRIPT_DIR/fm-quarterdeck.sh" publish "$(jq -r '.task' <<<"$1")" >/dev/null 2>&1 || return 1
  file=$(fm_quarterdeck_rec_path "$STATE" "$(jq -r '.key' <<<"$1")") && [ -f "$file" ]
}

apply_recheck() {  # <item-json>
  local item=$1 task key
  task=$(jq -r '.task' <<<"$item")
  key=$(jq -r '.key' <<<"$item")
  if [ ! -f "$STATE/reconcile-requests/$task.request" ]; then
    record_failure "$item" "the re-check request could not be filed"
    mark_needs_wake "$item" not-applied
    return 0
  fi
  set_deferral "$key" deferred '' '' || true
  mark_press_applied "$item"
  tell_main "$item" "The captain asked on Quarterdeck whether this is still open; the re-check request is on file. The captain's words: $(one_line "$(jq -r '.answer' <<<"$item")")"
  mark_needs_wake "$item" applied
  record_result "$key" "re-checking whether this is still open"
}

apply_snooze() {  # <item-json>
  local item=$1 task key until err file
  task=$(jq -r '.task' <<<"$item")
  key=$(jq -r '.key' <<<"$item")
  until=$(jq -r '.snoozedUntil' <<<"$item")
  case "$until" in
    [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]) ;;
    *) record_failure "$item" "Quarterdeck sent no readable date"; mark_needs_wake "$item" not-applied; return 0 ;;
  esac
  if err=$(home_env "$SCRIPT_DIR/fm-captain-hold.sh" defer "$task" --until "$until" 2>&1 >/dev/null); then
    file=$(fm_quarterdeck_rec_path "$STATE" "$key")
    if rec_lock; then
      if [ -f "$file" ]; then
        fm_quarterdeck_rec_set "$file" snoozed "$until"
        fm_quarterdeck_rec_set "$file" snooze_deferred ''
      fi
      fm_quarterdeck_unlock "$STATE"
    fi
    mark_press_applied "$item"
    journal_quiet_press "$task" "qd-$(press_hash "$item")" "Quarterdeck Snooze: re-held until $until"
    record_result "$key" "re-held until $until"
  else
    record_failure "$item" "$(refusal_reason "$err")"
    mark_needs_wake "$item" not-applied
  fi
}

notice_converted_file() { printf '%s/quarterdeck/notice-converted/%s\n' "$STATE" "$1"; }

notice_author_for_key() {  # <key>
  local key=$1 author='' home_id=''
  if [ -f "$STATE/fleet-ledger.jsonl" ]; then
    author=$(grep -aF '"event":"fyi.posted"' "$STATE/fleet-ledger.jsonl" 2>/dev/null \
      | LC_ALL=C tr -d '\000' \
      | jq -Rr --arg key "$key" 'fromjson? | select(type == "object" and .key == $key) | .author // empty' 2>/dev/null | tail -n 1)
  fi
  if [ -z "$author" ]; then
    home_id=$(fm_quarterdeck_home_id "$FM_HOME" "$CONFIG" 2>/dev/null) || home_id=unknown
    author=$home_id
  fi
  printf '%s\n' "$author"
}

notice_missed_already() {  # <key>
  [ -f "$STATE/fleet-ledger.jsonl" ] \
    && grep -aF '"event":"notice.missed"' "$STATE/fleet-ledger.jsonl" 2>/dev/null \
      | LC_ALL=C tr -d '\000' \
      | jq -Rne --arg key "$1" '[inputs | fromjson? | select(type == "object" and .key == $key)] | length > 0' >/dev/null 2>&1
}

# Whether the question a notice became is on the page, or was there and has been
# settled since. Otherwise prints why not.
notice_question_shown() {  # <task-id>
  local rc=0 error
  home_env "$SCRIPT_DIR/fm-captain-hold.sh" open "$1" >/dev/null 2>&1 || rc=$?
  case "$rc" in
    0)
      error=$(home_env "$SCRIPT_DIR/fm-quarterdeck.sh" publish "$1" 2>&1 >/dev/null) && return 0
      printf 'question %s is held, but the page did not take it: %s\n' "$1" "$(one_line "$error")" ;;
    1)
      ! home_env "$SCRIPT_DIR/fm-tasks-axi.sh" show "$1" --full 2>/dev/null \
        | grep -q 'Resolution recorded by fm-captain-hold' || return 0
      printf 'nobody has asked its question yet; hold it as captain question %s\n' "$1" ;;
    *) printf 'the backlog could not be read for question %s\n' "$1" ;;
  esac
  return 1
}

# Keep a notice open whose question is not on the page, and tell the live
# firstmate why when a reason is given.
notice_unasked() {  # <key> <notice> [<reason>]
  notice_retry_write "$(notice_retry_file "$2")" "$(date +%s)" "${RESPONSE_ID:-none}" unasked || true
  [ -z "${3:-}" ] || (
    wake_lib
    # shellcheck source=bin/fm-dispatcher-lib.sh
    . "$SCRIPT_DIR/fm-dispatcher-lib.sh"
    fm_dispatch_live_hand "$STATE" "Notice $1 needs an answer and is still open: $3. It is checked again on its own, and closes once the question is on the page."
  ) || printf 'fm-procevent-quarterdeck: the live firstmate could not be told about %s\n' "$1" >&2
  printf 'fm-procevent-quarterdeck: the question for %s is not on the page yet; will retry\n' "$1" >&2
}

# Handle the structured action="needs-answer" button on a notice: log one
# notice.missed event, run a no-fyi decision to hold a real question with
# options, then ack and resolve the old notice so only one card remains.
# The conversion record holds the state and, once a decision asked it, the
# question's id. A decision that ended unasked leaves no id: the live firstmate
# was handed the question under the decision's own id for it.
apply_notice_needs_answer() {  # <item-json>
  local item=$1 key notice title body conv_file state='' author ev_id ev_dir outbox_file tries
  local question why='' just_handed=0
  key=$(jq -r '.key' <<<"$item")
  notice=$(jq -r '.notice' <<<"$item")
  title=$(jq -r '.title // ""' <<<"$item")
  body=$(jq -r '.body // ""' <<<"$item")
  conv_file=$(notice_converted_file "$notice")
  [ ! -f "$conv_file" ] || state=$(head -n 1 "$conv_file" 2>/dev/null || true)

  # Repeated delivery after conversion: never log a second miss or create a second question.
  if [ "$state" = "done" ]; then
    page_ack "$key" || true
    page_resolve "$key" "converted to a held question" quarterdeck || true
    rm -f -- "$(notice_retry_file "$notice")"
    return 0
  fi

  # 1. Record notice.missed once (idempotent via marker and ledger check).
  if [ -z "$state" ]; then
    author=$(notice_author_for_key "$key")
    if [ -e "$CONFIG/fleet-ledger" ] && ! notice_missed_already "$key"; then
      home_env "$SCRIPT_DIR/fm-fleet-ledger.sh" notice_missed "$key" "${title:-$key}" "$author" >/dev/null 2>&1 || true
    fi
    (umask 077; mkdir -p "${conv_file%/*}") && printf 'missed\n' > "$conv_file" || true
    state=missed
  fi

  # 2. Run a no-fyi decision on this notice and hold the resulting question.
  ev_id="needs-answer-$notice"
  ev_dir="$STATE/dispatch/events/$ev_id"
  outbox_file="$STATE/dispatch/outbox/$ev_id.json"
  if [ "$state" != held ]; then
    if [ "$state" != asked ] && [ ! -d "$ev_dir" ] && [ ! -f "$outbox_file" ]; then
      mkdir -p "$ev_dir" "$STATE/dispatch/outbox" || {
        printf 'fm-procevent-quarterdeck: cannot create conversion event for %s\n' "$key" >&2
        return 1
      }
      printf -- '-\n' > "$ev_dir/task"
      printf 'model\n' > "$ev_dir/class"
      printf '1\n' > "$ev_dir/no-fyi"
      printf 'needs-answer\n' > "$ev_dir/rule"
      printf 'notice %s\n' "$notice" > "$ev_dir/group"
      : > "$ev_dir/rows"
      : > "$ev_dir/follow-ups"
      printf '%s\t0\tcheck\tneeds-answer:%s\tcheck: notice %s marked needs-answer: %s\n' \
        "$(date +%s)" "$notice" "$key" "$title" > "$ev_dir/queue"
      printf 'Notice key: %s\nTitle: %s\n\n%s\n' "$key" "$title" "$body" > "$ev_dir/notice-body"
    fi
    tries=0
    [ ! -d "$ev_dir" ] || just_handed=1
    while [ -d "$ev_dir" ] && [ "$tries" -lt 3 ]; do
      rm -f "$ev_dir/not-before"
      home_env "$SCRIPT_DIR/fm-decision.sh" run "$ev_id" >/dev/null 2>&1 || true
      tries=$((tries + 1))
    done
    if [ -d "$ev_dir" ]; then
      printf 'fm-procevent-quarterdeck: conversion decision for %s is not finished yet; will retry\n' "$key" >&2
      return 1
    fi
    # A decided event is never run again, even if another flush holds its question.
    [ "$(head -n 1 "$conv_file" 2>/dev/null)" = asked ] || printf 'asked\n' > "$conv_file" || true
    if [ -f "$outbox_file" ]; then
      why=$(home_env "$SCRIPT_DIR/fm-decision.sh" flush 2>&1 >/dev/null \
        | sed -n "s/^fm-decision: question $ev_id was not held: //p" | head -n 1) || true
      if [ -f "$outbox_file" ]; then
        notice_unasked "$key" "$notice" "${why:+its question could not be held: $why}"
        return 1
      fi
    fi
    question=$(sed -n 2p "$conv_file" 2>/dev/null)
    [ -z "$question" ] || just_handed=0
    if ! why=$(notice_question_shown "${question:-ask-$ev_id}"); then
      [ "$just_handed" = 0 ] || why=''
      notice_unasked "$key" "$notice" "$why"
      return 1
    fi
    printf 'held\n' > "$conv_file" || true
  fi

  # 3. Resolve the old notice only after the new question is on the page.
  if page_ack "$key"; then
    if page_resolve "$key" "converted to a held question" quarterdeck; then
      printf 'done\n' > "$conv_file" || true
      rm -f -- "$(notice_retry_file "$notice")"
      return 0
    fi
    notice_retry_write "$(notice_retry_file "$notice")" "$(date +%s)" "${RESPONSE_ID:-none}" converted || true
  fi
  printf 'fm-procevent-quarterdeck: converted %s but could not close the old notice; will retry\n' "$key" >&2
  return 1
}

# Hand what the captain did on a notice to firstmate, then close the notice.
apply_notice() {  # <item-json>
  local item=$1 key notice action typed response text line file told_file told='' needs_nobody='' notice_state='now closed on the page'
  key=$(jq -r '.key' <<<"$item")
  notice=$(jq -r '.notice' <<<"$item")
  action=$(jq -r '.action // ""' <<<"$item")
  typed=$(typed_words "$action" "$(jq -r '.answer' <<<"$item")")
  file=$(notice_retry_file "$notice")
  case "$(jq -r '.trigger + ":" + .action' <<<"$item")" in
    snooze:*)
      line="set aside until $(jq -r '.snoozedUntil' <<<"$item"); firstmate has been told to look at it again then"
      text=$(jq -r '"The captain set this notice aside on Quarterdeck until \(.snoozedUntil). Do nothing about it before then. Look at it again on that date, and post it again only if it is still true."' <<<"$item") ;;
    *:recheck)
      line="passed to firstmate to check whether this is still true"
      text=$(jq -r '"The captain asked on Quarterdeck for this notice to be checked again. Find out whether it is still true, act on what you find, and tell the captain.\n\nThe captain'"'"'s words: \(.answer)"' <<<"$item") ;;
    *:already_done)
      line="closed as already done"
      [ -n "$typed" ] || needs_nobody=1
      text=$(jq -r '"The captain marked this notice as already done on Quarterdeck, so the notice itself asks for nothing. The captain also typed the words below: read them and do what they ask.\n\nThe captain'"'"'s words: \(.answer)"' <<<"$item") ;;
    *:needs-answer)
      notice_state='still being converted to a held question on the page'
      text=$(jq -r '"The captain pressed This needs my answer on this notice on Quarterdeck. The listener is turning this notice into a held question itself, so do not hold a second question for it. The captain also typed the words below: read them and act on what they ask.\n\nThe captain'"'"'s words: \(.answer)"' <<<"$item") ;;
    *)
      line="passed to firstmate to act on"
      text=$(jq -r '"The captain replied on Quarterdeck to this notice. The reply is an instruction: act on it.\n\nThe captain'"'"'s words: \(if .answer == "" then .action else .answer end)"' <<<"$item") ;;
  esac
  text=$(jq -r --arg text "$text" --arg state "$notice_state" '$text + "\n\nThe notice, \($state) (\(.key)): \(.title)\n\(.body)"' <<<"$item")
  # Once handed over, a retry only closes the notice: this home may have been
  # closed or opened since, and the note would go to the other session as well.
  response=${RESPONSE_ID:-none}
  if [ "$action" = needs-answer ]; then
    told_file=$(notice_told_file "$notice")
    if [ -z "$typed" ] || [ "$(cat "$told_file" 2>/dev/null || true)" = "$response" ]; then
      told=told
    elif inbox_note "notice.$RESPONSE_ID.$notice" "$text"; then
      told=told
      (umask 077; mkdir -p "${told_file%/*}" && printf '%s\n' "$response" > "$told_file") || true
    fi
    if [ -n "$told" ]; then
      if apply_notice_needs_answer "$item"; then
        rm -f -- "$told_file"
        return 0
      fi
    else
      notice_retry_write "$file" "$(date +%s)" "$response" ''
    fi
    mark_needs_wake "$item" not-applied
    return 1
  fi
  [ "$(sed -n 2,3p "$file" 2>/dev/null)" != "$response"$'\n'told ] || told=told
  if [ -z "$told" ] && { [ -n "$needs_nobody" ] || inbox_note "notice.$RESPONSE_ID.$notice" "$text"; }; then
    told=told
    notice_retry_write "$file" 0 "$response" "$told" || true
  fi
  if [ -n "$told" ] && page_ack "$key"; then
    record_result "$key" "$line"
    if page_resolve "$key" "$line" captain; then
      [ -z "$needs_nobody" ] || journal_quiet_press "-" "qd-$(press_hash "$item")" "Quarterdeck notice $notice Already done: $line"
      rm -f -- "$file"
      return 0
    fi
  fi
  notice_retry_write "$file" "$(date +%s)" "$response" "$told"
  if [ -n "$needs_nobody" ] || [ -z "$told" ]; then
    mark_needs_wake "$item" not-applied
  fi
  printf 'fm-procevent-quarterdeck: the reply on %s was not handed over, acknowledged, and closed; it will be retried\n' "$key" >&2
}

# Extract the original question text (before the generated "\n\nContext\n"
# block) from a Quarterdeck card body, falling back to the title when absent.
reopen_question_fallback() {  # <key> <title>
  local key=$1 title=$2 cli shown body question=''
  if cli=$(fm_quarterdeck_cli "$CONFIG") && shown=$(fm_run_timed 20 "$cli" show "$key" --full --json 2>/dev/null); then
    body=$(jq -r '.item.body // ""' <<<"$shown" 2>/dev/null || true)
    if [ -n "$body" ]; then
      question=$(jq -rn --arg b "$body" '
        $b | split("\n\nContext\n") | (if length > 1 then .[:-1] else . end) | join("\n\nContext\n") | sub("^\\s+"; "") | sub("\\s+$"; "")
      ' 2>/dev/null || true)
    fi
  fi
  if [ -n "$question" ]; then
    printf '%s' "$question"
  else
    printf '%s' "$title"
  fi
}

mark_result_item_declined() {  # <result-file> <key> <response-id> <reason>
  local file=$1 key=$2 rid=$3 reason=$4 tmp
  [ -f "$file" ] && [ -w "$file" ] || return 1
  tmp=$(umask 077; mktemp "${file}.XXXXXX") || return 1
  if jq -c --arg k "$key" --arg r "$rid" --arg why "$reason" '
    .items = ((.items // []) | map(
      if .key == $k and ((.responseId // "") == $r or $r == "") then
        .declined = true | .declinedReason = $why
      else . end))
  ' "$file" > "$tmp" && mv -f -- "$tmp" "$file"; then
    return 0
  fi
  rm -f -- "$tmp"
  return 1
}

# An item reduced to its later Overrule alone.
REOPEN_ONLY_JQ='def reopen_only:
  .trigger = "reopen"
  | .orphan = false
  | .action = ""
  | .answer = (.reopenedText // "")
  | .answeredAt = (.reopenedAt // "")
  | .snoozedUntil = ""
  | .responseId = (.reopenedAt // "")
  | .reopenedAt = ""
  | .reopenedText = "";'

# Rewrite an orphan item whose underlying press was already applied so the
# capture read shows only the later Overrule and its words.
mark_result_item_reopen_only() {  # <result-file> <key> <response-id>
  local file=$1 key=$2 rid=$3 tmp
  [ -f "$file" ] && [ -w "$file" ] || return 1
  tmp=$(umask 077; mktemp "${file}.XXXXXX") || return 1
  if jq -c --arg k "$key" --arg r "$rid" "$REOPEN_ONLY_JQ"'
    .items = ((.items // []) | map(
      if .key == $k and ((.responseId // "") == $r or $r == "") then
        reopen_only
      else . end))
  ' "$file" > "$tmp" && mv -f -- "$tmp" "$file"; then
    return 0
  fi
  rm -f -- "$tmp"
  return 1
}

# Close a declined Overrule or orphan card back down with one plain sentence,
# claiming words reached the owner only when they actually did.
decline_reopen_card() {  # <item-json> <result-file> <words> <why> [reopened-at-to-ack]
  local item=$1 result_file=$2 reopen_words=$3 why=$4 extra_ack=${5:-} key told=0 close_line actor saved_rid
  key=$(jq -r '.key' <<<"$item")
  page_ack "$key" || true
  if [ -n "$extra_ack" ] && [ "$extra_ack" != "$RESPONSE_ID" ]; then
    saved_rid=$RESPONSE_ID
    RESPONSE_ID=$extra_ack
    page_ack "$key" || true
    RESPONSE_ID=$saved_rid
  fi
  if fm_parent_channel_session_closed "$FM_HOME"; then
    if tell_main_now "$item" "The captain overruled closed card $key on Quarterdeck, but it was not reopened ($why). Review the captain's words: $(one_line "$reopen_words")"; then
      told=1
    else
      MAIN_UNTOLD=1
    fi
  elif mark_result_item_declined "$result_file" "$key" "$RESPONSE_ID" "$why"; then
    told=1
  fi
  mark_needs_wake "$item" not-applied
  if [ "$told" -eq 1 ]; then
    close_line="Not reopened: $why; your words were sent to the owner."
  else
    close_line="Not reopened: $why."
  fi
  record_result "$key" "$close_line"
  actor=$(fm_quarterdeck_actor "$FM_HOME")
  page_resolve "$key" "$close_line" "$actor" "$close_line" || true
}

apply_reopen() {  # <item-json> <result-file> [words-override] [source-override] [reopened-at-to-ack] [close-as-answered] [latest-answer]
  local item=$1 result_file=$2 words_override=${3:-} source_override=${4:-Quarterdeck overrule} extra_ack=${5:-} close_answered=${6:-0} latest_answer=${7:-}
  local task key title reopen_words tmp out='' err rc=0 stamp hold_set='' overrule_id fallback_reason='' saved_rid
  local -a args=()
  task=$(jq -r '.task' <<<"$item")
  key=$(jq -r '.key' <<<"$item")
  title=$(jq -r '.title // ""' <<<"$item")
  if [ -n "$words_override" ]; then
    reopen_words=$words_override
  else
    reopen_words=$(jq -r '.answer // ""' <<<"$item")
  fi
  overrule_id=$(jq -r '[.responseId, .answeredAt] | map(select(. != null and . != "")) | .[0] // ""' <<<"$item")
  [ -n "$(printf '%s' "$reopen_words" | tr -d '[:space:]')" ] \
    || reopen_words='The captain asked to reopen this question.'
  if fm_quarterdeck_parse_key "$key"; then
    stamp=$FM_QUARTERDECK_KEY_STAMP
    if [ "${#stamp}" -eq 14 ]; then
      hold_set="${stamp:0:4}-${stamp:4:2}-${stamp:6:2}T${stamp:8:2}:${stamp:10:2}:${stamp:12:2}Z"
    fi
  fi
  fallback_reason=$(reopen_question_fallback "$key" "$title")
  tmp=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-quarterdeck-reopen.XXXXXX") || return 1
  printf '%s\n' "$reopen_words" > "$tmp"
  args=(reopen "$task" --words-file "$tmp" --source "$source_override" --quarterdeck-key "$key")
  [ -z "$hold_set" ] || args+=(--hold-set "$hold_set")
  [ -z "$overrule_id" ] || args+=(--overrule-id "$overrule_id")
  [ -z "$fallback_reason" ] || args+=(--reason "$fallback_reason")
  err=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-quarterdeck-reopen-err.XXXXXX") || { rm -f -- "$tmp"; return 1; }
  out=$(home_env "$SCRIPT_DIR/fm-captain-hold.sh" "${args[@]}" 2>"$err") || rc=$?
  rm -f -- "$tmp"
  if [ "$rc" -eq 0 ]; then
    rm -f -- "$err"
    page_ack "$key" || true
    if [ -n "$extra_ack" ] && [ "$extra_ack" != "$RESPONSE_ID" ]; then
      saved_rid=$RESPONSE_ID
      RESPONSE_ID=$extra_ack
      page_ack "$key" || true
      RESPONSE_ID=$saved_rid
    fi
    # A replay of an already-applied Overrule leaves the card's result and main
    # home untouched.
    case "$out" in
      "replayed: "*) return 0 ;;
    esac
    mark_press_applied "$item"
    if [ "$close_answered" = 1 ]; then
      tell_main "$item" "The captain responded on Quarterdeck (latest answer first): $(one_line "$reopen_words")"
      mark_needs_wake "$item" applied
      record_result "$key" "received your response; owner woken to act on it"
      page_resolve "$key" "captain answered on Quarterdeck" captain "${latest_answer:-$(one_line "$reopen_words")}" || true
    else
      tell_main "$item" "The captain overruled a supervisor close on Quarterdeck and reopened this question. Act on the captain's words; ask again only when they do not settle it. The captain's words: $(one_line "$reopen_words")"
      mark_needs_wake "$item" applied
      record_result "$key" "reopened with your words; owner woken to act on them"
    fi
    return 0
  fi
  local err_text
  err_text=$(cat "$err" 2>/dev/null || true)
  rm -f -- "$err"
  if [ "$rc" -eq 124 ]; then
    return 1
  fi
  decline_reopen_card "$item" "$result_file" "$reopen_words" "$(refusal_reason "$err_text")" "$extra_ack"
}

# Handle an unacknowledged answer, re-check, or snooze on a card of this home
# whose local record file is gone (including answered + unacknowledged reopen).
apply_orphan_response() {  # <item-json> <result-file>
  local item=$1 result_file=$2 task key trigger action answer until reopened_at reopened_text
  local latest_words combined_words task_open=0 close_answered=0 extra_ack='' show='' actor
  local saved_rid reopen_item rc=0
  task=$(jq -r '.task' <<<"$item")
  key=$(jq -r '.key' <<<"$item")
  trigger=$(jq -r '.trigger' <<<"$item")
  action=$(jq -r '.action // ""' <<<"$item")
  reopened_at=$(jq -r '.reopenedAt // ""' <<<"$item")
  reopened_text=$(jq -r '.reopenedText // ""' <<<"$item")
  if [ -z "$reopened_at" ] && press_already_applied "$item"; then
    page_ack "$key" || true
    if [ "$trigger" = answer ] && [ "$action" != recheck ]; then
      page_resolve "$key" "already applied" captain || true
    fi
    return 0
  fi
  if [ -n "$reopened_at" ] && press_reopen_pair_applied "$item"; then
    page_ack "$key" || true
    if [ "$reopened_at" != "$RESPONSE_ID" ]; then
      saved_rid=$RESPONSE_ID
      RESPONSE_ID=$reopened_at
      page_ack "$key" || true
      RESPONSE_ID=$saved_rid
    fi
    if [ "$trigger" = answer ] && [ "$action" != recheck ]; then
      page_resolve "$key" "already applied" captain || true
    fi
    return 0
  fi
  if [ -n "$reopened_at" ] && press_already_applied "$item"; then
    # The underlying press was already applied; ack its lost receipt and
    # handle the later Overrule on its own instead of replaying the old press.
    page_ack "$key" || true
    mark_result_item_reopen_only "$result_file" "$key" "$RESPONSE_ID" || true
    reopen_item=$(jq -c "$REOPEN_ONLY_JQ"' reopen_only' <<<"$item")
    saved_rid=$RESPONSE_ID
    RESPONSE_ID=$reopened_at
    apply_reopen "$reopen_item" "$result_file" "$reopened_text" "Quarterdeck overrule" "" 0 || rc=$?
    RESPONSE_ID=$saved_rid
    return "$rc"
  fi
  answer=$(jq -r '.answer // ""' <<<"$item")
  until=$(jq -r '.snoozedUntil // ""' <<<"$item")
  if [ "$trigger" = snooze ]; then
    latest_words="Snoozed until ${until:-later}"
  elif [ "$action" = recheck ]; then
    latest_words=${answer:-Check if still open}
  else
    latest_words=${answer:-$action}
    [ -n "$latest_words" ] || latest_words='Captain responded on Quarterdeck'
    close_answered=1
  fi
  if [ -n "$reopened_at" ]; then
    combined_words=$(printf '%s\n\nEarlier overrule: %s' "$latest_words" "${reopened_text:-The captain asked to reopen this question.}")
    [ "$close_answered" = 1 ] || extra_ack=$reopened_at
  else
    combined_words=$latest_words
  fi
  if show=$(home_env "$SCRIPT_DIR/fm-tasks-axi.sh" show "$task" --full 2>/dev/null); then
    if ! printf '%s\n' "$show" | grep -q '^ *state: done$'; then
      task_open=1
    fi
  fi
  if [ "$task_open" -eq 1 ] || [ -n "$reopened_at" ]; then
    apply_reopen "$item" "$result_file" "$combined_words" "Quarterdeck response" "$extra_ack" "$close_answered" "$latest_words" || return $?
    if [ "$trigger" = snooze ]; then
      case "$until" in
        [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9])
          home_env "$SCRIPT_DIR/fm-captain-hold.sh" defer "$task" --until "$until" >/dev/null 2>&1 || true ;;
      esac
    fi
    return 0
  fi
  # Plain response on a card with no local record whose task is already closed:
  # hand words to the owner, ack exact response, record result, and close card.
  page_ack "$key" || true
  tell_main "$item" "The captain responded on Quarterdeck to card $key (no local card record; task is already closed). Review his words: $(one_line "$combined_words")"
  mark_needs_wake "$item" applied
  record_result "$key" "received your response; sent to the owner"
  if [ "$close_answered" = 1 ]; then
    page_resolve "$key" "captain answered on Quarterdeck; sent to owner" captain "$latest_words" || true
  else
    actor=$(fm_quarterdeck_actor "$FM_HOME")
    page_resolve "$key" "received your response; sent to the owner" "$actor" "Sent captain's response on closed task to the owner." || true
  fi
}

cmd_autohandle() {
  local sid=${1:-} seq=${2:-} result=${3:-} item trigger action key orphan rc mark
  [ "$#" -eq 3 ] || usage
  [ -f "$result" ] || die "no such result: $result"
  MAIN_NOTES=''
  MAIN_UNTOLD=''
  NEEDS_WAKE=0
  WAKE_ANNOUNCE_MARKS=()
  while IFS= read -r item; do
    trigger=$(jq -r '.trigger' <<<"$item")
    action=$(jq -r '.action' <<<"$item")
    key=$(jq -r '.key' <<<"$item")
    orphan=$(jq -r '.orphan // false' <<<"$item")
    RESPONSE_ID=$(jq -r '.responseId // ""' <<<"$item")
    if fm_quarterdeck_parse_notice "$key"; then
      apply_notice "$item"
      continue
    fi
    fm_quarterdeck_slug_valid "$(jq -r '.task' <<<"$item")" || continue
    if [ "$trigger" = reopen ]; then
      apply_reopen "$item" "$result" || die_after_notes "the reopen on $key could not be applied; will retry"
      continue
    fi
    if [ "$orphan" = true ] && restore_commented_card "$item"; then
      orphan=false
      item=$(jq -c '.orphan = false | .comment = true' <<<"$item")
    fi
    if [ "$orphan" = true ]; then
      apply_orphan_response "$item" "$result" || die_after_notes "the response on $key could not be applied; will retry"
      continue
    fi
    mark_received "$item"
    # A comment already recorded is finished before the check that would call
    # its key replaced once the team has asked a new question.
    if [ "$(jq -r '.comment // false' <<<"$item")" = true ] && press_already_applied "$item"; then
      apply_comment "$item"
      continue
    fi
    rc=0
    superseded "$key" || rc=$?
    if [ "$rc" -eq 2 ]; then
      record_failure "$item" "this home's backlog could not be read"
      mark_needs_wake "$item" not-applied
      continue
    fi
    if [ "$rc" -eq 0 ]; then
      # Sync retires the old item; until then it must not be reported again.
      if [ "$trigger" = snooze ]; then
        set_deferral "$key" snooze_deferred "$(jq -r '.snoozedUntil' <<<"$item")" "$(date +%s)" || true
      else
        set_deferral "$key" deferred '' '' || true
      fi
      record_result "$key" "not applied: a newer question replaced this one"
      mark_needs_wake "$item" not-applied
      continue
    fi
    case "$trigger:$action" in
      snooze:*) apply_snooze "$item" ;;
      answer:someday) apply_someday "$item" ;;
      answer:recheck) apply_recheck "$item" ;;
      answer:*) if [ "$(jq -r '.comment // false' <<<"$item")" = true ]; then
          apply_comment "$item"
        else
          apply_answer "$sid" "$seq" "$item" "$result"
        fi ;;
    esac
  done < <(result_items "$result")
  send_main_notes || MAIN_UNTOLD=1
  [ -z "$MAIN_UNTOLD" ] || die "the answer is recorded, but the main home could not be told; this capture stays unacknowledged"
  if [ "$NEEDS_WAKE" -eq 1 ] && ! fm_parent_channel_session_closed "$FM_HOME"; then
    publish_capture_wake "$sid" "$seq" "$result" || die "cannot queue the Quarterdeck wake for $sid $seq"
    for mark in "${WAKE_ANNOUNCE_MARKS[@]+"${WAKE_ANNOUNCE_MARKS[@]}"}"; do
      (umask 077; mkdir -p "${mark%/*}" && : > "$mark") || true
    done
  fi
  home_env "$SCRIPT_DIR/fm-procevent.sh" handled "$sid" "$seq" >/dev/null
}

cmd_retire() {
  local home_id sid
  home_id=$(fm_quarterdeck_home_id "$FM_HOME" "$CONFIG") || die "cannot determine this home's id"
  sid=$(fm_quarterdeck_source_id "$home_id")
  home_env "$SCRIPT_DIR/fm-procevent.sh" retire "$sid"
}

case "${1:-}" in
  poll) shift; cmd_poll "$@" ;;
  answers) shift; cmd_answers "$@" ;;
  reconciles) shift; cmd_reconciles "$@" ;;
  read) shift; cmd_read "$@" ;;
  terminal) jq -e '.off == true' "${2:-}" >/dev/null 2>&1; exit $? ;;
  silent) shift; cmd_silent "$@" ;;
  relisten) exit 0 ;;
  self-announcing) exit 0 ;;
  autohandle) shift; cmd_autohandle "$@" ;;
  retire) shift; cmd_retire ;;
  *) usage ;;
esac
