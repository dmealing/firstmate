#!/usr/bin/env bash
# Behavior tests for the dispatcher service and its decision worker: which rows
# become which events, who owns a row, the caps, the per-task lock, and news.
# fm-dispatcher-recovery.test.sh covers retries and crashes.
set -u

# shellcheck source=tests/dispatcher-helpers.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/dispatcher-helpers.sh"

# --- one event ----------------------------------------------------------------
new_home one
say_status alpha 'done [at=1]: built it'
dispatcher once || fail "a pass with one event failed"
is "$(engine_calls)" 1 "one event is one conversation"
is "$(queued)" 0 "the decided row is acknowledged"
is "$(event_count)" 0 "the finished event leaves no record"
is "$(journal | jq -r '.task + " " + .verdict + " " + .summary')" 'alpha routine nothing to do yet' "the journal holds the decision"
assert_contains "$(cat "$FM_HOME/engine/1")" 'built it' "the message carries the new status line"
assert_contains "$(cat "$FM_HOME/engine/1.d/actor")" 'decision ' "the conversation runs as the decision actor"
[ ! -e "$FM_HOME/page.log" ] || fail "a routine decision told the captain"
dispatcher once || fail "an empty pass failed"
is "$(engine_calls)" 1 "nothing queued starts nothing"
pass "one wake becomes one conversation, one journal line, and an acknowledgement"

new_home burst
say_status alpha 'working [at=1]: half way'
say_status alpha 'done [at=2]: built it'
say_status beta 'done [at=2]: tested it'
wake heartbeat fleet 'heartbeat'
wake heartbeat fleet 'heartbeat'
dispatcher once || fail "a burst pass failed"
dispatcher once || fail "the second burst pass failed"
is "$(engine_calls)" 3 "two tasks and the heartbeats are three conversations"
is "$(queued)" 0 "every row of the burst is acknowledged"
is "$(journal | jq -s '[.[] | select(.task == "alpha") | .wakes[]] | length')" 2 "one decision answers for both rows of its task"
pass "all rows of one task are one event, and so are the heartbeats"

new_home free
say_status alpha 'working [at=1]: half way'
dispatcher once || fail "a pass with progress only failed"
is "$(engine_calls)$(queued)$(journal_count)" 000 "progress is acknowledged with no conversation and no journal line"
say_status alpha 'done [at=2] [for=captain] [class=outcome]: The report is ready'
dispatcher once || fail "a pass with a captain outcome failed"
is "$(engine_calls)" 0 "a tagged captain outcome needs no conversation"
assert_contains "$(cat "$FM_HOME/page.log")" 'The report is ready' "the outcome is on Quarterdeck"
is "$(journal | jq -r .verdict)" captain "and in the journal"
say_status alpha 'needs-decision [key=color] [at=3] [for=captain]: Blue or green?'
dispatcher once || fail "a pass with a question failed"
is "$(engine_calls)" 1 "a question goes to a conversation, which files it as a hold"
pass "events the router can settle spend no conversation"

# --- a line written for the captain ---------------------------------------------
merged='done [key=merged-alpha] [at=5] [for=captain] [class=outcome]: merged alpha https://example.test/pull/7 yolo'
new_home tagged
task alpha "$merged"
say_status alpha 'done [at=6]: child gamma done: tidied up'
dispatcher once || fail "a pass with a tagged merge line failed"
is "$(engine_calls)" 1 "the untagged line beside it still takes a conversation"
assert_contains "$(cat "$FM_HOME/page.log")" 'merged alpha https://example.test/pull/7' "a routine answer cannot keep the merge from the captain"
is "$(journal | jq -r '.verdict + ": " + .summary + " / " + .captain')" \
  'captain: nothing to do yet / merged alpha https://example.test/pull/7 yolo' "the journal has the decision and the words told"
