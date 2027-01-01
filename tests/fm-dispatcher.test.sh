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

new_home tagged-data-path
mkdir -p "$FM_HOME/data/alpha" "$FM_HOME/shots"
printf 'Findings.\n' > "$FM_HOME/data/alpha/report.md"
echo text > "$FM_HOME/stub-mode"
echo 'DECISION {"verdict":"captain","summary":"pick","captain":"Pick a way.","kind":"question","asks":{"question":"Which way?","options":[{"choice":"Option A","consequence":"ships A"},{"choice":"Option B","consequence":"ships B"}],"recommend":"Option A","task":""},"started":[],"follow_ups":[]}' > "$FM_HOME/stub-text"
say_status alpha 'needs-decision [at=1] [for=captain]: see data/alpha/report.md and shots/home.png at https://example.test/shots/home.png'
dispatcher once || fail "a question with a tagged local path failed"
held=$(cat "$FM_HOME/data/backlog.md")
assert_contains "$held" 'Option A' "a tagged line naming a local file kept the question from being held"
assert_contains "$(cat "$FM_HOME/page.log")" 'see (local file) and (local file) at https://example.test/shots/home.png' "local paths were not masked, or a web link was"
is "$(find "$S/dispatch/outbox" -name '*.json' | wc -l | tr -d ' ')" 0 "the question is not left unheld"
pass "a tagged line naming local files or pictures never keeps a question from being held"

new_home separate-retry
task alpha
hold_action() { bash "$ROOT/bin/fm-captain-hold.sh" hold "$@" --needs action --no-follow-ups --repo demo >/dev/null || fail "setup hold failed"; }
hold_action alpha --title 'Alpha' --reason 'approve alpha'
hold_action other-call --title 'Other' --reason 'approve other' --origin alpha
FM_STATE_OVERRIDE="$S" bash -c '. "$1/bin/fm-dispatcher-lib.sh"; fm_dispatch_news "$2" q1 "Which way?" "Which way?" "$3"' _ "$ROOT" "$S" \
  '{"kind":"question","task":"alpha","asks":{"question":"Which way?","options":[{"choice":"A","consequence":"ships A"},{"choice":"B","consequence":"ships B"}],"recommend":"A","task":"alpha","documents":[]}}' \
  || fail "could not queue a question"
FM_STATE_OVERRIDE="$S" bash -c '. "$1/bin/fm-wake-lib.sh"; fm_lock_try_acquire "$2" && : > "$3" && exec sleep 60' \
  _ "$ROOT" "$S/.control-ask-q1.lock" "$FM_HOME/locked" &
blocker=$!
wait_until "the blocking lock" test -e "$FM_HOME/locked"
set -m
decision flush >/dev/null 2>&1 &
killed=$!
set +m
wait_until "the recorded target" grep -q '"target"' "$S/dispatch/outbox/q1.json"
kill -KILL -- "-$killed"
kill "$blocker"
wait "$killed" "$blocker" 2>/dev/null || true
decision flush || fail "the retry after a killed run failed"
assert_contains "$(cat "$FM_HOME/data/backlog.md")" 'ask-q1' "the retry dropped a separate question"
pass "a run killed during a hold repeats it as the same separate question"

new_home burst
say_status alpha "working [at=1]: half way\\"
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
is "$(journal | tail -n 1 | jq -r .verdict)" captain "two tries without a decision still tell a tagged line"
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
is "$(journal | tail -n 1 | jq -r .verdict)" routine "a due hold nobody decided goes to the live firstmate"
assert_contains "$(cat "$S"/dispatch/live.inbox/*.msg)" 'recheck due 2026-12-15' "which is handed over, never closed in silence"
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
assert_contains "$(bash "$ROOT/bin/fm-branch-prompt.sh" --decision)" "attach every such picture, as \`image:<label>=<path>\` in \`asks.documents\`" \
  "a decision is told to attach the pictures its question is about"
decision_authority=$(bash "$ROOT/bin/fm-branch-prompt.sh" --decision | awk '/^# Authority$/{on=1;next} /^# /{if(on)exit} on')
assert_contains "$decision_authority" 'bin/fm-update.sh' "decision Authority section bars fleet updates"
assert_contains "$decision_authority" 'bin/fm-control.sh' "decision Authority section bars second-mate control relaunch/exit"
assert_contains "$decision_authority" 'report that an update is available' "decision Authority section states the report-an-update rule"
assert_contains "$decision_authority" 'steer any home or task other than the one this event concerns' "decision Authority section states the steer-only-this-event rule"
assert_contains "$decision_authority" 'several homes' "decision Authority section bars messaging several homes"
assert_contains "$decision_authority" 'reconcile close' "decision Authority section states the open captain card rule"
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
printf 'demo 2\nharness/gemini+agy 3\n' > "$FM_HOME/config/project-capacity"
say_status alpha 'done [at=1]: built it'
dispatcher once || fail "a pass with a declared limit failed"
assert_contains "$(sed -n '/^# START LIMITS/,/^# /p' "$FM_HOME/engine/1")" 'demo: 0 of 2 places held' "the decision is shown the project's cap"
assert_contains "$(cat "$FM_HOME/engine/1")" 'Workers on gemini or agy, all projects and homes together: 0 of 3 places held' "and the worker tool limit"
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
assert_contains "$(cat "$S/inbox/.replies/$note")" 'No answer yet; this note is still open and will be looked at again' "an answerless decision marks the note owed instead of settling it with the summary"
[ -f "$S/inbox/.replies/$note.owed" ] || fail "the owed marker is missing"
[ -f "$S/inbox/handled/$note.note" ] || fail "an owed note was left waiting"
pass "a decision reads a captain note in full, and an answerless decision leaves it owed"

