#!/usr/bin/env bash
# Behavior tests for the live session beside a dispatcher: follow-ups, the
# catch-up it gets when the captain types, the fallback when the dispatcher
# dies, and the way back when the home is switched off.
set -u

# shellcheck source=tests/dispatcher-helpers.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/dispatcher-helpers.sh"

at_least() { [ "$("$2")" -ge "$1" ]; }
no_events() { [ "$(event_count)" = 0 ]; }
retry_waiting() { compgen -G "$S/dispatch/events/*/not-before" > /dev/null; }
catch_up() { bash "$ROOT/bin/fm-catch-up.sh" hook < /dev/null; }

# --- follow-ups ---------------------------------------------------------------
new_home follow
echo follow > "$FM_HOME/stub-mode"
task beta
say_status alpha 'done [at=1]: built it'
dispatcher once || fail "the first pass failed"
is "$(followup list | wc -l | tr -d ' ')" 2 "a decision leaves its follow-ups"
echo decide > "$FM_HOME/stub-mode"
dispatcher once || fail "the pass with a due follow-up failed"
is "$(engine_calls)" 2 "a follow-up whose time has come starts a conversation"
assert_contains "$(cat "$FM_HOME/engine/2")" 'check the rebuild' "which is told what to look at"
is "$(followup list | wc -l | tr -d ' ')" 1 "a handled follow-up is gone"
say_status beta 'working [at=2]: half way'
dispatcher once || fail "the pass before the state failed"
is "$(engine_calls)" 2 "another state of the task does not fire it"
say_status beta 'done [at=3]: tested it'
dispatcher once || fail "the pass at the state failed"
is "$(engine_calls)" 3 "the task reaching the state does"
assert_contains "$(cat "$FM_HOME/engine/3")" 'merge alpha after beta' "with its text"
is "$(followup list)" '' "and only once"
pass "follow-ups fire on their time or on their task's state, once"

new_home follow-reached
task beta 'done [at=1]: tested it'
followup add --when beta 'done' --consider 'merge alpha' --id reached > /dev/null || fail "a follow-up was not recorded"
case "$(followup list)" in 'reached  at '*) ;; *) fail "a follow-up whose state is already reached waits for an event that has passed: $(followup list)" ;; esac
followup add --when beta stopped --consider 'look' --id later > /dev/null || fail "a follow-up was not recorded"
case "$(followup list | grep '^later')" in *'when beta is stopped'*) ;; *) fail "a state that does not last was treated as reached" ;; esac
pass "a follow-up whose state is already reached is due at once"

new_home follow-free
followup add --when alpha merged --consider 'tell the captain' > /dev/null || fail "a follow-up was not recorded"
followup add --at 2001-01-01T00:00Z --consider 'check the disk' --id disk > /dev/null || fail "a timed follow-up was not recorded"
followup add --at 2001-01-01T00:00Z --consider 'check the disk' --id disk > /dev/null || fail "recording it again failed"
is "$(followup list | wc -l | tr -d ' ')" 2 "the same id is recorded once"
followup add --at 'next week' --consider 'x' > /dev/null 2>&1 && fail "a time nothing can read was accepted"
dispatcher once || fail "a pass failed"
is "$(engine_calls)" 1 "a follow-up with no task gets its own conversation"
rm "$FM_HOME/config/dispatcher"
followup add --when alpha 'done' --consider 'x' > /dev/null 2>&1 && fail "a home with no dispatcher recorded a follow-up nobody will read"
pass "follow-ups are recorded once, readable, and only where something fires them"

ids() { followup list | sed 's/ .*//' | sort | tr '\n' ' '; }
count_lines() { followup list | grep -c . || true; }