echo captain > "$FM_HOME/stub-mode"
task alpha "${merged//7/8}"
say_status alpha 'done [at=8]: child gamma done: tidied up'
dispatcher once || fail "a pass with other news failed"
assert_contains "$(tail -n 1 "$FM_HOME/page.log")" 'The fix is ready for review' "the answer's own words are told"
assert_contains "$(tail -n 1 "$FM_HOME/page.log")" 'pull/8' "and so is the merge they left out"
echo fail > "$FM_HOME/stub-mode"
task alpha "${merged//7/9}"
say_status alpha 'done [at=9]: child gamma done: tidied up'
for _ in 1 2 3 4 5 6; do dispatcher once || true; done
echo silent > "$FM_HOME/stub-mode"
rm -f "$S/dispatch/engine-failures"
for _ in 1 2 3; do dispatcher once || true; done
is "$(journal | tail -n 1 | jq -r .verdict)" failed "two tries without a decision are a failed handling"
assert_contains "$(tail -n 1 "$FM_HOME/page.log")" 'pull/9' "which tells the merge as well"
rm -f "$FM_HOME/page.log"
say_status alpha 'working [at=10] [for=captain] [class=progress]: The import is running'
dispatcher once || fail "a pass with tagged progress failed"
assert_contains "$(cat "$FM_HOME/page.log")" 'The import is running' "a tagged line of a record-only event is told too"
say_status alpha 'working [at=11]: quoting [for=captain] in the note'
dispatcher once || fail "a pass with a quoted tag failed"
is "$(grep -c . "$FM_HOME/page.log")" 1 "a tag quoted in a note is not a tag"
pass "a line tagged for the captain is told whatever the model answers"

# --- a captain hold whose date arrived ---------------------------------------------
new_home due
wake check captain-hold-due:renewal:2026-12-01 'check: captain hold renewal recheck due 2026-12-01'
dispatcher once || fail "a pass with a due hold failed"
is "$(engine_calls) $(queued) $(journal_count)" '1 0 1' "a due hold takes one conversation, which is journaled"
assert_contains "$(cat "$FM_HOME/engine/1")" 'captain hold renewal recheck due 2026-12-01' "the conversation is told which hold and date"
is "$(journal | jq -r '.task + " " + .verdict')" 'renewal routine' "the decision is recorded on the held task"
[ ! -e "$FM_HOME/page.log" ] || fail "a hold found settled was announced: $(cat "$FM_HOME/page.log")"
echo captain > "$FM_HOME/stub-mode"
wake check captain-hold-due:renewal:2026-12-08 'check: captain hold renewal recheck due 2026-12-08'
dispatcher once || fail "a pass with a hold due again failed"
is "$(engine_calls) $(grep -c 'ready for review' "$FM_HOME/page.log")" '2 1' "a hold that still stands reaches the captain by the decision"
echo silent > "$FM_HOME/stub-mode"
wake check captain-hold-due:renewal:2026-12-15 'check: captain hold renewal recheck due 2026-12-15'
for _ in 1 2 3; do dispatcher once || true; done
is "$(journal | tail -n 1 | jq -r .verdict)" failed "a due hold nobody decided is a failed handling"
assert_contains "$(tail -n 1 "$FM_HOME/page.log")" 'recheck due 2026-12-15' "which is shown, never closed in silence"
pass "a captain hold that comes due is checked by a decision, never closed by script"

new_home settle
say_status alpha 'done [at=1]: built it'
FM_DISPATCHER_SETTLE_SECS=600 dispatcher once || fail "a pass inside the settle time failed"
is "$(engine_calls) $(queued)" '0 1' "a fresh row waits for the rest of its burst"
pass "a burst settles before its event is made"

new_home progress
printf 'kind=secondmate\n' > "$S/mate.meta"
say_status mate 'working [at=1]: the importer fails on every file since Tuesday'
dispatcher once || fail "a pass with a second mate's line failed"
is "$(engine_calls)" 1 "a second mate's untagged progress may hold news, so a conversation reads it"
say_status mate 'done [key=child-pr-x] [for=none] [class=progress] [at=2]: child x PR ready: https://example.test/pull/1'
dispatcher once || fail "a pass with a tagged second-mate line failed"
is "$(engine_calls) $(queued)" '1 0' "a line its writer tagged as pure progress needs none"
pass "a second mate's lines go to a conversation unless tagged as progress"

