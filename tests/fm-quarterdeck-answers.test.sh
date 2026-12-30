#!/usr/bin/env bash
# tests/fm-quarterdeck-answers.test.sh - the Quarterdeck listener applying each
# answer the captain can give on the page.
set -u

# shellcheck source=tests/quarterdeck-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/quarterdeck-helpers.sh"

test_listener_applies_page_answers() {
  local home out show queue
  home=$(page_home listener)
  (cd "$home" && tasks-axi add work-a "Build widget" --kind ship --repo sample) >/dev/null || fail "could not add work-a"
  captain "$home" hold pick-route --title "Pick a route" --reason "captain must pick" --repo sample --option north --option south --recommend north >/dev/null \
    || fail "hold failed"
  captain "$home" hold work-a --reason "captain must say whether to build it" --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold failed"
  captain "$home" hold idea-b --title "Maybe idea" --reason "captain must decide on the idea" --repo sample \
    --needs decision --option yes --option no --recommend yes >/dev/null \
    || fail "hold failed"
  captain "$home" hold check-c --title "Check" --reason "captain must confirm" --repo sample \
    --needs decision --option yes --option no --recommend yes >/dev/null \
    || fail "hold failed"
  page_cli "$home" answer fm:testhome:pick-route:1:"$STAMP" north
  FAKE_QUARTERDECK_ACTION=backlog page_cli "$home" answer fm:testhome:work-a:1:"$STAMP" "queue it"
  FAKE_QUARTERDECK_ACTION=someday page_cli "$home" answer fm:testhome:idea-b:1:"$STAMP" "never mind"
  FAKE_QUARTERDECK_ACTION=recheck page_cli "$home" answer fm:testhome:check-c:1:"$STAMP" "is this still open?"
  arm_listener "$home"
  out=$(run_listener_once "$home" quarterdeck-testhome)
  assert_contains "$out" "answers-fed: quarterdeck-testhome" "the page answers never reached the intake: $out"
  assert_contains "$out" "autohandled: quarterdeck-testhome" "the listener did not apply its capture: $out"
  show=$(tasks_in "$home" show pick-route --full)
  assert_contains "$show" "state: done" "the plain answer did not close the decision"
  assert_contains "$show" "Answer: north" "the plain answer lost the captain's choice"
  show=$(tasks_in "$home" show work-a --full)
  assert_contains "$show" "Resolution mode: released" "the Backlog answer did not release the work item: $show"
  assert_contains "$show" "Backlog: queue it" "the Backlog answer text is missing"
  show=$(tasks_in "$home" show idea-b --full)
  assert_contains "$show" "hold_kind: parked" "the someday answer did not park the call: $show"
  [ -n "$(ls "$home/state/reconcile-requests" 2>/dev/null)" ] || fail "the re-check answer filed no request"
  for key in pick-route work-a idea-b; do
    [ "$(jq -r '.status' <<<"$(page_item "$home" "fm:testhome:$key:1:$STAMP")")" = closed ] \
      || fail "the applied answer for $key left its item open"
  done
  for key in pick-route work-a idea-b check-c; do
    [ "$(jq -r '.acknowledged' <<<"$(page_item "$home" "fm:testhome:$key:1:$STAMP")")" = true ] \
      || fail "the answer for $key was never marked received"
  done
  assert_result "$home" pick-route "closed; your answer is recorded"
  assert_result "$home" work-a "released to the backlog; it goes ahead when there is room"
  assert_result "$home" idea-b "parked; it stays in the backlog and is not asked again"
  assert_result "$home" check-c "re-checking whether this is still open"
  queue=$(cat "$home/state/.wake-queue" 2>/dev/null || true)
  assert_contains "$queue" "check: procevent quarterdeck quarterdeck-testhome 1" "the page answers produced no wake: $queue"
  pass "the listener applies plain, Backlog, someday, and re-check answers from the page"
}

test_listener_applies_now_next_and_drop() {
  local home out show capture task
  home=$(page_home now-next-drop)
  (cd "$home" && tasks-axi add plain-q "Already queued" --kind ship --repo sample) >/dev/null \
    || fail "could not add plain-q"
  for task in work-n work-x work-d; do
    (cd "$home" && tasks-axi add "$task" "Build $task" --kind ship --repo sample) >/dev/null \
      || fail "could not add $task"
    captain "$home" hold "$task" --reason "captain must say what to do with $task" --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold failed"
  done
  FAKE_QUARTERDECK_ACTION=now page_cli "$home" answer fm:testhome:work-n:1:"$STAMP" "Do it now"
  FAKE_QUARTERDECK_ACTION=next page_cli "$home" answer fm:testhome:work-x:1:"$STAMP" "after the release"
  FAKE_QUARTERDECK_ACTION=drop page_cli "$home" answer fm:testhome:work-d:1:"$STAMP" "superseded by the new design"
  arm_listener "$home"
  out=$(run_listener_once "$home" quarterdeck-testhome)
  assert_contains "$out" "answers-fed: quarterdeck-testhome" "the page answers never reached the intake: $out"
  assert_contains "$out" "autohandled: quarterdeck-testhome" "the listener did not apply its capture: $out"
  show=$(tasks_in "$home" show work-n --full)
  assert_contains "$show" "Resolution mode: released" "Do it now did not release the work item: $show"
  assert_contains "$show" "Do it now: start it next" "Do it now did not record its answer: $show"
  assert_not_contains "$show" "Captain note:" "a typed answer equal to the action label was recorded twice: $show"
  assert_contains "$show" "priority: 0" "Do it now did not put the task first in the queue: $show"
  assert_contains "$show" "held: no" "Do it now left the task held: $show"
  show=$(tasks_in "$home" show work-x --full)
  assert_contains "$show" "Resolution mode: released" "Next did not release the work item: $show"
  assert_contains "$show" "Next: queue it at the top" "Next did not record its answer: $show"
  assert_contains "$show" "Captain note: after the release" "Next lost the captain's words: $show"
  assert_contains "$show" "priority: 1" "Next did not put the task at the top of the queue: $show"
  show=$(tasks_in "$home" show work-d --full)
  assert_contains "$show" "state: done" "Drop did not close the task: $show"
  assert_contains "$show" "Drop: close it; this will not be done" "Drop did not record its answer: $show"
  assert_contains "$show" "Captain note: superseded by the new design" "Drop lost the captain's words: $show"
  assert_contains "$show" 'priority: "-"' "Drop set a queue priority: $show"
  for task in work-n work-x work-d; do
    [ "$(item_status "$home" "fm:testhome:$task:1:$STAMP")" = closed ] || fail "the applied answer for $task left its item open"
  done
  out=$(FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" FM_DATA_OVERRIDE="$home/data" "$ROOT/bin/fm-tasks-axi.sh" ready \
    | awk '/^ready\[/ { r = 1; next } r && /^[[:space:]]/ { sub(/^[[:space:]]+/, ""); sub(/,.*/, ""); printf "%s ", $0; next } { r = 0 }')
  [ "$out" = "work-n work-x plain-q " ] \
    || fail "firstmate's ready list does not put Do it now, then Next, ahead of queued work: $out"
  assert_result "$home" work-n "released to start now; it is first in the queue"
  assert_result "$home" work-x "released to go next; it is at the top of the queue"
  assert_result "$home" work-d "dropped; closed as will not do, with your words recorded"
  capture=$(printf '%s\t%s\t%s\n' work-n now "Do it now" work-x next "after the release" \
      work-d drop "superseded by the new design" \
    | jq -cRs --arg st "$STAMP" '{items: [split("\n")[] | select(length > 0) | split("\t")
        | {key:"fm:testhome:\(.[0]):1:\($st)", task:.[0], occurrence:1, trigger:"answer", mode:"release",
           answer:.[2], action:.[1], answeredAt:"", snoozedUntil:"", responseId:""}]}')
  # A stale result on each item proves the replay ran to a recorded close.
  for task in work-n work-x work-d; do
    quarterdeck "$home" result "fm:testhome:$task:1:$STAMP" "stale" || fail "could not stage a stale result for $task"
  done
  replay_capture "$home" "$capture" >/dev/null 2>&1 || true
  for task in work-n work-x work-d; do
    show=$(tasks_in "$home" show "$task" --full)
    [ "$(grep -o 'Resolution mode:' <<<"$show" | wc -l)" -eq 1 ] || fail "the replay recorded $task's answer twice: $show"
  done
  assert_contains "$(tasks_in "$home" show work-n --full)" "priority: 0" "the replay changed the Do it now priority"
  assert_contains "$(tasks_in "$home" show work-x --full)" "priority: 1" "the replay changed the Next priority"
  assert_contains "$(tasks_in "$home" show work-d --full)" "state: done" "the replay reopened the dropped task"
  assert_result "$home" work-n "released to start now; it is first in the queue"
  assert_result "$home" work-x "released to go next; it is at the top of the queue"
  assert_result "$home" work-d "dropped; closed as will not do, with your words recorded"
  pass "the listener applies Do it now, Next, and Drop, and an exact replay of each is a no-op"
}

test_page_button_text_is_never_a_captain_note() {
  local home out show task
  home=$(page_home page-button-text)
  for task in work-x work-y work-d; do
    (cd "$home" && tasks-axi add "$task" "Build $task" --kind ship --repo sample) >/dev/null \
      || fail "could not add $task"
    captain "$home" hold "$task" --reason "captain must say what to do with $task" --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold failed"
  done
  # The page sends its own button text as the answer when the captain types
  # nothing: the default texts and the page's current "Next up" label are the
  # page speaking, never words the captain typed.
  FAKE_QUARTERDECK_ACTION=next page_cli "$home" answer fm:testhome:work-x:1:"$STAMP" "Next up: do it after what is running"
  FAKE_QUARTERDECK_ACTION=next page_cli "$home" answer fm:testhome:work-y:1:"$STAMP" "Next up"
  FAKE_QUARTERDECK_ACTION=drop page_cli "$home" answer fm:testhome:work-d:1:"$STAMP" "Drop it: I do not want this done"
  arm_listener "$home"
  out=$(run_listener_once "$home" quarterdeck-testhome)
  assert_contains "$out" "autohandled: quarterdeck-testhome" "the page answers never reached the listener: $out"
  show=$(tasks_in "$home" show work-x --full)
  assert_contains "$show" "Resolution mode: released" "the default-text Next did not release the work item: $show"
  assert_contains "$show" "Next: queue it at the top" "the default-text Next did not record its answer: $show"
  assert_not_contains "$show" "Captain note:" "the page's default Next text became a captain note: $show"
  show=$(tasks_in "$home" show work-y --full)
  assert_contains "$show" "Resolution mode: released" "the Next up label did not release the work item: $show"
  assert_not_contains "$show" "Captain note:" "the page's Next up label became a captain note: $show"
  show=$(tasks_in "$home" show work-d --full)
  assert_contains "$show" "state: done" "the default-text Drop did not close the task: $show"
  assert_contains "$show" "Drop: close it; this will not be done" "the default-text Drop did not record its answer: $show"
  assert_not_contains "$show" "Captain note:" "the page's default Drop text became a captain note: $show"
  pass "the page's own button text is never recorded as a captain note"
}

