#!/usr/bin/env bash
# Behavior tests for how a dispatched event survives trouble: retries, an engine
# outage, the crash points between decision, journal and acknowledgement,
# duplicates, and the service's own refusals.
set -u

# shellcheck source=tests/dispatcher-helpers.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/dispatcher-helpers.sh"

# --- retries ------------------------------------------------------------------
new_home retry
echo silent > "$FM_HOME/stub-mode"
say_status alpha 'done [at=1]: built it'
dispatcher once
is "$(engine_calls) $(queued) $(journal_count)" '1 1 0' "a conversation with no decision acknowledges nothing"
echo decide > "$FM_HOME/stub-mode"
dispatcher once
is "$(engine_calls) $(queued) $(journal_count)" '2 0 1' "it is started once more"
assert_contains "$(cat "$FM_HOME/engine/2")" 'may already have acted' "the second one is told about the first"
pass "a conversation that ends without a decision is retried once"

new_home gaveup
echo silent > "$FM_HOME/stub-mode"
say_status alpha 'done [at=1]: built it'
dispatcher once
dispatcher once
dispatcher once
is "$(engine_calls) $(queued)" '2 0' "no third conversation"
is "$(journal | jq -r .verdict)" routine "the journal says nothing is asked of the captain"
assert_contains "$(journal | jq -r .hand_to_live)" 'done [at=1]: built it' "the hand-over names the last line"
assert_contains "$(cat "$S"/dispatch/live.inbox/*.msg)" 'About alpha: Two tries got no decision' "the live firstmate is handed the item"
[ ! -e "$FM_HOME/page.log" ] || fail "a card was raised: $(cat "$FM_HOME/page.log")"
assert_not_contains "$(cat "$FM_HOME/data/backlog.md")" 'alpha' "no question is held"
pass "a second failure goes to the live firstmate, never to the captain as a card"

# --- stopped on purpose --------------------------------------------------------
stop_record() {  # <task> <epoch> <outcome>: what `fm-control.sh exit` leaves
  printf 'parked_at=%s outcome=%s\n' "$2" "$3" > "$S/$1.control-parked"
}

new_home stopped
task alpha 'working [at=1]: building'
wake signal alpha.turn-ended 'signal: alpha.turn-ended'
stop_record alpha "$(($(date +%s) + 5))" stopped
dispatcher once || fail "a pass over a stopped worker's alarm failed"
is "$(engine_calls) $(queued)" '0 0' "an alarm about a worker stopped since is settled with no conversation"
is "$(journal | jq -r '.verdict + " " + .summary')" 'routine the worker was stopped on purpose after this alarm' "and is journaled as settled"
[ ! -e "$FM_HOME/page.log" ] || fail "a card was raised: $(cat "$FM_HOME/page.log")"

n=0
for case_ in "stopped -100" "already-stopped 5" "unconfirmed 5"; do
  new_home "still-$((n = n + 1))"
  echo silent > "$FM_HOME/stub-mode"
  task alpha 'working [at=1]: building'
  wake signal alpha.turn-ended 'signal: alpha.turn-ended'
  stop_record alpha "$(($(date +%s) + ${case_#* }))" "${case_% *}"
  dispatcher once
  is "$(engine_calls)" 1 "an exit record '$case_' does not settle the alarm"
done

new_home stopped-news
echo silent > "$FM_HOME/stub-mode"
say_status alpha 'done [at=1]: built it'
stop_record alpha "$(($(date +%s) + 5))" stopped
dispatcher once
is "$(engine_calls)" 1 "a status line of a stopped worker still reaches a decision"
pass "only an alarm older than a proven stop is settled without a decision"

new_home undecided
echo silent > "$FM_HOME/stub-mode"
say_status alpha 'done [at=1]: built it'
for _ in 1 2 3; do dispatcher once; done
say_status beta 'done [at=1]: tested it'
for _ in 1 2 3; do dispatcher once; done
is "$(journal | jq -r .verdict | tr '\n' ' ')" 'routine routine ' "an answered engine without a decision does not count as an outage, so each event is handed over after its two tries"
[ ! -e "$S/dispatch/engine-failures" ] || fail "answers without a decision were counted as engine failures"
pass "undecided answers are not an outage"

new_home outage
echo fail > "$FM_HOME/stub-mode"
for t in alpha beta gamma delta; do say_status "$t" "done [at=1]: $t"; done
for _ in 1 2 3 4; do dispatcher once; done
calls=$(engine_calls)
[ "$calls" -le 5 ] || fail "an engine that is down was called $calls times"
dispatcher once
is "$(engine_calls)" "$calls" "three failures in a row stop new conversations for a while"
[ "$(queued)" -ge 2 ] || fail "events were given up during an outage"
echo decide > "$FM_HOME/stub-mode"
for _ in 1 2 3; do FM_DISPATCHER_OUTAGE_SECS=0 dispatcher once; done
is "$(queued)" 0 "the waiting events are handled once the engine is back"
pass "an engine outage keeps events waiting"