new_home same
task alpha 'working: started'
task beta 'working: started'
followup add --when alpha 'done' --consider 'merge it' --id a1 > /dev/null
followup add --when alpha 'done' --consider 'tell beta' --id a2 > /dev/null
followup add --when alpha 'done' --consider 'merge it' --id a3 > /dev/null
followup add --when alpha failed --consider 'merge it' --id a4 > /dev/null
followup add --when beta 'done' --consider 'merge it' --id b1 > /dev/null
followup add --at 2099-01-01T00:00Z --consider 'merge it' --id t1 > /dev/null
followup add --at 2099-01-01T00:00Z --consider 'merge it' --id t2 > /dev/null
followup add --at 2099-01-01T00:00Z --task alpha --consider 'merge it' --id t3 > /dev/null
followup queue-due || fail "tidying failed"
is "$(count_lines)" 6 "only those with one task and one trigger are merged: $(followup list)"
assert_contains "$(followup list | grep 'when alpha is done')" 'merge it Also: tell beta' "the one kept holds each text once"
say_status alpha 'done [at=1]: built it'
dispatcher once || fail "the pass over merged follow-ups failed"
is "$(engine_calls)" 1 "they cost one decision"
assert_contains "$(cat "$FM_HOME/engine/1")" 'tell beta' "which is shown every text"
pass "follow-ups with one task and one trigger become one"

new_home overtaken
task alpha 'working: started'
followup add --at 2001-01-01T00:00Z --task alpha --unless 'done' --consider 'is it stuck' --id lapses > /dev/null
followup add --at 2001-01-01T00:00Z --task alpha --consider 'is it stuck' --id stays > /dev/null
followup add --at 2099-01-01T00:00Z --task beta --unless 'done' --consider 'is it stuck' --id unsure > /dev/null
task alpha 'done [at=1]: built it'
followup queue-due || fail "tidying failed"
is "$(ids)" 'stays unsure ' "one whose task reached its lapse state is dropped, any other is kept"
is "$(queued)" 1 "and only a kept one that is due is queued"
followup add --at 2099-01-01T00:00Z --task alpha --unless 'done' --consider 'the second round' --id next-round > /dev/null
followup queue-due
assert_contains "$(ids)" 'next-round' "a state reached before the follow-up was made does not end it"
printf '{"ts":%s,"event":"task.merged","task":"alpha","via":"local"}\n' "$(date +%s)" >> "$S/fleet-ledger.jsonl"
followup queue-due
case "$(ids)" in *next-round*) fail "a merged task's check for done was kept" ;; esac
pass "a timed follow-up its task has overtaken costs no decision"

new_home cleaned-up
task alpha 'working: started'
followup add --when alpha 'done' --consider 'merge it' --id orphan > /dev/null
printf '{"ts":%s,"event":"task.cleaned_up","task":"alpha"}\n' "$(date +%s)" >> "$S/fleet-ledger.jsonl"
followup queue-due
is "$(queued) $(ids)" '1 orphan ' "a state follow-up of a task that is gone comes back, and is not lost"
pass "a follow-up nothing can fire any more comes due"

new_home own-state
task alpha 'done [at=1]: built it'
printf '[{"task":"alpha","state":"done","consider":"after the rework"}]' | followup import e1 alpha "$(wc -c < "$S/alpha.status" | tr -d ' ')" || fail "import failed"
followup queue-due
is "$(queued)" 0 "the line a decision was looking at does not fire what it asked for"
task alpha 'working: again' 'done [at=2]: reworked'
followup queue-due
is "$(queued)" 1 "a later one does"
pass "a decision's own event does not refire its follow-up"

new_home early
followup add --at 2099-01-01T00:00Z --consider 'check the disk' --id disk > /dev/null
followup queue-all || fail "queueing all failed"
is "$(queued)" 1 "switching off queues it before its time"
dispatcher once || fail "the pass after switching on again failed"
is "$(engine_calls) $(queued) $(ids)" '0 0 disk ' "switching on again puts it back, with no decision"
pass "a follow-up queued before its time goes back to wait"