# --- what a decision is told, and its bound ---------------------------------------
new_home told
long=$(printf 'word %.0s' $(seq 1 100))
echo captain > "$FM_HOME/stub-mode"
say_status alpha "done [at=1]: $long and the last words"
dispatcher once || fail "the first pass failed"
assert_contains "$(cat "$FM_HOME/engine/1")" 'and the last words' "a 500-character status line reaches the conversation whole"
say_status alpha "blocked [at=2]: $(printf 'word %.0s' $(seq 1 500))hidden words"
dispatcher once || fail "the second pass failed"
message=$(cat "$FM_HOME/engine/2")
assert_not_contains "$message" 'hidden words' "a line past the limit is cut"
assert_contains "$message" "more characters, in line 2 of $S/alpha.status]" "the cut says how much is missing and where it is"
assert_contains "$message" 'What the captain was last told on this task' "the card has the told section"
assert_contains "$message" 'The fix is ready for review: https://example.test/pull/1' "with the words the captain got"
assert_contains "$message" 'alpha (captain told): The fix is ready' "and the state card says so too"
pass "a decision sees whole lines, marked cuts, and what the captain was told"

new_home capped
echo capped > "$FM_HOME/stub-mode"
say_status alpha 'done [at=1]: built it'
FM_DECISION_MAX_TURNS=7 dispatcher once || fail "a pass with a capped conversation failed"
assert_contains "$(cat "$FM_HOME/engine/1.d/args")" '--max-turns 7' "the conversation is started with its bound"
assert_contains "$(cat "$FM_HOME/engine/1.d/args")" 'Bash(*quota* override*)' "and may not lift a quota limit"
assert_contains "$(cat "$FM_HOME/engine/1.d/args")" 'Bash(*fm-update.sh*)' "and may not run fleet updates"
assert_contains "$(cat "$FM_HOME/engine/1.d/args")" 'Bash(*fm-secondmate-restart.sh*)' "and may not restart a live second mate"
assert_contains "$(cat "$FM_HOME/engine/1.d/args")" 'Bash(*fm-remote-secondmate-relaunch.sh*)' "and may not relaunch a remote second mate"
decision_authority=$(bash "$ROOT/bin/fm-branch-prompt.sh" --decision | awk '/^# Authority$/{on=1;next} /^# /{if(on)exit} on')
assert_contains "$decision_authority" 'bin/fm-update.sh' "decision Authority section bars fleet updates"
assert_contains "$decision_authority" 'bin/fm-control.sh' "decision Authority section bars second-mate control relaunch/exit"
assert_contains "$decision_authority" 'report that an update is available' "decision Authority section states the report-an-update rule"
assert_contains "$decision_authority" 'steer any home or task other than the one this event concerns' "decision Authority section states the steer-only-this-event rule"
assert_contains "$decision_authority" 'several homes' "decision Authority section bars messaging several homes"
assert_contains "$(cat "$FM_HOME/engine/2.d/args")" '--max-turns 1' "a capped conversation gets one closing call"
is "$(engine_calls) $(queued)" '2 0' "and the event is finished by it"
is "$(journal | jq -r '.verdict + " " + .started[0] + " " + (.attempts | tostring) + " " + (.woke | type)')" 'captain asked for a rebuild 1 number' \
  "the journal has what it did, in one try, and the wake time"
assert_contains "$(cat "$FM_HOME/page.log")" 'The import is half done.' "the captain hears what was left"
pass "a conversation that uses up its calls still ends in one decision"

# --- news ---------------------------------------------------------------------
new_home news
echo captain > "$FM_HOME/stub-mode"
touch "$FM_HOME/page-down"
say_status alpha 'done [at=1]: fixed'
dispatcher once || fail "a pass with the page down failed"
is "$(queued) $(journal_count)" '0 1' "an unreachable page does not hold up the event"
[ -n "$(ls "$S/dispatch/outbox")" ] || fail "undelivered news was not kept"
rm "$FM_HOME/page-down"
dispatcher once || fail "the pass after the page came back failed"
is "$(grep -c 'ready for review' "$FM_HOME/page.log")" 1 "the news is delivered once"
is "$(ls "$S/dispatch/outbox")" '' "delivered news leaves the outbox"
pass "news reaches Quarterdeck, and waits while the page is down"