leave_note() {  # [<note args>...]: sets $note
  bash "$ROOT/bin/fm-inbox.sh" note "$@" 'Please check on task alpha' >/dev/null || fail "could not leave a note"
  note=$(basename "$S"/inbox/*.note .note)
}
new_home note-owed
leave_note
dispatcher once || fail "a pass with an answerless decision failed"
# The owed note is raised again by the recheck, and a later decision carrying
# the captain's words settles it over the stub.
old_at=$(date -u -d "@$(($(date +%s) - 1000))" +%Y-%m-%dT%H:%M:%SZ)
sed -i "s/^at=.*/at=$old_at/" "$S/inbox/handled/$note.note"
raised=$("$ROOT/bin/fm-inbox.sh" recheck) || fail "the recheck should succeed"
assert_contains "$raised" "fuller answer owed" "the owed note is raised again on the check lane"
echo captain > "$FM_HOME/stub-mode"
dispatcher once || fail "the settling pass failed"
assert_contains "$(cat "$S/inbox/.replies/$note.r2")" 'The fix is ready for review' "the captain's words settle the note"
[ ! -f "$S/inbox/.replies/$note.owed" ] || fail "the owed marker outlived the answer"
assert_contains "$(cat "$FM_HOME/engine/2")" 'Please check on task alpha' "the later decision reads the handled note's full body"
assert_contains "$(cat "$FM_HOME/engine/2")" 'taken up once before' "the later decision is told the note was taken up before"
case "$(cat "$FM_HOME/engine/1")" in *'taken up once before'*) fail "a new note was called taken up before" ;; esac
pass "an owed note is raised again, and the captain's words settle it"

new_home note-failed-decision
echo fail > "$FM_HOME/stub-mode"
leave_note
for _ in 1 2 3; do dispatcher once || true; done
is "$(engine_calls)" 2 "two unusable engine results are the event's two tries"
is "$(journal | tail -n 1 | jq -r .verdict)" routine "nothing is asked of the captain after them"
assert_contains "$(cat "$S"/dispatch/live.inbox/*.msg)" "Answer captain note $note with bin/fm-inbox.sh reply." "the live firstmate is asked to answer the note"
assert_contains "$(cat "$S/inbox/.replies/$note")" 'No answer yet' "the note says it is still open"
[ -f "$S/inbox/.replies/$note.owed" ] || fail "the hand-over settled its note"
[ -f "$S/inbox/handled/$note.note" ] || fail "an owed note was left waiting"
# The owed note is raised again by the recheck, and a later real answer settles
# it over that stub.
old_at=$(date -u -d "@$(($(date +%s) - 1000))" +%Y-%m-%dT%H:%M:%SZ)
sed -i "s/^at=.*/at=$old_at/" "$S/inbox/handled/$note.note"
raised=$("$ROOT/bin/fm-inbox.sh" recheck) || fail "the recheck should succeed"
assert_contains "$raised" "fuller answer owed" "the owed note is raised again on the check lane"
echo captain > "$FM_HOME/stub-mode"
dispatcher once || fail "the settling pass failed"
assert_contains "$(cat "$S/inbox/.replies/$note.r2")" 'The fix is ready for review' "a later real answer settles the note"
[ ! -f "$S/inbox/.replies/$note.owed" ] || fail "the owed marker outlived the answer"
pass "a note nobody decided stays owed, and a later real answer settles it"

new_home note-told
echo captain > "$FM_HOME/stub-mode"
leave_note
dispatcher once || fail "a pass with a captain note failed"
assert_contains "$(cat "$S/inbox/.replies/$note")" 'The fix is ready for review' "the reply holds the captain's words"
[ ! -s "$FM_HOME/page.log" ] || fail "an answer the reply already gives was sent as news too"
pass "an answered note is not repeated as news"

new_home note-automatic
echo captain > "$FM_HOME/stub-mode"
leave_note --request-id watcher.1
dispatcher once || fail "a pass with an automatic note failed"
[ -f "$S/inbox/.replies/$note" ] && [ -f "$S/inbox/handled/$note.note" ] || fail "an automatic note was not settled"
assert_contains "$(cat "$FM_HOME/page.log")" 'The fix is ready for review' "its news still reaches the captain"
pass "an automatic sender's note keeps its news"

for sender in answer.1 notice.1 topic.1; do
  new_home "note-${sender%.*}"
  echo captain > "$FM_HOME/stub-mode"
  leave_note --request-id "$sender"
  dispatcher once || fail "a pass with a note from $sender failed"
  [ -f "$S/inbox/.replies/$note" ] || fail "the note from $sender got no reply"
  is "$(cat "$FM_HOME/page.log" 2>/dev/null | grep -c 'The fix is ready for review')" "$([ "$sender" = topic.1 ] && echo 0 || echo 1)" "news cards for a note from $sender"
done
pass "answers to notice and answer notes keep their news card, and topic notes do without"

new_home note-replied
echo captain > "$FM_HOME/stub-mode"
leave_note
bash "$ROOT/bin/fm-inbox.sh" reply "$note" 'I answered this myself' >/dev/null || fail "could not reply"
dispatcher once || fail "a pass with an answered note failed"
assert_contains "$(cat "$S/inbox/.replies/$note")" 'I answered this myself' "a reply already published stands"
[ -f "$S/inbox/handled/$note.note" ] || fail "a note with a reply was not acknowledged"
assert_contains "$(cat "$FM_HOME/page.log")" 'The fix is ready for review' "words the reply lacks are still sent"
pass "a note that already has its reply is not answered twice"

new_home note-stubbed
echo captain > "$FM_HOME/stub-mode"
leave_note
bash "$ROOT/bin/fm-inbox.sh" reply --more-coming "$note" 'routing to the team' >/dev/null \
  || fail "stub reply failed"
dispatcher once || fail "a pass with a stubbed note failed"
assert_contains "$(cat "$S/inbox/.replies/$note.r2")" 'The fix is ready for review' \
  "the decision's answer is published over the stub"
[ ! -f "$S/inbox/.replies/$note.owed" ] || fail "publishing over the stub settles the owed answer"
[ -f "$S/inbox/handled/$note.note" ] || fail "the answered note was not acknowledged"
[ ! -s "$FM_HOME/page.log" ] || fail "an answer the reply already gives was sent as news too"
pass "a stubbed note is answered by publishing over the stub"

new_home note-failed
leave_note
mkdir -p "$S/inbox"
: > "$S/inbox/.replies"
dispatcher once 2>/dev/null
is "$(engine_calls) $(queued) $(journal_count)" '1 1 0' "a reply that failed leaves its event open"
[ -f "$S/inbox/$note.note" ] || fail "a note without a reply was acknowledged"
rm -f "${S:?}/inbox/.replies" "$S"/dispatch/events/*/not-before
dispatcher once || fail "the pass after a failed reply failed"
is "$(engine_calls) $(queued) $(journal_count)" '1 0 1' "it is answered later with no second conversation"
[ -f "$S/inbox/.replies/$note" ] && [ -f "$S/inbox/handled/$note.note" ] || fail "the retry did not settle the note"
pass "a reply that failed is tried again"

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
assert_not_contains "$(cat "$FM_HOME/page.log")" 'usage limit' "a healthy engine must not be blamed for usage limit"
pass "a removed folder or missing queue time never raises a stalled notice, while a real wait over 30 minutes does"

# --- claimed-task stall: record refusal, backoff, prompt run, real stalled cause ---
new_home lease-backoff
task alpha
sleep 60 & holder=$!
echo "$holder" > "$S/.lock"
claimed_at=$(($(date +%s) - 600))
printf 'main\t%s\t%s\n' "$holder" "$claimed_at" > "$S/.lease-alpha"
say_status alpha 'done [at=1]: built it'
dispatcher once || fail "first refused pass failed"
is "$(engine_calls) $(queued)" '0 1' "a claimed task starts no engine call"
ev_dir=$(dirname "$(grep -lx alpha "$S"/dispatch/events/*/task)")
[ ! -e "$ev_dir/attempts" ] || fail "a refused lease claim counted an engine attempt"
[ -f "$ev_dir/lease-refused" ] || fail "a refused lease claim was discarded instead of recorded"
is "$(jq -r '.holder' "$ev_dir/lease-refused")" main "recorded lease holder"
is "$(jq -r '.pid' "$ev_dir/lease-refused")" "$holder" "recorded lease holder pid"
is "$(jq -r '.since' "$ev_dir/lease-refused")" "$claimed_at" "recorded lease claim time"
[ "$(jq -r '.age' "$ev_dir/lease-refused")" -ge 600 ] || fail "recorded lease age is too small: $(cat "$ev_dir/lease-refused")"
is "$(jq -r '.count' "$ev_dir/lease-refused")" 1 "recorded first refusal count"
assert_contains "$(cat "$S/dispatch/worker.log")" "holder=main pid=$holder" "worker log recorded holder and pid"
delay=$(( $(cat "$ev_dir/not-before") - $(date +%s) ))
[ "$delay" -ge 15 ] && [ "$delay" -le 25 ] || fail "first lease backoff was ${delay}s, expected ~20s"
# Repeated refused starts space out exponentially up to the 300s cap.
for want in 40 80 160 300 300; do
  printf '0\n' > "$ev_dir/not-before"
  dispatcher once || fail "refused backoff pass (want ${want}s) failed"
  delay=$(( $(cat "$ev_dir/not-before") - $(date +%s) ))
  [ "$delay" -ge $((want - 5)) ] && [ "$delay" -le $((want + 5)) ] || fail "backoff delay was ${delay}s, expected ~${want}s"
done
is "$(jq -r '.count' "$ev_dir/lease-refused")" 6 "six refused starts counted"
# While still in backoff and still leased, another pass does not re-start it.
dispatcher once || fail "pass during backoff failed"
is "$(jq -r '.count' "$ev_dir/lease-refused")" 6 "backoff stopped another start while the lease stayed held"
# Once the lease is free, the waiting event runs promptly even though not-before is ~300s away.
FM_SUPERVISION_ACTOR=main FM_LEASE_HOLDER_PID=$holder bash "$ROOT/bin/fm-lease.sh" release alpha >/dev/null 2>&1
kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null || true
rm -f "$S/.lock"
dispatcher once || fail "pass after lease release failed"
is "$(engine_calls) $(queued) $(event_count)" '1 0 0' "waiting event did not run promptly once the lease cleared"
pass "refused lease claims record holder/pid/age, space out exponentially, and run promptly once free"

new_home stalled-claimed
task alpha
sleep 60 & holder=$!
echo "$holder" > "$S/.lock"
claimed_at=$(($(date +%s) - 2400))
claimed_utc=$(date -u -d "@$claimed_at" '+%Y-%m-%dT%H:%MZ' 2>/dev/null || date -u -r "$claimed_at" '+%Y-%m-%dT%H:%MZ')
printf 'main\t%s\t%s\n' "$holder" "$claimed_at" > "$S/.lease-alpha"
say_status alpha 'done [at=1]: built it'
dispatcher once || fail "initial pass for stalled-claimed failed"
ev_dir=$(dirname "$(grep -lx alpha "$S"/dispatch/events/*/task)")
awk -F '\t' -v OFS='\t' -v ts="$claimed_at" 'NR == 1 { $1 = ts } { print }' "$ev_dir/queue" > "$ev_dir/queue.tmp"
mv -f "$ev_dir/queue.tmp" "$ev_dir/queue"
dispatcher once || fail "stalled pass for stalled-claimed failed"
decision flush || fail "flush failed"
[ -e "$S/dispatch/stalled" ] || fail "claimed wait over 30m did not raise stalled marker"
assert_contains "$(cat "$FM_HOME/page.log")" "claimed by main (pid $holder) since $claimed_utc" "stalled notice did not name the real lease holder and time"
assert_not_contains "$(cat "$FM_HOME/page.log")" 'usage limit' "stalled notice blamed usage limit for a held task lease"
printf '0\n' > "$ev_dir/not-before"
dispatcher once || fail "retry pass for stalled-claimed failed"
is "$(jq -r '.count' "$ev_dir/lease-refused")" 2 "the stalled event was not retried"
dispatcher once || fail "pass after the stalled retry failed"
decision flush || fail "flush after the stalled retry failed"
is "$(grep -c 'over half an hour' "$FM_HOME/page.log")" 1 "a retry repeated the stalled notice"
kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null || true
pass "stalled notice names the real lease holder and time instead of blaming usage limit"

new_home stalled-engine-down
say_status alpha 'done [at=1]: built it'
FM_DISPATCHER_MAX=0 dispatcher once || fail "could not create event"
ev_dir=$(dirname "$(grep -lx alpha "$S"/dispatch/events/*/task)")
old_epoch=$(($(date +%s) - 1801))
awk -F '\t' -v OFS='\t' -v ts="$old_epoch" 'NR == 1 { $1 = ts } { print }' "$ev_dir/queue" > "$ev_dir/queue.tmp"
mv -f "$ev_dir/queue.tmp" "$ev_dir/queue"
printf '...' > "$S/dispatch/engine-failures"
dispatcher once || fail "stalled pass while engine down failed"
decision flush || fail "flush failed"
assert_contains "$(cat "$FM_HOME/page.log")" 'usage limit' "stalled notice did not mention usage limit when engine is really down"
pass "stalled notice blames usage limit when the decision engine is really down"