new_home nul-readers
now=$(date +%s)
mkdir -p "$S/dispatch"
task alpha 'working: started'
followup add --at 2099-01-01T00:00Z --task alpha --unless 'done' --consider 'check alpha' --id after-nul > /dev/null || fail "could not add follow-up"
{
  printf '{"v":1,"ts":%s,"event":"decision.made","task":"alpha","decision":"d1","class":"model","rule":"r","attempts":1,"verdict":"routine","summary":"before empty bytes","started":[]}\n' "$now"
  dd if=/dev/zero bs=1 count=180 2>/dev/null
  printf '{"v":1,"ts":%s,"event":"decision.made","task":"beta","decision":"d2","class":"model","rule":"r","attempts":1,"verdict":"routine","summary":"on nul line","started":[]}\n' "$now"
  printf '{"v":1,"ts":%s,"event":"decision.made","broken\n' "$now"
  printf '{"v":1,"ts":%s,"event":"decision.made","task":"gamma","decision":"d3","class":"model","rule":"r","attempts":1,"verdict":"routine","summary":"after empty bytes","started":[]}\n' "$now"
  dd if=/dev/zero bs=1 count=180 2>/dev/null
  printf '{"v":1,"ts":%s,"event":"task.merged","task":"alpha","via":"local"}\n' "$now"
} > "$S/fleet-ledger.jsonl"
out=$(catch_up)
assert_contains "$out" 'before empty bytes' "catch-up missed the decision before NUL bytes"
assert_contains "$out" 'on nul line' "catch-up missed the decision on the line starting with NUL bytes"
assert_contains "$out" 'after empty bytes' "catch-up missed the decision after NUL bytes and a broken line"
followup queue-due || fail "followup queue-due failed on a ledger with NUL bytes"
is "$(ids)" '' "followup missed task.merged after leading NUL bytes"
pass "catch-up and follow-up read past NUL bytes and unreadable lines in the fleet ledger"

# --- catch-up -------------------------------------------------------------------
new_home catch
long=$(printf 'word %.0s' $(seq 1 40))
mkdir -p "$S/dispatch"
for n in $(seq 1 30); do
  jq -cn --arg id "e$n" --arg s "$n $long" --arg v "$([ "$n" = 2 ] && echo captain || echo routine)" \
    '{event: $id, wakes: [$id], class: "model", rule: "r", attempts: 1, verdict: $v, summary: $s, started: []}' \
    | bash "$ROOT/bin/fm-fleet-ledger.sh" decision_made alpha || fail "could not journal"
done
start_service
wait_until "the dispatcher to own the home" dispatcher status > /dev/null
out=$(catch_up)
[ "${#out}" -le 1500 ] || fail "the catch-up is ${#out} characters"
assert_contains "$out" '30 events' "it says how much happened"
assert_contains "$out" '2 word' "what the captain was told keeps its place"
assert_contains "$out" 'more in the journal' "it says what it left out"
assert_contains "$out" 'fm-followup.sh' "it says how to record a promise"
out=$(catch_up)
assert_not_contains "$out" 'events were handled' "a second message repeats nothing"
followup note 'tell the captain when the build is green' > /dev/null || fail "a promise was not recorded"
is "$(journal | tail -n 1 | jq -r .verdict)" promise "a promise is a journal line"
pass "the catch-up is short, shown once, and says how to keep a promise"