# --- ownership of a row ---------------------------------------------------------
new_home claimed
say_status alpha 'done [at=1]: built it'
bash "$ROOT/bin/fm-wake-drain.sh" > /dev/null 2>&1 || fail "the live session could not drain"
dispatcher once || fail "a pass beside a claimed row failed"
is "$(engine_calls) $(queued)" '0 1' "a row the live session drained is left to it"
FM_DISPATCHER_CLAIM_SECS=0 dispatcher once || fail "the pass after the claim lapsed failed"
is "$(engine_calls) $(queued)" '1 0' "a claim that was never acknowledged lapses"
pass "a row belongs to the live session or to the dispatcher, never both"

new_home held
echo held > "$FM_HOME/stub-mode"
for t in alpha beta gamma; do say_status "$t" "done [at=1]: $t"; done
dispatcher once & runner=$!
wait_until "two decisions" test -e "$FM_HOME/engine/2.d/started"
sleep 1
is "$(engine_calls)" 2 "a home runs two decisions at once"
drained=$(bash "$ROOT/bin/fm-wake-drain.sh" 2>&1)
assert_not_contains "$drained" 'WAKE_ACK_REQUIRED' "the live session is handed nothing while the dispatcher runs"
decision run "$(basename "$(dirname "$(grep -lx alpha "$S"/dispatch/events/*/task)")")"
is $? 75 "a second worker leaves a running event alone"
say_status alpha 'blocked [at=2]: the build broke'
bash "$ROOT/bin/fm-dispatcher.sh" once 2>/dev/null
is $? 1 "a home has one dispatcher"
touch "$FM_HOME/release"
wait "$runner"
is "$(queued)" 2 "a line written during a decision, and the third task, are still queued"
dispatcher once || fail "the follow-on pass failed"
is "$(engine_calls) $(queued)" '4 0' "each then gets its own conversation"
assert_contains "$(cat "$FM_HOME"/engine/[34])" 'the build broke' "the later line is shown to the later conversation"
pass "one decision a task, two a home, and no row handled twice"

new_home go-live
echo merge > "$FM_HOME/stub-mode"
echo 'bin/fm-merge-local.sh alpha' > "$FM_HOME/stub-ran"
say_status alpha 'done [at=1]: built it'
FM_DISPATCHER_MAX=0 dispatcher once
dispatcher once || fail "a pass that merges failed"
assert_contains "$(followup list)" '(alpha): The change of alpha was merged and no go-live step was recorded' "a merge with no go-live step leaves a follow-up"
is "$(journal | jq -r '.go_live // "none"')" none "and the journal claims none"
echo live > "$FM_HOME/stub-mode"
new_home go-live-done
echo live > "$FM_HOME/stub-mode"
echo 'bin/fm-merge-local.sh alpha' > "$FM_HOME/stub-ran"
say_status alpha 'done [at=1]: built it'
dispatcher once || fail "a pass that merges and goes live failed"
is "$(followup list)$(journal | jq -r .go_live)" 'installed, restarted and checked' "a recorded go-live step is journaled and needs no follow-up"
new_home go-live-other
echo merge > "$FM_HOME/stub-mode"
say_status alpha 'done [at=1]: built it'
dispatcher once || fail "a pass beside another actor's merge failed"
is "$(followup list)" '' "a landing this decision did not make is not its to finish"
pass "a decision that merges does the go-live step or leaves it as a follow-up"

new_home limits
mkdir -p "$FM_HOME/projects/demo"
git -C "$FM_HOME/projects/demo" init -q
printf 'demo 2\n' > "$FM_HOME/config/project-capacity"
say_status alpha 'done [at=1]: built it'
dispatcher once || fail "a pass with a declared limit failed"
assert_contains "$(sed -n '/^# START LIMITS/,/^# /p' "$FM_HOME/engine/1")" 'demo: 0 of 2 places held' "the decision is shown the project's cap"
new_home no-limits
say_status alpha 'done [at=1]: built it'
dispatcher once || fail "a pass with no declared limit failed"
case "$(cat "$FM_HOME/engine/1")" in *'# START LIMITS'*) fail "limits were shown where none are declared" ;; esac
pass "a declared project cap is shown before the decision"

new_home slots
say_status alpha 'done [at=1]: built it'
mkdir -p "$TMP_ROOT/busy-slots"
# A slot is held by a live process, so hold the only one from this shell.
bash -c '. "$1/bin/fm-wake-lib.sh"; fm_lock_try_acquire "$2/slot-1" && : > "$2/ready" && while [ ! -e "$2/go" ]; do sleep 0.1; done; fm_lock_release "$2/slot-1"' \
  _ "$ROOT" "$TMP_ROOT/busy-slots" & holder=$!