# --- crash points ---------------------------------------------------------------
crash_after() {  # <step> [<home>]: a home whose event was decided, then cut off after <step>
  new_home "${2:-crash-$1}"
  echo captain > "$FM_HOME/stub-mode"
  say_status alpha 'done [at=1]: built it'
  FM_DECISION_CRASH_AFTER=$1 dispatcher once 2>/dev/null
}
for step in outcome follow-ups reply news store journal cursor ack; do
  crash_after "$step"
  is "$(engine_calls)" 1 "crash after $step: one conversation so far"
  [ "$(journal_count)" -le 1 ] || fail "crash after $step journaled twice"
  case "$step" in
    outcome|follow-ups|reply|news|store) is "$(queued) $(journal_count)" '1 0' "crash after $step: nothing acknowledged before the journal line" ;;
    journal|cursor) is "$(queued) $(journal_count)" '1 1' "crash after $step: journaled, still queued" ;;
    ack) is "$(queued) $(journal_count)" '0 1' "crash after $step: acknowledged" ;;
  esac
  rm -f "$S"/dispatch/events/*/not-before
  dispatcher once || fail "the pass after a crash at $step failed"
  is "$(engine_calls) $(queued) $(journal_count) $(event_count)" '1 0 1 0' "crash after $step: finished with no second conversation"
  is "$(sed 's/.*add \([^ ]*\) .*/\1/' "$FM_HOME/page.log" | sort -u | wc -l | tr -d ' ')" 1 "crash after $step: one item on the page"
done
pass "a crash at any step is finished later, with one conversation and one journal line"