# --- the live session while the dispatcher runs, and after it dies ----------------
# The hook runs from a primary checkout, so give it one: a copy of bin/ in its
# own repository, under a process named claude.
CHECKOUT="$TMP_ROOT/checkout"
git init -q "$CHECKOUT"
fm_git_identity fmtest fmtest@example.invalid
git -C "$CHECKOUT" commit -q --allow-empty -m init
: > "$CHECKOUT/AGENTS.md"
cp -R "$ROOT/bin" "$ROOT/docs" "$CHECKOUT/"
mkdir -p "$TMP_ROOT/harness"
ln -s "$(command -v bash)" "$TMP_ROOT/harness/claude"
: > "$FM_HOME/config/supervision-host-off"
# The closing exit keeps the claude process alive as the hook's parent. Without
# it bash replaces itself with the hook, and the hook then finds no session.
# shellcheck disable=SC2016 # The inner shell expands these.
stop_hook() {
  printf '%s\n' '{"session_id":"s1","stop_hook_active":false}' | FM_ROOT_OVERRIDE="$CHECKOUT" "$TMP_ROOT/harness/claude" -c '
    printf "%s\n" "$$" > "$FM_HOME/state/.lock"
    "$1/bin/fm-claude-stop-autoarm.sh"
    exit $?' _ "$CHECKOUT" > "$FM_HOME/hook.out" 2>&1
  echo "$?" > "$FM_HOME/hook.rc"
}
task alpha
stop_hook & hook=$!
sleep 2
[ ! -e "$FM_HOME/hook.rc" ] || fail "the hook did not wait: $(cat "$FM_HOME/hook.out")"
is "$(cat "$FM_HOME/hook.out")" '' "the waiting hook says nothing"
pass "while the dispatcher runs, the live session's hook only waits"

echo held > "$FM_HOME/stub-mode"
say_status alpha 'done [at=1]: built it'
wait_until "a decision to start" test -e "$FM_HOME/engine/1.d/started"
# shellcheck disable=SC2154 # Set by start_service.
kill -9 "$service"
wait "$service" 2>/dev/null
touch "$FM_HOME/release"
wait_until "the running decision to finish" at_least 32 journal_count
echo decide > "$FM_HOME/stub-mode"
say_status alpha 'blocked [at=2]: the build broke'
wait_until "the hook to take over" test -e "$FM_HOME/hook.rc"
wait "$hook" 2>/dev/null
is "$(cat "$FM_HOME/hook.rc")" 2 "the hook wakes the session"
drained=$(bash "$ROOT/bin/fm-wake-drain.sh" 2>&1)
assert_contains "$drained" 'the build broke' "the session is given the queued line"
assert_contains "$drained" 'WAKE_ACK_REQUIRED' "to acknowledge itself"
assert_contains "$(cat "$FM_HOME/page.log")" 'The dispatcher has stopped' "the captain is told"
is "$(engine_calls)" 1 "nothing was decided after the dispatcher died"
pass "a dead dispatcher hands the queue back to the live session"

# A decision may outlive its dispatcher and finish at any moment, even between
# the hook's watcher ending on a new wake and the hook waking the session. The
# hook looks through the queue once in between, so this copy lets the decision
# take its own row off the queue there, and die before it can do any more.
new_home late-decision
: > "$FM_HOME/config/supervision-host-off"
mv "$CHECKOUT/bin/fm-wake-drain.sh" "$CHECKOUT/bin/fm-wake-drain-real.sh"
cat > "$CHECKOUT/bin/fm-wake-drain.sh" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --auto-merge-if-ready ] && [ ! -e "$FM_HOME/release" ] && grep -q 'beta.status' "$FM_HOME/state/.wake-queue"; then
  touch "$FM_HOME/release"
  i=0; while grep -q 'alpha.status' "$FM_HOME/state/.wake-queue" && [ "$i" -lt 200 ]; do sleep 0.1; i=$((i + 1)); done