wait_until "the slot to be taken" test -e "$TMP_ROOT/busy-slots/ready"
FM_DISPATCHER_SLOTS=1 FM_DISPATCHER_SLOT_DIR="$TMP_ROOT/busy-slots" dispatcher once || fail "a pass with no free slot failed"
is "$(engine_calls) $(queued)" '0 1' "no decision starts while the machine's slots are taken"
is "$(find "$S/dispatch/events" -name attempts)" '' "waiting for a slot uses up no try"
touch "$TMP_ROOT/busy-slots/go"
wait "$holder"
rm -f "$S"/dispatch/events/*/not-before
FM_DISPATCHER_SLOTS=1 FM_DISPATCHER_SLOT_DIR="$TMP_ROOT/busy-slots" dispatcher once || fail "the pass with a free slot failed"
is "$(engine_calls) $(queued)" '1 0' "it starts once a slot is free"
pass "decisions across homes share the machine's slots"

new_home noted
{ printf 'The captain replied on Quarterdeck to this notice. The reply is an instruction: act on it.\n\n'; printf "The captain's words: rebuild it %s and tell me\n" "$(printf 'x%.0s' $(seq 120))"; } \
  | bash "$ROOT/bin/fm-inbox.sh" note - >/dev/null || fail "could not leave a captain note"
note=$(basename "$S"/inbox/*.note .note)
dispatcher once || fail "a pass with a captain note failed"
is "$(engine_calls) $(queued)" '1 0' "a captain note is one conversation"
assert_contains "$(cat "$FM_HOME/engine/1")" 'xxx and tell me' "the conversation reads the captain's whole note, not its first words"
assert_contains "$(cat "$FM_HOME/engine/1")" "drain --ack $note" "and is told how to mark it handled"
pass "a decision reads a captain note in full"

new_home leased
task alpha
sleep 60 & holder=$!
echo "$holder" > "$S/.lock"
FM_SUPERVISION_ACTOR=main FM_LEASE_HOLDER_PID=$holder bash "$ROOT/bin/fm-lease.sh" claim alpha >/dev/null 2>&1 || fail "main could not lease the task"
say_status alpha 'done [at=1]: built it'
dispatcher once || fail "a pass beside a leased task failed"
is "$(engine_calls) $(queued)" '0 1' "a task another actor holds is not decided"
FM_SUPERVISION_ACTOR=main FM_LEASE_HOLDER_PID=$holder bash "$ROOT/bin/fm-lease.sh" release alpha >/dev/null 2>&1
kill "$holder" 2>/dev/null
rm -f "$S/.lock"
rm -f "$S"/dispatch/events/*/not-before
dispatcher once || fail "the pass after the lease failed"
is "$(engine_calls) $(queued)" '1 0' "it is decided once the lease is gone"
pass "a decision respects the task's lease"

# --- stalled notice -----------------------------------------------------------
new_home stalled-mid-pass
say_status beta 'working [at=1]: half way'
bash "$ROOT/bin/fm-wake-drain.sh" > /dev/null 2>&1 || fail "the live session could not drain beta"
task beta 'done [at=2] [for=captain] [class=outcome]: beta done'
say_status alpha 'done [at=1]: built it'
FM_DISPATCHER_MAX=0 dispatcher once || fail "could not create alpha event"
alpha_dir=$(dirname "$(grep -lx alpha "$S"/dispatch/events/*/task)")
alpha_id=$(basename "$alpha_dir")
echo held > "$FM_HOME/stub-mode"
decision run "$alpha_id" >/dev/null 2>&1 & alpha_pid=$!
wait_until "alpha decision to start" test -e "$FM_HOME/engine/1.d/started"
mkdir -p "$FM_HOME/hookbin"
cat > "$FM_HOME/hookbin/firstmate-quarterdeck" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = add ] && [ -d "$alpha_dir" ]; then
  echo decide > "$FM_HOME/release"
  i=0
  while [ -d "$alpha_dir" ] && [ "\$i" -lt 200 ]; do
    sleep 0.05
    i=\$((i + 1))
  done
  [ ! -d "$alpha_dir" ] && : > "$FM_HOME/removed-mid-pass"