new_home crash-replied
echo captain > "$FM_HOME/stub-mode"
bash "$ROOT/bin/fm-inbox.sh" note 'Please check on task alpha' >/dev/null || fail "could not leave a note"
note=$(basename "$S"/inbox/*.note .note)
FM_DECISION_CRASH_AFTER=replied dispatcher once 2>/dev/null
[ -f "$S/inbox/.replies/$note" ] && [ -f "$S/inbox/$note.note" ] || fail "the crash was not between the reply and the acknowledgement"
reply=$(cat "$S/inbox/.replies/$note")
rm -f "$S"/dispatch/events/*/not-before
dispatcher once || fail "the pass after a crash between reply and acknowledgement failed"
is "$(engine_calls) $(queued) $(event_count)" '1 0 0' "the note's event is finished with no second conversation"
is "$(cat "$S/inbox/.replies/$note")" "$reply" "the reply is not published twice"
[ -f "$S/inbox/handled/$note.note" ] || fail "the note was not acknowledged after the crash"
pass "a crash between a note's reply and its acknowledgement is finished later"

crash_after journal duplicate
rm -rf "$S/dispatch/events"
dispatcher once || fail "the pass over a journaled row failed"
is "$(engine_calls) $(queued) $(journal_count)" '1 0 1' "a row the journal already answers for is only acknowledged"
pass "a duplicate of a journaled event is harmless"

new_home nul-journal
say_status alpha 'done [at=1]: built alpha'
alpha_row=$(cat "$S/.wake-queue")
dispatcher once || fail "the pass before NUL bytes failed"
is "$(engine_calls) $(queued)" '1 0' "first event settled before NUL bytes"
dd if=/dev/zero bs=1 count=180 2>/dev/null >> "$S/fleet-ledger.jsonl"
say_status beta 'done [at=2]: built beta'
beta_row=$(cat "$S/.wake-queue")
dispatcher once || fail "the pass on a line starting with NUL bytes failed"
is "$(engine_calls) $(queued)" '2 0' "event on line with leading NUL bytes is found in journal and settled"
printf '{"v":1,"event":"decision.made","broken\n' >> "$S/fleet-ledger.jsonl"
say_status gamma 'done [at=3]: built gamma'
gamma_row=$(cat "$S/.wake-queue")
dispatcher once || fail "the pass after NUL bytes and a broken line failed"
is "$(engine_calls) $(queued)" '3 0' "event after NUL bytes is found in journal and settled"
printf '%s\n%s\n%s\n' "$alpha_row" "$beta_row" "$gamma_row" > "$S/.wake-queue"
dispatcher once || fail "the pass over finished rows with NUL bytes in the ledger failed"
is "$(engine_calls) $(queued) $(event_count)" '3 0 0' "finished events before, on, and after NUL bytes are not decided again"
pass "a fleet ledger with NUL bytes and a broken line still recognizes finished decisions"

# --- a killed try ---------------------------------------------------------------
new_home killed
echo held > "$FM_HOME/stub-mode"
printf '%s\n' 'cat data/notes.md' 'bin/fm-send.sh alpha go' '!bin/fm-spawn.sh beta demo' > "$FM_HOME/stub-ran"
say_status alpha 'done [at=1]: built it'
start_service
wait_until "the conversation to start" test -e "$FM_HOME/engine/1.d/started"
# shellcheck disable=SC2154 # Set by start_service.
kill -KILL "$service" "$(head -n 1 "$S"/dispatch/events/*/worker)"
wait "$service" 2>/dev/null
is "$(journal_count)" 0 "nothing could be journaled by the killed worker"
rm "$FM_HOME/stub-ran" "$S"/dispatch/events/*/not-before
echo decide > "$FM_HOME/stub-mode"
dispatcher once || fail "the pass after a killed worker failed"
is "$(journal | jq -r .verdict | tr '\n' ' ')" 'interrupted routine ' "the killed try has a line before the decision's own"
is "$(journal | head -n 1 | jq -c .started)" '["bin/fm-send.sh alpha go","bin/fm-spawn.sh beta demo (cut off, may have acted)"]' "it names what the try ran, and what was cut off, and leaves reads out"
is "$(journal | head -n 1 | jq -r '.wakes // "none"')" none "it answers for no wake"
assert_contains "$(cat "$FM_HOME/engine/2")" 'bin/fm-send.sh alpha go' "the next try is shown what ran"
is "$(engine_calls) $(queued)" '2 0' "and settles the event"
pass "what a killed try did is journaled and shown to the next"

new_home killed-away
echo held > "$FM_HOME/stub-mode"
echo 'bin/fm-send.sh alpha go' > "$FM_HOME/stub-ran"
say_status alpha 'done [at=1]: built it'
start_service
wait_until "the conversation to start" test -e "$FM_HOME/engine/1.d/started"
kill -KILL "$service" "$(head -n 1 "$S"/dispatch/events/*/worker)"
wait "$service" 2>/dev/null
rm "$FM_HOME/config/dispatcher"
bash -c '. "$1/bin/fm-wake-lib.sh"; . "$1/bin/fm-dispatcher-lib.sh"; fm_dispatcher_hand_back "$2" "$3"' _ "$ROOT" "$S" "$FM_HOME/config" >/dev/null 2>&1
is "$(journal | jq -r '.verdict + " " + .started[0]')" 'interrupted bin/fm-send.sh alpha go' "a session that takes over finds the line"
is "$(queued)" 1 "with the wake still queued"
pass "a killed try is journaled when the home is handed back"

# --- service --------------------------------------------------------------------
new_home off
rm "$FM_HOME/config/dispatcher"
say_status alpha 'done [at=1]: built it'
before=$(cd "$S" && find . -type f | sort | xargs cksum)
dispatcher run 2>/dev/null
is $? 78 "without the opt-in the service refuses for good"
is "$(cd "$S" && find . -type f | sort | xargs cksum)" "$before" "and touches nothing"
touch "$FM_HOME/config/dispatcher"
rm "$FM_HOME/config/fleet-ledger"
dispatcher run 2>/dev/null
is $? 78 "without a journal it refuses too"
pass "the service starts only in a home that opted in"