new_home lease-claim-error-no-live
say_status alpha 'done [at=1]: built it'
FM_DISPATCHER_MAX=0 dispatcher once || fail "could not create event"
ev_dir=$(dirname "$(grep -lx alpha "$S"/dispatch/events/*/task)")
printf 'bad/task\n' > "$ev_dir/task"
dispatcher once || fail "pass with failing lease claim failed"
is "$(engine_calls) $(queued)" '0 1' "a failing lease claim starts no engine call"
[ ! -e "$ev_dir/lease-refused" ] || fail "a claim failure with no live lease must not write lease-refused"
delay=$(( $(cat "$ev_dir/not-before") - $(date +%s) ))
[ "$delay" -ge 15 ] && [ "$delay" -le 25 ] || fail "plain claim-failure retry delay was ${delay}s, expected ~20s"
is "$(grep -c 'lease claim failed (no live lease)' "$S/dispatch/worker.log")" 1 "claim failure was not logged once"
dispatcher once || fail "second pass during plain retry window failed"
is "$(grep -c 'lease claim failed (no live lease)' "$S/dispatch/worker.log")" 1 "a claim failure with no live lease was cleared early and restarted on the next pass"
pass "a claim failure with no live lease keeps plain 20s retry without early clearing"

hold() { FM_DATA_OVERRIDE="$FM_HOME/data" bash "$ROOT/bin/fm-captain-hold.sh" "$@"; }
rows() { (cd "$FM_HOME" && tasks-axi "$@"); }
asking_home() {  # <name> [<asks.task>]: the conversation asks which look to build
  new_home "$1"
  cp "$ROOT/.tasks.toml" "$FM_HOME/.tasks.toml"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$FM_HOME/data/backlog.md"
  echo text > "$FM_HOME/stub-mode"
  printf 'DECISION {"verdict":"captain","summary":"two looks are ready","captain":"Two looks are ready.","kind":"question","asks":{"question":"Which look should be built?","options":[{"choice":"The dark one","consequence":"it is built this week"},{"choice":"The light one","consequence":"it is built next week"}],"recommend":"The dark one","task":"%s"},"started":[],"follow_ups":[]}\n' "${2:-}" > "$FM_HOME/stub-text"
  say_status alpha 'needs-decision [at=1]: which look?'
}
asked_once() {  # <task>: it is the one open question, and nothing went out as news
  is "$(grep -c 'Captain hold options:' "$FM_HOME/data/backlog.md")" 1 "questions on the captain's page"
  hold open "$1" || fail "$1 does not hold the question"
  case "$(cat "$FM_HOME/page.log" 2>/dev/null)" in *fm-news:*) fail "a question was sent as news too" ;; esac
  [ -z "$(ls "$S/dispatch/outbox" 2>/dev/null)" ] || fail "the question is still waiting"
}

asking_home asks alpha
rows add alpha "Build the look" --kind ship --repo demo >/dev/null || fail "could not add alpha"
dispatcher once || fail "a pass that asks failed"
asked_once alpha
shown=$(rows show alpha --full)
assert_contains "$(printf '%s\n' "$shown" | sed -n 's/.*fm-hold-v1:\([^"]*\)".*/\1/p' | base64 -d)" 'Which look should be built?' "the question is not in the hold"
assert_contains "$shown" 'The light one' "the options are not in the hold"
assert_contains "$shown" 'Recommendation: The dark one' "the recommendation is not in the hold"
pass "a decision that asks becomes a question with its options, not a notice"

asking_home asks-alone
dispatcher once || fail "a pass that asks about no task failed"
asked_once "$(rows list | grep -oE 'ask-[A-Za-z0-9._-]+' | head -n 1)"
pass "a question about no task is a captain item of its own"

asking_home asks-undeclared
question=$(cat "$FM_HOME/stub-text")
echo 'DECISION {"verdict":"captain","summary":"two looks","captain":"Tell me which look you want.","started":[],"follow_ups":[]}' > "$FM_HOME/stub-text"
dispatcher once 2>/dev/null
[ ! -s "$FM_HOME/page.log" ] || fail "words that do not say what they ask reached the captain"
printf '%s\n' "$question" > "$FM_HOME/stub-text"
rm -f "$S"/dispatch/events/*/not-before
dispatcher once || fail "the second try failed"
# shellcheck disable=SC2016 # The backticks are part of the text the engine is given.
assert_contains "$(cat "$FM_HOME/engine/2")" '`kind` is missing' "the second try is not told what was missing"
is "$(engine_calls) $(queued)" '2 0' "one more try settles it"
pass "a decision that does not say what it asks is tried again, told why"

asking_home asks-picture
jq -Rr 'sub("Which look should be built[?]"; "Is look-a.png or b right?")' "$FM_HOME/stub-text" > "$FM_HOME/t" && mv "$FM_HOME/t" "$FM_HOME/stub-text"
dispatcher once 2>/dev/null
rm -f "$S"/dispatch/events/*/not-before
dispatcher once 2>/dev/null
assert_contains "$(cat "$FM_HOME/engine/2")" 'look-a.png' "the second try is not told which picture is missing"
pass "a question naming a picture it does not attach is tried again"

asking_home asks-already
rows add alpha "Build the look" --kind ship --repo demo >/dev/null || fail "could not add alpha"
hold hold look-pick --title "Which look" --reason "Which look?" --repo demo --needs decision --option "Dark => a" --option "Light => b" --recommend Dark >/dev/null || fail "hold failed"
echo 'bin/fm-captain-hold.sh hold look-pick --reason "Which look?"' > "$FM_HOME/stub-ran"
: > "$FM_HOME/page.log"
dispatcher once || fail "a pass that held its own question failed"
asked_once look-pick
pass "a question the conversation held itself is not held twice"

asking_home asks-same-origin
hold hold look-pick --title "Which look" --reason "Which look?" --repo demo --origin alpha --needs decision --option "Dark => a" --option "Light => b" --recommend Dark >/dev/null || fail "hold failed"
: > "$FM_HOME/page.log"
dispatcher once || fail "a pass whose origin already has a question failed"
is "$(grep -c 'Captain hold origin: alpha' "$FM_HOME/data/backlog.md")" 2 "questions on the origin's card"
hold open look-pick || fail "the first question of the origin was closed"
[ -z "$(ls "$S/dispatch/outbox" 2>/dev/null)" ] || fail "the second question is still waiting"
pass "a further question from the same origin joins its card"

asking_home asks-retry alpha
rows add alpha "Build the look" --kind ship --repo demo >/dev/null || fail "could not add alpha"
mv "$FM_HOME/data/backlog.md" "$FM_HOME/data/backlog.kept"
mkdir "$FM_HOME/data/backlog.md"
dispatcher once 2>/dev/null
is "$(engine_calls) $(find "$S/dispatch/outbox" -name '*.json' | wc -l | tr -d ' ')" '1 1' "a question that could not be held is kept"
rmdir "$FM_HOME/data/backlog.md"
mv "$FM_HOME/data/backlog.kept" "$FM_HOME/data/backlog.md"
decision flush || fail "the retry failed"
asked_once alpha
is "$(engine_calls)" 1 "holding it later needs no second conversation"
pass "a question that could not be held is tried again"

# --- hand_to_live and instruction buttons -------------------------------------
decision_prompt_full=$(bash "$ROOT/bin/fm-branch-prompt.sh" --decision)
assert_contains "$decision_prompt_full" 'Never tell the captain to type, paste, or say anything to firstmate' "decision prompt forbids telling the captain to type an instruction"
assert_contains "$decision_prompt_full" 'hand_to_live' "decision prompt documents hand_to_live"
assert_contains "$decision_prompt_full" "A failed check on this home's own pull request is handled in this decision, never put in \`hand_to_live\`" "a failed check is not handed over"
assert_contains "$decision_prompt_full" 'gh-axi run view <run-id> --log-failed' "the failed job's log is read"
assert_contains "$decision_prompt_full" 'gh-axi run rerun <run-id> --failed' "only the failed jobs are re-run"
assert_contains "$decision_prompt_full" 'never a second re-run' "a test that fails again goes to the worker"

new_home hand-live
echo text > "$FM_HOME/stub-mode"
echo 'DECISION {"verdict":"routine","summary":"relaunch approved; handed to live firstmate","captain":"","hand_to_live":"Restart the worker mate","started":[],"follow_ups":[]}' > "$FM_HOME/stub-text"
say_status alpha 'done [at=1]: update ready'
dispatcher once || fail "a pass with hand_to_live failed"
[ ! -s "$FM_HOME/page.log" ] || fail "already-approved live-session work sent a card to the captain: $(cat "$FM_HOME/page.log")"
is "$(journal | jq -r '.hand_to_live')" 'Restart the worker mate' "journal records hand_to_live"
assert_contains "$(cat "$S/branch-outcomes.jsonl")" 'Handed to live firstmate: Restart the worker mate' "outcome store hands the instruction to live firstmate"
catch_out=$(bash "$ROOT/bin/fm-catch-up.sh" hook < /dev/null)
assert_contains "$catch_out" '[for live firstmate: Restart the worker mate]' "catch-up surfaces hand_to_live to the live session"