fi
exec "${BASH_SOURCE[0]%.sh}-real.sh" "$@"
SH
chmod +x "$CHECKOUT/bin/fm-wake-drain.sh"
echo held > "$FM_HOME/stub-mode"
export FM_DECISION_CRASH_AFTER=ack
start_service
unset FM_DECISION_CRASH_AFTER
say_status alpha 'done [at=1]: built it'
wait_until "a decision to start" test -e "$FM_HOME/engine/1.d/started"
kill -9 "$service"
wait "$service" 2>/dev/null
say_status beta 'blocked [at=2]: the build broke'
stop_hook
is "$(cat "$FM_HOME/hook.rc")" 2 "the hook wakes the session"
assert_not_contains "$(cat "$S/.wake-queue")" 'alpha.status' "the decision settled its own row in that moment"
assert_contains "$(bash "$ROOT/bin/fm-wake-drain.sh" 2>&1)" 'the build broke' "the session is given the queued line"
pass "a decision that ends while the live session takes over cannot silence its wake"

# --- switching off ----------------------------------------------------------------
new_home switch-off-midway
echo held > "$FM_HOME/stub-mode"
start_service
say_status alpha 'done [at=1]: built it'
wait_until "a decision to start" test -e "$FM_HOME/engine/1.d/started"
rm "$FM_HOME/config/dispatcher"
wait "$service"
is "$? $(event_count)" '78 1' "the service ends and leaves the running decision its event"
echo silent > "$FM_HOME/release.new"
mv "$FM_HOME/release.new" "$FM_HOME/release"
wait_until "the undecided event to be forgotten" no_events
assert_contains "$(bash "$ROOT/bin/fm-wake-drain.sh" 2>&1)" 'built it' "the live session is given the line"
pass "a decision that ends undecided after the switch-off leaves nothing claimed"

new_home switch-off
followup add --when alpha merged --consider 'tell the captain' > /dev/null || fail "a follow-up was not recorded"
echo silent > "$FM_HOME/stub-mode"
export FM_DECISION_RETRY_SECS=600
start_service
export FM_DECISION_RETRY_SECS=0
say_status alpha 'done [at=1]: built it'
wait_until "a first try" at_least 1 engine_calls
wait_until "the try to end" retry_waiting
rm "$FM_HOME/config/dispatcher"
wait "$service"
is $? 78 "the service ends for good"
is "$(queued)" 2 "the undecided row and the follow-up are in the queue"
wait_until "nothing to be left claimed" no_events
drained=$(bash "$ROOT/bin/fm-wake-drain.sh" 2>&1)
assert_contains "$drained" 'built it' "the live session sees the line"
assert_contains "$drained" 'tell the captain' "and the follow-up"
is "$(catch_up)" '' "and no catch-up"
pass "switching off returns every wake and follow-up to the live session"

new_home away
say_status alpha 'done [at=1]: built it'
: > "$S/.afk"
dispatcher once 2>/dev/null && fail "the dispatcher worked while the captain is marked away"
is "$(engine_calls) $(queued)" '0 1' "the away rules keep the queue"
pass "the dispatcher stands down for the away record"

# --- live session turn end releases leftover main leases ----------------------
new_home main-turn-end-lease
task alpha
task beta
# Simulate a live primary session that claims two tasks during its turn,
# never manually releases them, and then finishes its turn.
# shellcheck disable=SC2016 # The inner shell expands these.
FM_ROOT_OVERRIDE="$CHECKOUT" "$TMP_ROOT/harness/claude" -c '
  printf "%s\n" "$$" > "$FM_HOME/state/.lock"
  FM_SUPERVISION_ACTOR=main FM_LEASE_HOLDER_PID="$$" "$1/bin/fm-lease.sh" claim alpha >/dev/null 2>&1 || exit 1
  FM_SUPERVISION_ACTOR=main FM_LEASE_HOLDER_PID="$$" "$1/bin/fm-lease.sh" claim beta >/dev/null 2>&1 || exit 1
  : > "$FM_HOME/claimed"
  while [ ! -e "$FM_HOME/do-stop" ]; do sleep 0.05; done
  FM_ROOT_OVERRIDE="$1" "$1/bin/fm-turn-wait.sh" nothing >/dev/null 2>&1 || true
  printf "%s\n" "{\"session_id\":\"s1\",\"stop_hook_active\":false}" | FM_ROOT_OVERRIDE="$1" "$1/bin/fm-turnend-guard.sh" --claude >/dev/null 2>&1
  echo "$?" > "$FM_HOME/guard.rc"
  while [ ! -e "$FM_HOME/finish" ]; do sleep 0.05; done
