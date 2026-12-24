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

# Already done on a notice closes it. An open home is told, with nothing to do;
# a home closed on purpose needs nobody.
test_already_done_on_a_notice_asks_for_nothing() {
  local home main="" where caps="wait response result-text" key=fm-news:testhome:crash notes
  for where in open closed; do
    home=$(page_home "notice-done-$where")
    [ "$where" = open ] || main=$(close_home "$home")
    printf 'Body.\n' | FAKE_QUARTERDECK_CAPS=$caps quarterdeck "$home" fyi crash "Title" || fail "could not post the notice"
    FAKE_QUARTERDECK_CAPS=$caps page_cli "$home" answer "$key" "Already done: restarted it" --action already_done
    rm -f -- "$home/state/.wake-queue"
    arm_listener "$home"
    FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome >/dev/null
    jq -e '.status == "closed" and .result == "closed as already done" and .ackedResponse == .responseId' \
      <<<"$(page_item "$home" "$key")" >/dev/null || fail "the notice was not settled: $(page_item "$home" "$key")"
    notes=$(inbox_notes "$home")
    if [ "$where" = open ]; then
      assert_contains "$notes" "restarted it" "the captain's words on the notice were lost: $notes"
      assert_not_contains "$notes" "act on it" "Already done was handed over as work: $notes"
    else
      assert_not_contains "$notes" "restarted it" "a closed home was handed a settled notice: $notes"
      assert_not_contains "$(inbox_notes "$main")" "restarted it" "the main home was told of a settled notice"
      [ ! -s "$home/state/.wake-queue" ] || fail "a settled notice woke the closed home: $(cat "$home/state/.wake-queue")"
    fi
  done
  pass "Already done on a notice settles it and asks nobody for work"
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

test_listener_applies_page_answers
test_listener_applies_now_next_and_drop
test_listener_closes_already_done_as_done
test_an_answer_this_home_does_not_know_stays_held_and_says_so
test_already_done_on_a_notice_asks_for_nothing
test_page_button_text_is_never_a_captain_note
test_listener_applies_a_later_snooze
require_no_writes_outside_quarterdeck_home