# The instruction rings the live session. The session's Stop hook runs from a
# primary checkout under a process named claude, so give it both.
CHECKOUT="$TMP_ROOT/checkout"
git init -q "$CHECKOUT"
fm_git_identity fmtest fmtest@example.invalid
git -C "$CHECKOUT" commit -q --allow-empty -m init
: > "$CHECKOUT/AGENTS.md"
cp -R "$ROOT/bin" "$ROOT/docs" "$CHECKOUT/"
mkdir -p "$TMP_ROOT/harness"
ln -s "$(command -v bash)" "$TMP_ROOT/harness/claude"
# The closing exit keeps the claude process alive as the hook's parent.
# shellcheck disable=SC2016 # The inner shell expands these.
turn_ends() {  # [<hook event>]: leaves the hook's words in hook.out and its exit in hook.rc
  rm -f "$FM_HOME/hook.rc"
  jq -cn --arg e "${1:-Stop}" '{session_id: "s1", hook_event_name: $e, stop_hook_active: false}' \
    | FM_ROOT_OVERRIDE="$CHECKOUT" "$TMP_ROOT/harness/claude" -c '
    printf "%s\n" "$$" > "$FM_HOME/state/.lock"
    "$1/bin/fm-claude-stop-autoarm.sh"
    exit $?' _ "$CHECKOUT" > "$FM_HOME/hook.out" 2>&1
  echo "$?" > "$FM_HOME/hook.rc"
}
rang() { [ -e "$FM_HOME/hook.rc" ]; }
waiting() { kill -0 "$(cat "$S/dispatch/parked" 2>/dev/null)" 2>/dev/null; }
stays_quiet() {  # <what went wrong>: the hook has settled into its wait, and a while later still waits
  rang_or_waits() { rang || waiting; }
  wait_until "the hook to wait" rang_or_waits
  sleep 1.5
  ! rang || fail "$1: $(cat "$FM_HOME/hook.out")"
}
unread() { find "$S/dispatch/live.inbox" -maxdepth 1 -name '*.msg' 2>/dev/null | wc -l | tr -d ' '; }
hand() {  # <instruction>: one decision hands it over
  jq -rn --arg i "$1" '"DECISION " + ({verdict: "routine", summary: "handed over", captain: "", hand_to_live: $i, started: [], follow_ups: []} | tojson)' > "$FM_HOME/stub-text"
  hands=$((${hands:-0} + 1))
  local before
  before=$(journal_count)
  # No file stands behind this wake, so the running watcher cannot raise it too.
  wake check "live-work-$hands" "check: work $hands needs the live session"
  wait_until "the decision to be journaled" test_more_than "$before"
}
test_more_than() { [ "$(journal_count)" -gt "$1" ]; }
queue_empty() { [ "$(queued)" = 0 ]; }

new_home hand-live-rings
echo text > "$FM_HOME/stub-mode"
start_service
wait_until "the dispatcher to own the home" dispatcher status >/dev/null
turn_ends & hook=$!
stays_quiet "a session with nothing to read was woken"
hand 'Restart the worker mate'
wait_until "the idle session to be rung" rang
wait "$hook" 2>/dev/null
is "$(cat "$FM_HOME/hook.rc")" 2 "the ring wakes the session"
assert_contains "$(cat "$FM_HOME/hook.out")" "$S/dispatch/live.inbox" "the ring names the instructions"
assert_contains "$(cat "$FM_HOME/hook.out")" 'fm-task-inbox-ack.sh' "and how to say they were read"
assert_contains "$(cat "$S/dispatch/live.inbox/001.msg")" 'About the fleet: Restart the worker mate' "the whole instruction is on disk"

# Unread at the next turn end: quiet until the re-ring is due, and a repeat adds nothing.
turn_ends & hook=$!
hand 'Restart the worker mate'
is "$(unread)" 1 "the same open instruction is kept once"
stays_quiet "the same open instruction rang twice"
hand 'Run the update'
wait_until "a new instruction to ring" rang
wait "$hook" 2>/dev/null
is "$(cat "$FM_HOME/hook.rc") $(unread)" '2 2' "a different instruction rings at once"

export FM_TASK_INBOX_GRACE_SECS=1
sleep 1.1
turn_ends
is "$(cat "$FM_HOME/hook.rc")" 2 "an unread instruction rings again once its spacing has passed"
sleep 1.1
turn_ends
is "$(cat "$FM_HOME/hook.rc")" 2 "and a third time"
sleep 1.1
turn_ends & hook=$!
stays_quiet "the rings have no limit"
unset FM_TASK_INBOX_GRACE_SECS
kill "$(cat "$S/dispatch/parked")" 2>/dev/null
wait "$hook" 2>/dev/null

# Acknowledging the instructions is what stops the rings.
bash "$CHECKOUT/bin/fm-task-inbox-ack.sh" "$S/dispatch/live.inbox" 001.msg 002.msg || fail "the instructions could not be acknowledged"
export FM_TASK_INBOX_GRACE_SECS=1
turn_ends & hook=$!
stays_quiet "a read instruction rang"
hand 'Restart the worker mate'
wait_until "the instruction given again after it was read to ring" rang
wait "$hook" 2>/dev/null
unset FM_TASK_INBOX_GRACE_SECS
# A ring that came back as an event would be a decision nobody asked for.
wait_until "the queue to empty after the rings" queue_empty
is "$(journal_count)" "$hands" "a ring queues nothing for the dispatcher"
pass "an instruction for the live session rings it until read, once per open instruction"

# Away and quiet mode hold every ring.
hand 'Close the old session'
# The lookout cannot ring, and must stay to report a lost dispatcher.
dispatcher lookout 2>/dev/null & lookout=$!
wait_until "the lookout to wait" waiting
sleep 1.5
kill -0 "$lookout" 2>/dev/null || fail "a due instruction ended the lookout"
kill "$(cat "$S/dispatch/parked")" 2>/dev/null
wait "$lookout" 2>/dev/null
: > "$S/.afk"
turn_ends
is "$(cat "$FM_HOME/hook.rc") $(cat "$FM_HOME/hook.out")" '0 ' "a session marked away was rung"
rm -f "$S/.afk"
wait_until "the dispatcher to own the home again" dispatcher status >/dev/null
# A turn that an API error ended is woken no faster than its cooldown.
: > "$S/.claude-autoarm-stopfailure-rewake"
FM_CLAUDE_STOPFAILURE_REWAKE_COOLDOWN=8 turn_ends StopFailure & hook=$!
stays_quiet "an error-ended turn was rung inside its cooldown"
wait_until "the ring after the cooldown" rang
wait "$hook" 2>/dev/null
is "$(cat "$FM_HOME/hook.rc")" 2 "the ring comes after the cooldown"
# shellcheck disable=SC2154 # Set by start_service.
kill "$service"
wait "$service" 2>/dev/null
pass "away mode and the error cooldown hold the ring"

new_home hand-live-unread
echo text > "$FM_HOME/stub-mode"
echo 'DECISION {"verdict":"routine","summary":"handed over","captain":"","hand_to_live":"Restart the worker mate","started":[],"follow_ups":[]}' > "$FM_HOME/stub-text"
say_status alpha 'done [at=1]: update ready'
dispatcher once || fail "a pass with hand_to_live failed"
dispatcher once || fail "a pass with an unread instruction failed"
[ ! -s "$FM_HOME/page.log" ] || fail "the captain was told of a new instruction"
age() {  # <minutes> <record>
  touch -d "$1 minutes ago" "$S/dispatch/live.inbox/$2" 2>/dev/null \
    || touch -t "$(date -v-"$1"M +%Y%m%d%H%M.%S)" "$S/dispatch/live.inbox/$2"
}
age 8 001.msg
dispatcher once || fail "a pass with an instruction unread for 8 minutes failed"
[ ! -s "$FM_HOME/page.log" ] || fail "the captain was told before the hour was up"
cp "$S/dispatch/live.inbox/001.msg" "$S/dispatch/live.inbox/002.msg"
age 61 001.msg
age 1 002.msg
dispatcher once || fail "a pass with overdue instructions failed"
dispatcher once || fail "a second pass with overdue instructions failed"
is "$(grep -c . "$FM_HOME/page.log")" 1 "instructions nobody reads are one notice"
assert_contains "$(cat "$FM_HOME/page.log")" 'picked up 2 instructions' "which covers all of them"
assert_contains "$(cat "$FM_HOME/page.log")" 'left 2 instructions unread, the oldest for over 60 minutes' "giving the age of the oldest only"
is "$(queued) $(engine_calls)" '0 1' "and never an event of its own"
pass "instructions unread for an hour reach the captain in one notice"