' _ "$CHECKOUT" & main_pid=$!
wait_until "main session to claim both leases" test -e "$FM_HOME/claimed"
say_status alpha 'done [at=1]: built alpha'
say_status beta 'done [at=2]: built beta'
# Active turn: neither task is decided and leases stay intact.
dispatcher once || fail "pass during active main turn failed"
is "$(engine_calls) $(queued)" '0 2' "leases in active use during a live turn must not be broken"
[ -e "$S/.lease-alpha" ] && [ -e "$S/.lease-beta" ] || fail "active turn leases vanished"
# A foreign session ending its turn must never release the owning session's leases.
printf '%s\n' '{"session_id":"foreign","stop_hook_active":false}' | FM_ROOT_OVERRIDE="$CHECKOUT" bash "$CHECKOUT/bin/fm-turnend-guard.sh" --claude >/dev/null 2>&1
[ -e "$S/.lease-alpha" ] && [ -e "$S/.lease-beta" ] || fail "foreign session released owning session's leases"
# Start dispatcher so turnend-guard allows Stop (turn finishes cleanly).
start_service
wait_until "dispatcher to own home" dispatcher status >/dev/null
: > "$FM_HOME/do-stop"
wait_until "turnend-guard to finish" test -e "$FM_HOME/guard.rc"
is "$(cat "$FM_HOME/guard.rc")" 0 "turnend-guard should allow Stop while dispatcher owns home"
[ ! -e "$S/.lease-alpha" ] && [ ! -e "$S/.lease-beta" ] || fail "finished main turn left main leases behind"
wait_until "both waiting events to run promptly once leases cleared" no_events
is "$(engine_calls) $(queued)" '2 0' "waiting events did not run promptly after main turn released its leases"
kill -TERM "$service" 2>/dev/null; wait "$service" 2>/dev/null || true
: > "$FM_HOME/finish"
wait "$main_pid" 2>/dev/null || true
pass "a finished main turn releases leftover main leases and unblocks waiting events promptly"

new_home main-stopfailure-lease
task alpha
task beta
# shellcheck disable=SC2016 # The inner shell expands these.
FM_ROOT_OVERRIDE="$CHECKOUT" "$TMP_ROOT/harness/claude" -c '
  printf "%s\n" "$$" > "$FM_HOME/state/.lock"
  FM_SUPERVISION_ACTOR=main FM_LEASE_HOLDER_PID="$$" "$1/bin/fm-lease.sh" claim alpha >/dev/null 2>&1 || exit 1
  FM_SUPERVISION_ACTOR=branch FM_LEASE_HOLDER_PID="$$" "$1/bin/fm-lease.sh" claim beta >/dev/null 2>&1 || exit 1
  # A blocked Stop (no watcher, no dispatcher) must NOT release active main leases.
  printf "%s\n" "{\"session_id\":\"s1\",\"stop_hook_active\":false}" | FM_ROOT_OVERRIDE="$1" FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 "$1/bin/fm-turnend-guard.sh" --claude >/dev/null 2>&1
  echo "$?" > "$FM_HOME/blocked.rc"
  [ -e "$FM_HOME/state/.lease-alpha" ] || { echo "lost-on-block" > "$FM_HOME/err"; exit 1; }
  # StopFailure ends the turn even when Stop does not run: main lease is released, branch lease stays.
  : > "$FM_HOME/state/.afk"
  printf "%s\n" "{\"hook_event_name\":\"StopFailure\",\"session_id\":\"s1\"}" | FM_ROOT_OVERRIDE="$1" "$1/bin/fm-claude-stop-autoarm.sh" >/dev/null 2>&1
  [ ! -e "$FM_HOME/state/.lease-alpha" ] || { echo "kept-on-stopfailure" > "$FM_HOME/err"; exit 1; }
  [ -e "$FM_HOME/state/.lease-beta" ] || { echo "dropped-branch" > "$FM_HOME/err"; exit 1; }
  # With no main lease left, a turn end never waits for a guarded action holding the command lock.
  . "$1/bin/fm-wake-lib.sh"
  fm_lock_try_acquire "$FM_HOME/state/.fm-lease-command.lock" || exit 1
  printf "%s\n" "{\"hook_event_name\":\"StopFailure\",\"session_id\":\"s1\"}" | FM_ROOT_OVERRIDE="$1" timeout 10 "$1/bin/fm-claude-stop-autoarm.sh" >/dev/null 2>&1
  [ "$?" -ne 124 ] || { echo "waited-on-lock" > "$FM_HOME/err"; exit 1; }
