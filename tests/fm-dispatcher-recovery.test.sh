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
is "$(journal | jq -r .verdict)" failed "the journal says it was not handled"
assert_contains "$(cat "$FM_HOME/page.log")" 'tried twice' "the captain is shown the failed handling"
pass "a second failure is shown to the captain"

new_home undecided
echo silent > "$FM_HOME/stub-mode"
say_status alpha 'done [at=1]: built it'
for _ in 1 2 3; do dispatcher once; done
say_status beta 'done [at=1]: tested it'
for _ in 1 2 3; do dispatcher once; done
is "$(journal | jq -r .verdict | tr '\n' ' ')" 'failed failed ' "an answered engine without a decision does not count as an outage, so each event fails after its two tries"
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
for step in outcome follow-ups news store journal cursor ack; do
  crash_after "$step"
  is "$(engine_calls)" 1 "crash after $step: one conversation so far"
  [ "$(journal_count)" -le 1 ] || fail "crash after $step journaled twice"
  case "$step" in
    outcome|follow-ups|news|store) is "$(queued) $(journal_count)" '1 0' "crash after $step: nothing acknowledged before the journal line" ;;
    journal|cursor) is "$(queued) $(journal_count)" '1 1' "crash after $step: journaled, still queued" ;;
    ack) is "$(queued) $(journal_count)" '0 1' "crash after $step: acknowledged" ;;
  esac
  rm -f "$S"/dispatch/events/*/not-before
  dispatcher once || fail "the pass after a crash at $step failed"
  is "$(engine_calls) $(queued) $(journal_count) $(event_count)" '1 0 1 0' "crash after $step: finished with no second conversation"
  is "$(sed 's/.*add \([^ ]*\) .*/\1/' "$FM_HOME/page.log" | sort -u | wc -l | tr -d ' ')" 1 "crash after $step: one item on the page"
done
pass "a crash at any step is finished later, with one conversation and one journal line"

crash_after journal duplicate
rm -rf "$S/dispatch/events"
dispatcher once || fail "the pass over a journaled row failed"
is "$(engine_calls) $(queued) $(journal_count)" '1 0 1' "a row the journal already answers for is only acknowledged"
pass "a duplicate of a journaled event is harmless"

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