new_home hand-live-refused
echo text > "$FM_HOME/stub-mode"
echo 'DECISION {"verdict":"captain","summary":"needs live restart","captain":"Tell firstmate to restart the worker mate.","kind":"fyi","hand_to_live":"Restart the worker mate","started":[],"follow_ups":[]}' > "$FM_HOME/stub-text"
say_status alpha 'done [at=1]: update ready'
dispatcher once 2>/dev/null
[ ! -s "$FM_HOME/page.log" ] || fail "a hand_to_live notice card was not refused"
echo 'DECISION {"verdict":"routine","summary":"handed to live firstmate","captain":"","hand_to_live":"Restart the worker mate","started":[],"follow_ups":[]}' > "$FM_HOME/stub-text"
rm -f "$S"/dispatch/events/*/not-before
dispatcher once || fail "second try after hand_to_live refusal failed"
assert_contains "$(cat "$FM_HOME/engine/2")" 'hand_to_live' "the retry explains why hand_to_live with a notice was refused"
[ ! -s "$FM_HOME/page.log" ] || fail "the retry still sent a card to the captain"

new_home ask-instruction-button
rows add alpha "Clean up upstream PR" --kind ship --repo demo >/dev/null || fail "could not add alpha"
echo text > "$FM_HOME/stub-mode"
echo 'DECISION {"verdict":"captain","summary":"needs approval to close PR 12","captain":"PR 12 is superseded upstream.","kind":"question","asks":{"question":"Close PR 12 upstream?","options":[{"choice":"Close PR 12 upstream","consequence":"closes PR 12 upstream"},{"choice":"Not now","consequence":"leaves PR 12 open"}],"recommend":"Close PR 12 upstream","task":"alpha"},"started":[],"follow_ups":[]}' > "$FM_HOME/stub-text"
say_status alpha 'needs-decision [at=1]: close PR 12?'
dispatcher once || fail "instruction-button hold failed"
asked_once alpha
shown=$(rows show alpha --full)
assert_contains "$shown" 'Close PR 12 upstream' "recommended button carries the exact instruction"
assert_contains "$shown" 'Not now' "Not now option is present"
assert_contains "$shown" 'Recommendation: Close PR 12 upstream' "recommendation matches instruction button"
pass "already-approved live work uses hand_to_live with no card; captain instructions use hold buttons"

# --- typed kinds: fyi, question, action ---------------------------------------
new_home kind-fyi
echo text > "$FM_HOME/stub-mode"
echo 'DECISION {"verdict":"captain","summary":"nightly build passed","captain":"The nightly build passed.","kind":"fyi","started":[],"follow_ups":[]}' > "$FM_HOME/stub-text"
say_status alpha 'done [at=1]: build green'
dispatcher once || fail "fyi pass failed"
assert_contains "$(cat "$FM_HOME/page.log")" 'fm-news:' "fyi did not post a notice"
is "$(grep -F '"event":"fyi.posted"' "$S/fleet-ledger.jsonl" | jq -r '.author')" dispatcher "fyi.posted did not record dispatcher as author"
pass "kind fyi posts a notice and records dispatcher as author in the ledger"

new_home kind-action
rows add alpha "Sign the release" --kind ship --repo demo >/dev/null || fail "could not add alpha"
echo text > "$FM_HOME/stub-mode"
echo 'DECISION {"verdict":"captain","summary":"needs captain to sign","captain":"Please sign the release key.","kind":"action","asks":{"question":"Sign the release key?","options":[{"choice":"Done signing","consequence":"publishes the release"},{"choice":"Hold release","consequence":"keeps release unpublished"}],"recommend":"Done signing","task":"alpha"},"started":[],"follow_ups":[]}' > "$FM_HOME/stub-text"
say_status alpha 'blocked [at=1]: needs signing'
dispatcher once || fail "action pass failed"
asked_once alpha
assert_contains "$(rows show alpha --full)" 'Captain hold needs: action' "kind action did not hold with --needs action"
pass "kind action holds through fm-captain-hold with --needs action"

new_home kind-two-ways
rows add alpha "Pick an approach" --kind ship --repo demo >/dev/null || fail "could not add alpha"
echo text > "$FM_HOME/stub-mode"
echo 'DECISION {"verdict":"captain","summary":"two ways forward","captain":"There are two ways forward; I recommend the first.","kind":"fyi","options":["First way","Second way"],"recommend":"First way","started":[],"follow_ups":[]}' > "$FM_HOME/stub-text"
say_status alpha 'needs-decision [at=1]: pick approach'
dispatcher once 2>/dev/null
[ ! -s "$FM_HOME/page.log" ] || fail "fyi with options and recommendation was not refused"
echo 'DECISION {"verdict":"captain","summary":"two ways forward","captain":"There are two ways forward; I recommend the first.","kind":"question","asks":{"question":"Which way forward should be taken?","options":[{"choice":"First way","consequence":"ships faster"},{"choice":"Second way","consequence":"keeps legacy path"}],"recommend":"First way","task":"alpha"},"started":[],"follow_ups":[]}' > "$FM_HOME/stub-text"
rm -f "$S"/dispatch/events/*/not-before
dispatcher once || fail "second try as question failed"
assert_contains "$(cat "$FM_HOME/engine/2")" 'fyi' "retry did not explain why fyi with options was refused"
asked_once alpha
shown=$(rows show alpha --full)
assert_contains "$shown" 'First way' "question did not hold the first option"
assert_contains "$shown" 'Recommendation: First way' "question did not hold the recommendation"
pass "two ways forward with options is refused as fyi and held as question"

new_home kind-missing-twice
echo text > "$FM_HOME/stub-mode"
echo 'DECISION {"verdict":"captain","summary":"missing kind","captain":"Something happened.","started":[],"follow_ups":[]}' > "$FM_HOME/stub-text"
say_status alpha 'needs-decision [at=1]: missing kind'
dispatcher once 2>/dev/null
rm -f "$S"/dispatch/events/*/not-before
dispatcher once 2>/dev/null
rm -f "$S"/dispatch/events/*/not-before
dispatcher once || fail "fallback after two unusable tries failed"
case "$(cat "$FM_HOME/page.log" 2>/dev/null)" in *fm-news:*) fail "unusable missing-kind fallback posted as fyi" ;; esac
assert_not_contains "$(cat "$FM_HOME/data/backlog.md")" 'alpha' "a question was held"
assert_contains "$(cat "$S"/dispatch/live.inbox/*.msg)" 'missing kind' "the live firstmate was not handed the item"
pass "missing kind still unusable after two tries goes to the live firstmate, never to the captain"

# --- "fyi" with nothing to tell ---------------------------------------------------
n=0
new_home kind-empty-fyi
echo text > "$FM_HOME/stub-mode"
echo 'DECISION {"verdict":"routine","kind":"fyi","summary":"nothing new","captain":"","started":[],"follow_ups":[]}' > "$FM_HOME/stub-text"
say_status alpha 'done [at=1]: built it'
dispatcher once || fail "a fyi with no words was refused"
is "$(engine_calls) $(journal | jq -r '.verdict + " " + (.kind // "none")')" '1 routine none' "a fyi with no words is one usable decision with no kind"
for extra in '"kind":"question"' '"kind":"action"' '"kind":"fyi","options":["a","b"]' '"kind":"fyi","requested_action":"merge it"'; do
  new_home "kind-empty-$((n = n + 1))"
  echo text > "$FM_HOME/stub-mode"
  printf 'DECISION {"verdict":"routine",%s,"summary":"nothing new","captain":"","started":[],"follow_ups":[]}\n' "$extra" > "$FM_HOME/stub-text"
  say_status alpha 'done [at=1]: built it'
  dispatcher once 2>/dev/null
  is "$(journal_count) $(queued)" '0 1' "no words with $extra is still refused"
done
pass "fyi with no words and nothing asked is accepted, anything asked without words is refused"