new_home restart
export XDG_CONFIG_HOME="$FM_HOME/xdg" FM_DISPATCHER_RESTART_WAIT=15
units="$XDG_CONFIG_HOME/systemd/user"
mkdir -p "$units"
# The user's service manager: it ends the running service and starts another.
cat > "$FAKEBIN/systemctl" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_HOME/systemctl.log"
case "$*" in *" restart "*) ;; *) exit 0 ;; esac
[ ! -e "$FM_HOME/refuse" ] || exit 1
old=$(cat "$FM_HOME/state/.dispatcher.lock/pid" 2>/dev/null)
[ -z "$old" ] || kill -TERM "$old" 2>/dev/null
[ -e "$FM_HOME/broken" ] || { while [ -n "$old" ] && kill -0 "$old" 2>/dev/null; do sleep 0.1; done; setsid bash "$FM_TEST_DISPATCHER" run; } >/dev/null 2>&1 &
SH
chmod +x "$FAKEBIN/systemctl"
export FM_TEST_DISPATCHER="$ROOT/bin/fm-dispatcher.sh"
restarts() { cat "$FM_HOME/systemctl.log" 2>/dev/null | grep -c ' restart ' || true; }
restart() { dispatcher restart-if-changed 2>&1; }
started() { [ -s "$S/dispatch/started-as" ]; }
queue_empty() { [ "$(queued)" -eq 0 ]; }
start_service
wait_until "the service to start" started
is "$(restart)" 'dispatcher: already current' "nothing changed, nothing restarted"
is "$(restarts)" 0 "and the service manager is not asked"
echo sonnet > "$FM_HOME/config/dispatcher"
out=$(restart); rc=$?
is "$rc" 1 "a due restart with no unit is a failure"
assert_contains "$out" 'no user service runs it' "which says what is missing"
env FM_HOME="$TMP_ROOT/other-home" bash "$ROOT/bin/fm-dispatcher.sh" unit > "$units/a-other.service"
printf '[Service]\nExecStart=/bin/sleep 9\nEnvironment="FM_HOME=%s"\n' "$FM_HOME" > "$units/b-session.service"
dispatcher unit > "$units/fm-dispatcher-mine.service"
printf '%s\n' 1 2 3 > "$S/dispatch/starts"
echo held > "$FM_HOME/stub-mode"
say_status alpha 'done [at=1]: built it'
wait_until "a decision under way" test -e "$FM_HOME/engine/1.d/started"
wake check beta 'check: beta'
is "$(restart)" 'dispatcher: restarted (fm-dispatcher-mine.service)' "a changed setting restarts this home's own unit"
wait "$service" 2>/dev/null
is "$(grep ' restart ' "$FM_HOME/systemctl.log")" '--user --no-block restart fm-dispatcher-mine.service' "and no other unit"
is "$(wc -l < "$S/dispatch/starts" | tr -d ' ')" 1 "a restart on purpose is not counted as a crash"
is "$(engine_calls)" 1 "the decision under way was left alone"
echo decide > "$FM_HOME/release"
wait_until "every queued wake to be handled" queue_empty
is "$(journal_count)" 2 "each wake was decided once"
is "$(restart)" 'dispatcher: already current' "the new one runs with what is on disk"
kill -KILL "$(cat "$S/.dispatcher.lock/pid")"
is "$(restart)" 'dispatcher: restarted (fm-dispatcher-mine.service)' "one that died is started"
touch "$FM_HOME/refuse"
rm "$S/dispatch/started-as"
out=$(restart) && fail "a refused restart was reported as done"
assert_contains "$out" 'by hand' "a refused restart says so"
rm "$FM_HOME/refuse"
touch "$FM_HOME/broken"
out=$(FM_DISPATCHER_RESTART_WAIT=1 restart) && fail "a service that did not come back was reported as restarted"
assert_contains "$out" 'not running after a restart' "one that does not come back says so"
rm "$FM_HOME/config/fleet-ledger"
out=$(restart) && fail "a home with a missing setting was restarted"
assert_contains "$out" 'config/fleet-ledger is absent' "a missing setting is named"
before=$(restarts)
rm "$FM_HOME/config/dispatcher"
is "$(restart)$(restarts)" "$before" "a home that is not switched on is left alone, in silence"
rm "$FAKEBIN/systemctl"
unset XDG_CONFIG_HOME FM_DISPATCHER_RESTART_WAIT
pass "a changed or stopped dispatcher is restarted, and nothing else"

new_home crashloop
now=$(date +%s)
mkdir -p "$S/dispatch"
printf '%s\n' "$now" "$now" "$now" "$now" > "$S/dispatch/starts"
dispatcher run 2>/dev/null
is $? 78 "the fifth start in ten minutes is the last"
assert_contains "$(cat "$FM_HOME/page.log")" 'keeps failing' "the captain is told"
pass "a crash loop ends and is reported"

new_home planned-test
dispatcher planned-test 30
is $? 0 "a planned test can be announced"
dispatcher notice-lost
assert_contains "$(cat "$FM_HOME/page.log")" 'Planned test: The dispatcher has stopped' "a planned test says so in the title"
: > "$FM_HOME/page.log"
printf '%s\n' "$(($(date +%s) - 1))" > "$S/dispatch/planned-test"
dispatcher notice-lost
assert_not_contains "$(cat "$FM_HOME/page.log")" 'Planned test' "a test whose time is up marks nothing"
dispatcher planned-test 30
dispatcher planned-test off
: > "$FM_HOME/page.log"
dispatcher notice-lost
assert_not_contains "$(cat "$FM_HOME/page.log")" 'Planned test' "a test that is over marks nothing"
for minutes in 0 241 5x ''; do
  dispatcher planned-test "$minutes" 2>/dev/null
  is $? 2 "a planned test of '$minutes' minutes is refused"
done
pass "a planned test marks the notices it causes, and only those"