fi
exec "$FAKEBIN/firstmate-quarterdeck" "\$@"
SH
chmod +x "$FM_HOME/hookbin/firstmate-quarterdeck"
PATH="$FM_HOME/hookbin:$PATH" FM_DISPATCHER_CLAIM_SECS=0 dispatcher once || fail "pass with mid-pass folder removal failed"
wait "$alpha_pid" || fail "alpha decision failed"
[ -e "$FM_HOME/removed-mid-pass" ] || fail "alpha folder was not removed mid-pass"
decision flush || fail "flush failed"
[ ! -e "$S/dispatch/stalled" ] || fail "a folder removed mid-pass raised the stalled marker"
assert_not_contains "$(cat "$FM_HOME/page.log")" 'not looked at' "a folder removed mid-pass raised a false stalled notice"

new_home stalled-bad-queue
say_status alpha 'done [at=1]: built it'
FM_DISPATCHER_MAX=0 dispatcher once || fail "could not create event"
ev_dir=$(dirname "$(grep -lx alpha "$S"/dispatch/events/*/task)")
rm -f "$ev_dir/queue"
FM_DISPATCHER_MAX=0 dispatcher once || fail "pass with missing queue file failed"
[ ! -e "$S/dispatch/stalled" ] || fail "a missing queue file counted as waiting since epoch 0"
: > "$ev_dir/queue"
FM_DISPATCHER_MAX=0 dispatcher once || fail "pass with empty queue file failed"
[ ! -e "$S/dispatch/stalled" ] || fail "an empty queue file counted as waiting since epoch 0"
printf 'not-an-epoch\t1\tsignal\talpha.status\tsignal: alpha.status\n' > "$ev_dir/queue"
FM_DISPATCHER_MAX=0 dispatcher once || fail "pass with non-numeric queue time failed"
[ ! -e "$S/dispatch/stalled" ] || fail "a non-numeric queue time counted as waiting since epoch 0"
printf '0\t1\tsignal\talpha.status\tsignal: alpha.status\n' > "$ev_dir/queue"
FM_DISPATCHER_MAX=0 dispatcher once || fail "pass with zero queue time failed"
[ ! -e "$S/dispatch/stalled" ] || fail "a zero queue time counted as waiting since epoch 0"
printf '1\t1\tsignal\talpha.status\tsignal: alpha.status\n' > "$ev_dir/queue"
chmod 000 "$ev_dir/queue"
if [ ! -r "$ev_dir/queue" ]; then
  FM_DISPATCHER_MAX=0 dispatcher once || fail "pass with unreadable queue file failed"
  [ ! -e "$S/dispatch/stalled" ] || fail "an unreadable queue file counted as waiting since epoch 0"
fi
chmod 600 "$ev_dir/queue"
decision flush || fail "flush failed"
[ ! -e "$FM_HOME/page.log" ] || fail "missing or unreadable queue times raised a notice: $(cat "$FM_HOME/page.log")"

new_home stalled-real-wait
say_status alpha 'done [at=1]: built it'
FM_DISPATCHER_MAX=0 dispatcher once || fail "could not create event"
ev_dir=$(dirname "$(grep -lx alpha "$S"/dispatch/events/*/task)")
old_epoch=$(($(date +%s) - 1801))
awk -F '\t' -v OFS='\t' -v ts="$old_epoch" 'NR == 1 { $1 = ts } { print }' "$ev_dir/queue" > "$ev_dir/queue.tmp"
mv -f "$ev_dir/queue.tmp" "$ev_dir/queue"
FM_DISPATCHER_MAX=0 dispatcher once || fail "pass with real stalled wait failed"
decision flush || fail "flush failed"
[ -e "$S/dispatch/stalled" ] || fail "a real wait over 30 minutes did not set the stalled marker"
assert_contains "$(cat "$FM_HOME/page.log")" 'Firstmate has not looked at 1 events for over half an hour' "a real wait over 30 minutes did not raise the stalled notice"
pass "a removed folder or missing queue time never raises a stalled notice, while a real wait over 30 minutes does"