# --- one-question-per-card: local data/ paths refused by --check and safe in escalation ---
new_home asks-data-path
mkdir -p "$FM_HOME/data/alpha"
printf 'Report body.\n' > "$FM_HOME/data/alpha/report.md"
echo text > "$FM_HOME/stub-mode"
printf 'DECISION {"verdict":"captain","summary":"see report","captain":"Review data/alpha/report.md and decide.","kind":"question","asks":{"question":"Which option from data/alpha/report.md?","options":[{"choice":"Option A","consequence":"ships A"},{"choice":"Option B","consequence":"ships B"}],"recommend":"Option A","task":""},"started":[],"follow_ups":[]}\n' > "$FM_HOME/stub-text"
say_status alpha 'needs-decision [at=1]: pick from report'
dispatcher once 2>/dev/null
[ ! -s "$FM_HOME/page.log" ] || fail "a question pointing at an unattached data/ file reached the captain"
printf 'DECISION {"verdict":"captain","summary":"see report","captain":"Review data/alpha/report.md and decide.","kind":"question","asks":{"question":"Which option from data/alpha/report.md?","options":[{"choice":"Option A","consequence":"ships A"},{"choice":"Option B","consequence":"ships B"}],"recommend":"Option A","task":"","documents":["markdown:Report=%s/data/alpha/report.md"]},"started":[],"follow_ups":[]}\n' "$FM_HOME" > "$FM_HOME/stub-text"
rm -f "$S"/dispatch/events/*/not-before
dispatcher once || fail "the second try with attached document failed"
assert_contains "$(cat "$FM_HOME/engine/2")" 'data/alpha/report.md' "the retry was not told which local file was unattached"
assert_contains "$(cat "$FM_HOME/data/backlog.md")" 'Option A' "the retry with attached document did not hold the question"

new_home escalate-data-path
mkdir -p "$FM_HOME/data/alpha"
printf 'Findings.\n' > "$FM_HOME/data/alpha/nm-1-findings.txt"
echo silent > "$FM_HOME/stub-mode"
say_status alpha "needs-decision [at=1] [key=nm-1]: ask-user file=$FM_HOME/data/alpha/nm-1-findings.txt"
dispatcher once 2>/dev/null
rm -f "$S"/dispatch/events/*/not-before
dispatcher once 2>/dev/null
rm -f "$S"/dispatch/events/*/not-before
dispatcher once || fail "escalation with a local data/ path in the status line failed"
assert_contains "$(cat "$S"/dispatch/live.inbox/*.msg)" 'nm-1-findings.txt' "the hand-over lost the data/ path of the status line"
pass "unattached local data/ files are refused by --check, accepted when attached, and never break escalation"

# --- the watcher's settings ---------------------------------------------------
# A copy of bin/ whose watcher only records what it was started with.
SETTINGS_BIN="$TMP_ROOT/settings-root/bin"
mkdir -p "$TMP_ROOT/settings-root"
cp -R "$ROOT/bin" "$SETTINGS_BIN"
cat > "$SETTINGS_BIN/fm-watch.sh" <<'SH'
#!/usr/bin/env bash
printf '%s %s %s %s\n' "$$" "${FM_STALL_WAIT_COMMANDS:-unset}" "${FM_CHECK_INTERVAL:-unset}" \
  "${FM_WATCH_HANDLING_SUCCESSOR:-unset}" > "$FM_HOME/watcher-env.tmp"
mv "$FM_HOME/watcher-env.tmp" "$FM_HOME/watcher-env"
while :; do sleep 0.1; done
SH

watcher_start() {  # start the copied dispatcher, wait for its record, set $seen
  rm -f "$FM_HOME/watcher-env"
  env -u FM_STALL_WAIT_COMMANDS -u FM_CHECK_INTERVAL bash "$SETTINGS_BIN/fm-dispatcher.sh" run 2>/dev/null &
  service=$!
  wait_until "the watcher to start" test -s "$FM_HOME/watcher-env"
  wait_until "the watcher record" test -s "$S/dispatch/watcher"
  seen=$(cat "$FM_HOME/watcher-env")
  is "$(head -n 1 "$S/dispatch/watcher")" "${seen%% *}" "the recorded pid is the watcher's own"
  seen=${seen#* }
}
watcher_end() {
  kill "$service"
  wait "$service" 2>/dev/null
  [ ! -e "$S/dispatch/watcher" ] || fail "the watcher record was left behind"
}

new_home watch-settings-none
watcher_start
is "$seen" 'unset unset 1' "a home with no settings file starts the watcher as before"
watcher_end
pass "without watcher settings the watcher starts as before"

new_home watch-settings
# Slower than the pause before the record is taken: it must still name the watcher.
printf 'sleep 0.5\nexport FM_STALL_WAIT_COMMANDS=queue-client\nexport FM_CHECK_INTERVAL=111\n' > "$FM_HOME/config/watch.env"
watcher_start
is "$seen" 'queue-client 111 1' "config/watch.env reaches the dispatcher's watcher"
FM_STATE_OVERRIDE="$S" bash -c '. "$1/bin/fm-wake-lib.sh"; . "$1/bin/fm-dispatcher-lib.sh"; fm_dispatch_process_live "$2"' \
  _ "$ROOT" "$S/dispatch/watcher" || fail "the record does not identify the running watcher"
watcher_end
printf 'export FM_CHECK_INTERVAL=30\n' > "$FM_HOME/config/x-mode.env"
watcher_start
is "$seen" 'queue-client 30 1' "x-mode.env wins over watch.env"
watcher_end
pass "the dispatcher's watcher takes the home's watcher settings, x-mode last"

new_home watch-settings-broken
printf 'export FM_STALL_WAIT_COMMANDS=queue-client\nif\n' > "$FM_HOME/config/watch.env"
watcher_start
assert_contains "$(cat "$S/dispatch/watcher.err")" 'watch.env' "a broken settings file is named in the watcher's errors"
kill -0 "$service" 2>/dev/null || fail "a broken settings file stopped the dispatcher"
watcher_end
pass "a broken watch.env is reported and does not stop the dispatcher"

# --- a repeat look whose recorded facts have not changed -------------------------
checked='[{"name":"ci","status":"completed","conclusion":"success","started_at":"2026-01-01T00:00:00Z","id":1}]'
pr_url=https://github.com/example/demo/pull/7
observe_pr() {  # <head digit> <checks json> [<checked_at>]
  mkdir -p "$FM_HOME/data/alpha"
  jq -cn --arg url "$pr_url" --arg head "$(printf '%040d' "$1")" --argjson checks "$2" --arg at "${3:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}" \
    '{schema: "fm-contributions.v1", task: "alpha", records: [{url: $url, kind: "pr", checked_at: $at, error: null, verdict: null,
      seen: [], pending: [], notified: [], observation: {state: "open", head: $head, checks: $checks, reviews: [], events: [], draft: false,
        mergeable: "mergeable", can_merge: true, review_decision: ""}}]}' > "$FM_HOME/data/alpha/contributions.json"
}
transcript() { touch -t "$1" "$looks_wt/session.jsonl"; }
axi() { ( cd "$FM_HOME" && tasks-axi "$@" ) >/dev/null || fail "tasks-axi $1 failed"; }
only_followup() { find "$S/dispatch/followups" -name '*.json' | head -n 1; }
edit_followup() { local f; f=$(only_followup); jq -c "$1" "$f" > "$f.new" && mv -f "$f.new" "$f"; }
come_due() { edit_followup '.at = 1 | if .look then .look.every = 600 else . end'; }
looks_booked() { journal | jq -c 'select(.class == "look")' | wc -l | tr -d ' '; }
notice() {  # <orphan|stale|turn-ended>
  case "$1" in
    orphan) wake check progress-orphan:alpha 'check: progress-orphan alpha worker-dead' ;;
    stale) wake stale fm-alpha 'stale: fm-alpha' ;;
    wedge) wake stale fm-alpha "stale: fm-alpha (idle ${2:-60}s, possible wedge, escalation 1)" ;;
    turn-ended) wake signal alpha.turn-ended 'signal: alpha.turn-ended' ;;
  esac
}
# A home where a model has looked at alpha once, on <notice>, and booked a check.
looked_home() {  # <name> [<follow-up json>]
  local booked='{"at":"2099-01-01T00:00Z","task":"alpha","unless":"done","consider":"is it still working?"}'
  new_home "$1"
  export CLAUDE_CONFIG_DIR="$FM_HOME/claude"
  looks_wt="$CLAUDE_CONFIG_DIR/projects/$(printf '%s' "$FM_HOME/wt" | tr -c 'A-Za-z0-9' '-')"
  mkdir -p "$looks_wt"
  printf 'kind=ship\nproject=demo\nharness=claude\nwindow=fm-alpha\nworktree=%s\npr=%s\n' "$FM_HOME/wt" "$pr_url" > "$S/alpha.meta"
  transcript 202601010000
  observe_pr 1 "$checked"
  axi add beta 'other work'
  axi add alpha 'the work' --start
  echo text > "$FM_HOME/stub-mode"
  printf 'DECISION {"verdict":"routine","summary":"looked","captain":"","started":[],"follow_ups":[%s]}\n' "${2-$booked}" > "$FM_HOME/stub-text"
  say_status alpha 'working [at=1]: building'
  notice "${3:-turn-ended}"
  dispatcher once || fail "$1: the first look failed"
  wait_until "$1: the first look" no_events
  is "$(engine_calls)" 1 "$1: a model looks first"
}
no_events() { [ "$(event_count)" = 0 ]; }
pass_once() { dispatcher once || fail "$1: the pass failed"; wait_until "$1" no_events; }

looked_home look-again
looked_at=$(jq .look.looked "$(only_followup)")
come_due
pass_once 'an unchanged check'
is "$(engine_calls)" 1 "an unchanged check starts no model"
is "$(looks_booked)" 1 "the journal has the look the script booked"
is "$(queued)" 0 "its notification is acknowledged"
is "$(jq -c '[.look.looked, .queued, .consider]' "$(only_followup)")" "[$looked_at,null,\"is it still working?\"]" "it is booked again and the limit stays"
later=$(jq --argjson now "$(date +%s)" '.at - $now' "$(only_followup)")
{ [ "$later" -gt 500 ] && [ "$later" -le 600 ]; } || fail "it should wait as long as the first time, got $later"
edit_followup ".look.looked = $looked_at - 14300"
come_due
pass_once 'a check near the limit'
is "$(engine_calls)" 1 "inside the limit there is still no model"
is "$(jq .at "$(only_followup)")" "$((looked_at + 100))" "the next look is never past the limit"
edit_followup ".look.looked = $looked_at - 14400"
come_due
pass_once 'a check at the limit'
is "$(engine_calls)" 2 "at the limit a model looks though nothing changed"
is "$(looks_booked)" 2 "and the script booked nothing for it"
pass "a due check with unchanged facts is booked again by script until the limit"

changed_look() {  # <what> <command...>: that change sends the check, booked with its facts, to a model
  local what=$1 calls
  shift
  calls=$(engine_calls)
  [ "$(jq '.look.facts != null' "$(only_followup)")" = true ] || fail "before $what the check has no stored facts"
  "$@"
  come_due
  pass_once "$what"
  is "$(engine_calls)" "$((calls + 1))" "$what starts a model"
}
append_line() { echo "$1" >> "$S/alpha.status"; }
looked_home look-changed
changed_look 'a new status line' append_line 'working [at=2]: testing'
changed_look 'a grown transcript' transcript 202601010001
transcript "$(date -d '-120 seconds' +%Y%m%d%H%M.%S 2>/dev/null || date -v-120S +%Y%m%d%H%M.%S)"
come_due
pass_once 'a look at a freshly written transcript'
changed_look 'a Claude transcript that grew just now' transcript "$(date +%Y%m%d%H%M.%S)"
changed_look 'a new head' observe_pr 2 "$checked"
changed_look 'a changed check' observe_pr 2 '[{"name":"ci","status":"completed","conclusion":"failure","started_at":"2026-01-01T00:00:00Z","id":1}]'
changed_look 'a hold' axi hold alpha --reason 'waits for the vendor' --kind external
changed_look 'a dependency' axi block alpha --by beta
is "$(looks_booked)" 0 "none of them is booked by script"
pass "each kind of changed fact sends the check to a model"

# When in doubt, a model.
looked_home look-doubt
changed_look 'a check with no stored facts' edit_followup 'del(.look)'
changed_look 'an old PR observation' observe_pr 1 "$checked" 2026-01-01T00:00:00Z
is "$(jq -c .look "$(only_followup)")" null "a look that could not read a fact stores none"
observe_pr 1 "$checked"
come_due
pass_once 'a check after an unreadable fact'
changed_look 'an unreadable transcript' rm -f "$looks_wt/session.jsonl"
transcript 202601010000
come_due
pass_once 'a check after an unreadable transcript'
changed_look 'an open question' append_line 'needs-decision [at=2] [key=q]: which one?'
calls=$(engine_calls)
come_due
pass_once 'the check of a task with an open question'
is "$(engine_calls)" "$((calls + 1))" "an unanswered question goes to a model though nothing changed since"
append_line 'resolved [at=3] [key=q]: the first'
come_due
pass_once 'a check after the answer'
changed_look 'an open blocker' append_line 'blocked [at=4] [key=b]: no login'
append_line 'resolved [at=5] [key=b]: logged in'
come_due
pass_once 'a check after the blocker'
changed_look 'a failure' append_line 'failed [at=6]: it broke'
calls=$(engine_calls)
come_due
pass_once 'the check of a failed task'
is "$(engine_calls)$(looks_booked)" "$((calls + 1))0" "a failed task goes to a model though nothing changed since"

looked_home look-state '{"task":"alpha","state":"stopped","consider":"see why it stopped"}'
notice stale
pass_once 'a follow-up that waits for a state'
is "$(engine_calls)$(looks_booked)" 20 "a follow-up that waits for a state goes to a model"
looked_home look-must '{"at":"2099-01-01T00:00Z","task":"alpha","unless":"must-run","consider":"install it"}'
is "$(jq -c '[has("unless"), has("unless_defaulted"), .look]' "$(only_followup)")" '[false,false,null]' "must-run stores no end state, no defaulted note, and no stored facts"
come_due
pass_once 'a follow-up that must happen'
is "$(engine_calls)$(looks_booked)" 20 "a follow-up that must happen at its time goes to a model"
followup drop "$(basename "$(only_followup)" .json)"
echo decide > "$FM_HOME/stub-mode"
followup add --id promise --task alpha --at 1 --unless 'done' --consider 'tell the captain how it went' >/dev/null
pass_once 'a promise'
is "$(engine_calls)$(looks_booked)" 30 "a promise to the captain goes to a model"
followup add --id loose --at 1 --consider 'look around' >/dev/null
pass_once 'a look with no task'
is "$(engine_calls)$(looks_booked)" 40 "a look with no task goes to a model"
echo text > "$FM_HOME/stub-mode"
printf 'DECISION {"verdict":"captain","summary":"slow","captain":"It is slow; I look again at noon.","kind":"fyi","started":[],"follow_ups":[{"at":"2099-01-01T00:00Z","task":"alpha","unless":"done","consider":"still slow?"}]}\n' > "$FM_HOME/stub-text"
say_status alpha 'working [at=2]: slow'
notice turn-ended
pass_once 'words for the captain'
is "$(jq -c .look "$(only_followup)")" null "a check booked with words for the captain has no stored facts"
pass "in doubt, a due look goes to a model"

looked_home look-notice ''
notice orphan
pass_once 'a notice with a reason no model saw'
is "$(engine_calls)$(looks_booked)" 20 "a notice with a reason no model has seen starts a model"
minute=1
for kind in orphan stale wedge turn-ended; do
  calls=$(engine_calls) booked=$(looks_booked)
  transcript "20260101000$minute"
  minute=$((minute + 1))
  notice "$kind" 300
  pass_once "a $kind notice after a change"
  is "$(engine_calls)" "$((calls + 1))" "a $kind notice after a change starts a model"
  is "$(only_followup)" '' "and its look replaces the one booked for the limit"
  notice "$kind" 900
  pass_once "an unchanged $kind notice"
  is "$(engine_calls)" "$((calls + 1))" "an unchanged $kind notice starts no model"
  is "$(looks_booked)" "$((booked + 1))" "the script books the next look for the $kind notice"
  is "$(jq .at "$(only_followup)")" "$(($(jq .looked "$S/dispatch/looks/alpha.json") + 14400))" "a model still looks after the $kind notice, at the limit"
done
jq -c '.looked -= 14400' "$S/dispatch/looks/alpha.json" > "$S/look.new" && mv -f "$S/look.new" "$S/dispatch/looks/alpha.json"
notice stale
pass_once 'a notice past the limit'
is "$(engine_calls)" "$((calls + 2))" "a notice past the limit starts a model"
pass "idle, quiet, and turn-end notices with unchanged facts are booked by script, inside the limit"

looked_home look-mixed
come_due
say_status alpha 'done [at=3]: PR ready'
pass_once 'a check together with news'
is "$(engine_calls)$(looks_booked)" 20 "a check that comes due with other news goes to a model"
is "$(bash "$ROOT/bin/fm-catch-up.sh" hook | grep -c 'script booked')" 0 "looks a script booked stay out of the catch-up"
pass "only a look with nothing else in it is booked by script"

looked_home look-gave-up
echo silent > "$FM_HOME/stub-mode"
transcript 202601010001
notice stale
for _ in 1 2 3; do dispatcher once 2>/dev/null; rm -f "$S"/dispatch/events/*/not-before; done
wait_until 'the two unusable tries' no_events
calls=$(engine_calls)
echo decide > "$FM_HOME/stub-mode"
notice stale
pass_once 'the same notice after two unusable tries'
is "$(engine_calls)$(looks_booked)" "$((calls + 1))0" "a notice no model judged goes to a model again"
pass "a look that no model completed is not recorded"