# Answers Drop on drop-me, held for the captain, and asserts it is refused with
# the given reason, left held, and not retried.
# The answer texts are the ones Quarterdeck's formatAlreadyDoneText writes: its
# default sentence, or its label in front of what the captain typed. Every task
# is a held work item, whose recorded close mode would release it to start.
test_listener_closes_already_done_as_done() {
  local home show capture task before
  home=$(page_home already-done)
  for task in work-a work-b work-c; do
    (cd "$home" && tasks-axi add "$task" "Build $task" --kind ship --repo sample) >/dev/null \
      || fail "could not add $task"
    captain "$home" hold "$task" --reason "captain must say what to do with $task" --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold failed"
  done
  FAKE_QUARTERDECK_ACTION=already_done page_cli "$home" answer fm:testhome:work-a:1:"$STAMP" "Already done: this work is already finished"
  FAKE_QUARTERDECK_ACTION=already_done page_cli "$home" answer fm:testhome:work-b:1:"$STAMP" "Already done: merged last night"
  FAKE_QUARTERDECK_ACTION=already_done page_cli "$home" answer fm:testhome:work-c:1:"$STAMP" "already done in the spring release"
  arm_listener "$home"
  run_listener_once "$home" quarterdeck-testhome >/dev/null
  for task in work-a work-b work-c; do
    show=$(tasks_in "$home" show "$task" --full)
    assert_contains "$show" "state: done" "Already done did not close $task: $show"
    assert_contains "$show" "Already done: close it as finished" "Already done did not record its answer: $show"
    assert_not_contains "$show" "Resolution mode: released" "Already done released $task to start: $show"
    assert_not_contains "$show" "will not be done" "Already done was recorded as a drop: $show"
    [ "$(item_status "$home" "fm:testhome:$task:1:$STAMP")" = closed ] || fail "the applied answer for $task left its item open"
    assert_result "$home" "$task" "closed as already done; your answer is recorded"
  done
  assert_not_contains "$(tasks_in "$home" show work-a --full)" "Captain note:" "the page's default text became a captain note"
  assert_contains "$(tasks_in "$home" show work-b --full)" "Captain note: merged last night" "the captain's note was lost"
  assert_contains "$(tasks_in "$home" show work-c --full)" "Captain note: already done in the spring release" "the captain's own wording was lost"
  capture=$(find "$home/state" -type f -name '*.result' -exec grep -l 'merged last night' {} + | head -n 1)
  [ -n "$capture" ] || fail "no capture was kept to replay"
  before=$(tasks_in "$home" show work-b --full)
  replay_capture "$home" "$(cat "$capture")" >/dev/null 2>&1 || true
  assert_equals "$before" "$(tasks_in "$home" show work-b --full)" "a replay applied Already done again"
  assert_result "$home" work-b "closed as already done; your answer is recorded"
  pass "Already done closes a held work item as done, with the captain's note, and never releases or drops it"
}

# An answer action newer than this home, and an answer that carries no text.
test_an_answer_this_home_does_not_know_stays_held_and_says_so() {
  local home main show notes
  home=$(page_home unknown-answer)
  main=$(close_home "$home")
  captain "$home" hold pick-a --title "Pick a" --reason "captain must decide a" --repo sample --needs decision --option yes --option no --recommend yes >/dev/null \
    || fail "hold failed"
  FAKE_QUARTERDECK_ACTION=teleport page_cli "$home" answer fm:testhome:pick-a:1:"$STAMP" "Move it to the other yard"
  arm_listener "$home"
  run_listener_once "$home" quarterdeck-testhome >/dev/null
  show=$(tasks_in "$home" show pick-a --full)
  assert_contains "$show" "hold_kind: captain" "an unknown answer released the hold: $show"
  assert_not_contains "$show" "Resolution mode:" "an unknown answer was recorded as applied: $show"
  assert_result "$home" pick-a 'not applied: this home does not know the answer "teleport"; it stays held'
  [ "$(item_status "$home" "fm:testhome:pick-a:1:$STAMP")" = answered ] || fail "an unknown answer retired its item"
  notes=$(inbox_notes "$main")
  assert_contains "$notes" "Move it to the other yard" "the main home never heard of an answer nobody applied: $notes"
  rm -f "$home/once.done"
  FM_QUARTERDECK_RETRY_SECONDS=0 run_listener_once "$home" quarterdeck-testhome >/dev/null
  assert_equals "$notes" "$(inbox_notes "$main")" "an unknown answer was handed over again on a retry"
  replay_capture "$home" "$(jq -cn --arg st "$STAMP" '{items: [{key:"fm:testhome:pick-a:1:\($st)", task:"pick-a",
    occurrence:1, trigger:"answer", mode:"done", answer:"", action:"", answeredAt:"", snoozedUntil:"", responseId:""}]}')" \
    >/dev/null 2>&1 || true
  assert_result "$home" pick-a "not applied: the answer has no text; it stays held"
  assert_contains "$(tasks_in "$home" show pick-a --full)" "hold_kind: captain" "an empty answer released the hold"
  pass "an answer this home does not know, or one with no text, stays held and says it was not applied"
}

# Already done on a notice with only the page's default text closes it quietly in
# open and closed homes, with one journal line and no wake or inbox note.
test_already_done_on_a_notice_asks_for_nothing() {
  local home main="" where caps="wait response result-text" key=fm-news:testhome:crash notes ledger
  for where in open closed; do
    home=$(page_home "notice-done-$where")
    : > "$home/config/fleet-ledger"
    [ "$where" = open ] || main=$(close_home "$home")
    printf 'Body.\n' | FAKE_QUARTERDECK_CAPS=$caps quarterdeck "$home" fyi crash "Title" || fail "could not post the notice"
    FAKE_QUARTERDECK_CAPS=$caps page_cli "$home" answer "$key" "Already done: this work is already finished" --action already_done
    rm -f -- "$home/state/.wake-queue"
    arm_listener "$home"
    FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome >/dev/null
    jq -e '.status == "closed" and .result == "closed as already done" and .ackedResponse == .responseId' \
      <<<"$(page_item "$home" "$key")" >/dev/null || fail "the notice was not settled: $(page_item "$home" "$key")"
    notes=$(inbox_notes "$home")
    assert_not_contains "$notes" "already done" "a settled notice was handed to the $where home: $notes"
    [ ! -s "$home/state/.wake-queue" ] || fail "a settled notice woke the $where home: $(cat "$home/state/.wake-queue")"
    [ "$where" = open ] || assert_not_contains "$(inbox_notes "$main")" "already done" "the main home was told of a settled notice"
    ledger=$(grep -F '"event":"decision.made"' "$home/state/fleet-ledger.jsonl" 2>/dev/null || true)
    assert_equals 1 "$(printf '%s\n' "$ledger" | grep -c .)" "expected one journal line for notice Already done ($where): $ledger"
    jq -e '.attempts == 0 and .class == "script" and .rule == "quarterdeck-applied" and .verdict == "routine"' <<<"$ledger" >/dev/null \
      || fail "notice Already done journal shape wrong ($where): $ledger"
  done
  pass "Already done on a notice settles quietly, journals once, and asks nobody for work"
}

# Words typed with a notice press reach the session that can act on them: this
# home's while open, the main home's while closed.
test_words_typed_with_a_notice_press_are_handed_over() {
  local home main="" where action words target notes caps="wait response result-text" key=fm-news:testhome:crash
  for where in open closed; do
    for action in already_done needs-answer; do
      words="Already done: restarted it"
      [ "$action" = already_done ] || words="ask me about the old branch too"
      home=$(page_home "notice-typed-$action-$where")
      [ "$where" = open ] || main=$(close_home "$home")
      printf 'Body.\n' | FAKE_QUARTERDECK_CAPS=$caps quarterdeck "$home" fyi crash "Title" || fail "could not post the notice"
      FAKE_QUARTERDECK_CAPS=$caps page_cli "$home" answer "$key" "$words" --action "$action"
      arm_listener "$home"
      FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome >/dev/null
      target=$home
      [ "$where" = open ] || target=$main
      notes=$(inbox_notes "$target")
      assert_contains "$notes" "$words" "the words typed with a notice $action were lost ($where)"
      if [ "$action" = needs-answer ]; then
        assert_not_contains "$notes" "now closed on the page" "needs-answer note falsely claimed the notice was already closed ($where)"
        assert_contains "$notes" "still being converted" "needs-answer note did not say the notice is still being converted ($where)"
        assert_contains "$notes" "do not hold a second question" "needs-answer note did not tell the reader the listener raises the question ($where)"
      fi
    done
  done
  pass "words typed with a notice Already done or needs-answer reach the supervisor with truthful state"
}