' _ "$CHECKOUT" || fail "stopfailure / blocked-stop check failed: $(cat "$FM_HOME/err" 2>/dev/null)"
is "$(cat "$FM_HOME/blocked.rc")" 2 "blocked stop should exit 2"
pass "a blocked Stop preserves active main leases while StopFailure releases only main leases"

new_home main-blocked-stop-dispatcher
task alpha
start_service
wait_until "dispatcher to own home for blocked stop test" dispatcher status >/dev/null
# Run both Claude Stop hooks in parallel on a blocked Stop (turn-wait undeclared)
# while the dispatcher owns the home: neither hook may release main's lease.
# shellcheck disable=SC2016 # The inner shell expands these.
FM_ROOT_OVERRIDE="$CHECKOUT" "$TMP_ROOT/harness/claude" -c '
  printf "%s\n" "$$" > "$FM_HOME/state/.lock"
  FM_SUPERVISION_ACTOR=main FM_LEASE_HOLDER_PID="$$" "$1/bin/fm-lease.sh" claim alpha >/dev/null 2>&1 || exit 1
  printf "%s\n" "{\"session_id\":\"s1\",\"stop_hook_active\":false}" | FM_ROOT_OVERRIDE="$1" FM_DISPATCHER_PARK_SECS=10 "$1/bin/fm-claude-stop-autoarm.sh" >/dev/null 2>&1 &
  arm_pid=$!
  printf "%s\n" "{\"session_id\":\"s1\",\"stop_hook_active\":false}" | FM_ROOT_OVERRIDE="$1" "$1/bin/fm-turnend-guard.sh" --claude >/dev/null 2>&1
  echo "$?" > "$FM_HOME/guard-blocked.rc"
  i=0
  while [ ! -f "$FM_HOME/state/dispatch/parked" ] && [ "$i" -lt 100 ]; do sleep 0.05; i=$((i + 1)); done
  [ -f "$FM_HOME/state/dispatch/parked" ] || { echo "arm-did-not-park" > "$FM_HOME/err"; kill "$arm_pid" 2>/dev/null || true; exit 1; }
  [ -e "$FM_HOME/state/.lease-alpha" ] || { echo "lost-on-dispatcher-blocked-stop" > "$FM_HOME/err"; kill "$arm_pid" 2>/dev/null || true; exit 1; }
  kill "$arm_pid" 2>/dev/null || true
  wait "$arm_pid" 2>/dev/null || true
' _ "$CHECKOUT" || fail "dispatcher blocked-stop check failed: $(cat "$FM_HOME/err" 2>/dev/null)"
is "$(cat "$FM_HOME/guard-blocked.rc")" 2 "undeclared turn-wait should block Stop even while dispatcher owns home"
kill -TERM "$service" 2>/dev/null; wait "$service" 2>/dev/null || true
pass "a blocked Stop in a dispatcher-owned home keeps main leases when both Stop hooks run"