looked_home look-pinned
mkdir -p "$FM_HOME/pinned/projects"
mv "$looks_wt" "$FM_HOME/pinned/projects/"
printf 'account=%s\n' "$FM_HOME/pinned" >> "$S/alpha.meta"
come_due
pass_once 'a check on a pinned-account worker'
is "$(engine_calls)$(looks_booked)" 11 "the pinned store's transcript counts"
pass "a pinned-account worker's facts are read from its own store"
unset CLAUDE_CONFIG_DIR

# --- timed follow-up default `done` and `must-run` ----------------------------
assert_contains "$decision_prompt_full" 'Do not book a timed check only to watch a live worker or a running validation' "decision prompt forbids polling live workers or running validation"
assert_contains "$decision_prompt_full" 'must-run' "decision prompt documents must-run"

looked_home look-default-unless '{"at":"2099-01-01T00:00Z","task":"alpha","consider":"is it still working?"}'
is "$(engine_calls)" 1 "a timed follow-up with no unless is accepted in one model call, not rejected"
is "$(jq -c '[.unless, .unless_defaulted, (.look.facts != null)]' "$(only_followup)")" '["done",true,true]' "missing unless defaults to done, records that it was filled in, and stores facts"
come_due
pass_once 'defaulted unless unchanged check'
is "$(engine_calls)$(looks_booked)" 11 "a defaulted timed follow-up skips a second model call when nothing changed"
task alpha 'done [at=9]: finished'
followup queue-due || fail "queue-due after done failed"
is "$(only_followup)" '' "a defaulted timed follow-up lapses when its task reaches done"

looked_home look-empty-unless '{"at":"2099-01-01T00:00Z","task":"alpha","unless":"","consider":"still going?"}'
is "$(engine_calls)" 1 "an empty unless is accepted in one model call"
is "$(jq -c '[.unless, .unless_defaulted, (.look.facts != null)]' "$(only_followup)")" '["done",true,true]' "empty unless also defaults to done with unless_defaulted recorded"

looked_home look-must-survives '{"at":"2099-01-01T00:00Z","task":"alpha","unless":"must-run","consider":"run at noon"}'
task alpha 'done [at=9]: finished'
followup queue-due || fail "queue-due for must-run after done failed"
[ -n "$(only_followup)" ] || fail "must-run lapsed when its task reached done"
is "$(jq -c '[has("unless"), has("unless_defaulted")]' "$(only_followup)")" '[false,false]' "must-run stores no end state"

new_home look-import-unchanged
task beta 'working: started'
printf '%s\n' '[{"at":"2099-01-01T00:00Z","consider":"fleet check"},{"task":"beta","state":"done","consider":"after beta"},{"at":"2099-01-01T00:00Z","task":"beta","unless":"merged","consider":"after merge"}]' \
  | followup import imp || fail "followup import failed"
is "$(jq -c '[.task, has("unless"), has("unless_defaulted")]' "$S/dispatch/followups/imp-1.json")" '["",false,false]' "a timed follow-up with no task stays as it is"
is "$(jq -c '[.task, .state, has("unless"), has("unless_defaulted")]' "$S/dispatch/followups/imp-2.json")" '["beta","done",false,false]' "a state follow-up stays as it is"
is "$(jq -c '[.task, .unless, has("unless_defaulted")]' "$S/dispatch/followups/imp-3.json")" '["beta","merged",false]' "an explicit unless is preserved without unless_defaulted"
new_home look-import-fallback
task alpha 'working: started'
printf '%s\n' '["Install it on the host after the merge",{"task":"alpha","consider":"no state given"}]' \
  | followup import fb alpha || fail "followup import of fallback entries failed"
is "$(cat "$S"/dispatch/followups/fb-*.json | jq -sc '[.[] | [.task, has("unless"), has("unless_defaulted")]]')" \
  '[["alpha",false,false],["alpha",false,false]]' "a bare sentence and a task with no state or time get no end state"
task alpha 'done [at=9]: finished'
followup queue-due || fail "queue-due for fallback entries failed"
is "$(cat "$S"/dispatch/followups/fb-*.json | jq -r '.consider, (.also // [])[]' | LC_ALL=C sort)" \
  "$(printf 'Install it on the host after the merge\nno state given')" "fallback entries do not lapse when their task reaches done"
pass "timed task follow-ups default to done with a note, must-run always runs, and fallback, taskless, or state entries stay unchanged"