# Every ACTION_META label and default text (backlog, someday, already_done, drop,
# done, and notice already_done / needs-answer) stays quiet with no Captain note.
test_action_meta_page_texts_are_quiet_and_record_no_captain_note() {
  local home caps="action actions priority-actions already-done snooze wait response result-text"
  local idx=0 spec task action text show stub
  home=$(page_home action-meta-texts)
  : > "$home/config/fleet-ledger"
  arm_listener "$home"
  for spec in \
    'backlog|Backlog' \
    'backlog|Backlog: queue it; ask me only if it cannot proceed without a choice' \
    'someday|Not sure' \
    'someday|Not sure I ever want this' \
    'already_done|Already done' \
    'already_done|Already done: this work is already finished' \
    'drop|Drop' \
    'drop|Drop it: I do not want this done' \
    'done|Done'; do
    idx=$((idx + 1))
    action=${spec%%|*}
    text=${spec#*|}
    task="am-$idx"
    (cd "$home" && tasks-axi add "$task" "Task $task" --kind ship --repo sample) >/dev/null || fail "could not add $task"
    FAKE_QUARTERDECK_CAPS=$caps captain "$home" hold "$task" --reason "captain must decide $task" \
      --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold $task failed"
    FAKE_QUARTERDECK_NOW="2026-01-02T14:00:0${idx}Z" FAKE_QUARTERDECK_CAPS=$caps \
      page_cli "$home" answer "fm:testhome:$task:1:$STAMP" "$text" --action "$action"
    rm -f "$home/once.done" "$home/state/.wake-queue"
    FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome >/dev/null
    [ ! -s "$home/state/.wake-queue" ] || fail "ACTION_META text for $action ($text) woke an open home: $(cat "$home/state/.wake-queue")"
    show=$(tasks_in "$home" show "$task" --full)
    assert_not_contains "$show" "Captain note:" "ACTION_META text for $action ($text) was recorded as a Captain note: $show"
  done

  # Notice Already done with label and default text stays quiet with no inbox note.
  for text in "Already done" "Already done: this work is already finished"; do
    idx=$((idx + 1))
    printf 'Body.\n' | FAKE_QUARTERDECK_CAPS=$caps quarterdeck "$home" fyi "n-$idx" "Notice $idx" || fail "could not post notice n-$idx"
    FAKE_QUARTERDECK_NOW="2026-01-02T14:01:0${idx}Z" FAKE_QUARTERDECK_CAPS=$caps \
      page_cli "$home" answer "fm-news:testhome:n-$idx" "$text" --action already_done
    rm -f "$home/once.done" "$home/state/.wake-queue"
    FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome >/dev/null
    [ ! -s "$home/state/.wake-queue" ] || fail "notice already_done ($text) woke an open home"
    assert_not_contains "$(inbox_notes "$home")" "n-$idx" "notice already_done ($text) sent an inbox note"
  done

  # Notice needs-answer with exact default text ("This needs my answer") sends no typed-words inbox note.
  stub="$home/fakebin/claude"
  cat > "$stub" <<'SH'
#!/usr/bin/env bash
jq -cn --arg t 'DECISION {"verdict":"captain","summary":"pick","captain":"Pick one.","kind":"question","asks":{"question":"Which?","options":[{"choice":"A","consequence":"ships A"},{"choice":"B","consequence":"ships B"}],"recommend":"A","task":""},"started":[],"follow_ups":[]}' '{type:"result",is_error:false,num_turns:1,total_cost_usd:0,result:$t}'
SH
  chmod +x "$stub"
  printf 'Body.\n' | FAKE_QUARTERDECK_CAPS=$caps quarterdeck "$home" fyi na-plain "Plain needs-answer" || fail "could not post na-plain"
  FAKE_QUARTERDECK_NOW="2026-01-02T14:02:00Z" FAKE_QUARTERDECK_CAPS=$caps \
    page_cli "$home" answer "fm-news:testhome:na-plain" "This needs my answer" --action needs-answer
  rm -f "$home/once.done" "$home/state/.wake-queue"
  FM_SUPERVISION_ENGINE_CLAUDE_BIN="$stub" FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome >/dev/null
  [ ! -s "$home/state/.wake-queue" ] || fail "plain needs-answer woke an open home: $(cat "$home/state/.wake-queue")"
  assert_not_contains "$(inbox_notes "$home")" "na-plain" "plain needs-answer sent a typed-words inbox note"
  pass "every ACTION_META label and default text stays quiet and records no Captain note"
}

# A needs-answer with typed words on a closed second mate sends its note once to
# the main home; if conversion does not finish and the mate opens before retry,
# the sent marker survives notice_unasked and the mate never gets a second copy.
test_needs_answer_typed_words_not_sent_twice_across_home_open() {
  local home main caps="wait response result-text resolve-reason" key=fm-news:testhome:na-retry
  local question=ask-needs-answer-na-retry stub words="also inspect the nightly job" main_notes
  home=$(page_home na-typed-retry)
  main=$(close_home "$home")
  printf 'Body.\n' | FAKE_QUARTERDECK_CAPS=$caps quarterdeck "$home" fyi --author dispatcher na-retry "Title" || fail "could not post na-retry"
  stub="$home/fakebin/claude"
  cat > "$stub" <<'SH'
#!/usr/bin/env bash
jq -cn '{type:"result",is_error:false,num_turns:1,total_cost_usd:0,result:"I could not decide."}'
SH
  chmod +x "$stub"
  FAKE_QUARTERDECK_NOW="2026-01-02T15:00:00Z" FAKE_QUARTERDECK_CAPS=$caps \
    page_cli "$home" answer "$key" "$words" --action needs-answer
  arm_listener "$home"
  FM_SUPERVISION_ENGINE_CLAUDE_BIN="$stub" FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome >/dev/null
  main_notes=$(inbox_notes "$main")
  assert_contains "$main_notes" "$words" "closed mate needs-answer typed words never reached main: $main_notes"
  assert_contains "$main_notes" "still being converted" "needs-answer note did not state conversion is still running"
  [ "$(item_status "$home" "$key")" = answered ] || fail "unfinished conversion closed notice early"

  # Main opens the second mate, then a retry runs while the notice is still unasked.
  rm -f -- "$main/state/mate.idle-exit" "$home/once.done"
  FM_QUARTERDECK_RETRY_SECONDS=0 FM_SUPERVISION_ENGINE_CLAUDE_BIN="$stub" FAKE_QUARTERDECK_CAPS=$caps \
    run_listener_once "$home" quarterdeck-testhome >/dev/null
  assert_not_contains "$(inbox_notes "$home")" "$words" "retry after mate opened delivered typed words a second time to the mate"
  assert_equals "$main_notes" "$(inbox_notes "$main")" "retry sent a second copy to main"

  # Once the question is held, the next retry closes the notice and cleans up the sent marker.
  FAKE_QUARTERDECK_CAPS=$caps captain "$home" hold "$question" --title "Title" --reason "Which?" --needs decision \
    --option "A => ships A" --option "B => ships B" --recommend A >/dev/null || fail "could not hold $question"
  rm -f -- "$home/once.done"
  FM_QUARTERDECK_RETRY_SECONDS=0 FM_SUPERVISION_ENGINE_CLAUDE_BIN="$stub" FAKE_QUARTERDECK_CAPS=$caps \
    run_listener_once "$home" quarterdeck-testhome >/dev/null
  [ "$(item_status "$home" "$key")" = closed ] || fail "notice did not close after question was shown"
  assert_not_contains "$(inbox_notes "$home")" "$words" "closing retry delivered typed words to the mate"
  [ ! -e "$home/state/quarterdeck/notice-told/na-retry" ] || fail "notice-told marker was not cleaned up after close"
  pass "needs-answer typed-words note survives retry writes and is not delivered twice after home opens"
}

# Each button's own text plus typed words: the press is applied and one wake is
# queued, and the words are on the record the model reads.
test_typed_words_with_a_quiet_button_start_a_model() {
  local home task action words show result
  local caps="action actions priority-actions already-done snooze wait response result-text"
  home=$(page_home typed-with-button)
  for task in t-backlog t-drop t-already t-done t-someday; do
    (cd "$home" && tasks-axi add "$task" "Task $task" --kind ship --repo sample) >/dev/null || fail "could not add $task"
    FAKE_QUARTERDECK_CAPS=$caps captain "$home" hold "$task" --reason "captain must decide $task" \
      --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold $task failed"
  done
  arm_listener "$home"
  for task in t-backlog t-drop t-already t-done t-someday; do
    action=${task#t-}
    [ "$action" != already ] || action=already_done
    words="but also delete the old $task branch"
    FAKE_QUARTERDECK_CAPS=$caps page_cli "$home" answer "fm:testhome:$task:1:$STAMP" "$words" --action "$action"
    rm -f "$home/once.done" "$home/state/.wake-queue"
    FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome >/dev/null
    assert_equals 1 "$(grep -Fc 'check: procevent quarterdeck quarterdeck-testhome' "$home/state/.wake-queue" || true)" \
      "typed words with $action did not produce 1 wake"
    result=$(grep -l "$words" "$home"/state/procevent-inbox/*.result | head -n 1)
    assert_contains "$("$ROOT/bin/fm-procevent-quarterdeck.sh" read "$result")" "$words" \
      "the model's reading of the $action capture lost the typed words"
    show=$(tasks_in "$home" show "$task" --full)
    case "$action" in
      someday) assert_contains "$show" "hold_kind: parked" "$action with typed words was not applied: $show" ;;
      drop|already_done) assert_contains "$show" "state: done" "$action with typed words was not applied: $show" ;;
      *) assert_contains "$show" "Resolution mode: released" "$action with typed words was not applied: $show" ;;
    esac
    assert_contains "$show" "$words" "$action did not keep the typed words: $show"
  done
  pass "words typed with a quiet button apply the press and start a model"
}

test_listener_applies_a_later_snooze() {
  local home show
  home=$(page_home snooze)
  FAKE_QUARTERDECK_CAPS=snooze captain "$home" hold later-call --title "Later" --reason "captain must decide later" \
    --repo sample --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold failed"
  page_cli "$home" snooze fm:testhome:later-call:1:"$STAMP" --until 2099-02-03
  arm_listener "$home"
  FAKE_QUARTERDECK_CAPS=snooze run_listener_once "$home" quarterdeck-testhome >/dev/null
  show=$(tasks_in "$home" show later-call --full)
  assert_contains "$show" "hold_until: 2099-02-03" "the Later answer did not defer the hold: $show"
  assert_contains "$show" "hold_kind: captain" "the Later answer changed the hold kind: $show"
  assert_result "$home" later-call "re-held until 2099-02-03"
  pass "a Later snooze on the page defers the hold with the same reason"
}

test_quiet_presses_stay_quiet_journal_once_and_keep_history() {
  local home caps="action actions priority-actions already-done snooze wait response result-text"
  local task key show capture ledger count
  home=$(page_home quiet-presses)
  : > "$home/config/fleet-ledger"
  for task in q-backlog q-drop q-already q-done q-someday q-snooze; do
    (cd "$home" && tasks-axi add "$task" "Task $task" --kind ship --repo sample) >/dev/null || fail "could not add $task"
    FAKE_QUARTERDECK_CAPS=$caps captain "$home" hold "$task" --reason "captain must decide $task" \
      --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold $task failed"
  done
  arm_listener "$home"

  # Run each covered press in its own capture so none can mask another.
  FAKE_QUARTERDECK_NOW="2026-01-02T10:01:00Z" FAKE_QUARTERDECK_CAPS=$caps \
    page_cli "$home" answer "fm:testhome:q-backlog:1:$STAMP" "Backlog" --action backlog
  rm -f "$home/once.done" "$home/state/.wake-queue"
  FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome >/dev/null
  [ ! -s "$home/state/.wake-queue" ] || fail "Backlog woke an open home: $(cat "$home/state/.wake-queue")"
  show=$(tasks_in "$home" show q-backlog --full)
  assert_contains "$show" "Resolution mode: released" "Backlog missing from item history: $show"
  assert_contains "$show" "Backlog: queue it" "Backlog text missing from item history: $show"

  FAKE_QUARTERDECK_NOW="2026-01-02T10:02:00Z" FAKE_QUARTERDECK_CAPS=$caps \
    page_cli "$home" answer "fm:testhome:q-drop:1:$STAMP" "Drop it: I do not want this done" --action drop
  rm -f "$home/once.done"
  FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome >/dev/null
  [ ! -s "$home/state/.wake-queue" ] || fail "Drop woke an open home: $(cat "$home/state/.wake-queue")"
  show=$(tasks_in "$home" show q-drop --full)
  assert_contains "$show" "state: done" "Drop missing from item history: $show"
  assert_contains "$show" "Drop: close it" "Drop text missing from item history: $show"

  FAKE_QUARTERDECK_NOW="2026-01-02T10:03:00Z" FAKE_QUARTERDECK_CAPS=$caps \
    page_cli "$home" answer "fm:testhome:q-already:1:$STAMP" "Already done: this work is already finished" --action already_done
  rm -f "$home/once.done"
  FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome >/dev/null
  [ ! -s "$home/state/.wake-queue" ] || fail "Already done woke an open home: $(cat "$home/state/.wake-queue")"
  show=$(tasks_in "$home" show q-already --full)
  assert_contains "$show" "state: done" "Already done missing from item history: $show"
  assert_contains "$show" "Already done: close it as finished" "Already done text missing from item history: $show"

  FAKE_QUARTERDECK_NOW="2026-01-02T10:04:00Z" FAKE_QUARTERDECK_CAPS=$caps \
    page_cli "$home" answer "fm:testhome:q-done:1:$STAMP" "Done" --action 'done'
  rm -f "$home/once.done"
  FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome >/dev/null
  [ ! -s "$home/state/.wake-queue" ] || fail "structured Done woke an open home: $(cat "$home/state/.wake-queue")"
  show=$(tasks_in "$home" show q-done --full)
  assert_contains "$show" "Resolution mode: released" "structured Done missing from item history: $show"
  assert_contains "$show" "Answer: Done" "structured Done answer missing from item history: $show"

  FAKE_QUARTERDECK_NOW="2026-01-02T10:05:00Z" FAKE_QUARTERDECK_CAPS=$caps \
    page_cli "$home" answer "fm:testhome:q-someday:1:$STAMP" "Not sure I ever want this" --action someday
  rm -f "$home/once.done"
  FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome >/dev/null
  [ ! -s "$home/state/.wake-queue" ] || fail "Not sure I ever want this woke an open home: $(cat "$home/state/.wake-queue")"
  show=$(tasks_in "$home" show q-someday --full)
  assert_contains "$show" "hold_kind: parked" "someday missing from item history: $show"
  assert_contains "$show" "Resolution mode: parked" "someday resolution missing from item history: $show"

  FAKE_QUARTERDECK_NOW="2026-01-02T10:06:00Z" FAKE_QUARTERDECK_CAPS=$caps \
    page_cli "$home" snooze "fm:testhome:q-snooze:1:$STAMP" --until 2099-04-05
  rm -f "$home/once.done"
  FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome >/dev/null
  [ ! -s "$home/state/.wake-queue" ] || fail "Snooze woke an open home: $(cat "$home/state/.wake-queue")"
  show=$(tasks_in "$home" show q-snooze --full)
  assert_contains "$show" "hold_until: 2099-04-05" "Snooze missing from item history: $show"
  [ "$(jq -r '.result // ""' <<<"$(page_item "$home" "fm:testhome:q-snooze:1:$STAMP")")" = "re-held until 2099-04-05" ] \
    || fail "Snooze result missing on page: $(page_item "$home" "fm:testhome:q-snooze:1:$STAMP")"

  # Exactly one journal line per press (attempts: 0, class: script, rule: quarterdeck-applied).
  ledger=$(grep -F '"event":"decision.made"' "$home/state/fleet-ledger.jsonl" 2>/dev/null || true)
  assert_equals 6 "$(printf '%s\n' "$ledger" | grep -c .)" "expected 6 journal lines for 6 quiet presses: $ledger"
  for task in q-backlog q-drop q-already q-done q-someday q-snooze; do
    count=$(jq -Rc --arg t "$task" 'fromjson? | select(.task == $t and .attempts == 0 and .class == "script" and .rule == "quarterdeck-applied" and .verdict == "routine")' <<<"$ledger" | grep -c . || true)
    assert_equals 1 "$count" "expected 1 quiet journal line for $task: $ledger"
  done

  # Reading the same quiet press twice produces no second journal line and no wake.
  capture=$(find "$home/state/procevent-inbox" -maxdepth 1 -name '*.result' -exec grep -l 'q-backlog' {} + | head -n 1)
  [ -n "$capture" ] || fail "missing capture for q-backlog"
  FAKE_QUARTERDECK_CAPS=$caps replay_capture "$home" "$(cat "$capture")" >/dev/null 2>&1 || true
  [ ! -s "$home/state/.wake-queue" ] || fail "replaying quiet Backlog woke an open home"
  assert_equals 6 "$(grep -Fc '"event":"decision.made"' "$home/state/fleet-ledger.jsonl")" \
    "replaying quiet Backlog wrote a second journal line"

  pass "every covered quiet press starts no model, journals once, keeps item history, and stays idempotent on repeat read"
}

test_waking_presses_mixed_captures_and_unmarked_done_start_a_model_once() {
  local home caps="action actions priority-actions already-done snooze wait response result-text"
  local task wake_count before_wakes
  home=$(page_home waking-presses)
  : > "$home/config/fleet-ledger"
  for task in w-typed w-option w-unmarked-done w-unmarked-lower w-now w-next w-drop-busy w-mix-quiet w-mix-loud; do
    (cd "$home" && tasks-axi add "$task" "Task $task" --kind ship --repo sample) >/dev/null || fail "could not add $task"
    if [ "$task" = w-drop-busy ]; then
      (cd "$home" && tasks-axi start "$task") >/dev/null || fail "could not start $task"
      printf 'kind=ship\nproject=sample\n' > "$home/state/$task.meta"
    fi
    FAKE_QUARTERDECK_CAPS=$caps captain "$home" hold "$task" --reason "captain must decide $task" \
      --needs decision --option north --option south --recommend north >/dev/null || fail "hold $task failed"
  done
  arm_listener "$home"

  # 1. Typed words
  FAKE_QUARTERDECK_NOW="2026-01-02T11:01:00Z" FAKE_QUARTERDECK_CAPS=$caps \
    page_cli "$home" answer "fm:testhome:w-typed:1:$STAMP" "build it with caching"
  rm -f "$home/once.done" "$home/state/.wake-queue"
  FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome >/dev/null
  assert_equals 1 "$(grep -Fc 'check: procevent quarterdeck quarterdeck-testhome' "$home/state/.wake-queue" || true)" \
    "typed answer did not produce 1 wake: $(cat "$home/state/.wake-queue" 2>/dev/null)"

  # Same waking press read a second time in a new capture must NOT produce a second wake.
  jq -c --arg k "fm:testhome:w-typed:1:$STAMP" 'map(if .key == $k then .status = "answered" | .acknowledged = false else . end)' \
    "$home/page.json" > "$home/page.json.tmp" && mv "$home/page.json.tmp" "$home/page.json"
  rm -f "$home/once.done"
  FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome >/dev/null
  assert_equals 1 "$(grep -Fc 'check: procevent quarterdeck quarterdeck-testhome' "$home/state/.wake-queue" || true)" \
    "reading the same typed press twice produced a second wake: $(cat "$home/state/.wake-queue" 2>/dev/null)"

  # 2. Offered option
  FAKE_QUARTERDECK_NOW="2026-01-02T11:02:00Z" FAKE_QUARTERDECK_CAPS=$caps \
    page_cli "$home" answer "fm:testhome:w-option:1:$STAMP" "north"
  rm -f "$home/once.done" "$home/state/.wake-queue"
  FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome >/dev/null
  assert_equals 1 "$(grep -Fc 'check: procevent quarterdeck quarterdeck-testhome' "$home/state/.wake-queue" || true)" \
    "offered option did not produce 1 wake"

  # 3. Unmarked "Done" and "done" (no action field) MUST start a model, never decided by words.
  for task in w-unmarked-done w-unmarked-lower; do
    local word=Done
    [ "$task" = w-unmarked-done ] || word='done'
    FAKE_QUARTERDECK_NOW="2026-01-02T11:03:00Z" FAKE_QUARTERDECK_CAPS=$caps \
      page_cli "$home" answer "fm:testhome:$task:1:$STAMP" "$word"
    rm -f "$home/once.done" "$home/state/.wake-queue"
    FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome >/dev/null
    assert_equals 1 "$(grep -Fc 'check: procevent quarterdeck quarterdeck-testhome' "$home/state/.wake-queue" || true)" \
      "unmarked '$word' ($task) did not start a model"
  done

  # 4. Do it now & 5. Next up
  FAKE_QUARTERDECK_NOW="2026-01-02T11:04:00Z" FAKE_QUARTERDECK_CAPS=$caps \
    page_cli "$home" answer "fm:testhome:w-now:1:$STAMP" "Do it now" --action now
  rm -f "$home/once.done" "$home/state/.wake-queue"
  FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome >/dev/null
  assert_equals 1 "$(grep -Fc 'check: procevent quarterdeck quarterdeck-testhome' "$home/state/.wake-queue" || true)" \
    "Do it now did not produce 1 wake"

  FAKE_QUARTERDECK_NOW="2026-01-02T11:05:00Z" FAKE_QUARTERDECK_CAPS=$caps \
    page_cli "$home" answer "fm:testhome:w-next:1:$STAMP" "Next up" --action next
  rm -f "$home/once.done" "$home/state/.wake-queue"
  FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome >/dev/null
  assert_equals 1 "$(grep -Fc 'check: procevent quarterdeck quarterdeck-testhome' "$home/state/.wake-queue" || true)" \
    "Next up did not produce 1 wake"

  # 6. Refused Drop on work a worker holds: stays held AND starts a model.
  FAKE_QUARTERDECK_NOW="2026-01-02T11:06:00Z" FAKE_QUARTERDECK_CAPS=$caps \
    page_cli "$home" answer "fm:testhome:w-drop-busy:1:$STAMP" "Drop" --action drop
  rm -f "$home/once.done" "$home/state/.wake-queue"
  FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome >/dev/null
  assert_contains "$(tasks_in "$home" show w-drop-busy --full)" "hold_kind: captain" \
    "refused Drop on in-flight work released the hold"
  assert_equals 1 "$(grep -Fc 'check: procevent quarterdeck quarterdeck-testhome' "$home/state/.wake-queue" || true)" \
    "refused Drop on in-flight work did not produce 1 wake"

  # 7. Mixed capture (quiet Backlog + typed words) starts a model and still journals the quiet press.
  FAKE_QUARTERDECK_NOW="2026-01-02T11:07:00Z" FAKE_QUARTERDECK_CAPS=$caps \
    page_cli "$home" answer "fm:testhome:w-mix-quiet:1:$STAMP" "Backlog" --action backlog
  FAKE_QUARTERDECK_NOW="2026-01-02T11:07:01Z" FAKE_QUARTERDECK_CAPS=$caps \
    page_cli "$home" answer "fm:testhome:w-mix-loud:1:$STAMP" "use option north with retries"
  rm -f "$home/once.done" "$home/state/.wake-queue"
  FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome >/dev/null
  wake_count=$(grep -Fc 'check: procevent quarterdeck quarterdeck-testhome' "$home/state/.wake-queue" || true)
  assert_equals 1 "$wake_count" "mixed quiet+waking capture did not produce 1 wake"
  before_wakes=$(grep -F '"event":"decision.made"' "$home/state/fleet-ledger.jsonl" | grep -Fc '"task":"w-mix-quiet"' || true)
  assert_equals 1 "$before_wakes" "quiet press inside mixed capture was not journaled"

  pass "typed words, offered options, unmarked Done, Do it now, Next up, refused Drop, and mixed captures start a model once"
}

test_dispatcher_home_runs_no_model_for_quiet_presses_and_follows_up_refused_drop_and_typed() {
  local home stub caps="action actions priority-actions already-done snooze wait response result-text"
  local task calls catch_up
  home=$(page_home dispatcher-quiet)
  : > "$home/config/fleet-ledger"
  : > "$home/config/dispatcher"
  mkdir -p "$home/state/dispatch" "$home/slots"
  stub="$home/fakebin/claude"
  cat > "$stub" <<SH
#!/usr/bin/env bash
echo call >> "$home/engine-calls"
jq -cn --arg t 'DECISION {"verdict":"routine","summary":"followed up","captain":"","started":[],"follow_ups":[]}' \
  '{type:"result",is_error:false,num_turns:1,total_cost_usd:0,result:\$t}'
SH
  chmod +x "$stub"
  for task in d-snooze d-backlog d-busy d-typed; do
    (cd "$home" && tasks-axi add "$task" "Task $task" --kind ship --repo sample) >/dev/null || fail "could not add $task"
    if [ "$task" = d-busy ]; then
      (cd "$home" && tasks-axi start "$task") >/dev/null || fail "could not start $task"
      printf 'kind=ship\nproject=sample\n' > "$home/state/$task.meta"
    fi
    FAKE_QUARTERDECK_CAPS=$caps captain "$home" hold "$task" --reason "captain must decide $task" \
      --needs decision --option north --option south --recommend north >/dev/null || fail "hold $task failed"
  done
  arm_listener "$home"

  run_disp_once() {
    page_env "$home" env PATH="$home/fakebin:$PATH" REAL_TASKS_AXI="$TASKS_AXI_BIN" FM_ROOT_OVERRIDE="$ROOT" \
      FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
      FM_DISPATCHER_SLOT_DIR="$home/slots" FM_DISPATCHER_SETTLE_SECS=0 FM_DISPATCHER_TICK=0.2 \
      FM_SUPERVISION_ENGINE_CLAUDE_BIN="$stub" FM_TEST_HARNESS=claude \
      bash "$ROOT/bin/fm-dispatcher.sh" once >/dev/null 2>&1 || fail "dispatcher once failed"
  }

  # Quiet presses (Snooze + Backlog) in a dispatcher home: cards change at once, 0 AI calls, 2 attempts=0 journal lines.
  FAKE_QUARTERDECK_NOW="2026-01-02T12:01:00Z" FAKE_QUARTERDECK_CAPS=$caps \
    page_cli "$home" snooze "fm:testhome:d-snooze:1:$STAMP" --until 2099-05-06
  FAKE_QUARTERDECK_NOW="2026-01-02T12:02:00Z" FAKE_QUARTERDECK_CAPS=$caps \
    page_cli "$home" answer "fm:testhome:d-backlog:1:$STAMP" "Backlog" --action backlog
  rm -f "$home/once.done" "$home/state/.wake-queue"
  FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome >/dev/null
  run_disp_once
  [ ! -e "$home/engine-calls" ] || fail "dispatcher started a model for Snooze/Backlog: $(cat "$home/engine-calls")"
  assert_contains "$(tasks_in "$home" show d-snooze --full)" "hold_until: 2099-05-06" "Snooze did not defer d-snooze"
  assert_contains "$(tasks_in "$home" show d-backlog --full)" "Resolution mode: released" "Backlog did not release d-backlog"
  assert_equals 2 "$(grep -F '"event":"decision.made"' "$home/state/fleet-ledger.jsonl" | jq -Rc 'fromjson? | select(.attempts == 0)' | grep -c .)" \
    "expected 2 attempts=0 journal lines for Snooze and Backlog"
  catch_up=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" bash "$ROOT/bin/fm-catch-up.sh" hook)
  assert_contains "$catch_up" "d-snooze" "catch-up missed quiet Snooze: $catch_up"
  assert_contains "$catch_up" "d-backlog" "catch-up missed quiet Backlog: $catch_up"

  # Refused Drop on in-flight work: NOT dropped silently, dispatcher starts 1 model to follow up.
  FAKE_QUARTERDECK_NOW="2026-01-02T12:03:00Z" FAKE_QUARTERDECK_CAPS=$caps \
    page_cli "$home" answer "fm:testhome:d-busy:1:$STAMP" "Drop" --action drop
  rm -f "$home/once.done"
  FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome >/dev/null
  run_disp_once
  assert_contains "$(tasks_in "$home" show d-busy --full)" "hold_kind: captain" "refused Drop closed d-busy"
  calls=$(grep -c . "$home/engine-calls" 2>/dev/null || echo 0)
  assert_equals 1 "$calls" "dispatcher did not start 1 model for refused Drop on busy work"

  # Typed answer: dispatcher starts 1 model to pick it up.
  FAKE_QUARTERDECK_NOW="2026-01-02T12:04:00Z" FAKE_QUARTERDECK_CAPS=$caps \
    page_cli "$home" answer "fm:testhome:d-typed:1:$STAMP" "ship north after the release"
  rm -f "$home/once.done"
  FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome >/dev/null
  run_disp_once
  calls=$(grep -c . "$home/engine-calls" 2>/dev/null || echo 0)
  assert_equals 2 "$calls" "dispatcher did not start 1 model for typed answer"

  pass "dispatcher home starts no model for Snooze/Backlog and starts a model for refused Drop and typed answers"
}

# The sequence that lost the press: held until a date, replaced by a new
# question, then the same date chosen on the page.
test_a_repeated_later_date_is_confirmed_each_time() {
  local home key item show wakes adds press caps="action actions snooze wait response result-text"
  home=$(page_home same-date)
  FAKE_QUARTERDECK_CAPS=$caps captain "$home" hold chore --title "Chore" --reason "captain must do the chore" \
    --repo sample --needs action --until 2099-02-03 >/dev/null || fail "hold failed"
  FM_CAPTAIN_HOLD_NOW=2026-02-03T04:05:06Z FAKE_QUARTERDECK_CAPS=$caps captain "$home" hold chore --new-question \
    --reason "captain must do the new chore" --needs action --until 2099-02-03 >/dev/null || fail "replacing hold failed"
  key=$(jq -r '[.[] | select(.status == "open")][0].key' "$home/page.json")
  arm_listener "$home"
  for press in 2026-02-04T10:00:00Z 2026-02-05T10:00:00Z; do
    FAKE_QUARTERDECK_NOW=$press page_cli "$home" snooze "$key" --until 2099-02-03
    rm -f "$home/once.done"
    FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome >/dev/null
    item=$(page_item "$home" "$key")
    assert_equals true "$(jq -r '.snoozeAcknowledged' <<<"$item")" "the press at $press was not acknowledged: $item"
    assert_equals "re-held until 2099-02-03" "$(jq -r '.result' <<<"$item")" "the press at $press has no result: $item"
    assert_equals "$press" "$(jq -r '.resultResponse' <<<"$item")" "the result does not name the press at $press: $item"
  done
  show=$(tasks_in "$home" show chore --full)
  assert_contains "$show" "hold_until: 2099-02-03" "the repeated date was lost: $show"
  wakes=$(grep -c quarterdeck-testhome "$home/state/.wake-queue" 2>/dev/null || true)
  assert_equals 0 "${wakes:-0}" "a repeated Later started a model"
  adds=$(grep -c '^result ' "$home/page.log")
  rm -f "$home/once.done"
  FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome >/dev/null
  assert_equals "$adds" "$(grep -c '^result ' "$home/page.log")" "an acknowledged Later was handled again"
  pass "choosing the date already held is confirmed each time, with no model turn"
}

# hold_todo <home> <task>: a to-do card with a date and one option.
hold_todo() {
  FAKE_QUARTERDECK_CAPS=${caps:-$COMMENT_CAPS} captain "$1" hold "$2" --title "Chore $2" --reason "captain must do $2" \
    --repo sample --needs action --option "Send it" --until 2099-02-03 >/dev/null || fail "hold $2 failed"
}

test_a_comment_on_a_todo_card_is_recorded_and_the_task_stays_held() {
  local home old show result words caps="action actions already-done snooze wait response result-text"
  home=$(page_home todo-comment)
  words="Why is this still here? Done is not what I mean."
  hold_todo "$home" chore
  old=fm:testhome:chore:1:$STAMP
  arm_listener "$home"
  page_cli "$home" answer "$old" "$words"
  FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome >/dev/null
  show=$(tasks_in "$home" show chore --full)
  assert_contains "$show" "hold_kind: captain" "a comment ended the captain hold: $show"
  assert_contains "$show" "hold_until: 2099-02-03" "a comment lost the date: $show"
  assert_contains "$show" "> $words" "the comment was not recorded: $show"
  assert_not_contains "$show" "Resolution recorded" "a comment was taken as the answer: $show"
  assert_equals 1 "$(grep -Fc 'check: procevent quarterdeck quarterdeck-testhome' "$home/state/.wake-queue" || true)" \
    "the comment did not reach the team once"
  result=$(grep -l "$words" "$home"/state/procevent-inbox/*.result | head -n 1)
  assert_contains "$("$ROOT/bin/fm-procevent-quarterdeck.sh" read "$result")" "comment (not an answer" \
    "the team is not told this is a comment"
  assert_contains "$("$ROOT/bin/fm-procevent-quarterdeck.sh" read "$result")" "bin/fm-quarterdeck.sh reply" \
    "the team is not told how to answer on the card"
  assert_answered_card_stays "$home" "$old"

  # Redelivery and a sync change nothing.
  replay_capture "$home" "$(cat "$result")" >/dev/null 2>&1
  FAKE_QUARTERDECK_CAPS=$caps quarterdeck "$home" sync >/dev/null || fail "sync failed"
  assert_equals 1 "$(tasks_in "$home" show chore --full | grep -o "> $words" | wc -l | tr -d ' ')" "a replay recorded the comment twice"
  assert_answered_card_stays "$home" "$old"

  # More words, then a real answer, sent on the same answered card still count.
  FAKE_QUARTERDECK_NOW=2099-01-01T00:00:00Z page_cli "$home" answer "$old" "And one more thing"
  rm -f "$home/once.done"
  FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome >/dev/null
  assert_contains "$(tasks_in "$home" show chore --full)" "> And one more thing" "the second comment was not recorded"
  assert_answered_card_stays "$home" "$old"
  page_cli "$home" answer "$old" "Done"
  rm -f "$home/once.done"
  FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome >/dev/null
  show=$(tasks_in "$home" show chore --full)
  assert_contains "$show" "state: done" "Done on the answered card did not close the task: $show"
  assert_contains "$show" "> $words" "closing lost the comment: $show"
  assert_equals closed "$(item_status "$home" "$old")" "the closed task kept its card"
  pass "a comment on a to-do card is recorded, reaches the team, and leaves the task held"
}

# The page holds one card, <key>, answered, acknowledged, and saying so.
assert_answered_card_stays() {  # <home> <key>
  assert_equals "$2 answered true the team has your answer" \
    "$(jq -r '.[] | "\(.key) \(.status) \(.acknowledged) \(.result)"' "$1/page.json")" \
    "the answered card did not stay the only card"
}

test_an_answered_todo_comes_back_only_with_a_new_question() {
  local home key new caps="action actions already-done snooze wait response result-text" turn
  home=$(page_home todo-stays-answered)
  hold_todo "$home" chore
  key=fm:testhome:chore:1:$STAMP
  arm_listener "$home"
  page_cli "$home" answer "$key" "I sent it yesterday, look in the shared folder"
  FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome >/dev/null
  assert_answered_card_stays "$home" "$key"

  # The team works on it: the task body changes, syncs run, the listener
  # restarts with every retry already due, and the call is re-checked.
  for turn in 1 2 3; do
    sed "s/^\( *\)> I sent it.*/&\n\1Team progress $turn/" "$home/data/backlog.md" > "$home/backlog.new"
    mv "$home/backlog.new" "$home/data/backlog.md"
    assert_contains "$(tasks_in "$home" show chore --full)" "Team progress $turn" "the task body did not change"
    FAKE_QUARTERDECK_CAPS=$caps quarterdeck "$home" sync >/dev/null || fail "sync $turn failed"
    rm -f "$home/once.done"
    FM_QUARTERDECK_RETRY_SECONDS=0 FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome >/dev/null
    assert_answered_card_stays "$home" "$key"
  done
  FAKE_QUARTERDECK_CAPS=$caps quarterdeck "$home" note chore >/dev/null || fail "note failed"
  hold_todo "$home" chore
  assert_answered_card_stays "$home" "$key"
  assert_equals 1 "$(grep -Fc 'check: procevent quarterdeck quarterdeck-testhome' "$home/state/.wake-queue" || true)" \
    "the words did not reach the team exactly once"
  assert_equals 1 "$(tasks_in "$home" show chore --full | grep -o "> I sent it yesterday" | wc -l | tr -d ' ')" \
    "the words are not on the task exactly once"

  # A body rewritten whole, without the hold's own lines, changes nothing.
  printf 'Working on it.\n' > "$home/progress.txt"
  tasks_in "$home" update chore --body-file "$home/progress.txt" >/dev/null || fail "could not rewrite the task body"
  FAKE_QUARTERDECK_CAPS=$caps quarterdeck "$home" sync >/dev/null || fail "sync after a rewritten body failed"
  assert_answered_card_stays "$home" "$key"
  FM_CAPTAIN_HOLD_NOW=2026-01-02T04:00:00Z hold_todo "$home" chore
  assert_answered_card_stays "$home" "$key"

  # Even a page that lost the card does not get it back.
  cp "$home/page.json" "$home/page.saved"
  printf '[]\n' > "$home/page.json"
  FAKE_QUARTERDECK_CAPS=$caps quarterdeck "$home" sync >/dev/null || fail "sync after a lost card failed"
  assert_equals 0 "$(jq length "$home/page.json")" "a sync put the answered card back"
  mv "$home/page.saved" "$home/page.json"

  FAKE_QUARTERDECK_CAPS=$caps captain "$home" hold chore --reason "the folder is empty; where is the file?" \
    --needs action >/dev/null || fail "the new question failed"
  FAKE_QUARTERDECK_CAPS=$caps quarterdeck "$home" sync >/dev/null || fail "sync after the new question failed"
  new=$(jq -r '.[] | select(.status == "open") | .key' "$home/page.json")
  assert_equals "fm:testhome:chore:2:20260102040000" "$new" "the new question does not have exactly one new card"
  assert_contains "$(jq -r '.body' <<<"$(page_item "$home" "$new")")" "the folder is empty" "the new card does not ask the new question"
  assert_equals closed "$(item_status "$home" "$key")" "the answered card outlived the new question"
  assert_equals 2 "$(jq length "$home/page.json")" "more than one new card was made"
  pass "an answered to-do stays off the waiting list until the team asks a new question"
}

COMMENT_CAPS="action actions snooze wait response result-text resolve-reason"

# comment_on <home> <key> <words> [<time>]: a question or a comment, sent from
# the page's comment box, which leaves the card open.
comment_on() {
  FAKE_QUARTERDECK_NOW="${4:-}" page_cli "$1" answer "$2" "$3" --keep-open
}

listen() {  # <home>
  rm -f "$1/once.done"
  FM_QUARTERDECK_RETRY_SECONDS=0 FAKE_QUARTERDECK_CAPS=$COMMENT_CAPS run_listener_once "$1" quarterdeck-testhome
}

# hold_choice <home> <task>: queued work held for a decision between two choices.
hold_choice() {
  tasks_in "$1" add "$2" "Work $2" --repo sample >/dev/null || fail "could not add $2"
  FAKE_QUARTERDECK_CAPS=$COMMENT_CAPS captain "$1" hold "$2" --reason "which one for $2?" --needs decision \
    --option "North => ships north" --option "South => ships south" --recommend North >/dev/null || fail "hold $2 failed"
}

owed_on() {  # <home> <task>
  sed -n 's/^owed=//p' "$1/state/quarterdeck/items/$2".*.rec
}

wakes_in() {  # <home> <text>
  grep -Fc "$2" "$1/state/.wake-queue" 2>/dev/null || true
}

# The one card, <key>, is up without a result and owed an answer; its task is
# still held and has the words exactly once.
assert_card_owed() {  # <home> <task> <words>
  local show
  assert_equals "fm:testhome:$2:1:$STAMP open true null" \
    "$(jq -r '.[] | "\(.key) \(.status) \(.acknowledged) \(.result)"' "$1/page.json")" "the commented card is not the one open card"
  [ -n "$(owed_on "$1" "$2")" ] || fail "the card is not marked as owed an answer"
  show=$(tasks_in "$1" show "$2" --full)
  assert_contains "$show" "hold_kind: captain" "the comment let the task go: $show"
  assert_not_contains "$show" "Resolution" "the comment was taken as the answer: $show"
  assert_equals 1 "$(grep -Fo "> $3" <<<"$show" | wc -l | tr -d ' ')" "the words are not on the task exactly once: $show"
}

test_a_comment_keeps_its_card_open_and_owed() {
  local home task words result out turn adds
  for task in todo choice; do
    home=$(page_home "owed-$task")
    if [ "$task" = todo ]; then
      hold_todo "$home" todo
      words="do we have a bug??"
    else
      hold_choice "$home" choice
      words="Comment: I also want this on the other list, does this all tie together?"
    fi
    arm_listener "$home"
    comment_on "$home" "fm:testhome:$task:1:$STAMP" "$words"
    listen "$home" >/dev/null
    assert_card_owed "$home" "$task" "$words"
    [ "$task" != todo ] \
      || assert_contains "$(tasks_in "$home" show todo --full)" "hold_until: 2099-02-03" "the comment lost the date"
    result=$(grep -l "does this all tie\|have a bug" "$home"/state/procevent-inbox/*.result | head -n 1)
    out=$("$ROOT/bin/fm-procevent-quarterdeck.sh" read "$result")
    assert_contains "$out" "comment (not an answer" "the team is not told this is a comment: $out"
    assert_contains "$out" "waits on us" "the team is not told the card waits on it: $out"
    assert_contains "$out" "bin/fm-quarterdeck.sh reply" "the team is not told how to answer: $out"

    # Redelivery, syncs, restarts, edited bodies, notes, and the same hold again.
    adds=$(grep -c '^add ' "$home/page.log")
    replay_capture "$home" "$(cat "$result")" >/dev/null 2>&1
    for turn in 1 2; do
      awk -v t="$turn" '{ print } index($0, "> ") && !d { match($0, /^ */); printf "%sTeam progress %s\n", substr($0, 1, RLENGTH), t; d = 1 }' \
        "$home/data/backlog.md" > "$home/backlog.new"
      mv "$home/backlog.new" "$home/data/backlog.md"
      assert_contains "$(tasks_in "$home" show "$task" --full)" "Team progress $turn" "the task body did not change"
      FAKE_QUARTERDECK_CAPS=$COMMENT_CAPS quarterdeck "$home" sync >/dev/null || fail "sync $turn failed"
      listen "$home" >/dev/null
    done
    FAKE_QUARTERDECK_CAPS=$COMMENT_CAPS quarterdeck "$home" note "$task" >/dev/null || fail "note failed"
    assert_card_owed "$home" "$task" "$words"
    if [ "$task" = todo ]; then
      out=$(FAKE_QUARTERDECK_CAPS=$COMMENT_CAPS captain "$home" hold todo --reason "captain must do todo" --needs action \
        --option "Send it" --until 2099-02-03 2>&1) || fail "the repeated hold failed: $out"
      assert_contains "$out" "fm-quarterdeck.sh reply todo" "the repeated hold does not say how to answer: $out"
      assert_card_owed "$home" "$task" "$words"
    fi
    printf 'Working on it.\n' > "$home/progress.txt"
    tasks_in "$home" update "$task" --body-file "$home/progress.txt" >/dev/null || fail "could not rewrite the body"
    FAKE_QUARTERDECK_CAPS=$COMMENT_CAPS quarterdeck "$home" sync >/dev/null || fail "sync after a rewritten body failed"
    assert_equals "1 open" "$(jq -r '"\(length) \(.[0].status)"' "$home/page.json")" "a rewritten body changed the cards"
    assert_equals "$adds" "$(grep -c '^add ' "$home/page.log")" "the commented card was published again"
    assert_equals 1 "$(wakes_in "$home" 'check: procevent quarterdeck quarterdeck-testhome')" "the comment did not wake the team once"
  done
  pass "a question or a comment keeps its one card open, owed an answer, and leaves the task held"
}

test_the_team_answers_a_comment_on_the_same_card() {
  local home key result out
  home=$(page_home reply)
  hold_choice "$home" choice
  key=fm:testhome:choice:1:$STAMP
  arm_listener "$home"
  out=$(FAKE_QUARTERDECK_CAPS=$COMMENT_CAPS quarterdeck "$home" reply choice "Too early" 2>&1) && fail "a reply to nothing succeeded"
  assert_contains "$out" "no comment on task choice waits for an answer" "an early reply does not say why it is refused"
  comment_on "$home" "$key" "Is it ready?" 2099-01-01T00:00:00Z
  listen "$home" >/dev/null
  result=$(grep -l "Is it ready" "$home"/state/procevent-inbox/*.result | head -n 1)

  # The page does not take the reply: still owed, and the same command finishes.
  FAKE_QUARTERDECK_CAPS="wait response" quarterdeck "$home" reply choice "" >/dev/null 2>&1 && fail "an empty reply succeeded"
  mv "$home/fakebin/firstmate-quarterdeck" "$home/page-cli"
  cat > "$home/fakebin/firstmate-quarterdeck" <<'SH'
#!/usr/bin/env bash
case "$1 ${2:-}" in "result --help") echo "--response --text" ;; *) echo down; exit 1 ;; esac
SH
  chmod +x "$home/fakebin/firstmate-quarterdeck"
  FAKE_QUARTERDECK_CAPS=$COMMENT_CAPS quarterdeck "$home" reply choice "Yes, since noon" >/dev/null 2>&1 && fail "a refused reply succeeded"
  mv "$home/page-cli" "$home/fakebin/firstmate-quarterdeck"
  assert_card_owed "$home" choice "Is it ready?"
  FAKE_QUARTERDECK_CAPS=$COMMENT_CAPS quarterdeck "$home" reply choice "Yes, since noon" >/dev/null || fail "the reply failed"
  assert_equals "$key open Yes, since noon 2099-01-01T00:00:00Z" \
    "$(jq -r '.[] | "\(.key) \(.status) \(.result) \(.resultResponse)"' "$home/page.json")" "the answer is not on the same open card"
  assert_equals "" "$(owed_on "$home" choice)" "the answered card is still owed"
  assert_contains "$(tasks_in "$home" show choice --full)" "hold_kind: captain" "the reply let the task go"

  # Cut off after the page took the reply: the same command only clears the mark.
  sed -i.bak 's/^owed=.*/owed=2099-01-01T00:00:00Z/' "$home/state/quarterdeck/items/choice.1.$STAMP.rec"
  [ -n "$(owed_on "$home" choice)" ] || printf 'owed=2099-01-01T00:00:00Z\n' >> "$home/state/quarterdeck/items/choice.1.$STAMP.rec"
  FAKE_QUARTERDECK_CAPS=$COMMENT_CAPS quarterdeck "$home" reply choice "Yes, since noon" >/dev/null || fail "the repeated reply failed"
  assert_equals "1 open Yes, since noon" "$(jq -r '"\(length) \(.[0].status) \(.[0].result)"' "$home/page.json")" \
    "finishing a cut-off reply changed the card"
  assert_equals "" "$(owed_on "$home" choice)" "finishing a cut-off reply left the card owed"

  # The same reply again, and the comment delivered again, change nothing.
  FAKE_QUARTERDECK_CAPS=$COMMENT_CAPS quarterdeck "$home" reply choice "Yes, twice" >/dev/null 2>&1 && fail "a second reply succeeded"
  replay_capture "$home" "$(cat "$result")" >/dev/null 2>&1
  FAKE_QUARTERDECK_CAPS=$COMMENT_CAPS quarterdeck "$home" sync >/dev/null || fail "sync failed"
  assert_equals "1 open Yes, since noon" "$(jq -r '"\(length) \(.[0].status) \(.[0].result)"' "$home/page.json")" \
    "a repeat replaced the answer or the card"
  assert_equals "" "$(owed_on "$home" choice)" "a repeat marked the answered card owed again"

  # A second comment is owed in turn, and a choice then settles the card.
  comment_on "$home" "$key" "And the south?" 2099-01-01T00:05:00Z
  listen "$home" >/dev/null
  assert_card_owed "$home" choice "And the south?"
  FAKE_QUARTERDECK_NOW=2099-01-01T00:06:00Z page_cli "$home" answer "$key" "South" --pick South
  listen "$home" >/dev/null
  assert_contains "$(tasks_in "$home" show choice --full)" "Resolution mode: released" "a choice after a comment did not settle the task"
  assert_equals "1 closed" "$(jq -r '"\(length) \(.[0].status)"' "$home/page.json")" "a choice after a comment left the card up"
  assert_equals 0 "$(wakes_in "$home" 'comment-unanswered')" "the captain's own choice was reported as an unanswered comment"
  pass "the team's answer lands on the commented card, once, and a choice still settles it"
}

test_a_comment_cut_off_halfway_is_finished_by_the_retry() {
  local home key adds
  home=$(page_home comment-cut-off)
  hold_todo "$home" chore
  key=fm:testhome:chore:1:$STAMP
  arm_listener "$home"
  comment_on "$home" "$key" "Is it ready?"
  fail_tasks_once "$home" "update chore"
  listen "$home" >/dev/null
  assert_absent "$home/fail-once" "the backlog write never failed"
  assert_equals "open null" "$(jq -r '.[0] | "\(.status) \(.result)"' "$home/page.json")" "a failed write closed or answered the card"
  assert_equals "" "$(owed_on "$home" chore)" "words that are not on the task were marked owed"
  adds=$(grep -c '^add ' "$home/page.log")

  # Not on the task yet, so nothing but the captain may close the card.
  FAKE_QUARTERDECK_CAPS=$COMMENT_CAPS quarterdeck "$home" settle chore 1 --by firstmate --reason "supervisor close" --decision "not needed" >/dev/null 2>&1
  assert_equals open "$(item_status "$home" "$key")" "the card closed over words that are not recorded"
  listen "$home" >/dev/null
  assert_card_owed "$home" chore "Is it ready?"

  # Cut off after the task had the words, before the card was marked.
  sed -i.bak -e 's/^owed=.*/owed=/' -e 's/^captain_replied=.*/captain_replied=/' "$home/state/quarterdeck/items/chore.1.$STAMP.rec"
  rm -rf -- "${home:?}/state/quarterdeck/applied"
  jq -c 'map(.acknowledged = false)' "$home/page.json" > "$home/page.new"
  mv "$home/page.new" "$home/page.json"
  listen "$home" >/dev/null
  assert_card_owed "$home" chore "Is it ready?"
  assert_equals "$adds" "$(grep -c '^add ' "$home/page.log")" "a retry published the card again"
  pass "a comment cut off halfway is recorded once and its card marked by the retry"
}

test_a_comment_keeps_its_card_after_the_record_is_lost() {
  local home
  home=$(page_home comment-lost-record)
  hold_todo "$home" chore
  arm_listener "$home"
  comment_on "$home" "fm:testhome:chore:1:$STAMP" "Is it ready?"
  rm -f -- "${home:?}/state/quarterdeck/items/chore.1.$STAMP.rec"
  listen "$home" >/dev/null
  assert_card_owed "$home" chore "Is it ready?"
  pass "a comment on a card whose record was lost keeps that card open and owed"
}

test_closing_over_an_unanswered_comment_is_reported_once() {
  local home key turn
  home=$(page_home comment-unanswered)
  hold_todo "$home" chore
  key=fm:testhome:chore:1:$STAMP
  arm_listener "$home"
  comment_on "$home" "$key" "Is it ready?"
  listen "$home" >/dev/null
  # The first close is cut off: the wake is out, but the page refuses the close.
  mv "$home/fakebin/firstmate-quarterdeck" "$home/page-cli"
  cat > "$home/fakebin/firstmate-quarterdeck" <<'SH'
#!/usr/bin/env bash
case "$1 ${2:-}" in "resolve --help") ;; "resolve "*) echo down; exit 1 ;; esac
exec "$(dirname "$0")/../page-cli" "$@"
SH
  chmod +x "$home/fakebin/firstmate-quarterdeck"
  FAKE_QUARTERDECK_CAPS=$COMMENT_CAPS quarterdeck "$home" settle chore 1 --by firstmate --reason "no longer needed" --decision "not needed" >/dev/null 2>&1
  assert_equals "open 1" "$(item_status "$home" "$key") $(wakes_in "$home" 'check: comment-unanswered chore')" "a refused close was not reported once"
  mv "$home/page-cli" "$home/fakebin/firstmate-quarterdeck"
  for turn in 1 2; do
    FAKE_QUARTERDECK_CAPS=$COMMENT_CAPS quarterdeck "$home" settle chore 1 --by firstmate --reason "no longer needed" --decision "not needed" >/dev/null 2>&1
  done
  assert_equals closed "$(item_status "$home" "$key")" "the settled card stayed up"
  assert_equals 1 "$(wakes_in "$home" 'check: comment-unanswered chore')" "closing over a comment was not reported exactly once"
  pass "closing a commented card without an answer is reported once"
}

test_two_comments_are_both_recorded_and_the_newest_is_owed() {
  local home key show
  home=$(page_home kept-open-twice)
  hold_todo "$home" chore
  key=fm:testhome:chore:1:$STAMP
  arm_listener "$home"
  comment_on "$home" "$key" "First note" 2099-01-01T00:00:00Z
  # The second message lands while the first is being recorded.
  cat > "$home/fakebin/tasks-axi" <<'SH'
#!/usr/bin/env bash
home="$(dirname "$0")/.."
if [[ " $* " == *" update chore "* ]] && [ ! -e "$home/second.sent" ]; then
  : > "$home/second.sent"
  FAKE_QUARTERDECK_NOW=2099-01-01T00:01:00Z "$home/fakebin/firstmate-quarterdeck" \
    answer "fm:testhome:chore:1:$STAMP" "Second note" --keep-open
fi
exec "${REAL_TASKS_AXI:?}" "$@"
SH
  chmod +x "$home/fakebin/tasks-axi"
  export STAMP
  listen "$home" >/dev/null
  assert_present "$home/second.sent" "the second message was never sent"
  # Answering the first now leaves the second to be answered.
  FAKE_QUARTERDECK_CAPS=$COMMENT_CAPS quarterdeck "$home" reply chore "To the first" >/dev/null || fail "the first reply failed"
  listen "$home" >/dev/null
  show=$(tasks_in "$home" show chore --full)
  assert_contains "$show" "> First note" "the first message was lost"
  assert_contains "$show" "> Second note" "the second message was lost"
  assert_equals 2099-01-01T00:01:00Z "$(owed_on "$home" chore)" "the second message is not owed an answer"
  assert_equals "1 open" "$(jq -r '"\(length) \(.[0].status)"' "$home/page.json")" "two comments did not keep the one card open"
  assert_contains "$show" "hold_kind: captain" "the comments let the task go"
  pass "two comments are both recorded and the newest is owed an answer"
}

# answer_in_words <home> <key>: the captain's words on the card reach the task.
answer_in_words() {
  local caps="action actions already-done snooze wait response result-text"
  rm -f "$1/once.done"
  page_cli "$1" answer "$2" "I sent it yesterday"
  FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$1" quarterdeck-testhome >/dev/null
  assert_contains "$(tasks_in "$1" show chore --full)" "> I sent it yesterday" "the words were not recorded"
}

# assert_not_asked_again <home> <question> <hold args...>
assert_not_asked_again() {
  local home=$1 question=$2 out before caps="action actions already-done snooze wait response result-text"
  shift 2
  before=$(jq -c '[.[] | {key, status}]' "$home/page.json")
  out=$(FAKE_QUARTERDECK_CAPS=$caps captain "$home" hold chore --reason "$question" --needs action "$@" 2>&1) \
    || fail "the repeated hold failed: $out"
  assert_contains "$out" "the captain already answered this" "the team is not told the question is answered"
  FAKE_QUARTERDECK_CAPS=$caps quarterdeck "$home" sync >/dev/null || fail "sync failed"
  assert_equals "$before" "$(jq -c '[.[] | {key, status}]' "$home/page.json")" "the same question came back"
}

test_the_same_question_is_not_asked_again_after_its_date() {
  local home key question="captain must do chore" caps="action actions already-done snooze wait response result-text"
  home=$(page_home date-passed)
  FAKE_QUARTERDECK_CAPS=$caps captain "$home" hold chore --title "Chore" --reason "$question" \
    --repo sample --needs action --until 2020-01-01 >/dev/null || fail "hold failed"
  assert_contains "$(tasks_in "$home" show chore --full)" "held: no" "the hold date has not passed"
  key=fm:testhome:chore:1:$STAMP
  arm_listener "$home"
  answer_in_words "$home" "$key"
  FM_CAPTAIN_HOLD_NOW=2026-01-02T04:00:00Z assert_not_asked_again "$home" "$question" --until 2020-01-01
  FM_CAPTAIN_HOLD_NOW=2026-01-02T05:00:00Z FAKE_QUARTERDECK_CAPS=$caps captain "$home" hold chore \
    --reason "where did you put it?" --needs action >/dev/null || fail "the new question failed"
  assert_equals 1 "$(jq '[.[] | select(.status == "open")] | length' "$home/page.json")" \
    "the new question does not have exactly one card"
  assert_equals 2 "$(jq length "$home/page.json")" "more than one new card was made"
  pass "an answered question stays answered after its date passes"
}

test_the_same_later_question_survives_a_rewritten_body() {
  local home key question="captain must do the second chore" caps="action actions already-done snooze wait response result-text"
  home=$(page_home second-occurrence)
  hold_todo "$home" chore
  FM_CAPTAIN_HOLD_NOW=2026-01-02T04:00:00Z FAKE_QUARTERDECK_CAPS=$caps captain "$home" hold chore \
    --reason "$question" --needs action >/dev/null || fail "the second question failed"
  key=fm:testhome:chore:2:$STAMP
  assert_equals open "$(item_status "$home" "$key")" "the second question has no card"
  arm_listener "$home"
  answer_in_words "$home" "$key"
  printf 'Working on it.\n' > "$home/progress.txt"
  tasks_in "$home" update chore --body-file "$home/progress.txt" >/dev/null || fail "could not rewrite the task body"
  FM_CAPTAIN_HOLD_NOW=2026-01-02T05:00:00Z assert_not_asked_again "$home" "$question"
  pass "an answered later question stays answered after the task body is rewritten"
}

test_a_refused_later_is_applied_after_a_comment() {
  local home key rec caps="action actions snooze wait response result-text"
  home=$(page_home comment-after-later)
  hold_todo "$home" chore
  key=fm:testhome:chore:1:$STAMP
  rec="$home/state/quarterdeck/items/chore.1.$STAMP.rec"
  arm_listener "$home"
  page_cli "$home" snooze "$key" --until 2099-02-03
  fail_tasks_once "$home" "show chore"
  FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome >/dev/null
  assert_contains "$(jq -r '.result' <<<"$(page_item "$home" "$key")")" "not applied:" "the Later was not refused"

  page_cli "$home" answer "$key" "Just a note"
  rm -f "$home/once.done"
  FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome >/dev/null
  assert_equals answered "$(item_status "$home" "$key")" "the commented card did not stay answered"

  sed -i.bak 's/^snooze_deferred_at=.*/snooze_deferred_at=0/' "$rec"
  rm -f "$home/once.done"
  FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome >/dev/null
  assert_equals "re-held until 2099-02-03" "$(jq -r '.result' <<<"$(page_item "$home" "$key")")" \
    "the refused Later for the held date was not retried"

  assert_equals answered "$(item_status "$home" "$key")" "applying the Later put the commented card back"
  assert_equals 1 "$(jq length "$home/page.json")" "applying the Later made a second card"
  assert_contains "$(tasks_in "$home" show chore --full)" "> Just a note" "the comment was not recorded"
  pass "a refused Later is still applied after a comment on the same card"
}

test_a_comment_on_an_unstamped_hold_keeps_its_card_answered() {
  local home key caps="action actions snooze wait response result-text"
  home=$(page_home unstamped-comment)
  mv "$home/config/quarterdeck" "$home/flag"
  hold_todo "$home" chore
  sed -i.bak '/Captain hold set: /d' "$home/data/backlog.md"
  mv "$home/flag" "$home/config/quarterdeck"
  FAKE_QUARTERDECK_CAPS=$caps quarterdeck "$home" sync >/dev/null || fail "sync failed"
  key=fm:testhome:chore:1:0
  arm_listener "$home"
  page_cli "$home" answer "$key" "Just a note"
  FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome >/dev/null
  FAKE_QUARTERDECK_CAPS=$caps quarterdeck "$home" sync >/dev/null || fail "second sync failed"
  assert_answered_card_stays "$home" "$key"
  pass "a comment on a hold with no stamp keeps its card answered"
}

test_choices_on_a_todo_card_still_settle_it() {
  local home task caps="action actions already-done snooze wait response result-text"
  home=$(page_home todo-choices)
  for task in c-option c-pick c-done c-already; do hold_todo "$home" "$task"; done
  arm_listener "$home"
  page_cli "$home" answer "fm:testhome:c-option:1:$STAMP" "Send it"
  page_cli "$home" answer "fm:testhome:c-pick:1:$STAMP" "Send it - by post" --pick "Send it"
  page_cli "$home" answer "fm:testhome:c-done:1:$STAMP" "Done"
  page_cli "$home" answer "fm:testhome:c-already:1:$STAMP" "I did this last week" --action already_done
  FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome >/dev/null
  for task in c-option c-pick c-done c-already; do
    assert_contains "$(tasks_in "$home" show "$task" --full)" "state: done" "$task was not settled"
    assert_equals closed "$(item_status "$home" "fm:testhome:$task:1:$STAMP")" "$task kept its card"
  done
  pass "options, picks, Done, and Already done still settle a to-do card"
}

test_listener_applies_page_answers
test_listener_applies_now_next_and_drop
test_listener_closes_already_done_as_done
test_an_answer_this_home_does_not_know_stays_held_and_says_so
test_already_done_on_a_notice_asks_for_nothing
test_words_typed_with_a_notice_press_are_handed_over
test_action_meta_page_texts_are_quiet_and_record_no_captain_note
test_needs_answer_typed_words_not_sent_twice_across_home_open
test_typed_words_with_a_quiet_button_start_a_model
test_page_button_text_is_never_a_captain_note
test_listener_applies_a_later_snooze
test_a_repeated_later_date_is_confirmed_each_time
test_a_comment_on_a_todo_card_is_recorded_and_the_task_stays_held
test_an_answered_todo_comes_back_only_with_a_new_question
test_a_comment_keeps_its_card_open_and_owed
test_the_team_answers_a_comment_on_the_same_card
test_a_comment_cut_off_halfway_is_finished_by_the_retry
test_a_comment_keeps_its_card_after_the_record_is_lost
test_closing_over_an_unanswered_comment_is_reported_once
test_two_comments_are_both_recorded_and_the_newest_is_owed
test_the_same_question_is_not_asked_again_after_its_date
test_the_same_later_question_survives_a_rewritten_body
test_a_refused_later_is_applied_after_a_comment
test_a_comment_on_an_unstamped_hold_keeps_its_card_answered
test_choices_on_a_todo_card_still_settle_it
test_quiet_presses_stay_quiet_journal_once_and_keep_history
test_waking_presses_mixed_captures_and_unmarked_done_start_a_model_once
test_dispatcher_home_runs_no_model_for_quiet_presses_and_follows_up_refused_drop_and_typed
require_no_writes_outside_quarterdeck_home