# --- Google (agy) worker progress record in fm-look ---------------------------
agy_write_record() {  # <db> <agy-dir> <cid> <worktree> <status> <lmt-epoch> <killed> <waiting> <tr-epoch-or-none> [non-top-level]
  python3 - "$@" <<'PY'
import json, os, sqlite3, sys
from datetime import datetime, timezone
from pathlib import Path

db, agy_dir, cid, wt, status, lmt_raw, killed, waiting, tr_raw = sys.argv[1:10]
non_top = int(sys.argv[10]) if len(sys.argv) > 10 else 0
Path(db).parent.mkdir(parents=True, exist_ok=True)
conn = sqlite3.connect(db)
conn.execute("""
  CREATE TABLE IF NOT EXISTS conversation_summaries (
    conversation_id text PRIMARY KEY,
    status text NOT NULL DEFAULT '',
    step_count integer NOT NULL DEFAULT 0,
    last_modified_time datetime NOT NULL,
    killed numeric NOT NULL DEFAULT false,
    has_waiting_steps numeric NOT NULL DEFAULT 0,
    workspace_uris text NOT NULL,
    non_top_level numeric NOT NULL DEFAULT 0
  )
""")
lmt_str = datetime.fromtimestamp(int(lmt_raw), tz=timezone.utc).strftime("%Y-%m-%d %H:%M:%S.123456789+00:00")
conn.execute(
  "INSERT OR REPLACE INTO conversation_summaries (conversation_id, status, step_count, last_modified_time, killed, has_waiting_steps, workspace_uris, non_top_level) VALUES (?, ?, 5, ?, ?, ?, ?, ?)",
  (cid, status, lmt_str, int(killed), int(waiting), json.dumps([f"file://{wt}"]), non_top),
)
conn.commit()
conn.close()
tr = Path(agy_dir) / "brain" / cid / ".system_generated" / "logs" / "transcript.jsonl"
if tr_raw == "none":
    if tr.exists():
        tr.unlink()
else:
    tr.parent.mkdir(parents=True, exist_ok=True)
    tr.write_text('{"step":1}\n')
    t = int(tr_raw)
    os.utime(tr, (t, t))
PY
}

agy_home() {  # <name> <spawn-epoch>
  new_home "$1"
  agy_fake_home="$FM_HOME/agy-home"
  agy_dir="$agy_fake_home/.gemini/antigravity-cli"
  agy_db="$agy_dir/conversation_summaries.db"
  agy_bin="$FM_HOME/agy-bin"
  agy_wt="$FM_HOME/wt"
  mkdir -p "$agy_dir" "$agy_bin" "$agy_wt"
  cat > "$agy_bin/tmux" <<'SH'
#!/usr/bin/env bash
[ -e "$FM_HOME/endpoint-alive" ] || exit 1
running=agy
[ ! -e "$FM_HOME/agent-gone" ] || running=bash
case "$*" in
  list-windows*) echo fm-alpha ;;
  *pane_current_command*) echo "$running" ;;
  *pane_tty*) ;;
  *) echo '%1' ;;
esac
SH
  chmod +x "$agy_bin/tmux"
  : > "$FM_HOME/endpoint-alive"
  printf 'kind=ship\nproject=demo\nharness=agy\nwindow=firstmate:fm-alpha\nworktree=%s\nspawn_gen=s%s.1.1\npr=%s\n' "$agy_wt" "$2" "$pr_url" > "$S/alpha.meta"
  observe_pr 1 "$checked"
  axi add alpha 'the work' --start
  echo text > "$FM_HOME/stub-mode"
  printf 'DECISION {"verdict":"routine","summary":"looked","captain":"","started":[],"follow_ups":[{"at":"2099-01-01T00:00Z","task":"alpha","unless":"done","consider":"is it still working?"}]}\n' > "$FM_HOME/stub-text"
  say_status alpha 'working [at=1]: building'
  notice turn-ended
}

agy_pass() {  # <label>
  HOME="$agy_fake_home" PATH="$agy_bin:$PATH" dispatcher once || fail "$1: pass failed"
  wait_until "$1" no_events
}

now_ep=$(date +%s)
spawn_ep=$((now_ep - 600))
agy_home agy-progress "$spawn_ep"
agy_write_record "$agy_db" "$agy_dir" conv-old "$agy_wt" CASCADE_RUN_STATUS_IDLE "$((spawn_ep - 300))" 0 0 "$((spawn_ep - 300))"
agy_write_record "$agy_db" "$agy_dir" conv-live "$agy_wt" CASCADE_RUN_STATUS_RUNNING "$((now_ep - 60))" 0 0 "$((now_ep - 60))"
agy_write_record "$agy_db" "$agy_dir" conv-sub "$agy_wt" CASCADE_RUN_STATUS_IDLE "$((now_ep - 5))" 0 0 "$((now_ep - 5))" 1
agy_pass 'agy initial look'
is "$(engine_calls)" 1 "agy: a model looks first"
is "$(jq -r '.look.facts.grew' "$(only_followup)")" active "running fresh agy worker records active progress"

# Running and fresh: one more step written still counts as unchanged (no model).
agy_write_record "$agy_db" "$agy_dir" conv-live "$agy_wt" CASCADE_RUN_STATUS_RUNNING "$((now_ep - 10))" 0 0 "$((now_ep - 10))"
come_due
agy_pass 'agy running and fresh after another step'
is "$(engine_calls)$(looks_booked)" 11 "running fresh agy worker that wrote another step starts no model session"

# Running but old (past the existing stall limit): must wake a session.
old_tr=$((now_ep - 4000))
agy_write_record "$agy_db" "$agy_dir" conv-live "$agy_wt" CASCADE_RUN_STATUS_RUNNING "$((now_ep - 10))" 0 0 "$old_tr"
come_due
agy_pass 'agy running but old'
is "$(engine_calls)" 2 "running agy worker with an old transcript wakes a session"
is "$(jq -r '.look.facts.grew' "$(only_followup)")" "quiet:$old_tr" "old transcript is recorded as quiet since its write time"

# Reset to active before testing each fail-closed condition.
agy_reset_active() {
  local calls
  calls=$(engine_calls)
  agy_write_record "$agy_db" "$agy_dir" conv-live "$agy_wt" CASCADE_RUN_STATUS_RUNNING "$((now_ep - 10))" 0 0 "$((now_ep - 10))"
  : > "$FM_HOME/endpoint-alive"
  come_due
  agy_pass "agy reset active ($1)"
  is "$(engine_calls)" "$((calls + 1))" "reset to active looked once ($1)"
  is "$(jq -r '.look.facts.grew' "$(only_followup)")" active "reset stored active ($1)"
}

# Idle: must wake.
agy_reset_active idle
calls=$(engine_calls)
agy_write_record "$agy_db" "$agy_dir" conv-live "$agy_wt" CASCADE_RUN_STATUS_IDLE "$((now_ep - 5))" 0 0 "$((now_ep - 5))"
come_due
agy_pass 'agy idle'
is "$(engine_calls)" "$((calls + 1))" "idle agy worker wakes a session"
is "$(jq -c .look "$(only_followup)")" null "idle agy worker stores no look facts"

# Waiting on a step: must wake.
agy_reset_active waiting
calls=$(engine_calls)
agy_write_record "$agy_db" "$agy_dir" conv-live "$agy_wt" CASCADE_RUN_STATUS_RUNNING "$((now_ep - 5))" 0 1 "$((now_ep - 5))"
come_due
agy_pass 'agy waiting'
is "$(engine_calls)" "$((calls + 1))" "waiting agy worker wakes a session"

# Killed: must wake.
agy_reset_active killed
calls=$(engine_calls)
agy_write_record "$agy_db" "$agy_dir" conv-live "$agy_wt" CASCADE_RUN_STATUS_RUNNING "$((now_ep - 5))" 1 0 "$((now_ep - 5))"
come_due
agy_pass 'agy killed'
is "$(engine_calls)" "$((calls + 1))" "killed agy worker wakes a session"

# Dead endpoint: must wake even when record says running and fresh.
agy_reset_active dead-endpoint
calls=$(engine_calls)
rm -f "$FM_HOME/endpoint-alive"
come_due
agy_pass 'agy dead endpoint'
is "$(engine_calls)" "$((calls + 1))" "agy worker with dead endpoint wakes a session"

# Live pane with no agent in it: must wake even when record says running and fresh.
agy_reset_active no-agent
calls=$(engine_calls)
: > "$FM_HOME/agent-gone"
come_due
agy_pass 'agy agent gone'
is "$(engine_calls)" "$((calls + 1))" "agy pane with no agent left in it wakes a session"
rm -f "$FM_HOME/agent-gone"

# Missing transcript file: must wake.
agy_reset_active missing-transcript
calls=$(engine_calls)
agy_write_record "$agy_db" "$agy_dir" conv-live "$agy_wt" CASCADE_RUN_STATUS_RUNNING "$((now_ep - 5))" 0 0 none
come_due
agy_pass 'agy missing transcript'
is "$(engine_calls)" "$((calls + 1))" "agy worker with missing transcript wakes a session"

# Missing database record: must wake.
agy_reset_active missing-db
calls=$(engine_calls)
rm -f "$agy_db"
come_due
agy_pass 'agy missing db'
is "$(engine_calls)" "$((calls + 1))" "agy worker with missing progress database wakes a session"

# Older task's row for the same worktree copy: must wake (never matches row before spawn_gen).
agy_home agy-older-row "$now_ep"
agy_write_record "$agy_db" "$agy_dir" conv-prior "$agy_wt" CASCADE_RUN_STATUS_RUNNING "$((now_ep - 60))" 0 0 "$((now_ep - 10))"
agy_pass 'agy older task row initial look'
is "$(engine_calls)" 1 "initial look ran"
is "$(jq -c .look "$(only_followup)")" null "an older task's row for the same worktree is rejected and stores no look facts"
come_due
agy_pass 'agy older task row due check'
is "$(engine_calls)" 2 "an older task's row for the same worktree still wakes a session"
pass "agy worker progress record skips unchanged active looks and wakes on old, idle, waiting, killed, dead, missing, or prior-task records"
