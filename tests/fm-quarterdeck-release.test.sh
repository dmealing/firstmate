#!/usr/bin/env bash
# tests/fm-quarterdeck-release.test.sh - Quarterdeck answers that release or drop
# a task, when the release is refused, partly fails, or has to wait.
set -u

# shellcheck source=tests/quarterdeck-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/quarterdeck-helpers.sh"

test_a_priority_that_could_not_be_set_is_reported() {
  local home key show
  home=$(page_home now-priority-fail)
  key=fm:testhome:work-n:1:$STAMP
  (cd "$home" && tasks-axi add work-n "Build it" --kind ship --repo sample) >/dev/null || fail "could not add work-n"
  captain "$home" hold work-n --reason "captain must say when to build it" --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold failed"
  FAKE_QUARTERDECK_ACTION=now page_cli "$home" answer "$key" "Do it now"
  arm_listener "$home"
  fail_tasks_once "$home" "--priority"
  run_listener_once "$home" quarterdeck-testhome >/dev/null
  [ ! -e "$home/fail-once" ] || fail "the injected priority failure never fired"
  show=$(tasks_in "$home" show work-n --full)
  assert_contains "$show" "Resolution mode: released" "the recorded release was undone by the priority failure: $show"
  assert_contains "$show" 'priority: "-"' "the failed priority was reported set: $show"
  [ "$(item_status "$home" "$key")" = closed ] || fail "the released Do it now left its item open"
  assert_contains "$(jq -r '.body' <<<"$(page_item "$home" "$key")")" \
    "released, but its queue priority could not be set" "the page does not say the priority is still owed"
  assert_contains "$(cat "$home/state/.wake-queue" 2>/dev/null)" "check: quarterdeck-priority work-n:" \
    "firstmate was not told with the quarterdeck-priority check wake"
  assert_contains "$(cat "$home/state/.wake-queue" 2>/dev/null)" "update work-n --priority 0" \
    "firstmate was not told which priority is still owed"
  assert_equals "work-n" "$(cat "$home/data/queue-order")" \
    "a failed priority write skipped the queue-order placement"
  pass "a Do it now whose priority could not be set after the release says so on the page and wakes firstmate"
}

test_a_refused_release_keeps_the_previous_priority() {
  local home key show before
  for before in 3 none; do
    home=$(page_home "now-refused-$before")
    key=fm:testhome:work-n:1:$STAMP
    (cd "$home" && tasks-axi add work-n "Build it" --kind ship --repo sample) >/dev/null || fail "could not add work-n"
    [ "$before" = none ] || (cd "$home" && tasks-axi update work-n --priority "$before") >/dev/null \
      || fail "could not set the starting priority"
    captain "$home" hold work-n --reason "captain must say when to build it" --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold failed"
    FAKE_QUARTERDECK_ACTION=now page_cli "$home" answer "$key" "Do it now"
    printf 'away\n%s\n' "$(date +%s)" > "$home/state/.afk"
    arm_listener "$home"
    run_listener_once "$home" quarterdeck-testhome >/dev/null
    show=$(tasks_in "$home" show work-n --full)
    assert_contains "$show" "hold_kind: captain" "a release was applied while away: $show"
    [ "$before" != none ] || before='"-"'
    assert_contains "$show" "priority: $before" "the refused Do it now changed the queue priority: $show"
    # Still away, the captain changes the answer to Backlog; back, it applies
    # with the priority the task had before Do it now was ever pressed.
    FAKE_QUARTERDECK_NOW=2026-01-02T09:00:00Z FAKE_QUARTERDECK_ACTION=backlog page_cli "$home" answer "$key" "queue it"
    rm -f "$home/state/.afk" "$home/once.done"
    run_listener_once "$home" quarterdeck-testhome >/dev/null
    show=$(tasks_in "$home" show work-n --full)
    assert_contains "$show" "Backlog: queue it" "the changed Backlog answer was not applied: $show"
    assert_contains "$show" "priority: $before" "the refused Do it now left a priority behind on the Backlog release: $show"
    assert_result_key "$home" "$key" "released to the backlog; it goes ahead when there is room"
  done
  pass "a refused Do it now never touches the priority, and a later Backlog answer releases the task without it"
}

check_drop_refused() {  # <home> <reason>
  local home=$1 key=fm:testhome:drop-me:1:$STAMP show
  captain "$home" hold drop-me --reason "captain must say whether to keep it" --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold failed"
  FAKE_QUARTERDECK_ACTION=drop page_cli "$home" answer "$key" "not needed"
  arm_listener "$home"
  run_listener_once "$home" quarterdeck-testhome >/dev/null
  show=$(tasks_in "$home" show drop-me --full)
  assert_contains "$show" "hold_kind: captain" "a refused Drop released the hold: $show"
  assert_not_contains "$show" "state: done" "a refused Drop closed the task: $show"
  assert_not_contains "$show" "Resolution mode:" "a refused Drop recorded an answer: $show"
  assert_result_key "$home" "$key" "not applied: $2; it stays held"
  [ "$(item_status "$home" "$key")" = answered ] || fail "a refused Drop retired its item"
  rm -f "$home/once.done"
  FM_QUARTERDECK_RETRY_SECONDS=0 run_listener_once "$home" quarterdeck-testhome >/dev/null
  assert_not_contains "$(tasks_in "$home" show drop-me --full)" "state: done" "a refused Drop was applied on a retry"
}

test_drop_is_refused_for_dependents_and_live_work() {
  local home key
  home=$(page_home drop-dependents)
  (cd "$home" && tasks-axi add drop-me "Build base" --kind ship --repo sample \
    && tasks-axi add needs-it "Build on top" --kind ship --repo sample --blocked-by drop-me) >/dev/null \
    || fail "could not add the tasks"
  check_drop_refused "$home" "Another task depends on this (needs-it); park it instead"
  assert_contains "$(tasks_in "$home" show needs-it --full)" "blocked: yes" "a refused Drop unblocked the dependent"

  home=$(page_home drop-in-flight)
  (cd "$home" && tasks-axi add drop-me "Build it" --kind ship --repo sample && tasks-axi start drop-me) >/dev/null \
    || fail "could not start drop-me"
  printf 'kind=ship\nproject=sample\n' > "$home/state/drop-me.meta"
  check_drop_refused "$home" "This work is in flight; stop it first, or park it instead"

  # Marked in flight, but no worker was ever recorded: nothing to stop.
  home=$(page_home drop-no-worker)
  (cd "$home" && tasks-axi add drop-me "Build it" --kind ship --repo sample && tasks-axi start drop-me) >/dev/null \
    || fail "could not start drop-me"
  captain "$home" hold drop-me --reason "captain must say whether to keep it" --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold failed"
  key=fm:testhome:drop-me:1:$STAMP
  FAKE_QUARTERDECK_ACTION=drop page_cli "$home" answer "$key" "not needed"
  arm_listener "$home"
  run_listener_once "$home" quarterdeck-testhome >/dev/null
  assert_contains "$(tasks_in "$home" show drop-me --full)" "state: done" "Drop did not close an item with no worker record"

  home=$(page_home drop-pr)
  (cd "$home" && tasks-axi add drop-me "Build it" --kind ship --repo sample \
    --pr https://github.com/o/r/pull/7) >/dev/null || fail "could not add drop-me"
  check_drop_refused "$home" "This has a pull request (https://github.com/o/r/pull/7); close it first, or park it instead"
  pass "Drop is refused, left held, and not retried while a task depends on it, it is in flight, or it has a PR"
}

test_a_refused_drop_writes_its_result_through_the_page_command() {
  local home key show item
  home=$(page_home drop-result)
  (cd "$home" && tasks-axi add drop-me "Build base" --kind ship --repo sample \
    && tasks-axi add needs-it "Build on top" --kind ship --repo sample --blocked-by drop-me) >/dev/null \
    || fail "could not add the tasks"
  captain "$home" hold drop-me --reason "captain must say whether to keep it" --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold failed"
  key=fm:testhome:drop-me:1:$STAMP
  FAKE_QUARTERDECK_ACTION=drop FAKE_QUARTERDECK_CAPS="response result-text" \
    page_cli "$home" answer "$key" "Drop it: I do not want this done"
  arm_listener "$home"
  FAKE_QUARTERDECK_CAPS="response result-text" run_listener_once "$home" quarterdeck-testhome >/dev/null
  show=$(tasks_in "$home" show drop-me --full)
  assert_contains "$show" "hold_kind: captain" "a refused Drop released the hold: $show"
  assert_not_contains "$show" "state: done" "a refused Drop closed the task: $show"
  item=$(page_item "$home" "$key")
  [ "$(jq -r '.result' <<<"$item")" \
    = "not applied: Another task depends on this (needs-it); park it instead; it stays held" ] \
    || fail "the refused Drop's result line never reached the page: $item"
  pass "a refused Drop writes its not-applied result line through the page command"
}

test_listener_keeps_a_release_refused_while_away() {
  local caps
  for caps in '' wait; do
    FAKE_QUARTERDECK_CAPS=$caps check_refused_release_is_retried "away-${caps:-list}"
  done
  pass "a release stays refused while away, the page shows why, and a later retry applies it with or without wait"
}

check_refused_release_is_retried() {  # <name>
  local home out show body
  home=$(page_home "$1")
  (cd "$home" && tasks-axi add work-a "Build widget" --kind ship --repo sample) >/dev/null || fail "could not add work-a"
  captain "$home" hold work-a --reason "captain must say whether to build it" --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold failed"
  page_cli "$home" answer fm:testhome:work-a:1:"$STAMP" "go ahead"
  printf 'away\n%s\n' "$(date +%s)" > "$home/state/.afk"
  arm_listener "$home"
  out=$(run_listener_once "$home" quarterdeck-testhome)
  show=$(tasks_in "$home" show work-a --full)
  assert_contains "$show" "hold_kind: captain" "a release was applied while away: $show $out"
  body=$(jq -r '.body' <<<"$(page_item "$home" fm:testhome:work-a:1:"$STAMP")")
  assert_contains "$(tail -n 1 <<<"$body")" "Result: not applied:" "the refused answer shows no reason on the page: $body"
  assert_contains "$body" "it will be retried" "the refused answer does not say it will be retried: $body"
  [ "$(jq -r '.status' <<<"$(page_item "$home" fm:testhome:work-a:1:"$STAMP")")" = answered ] \
    || fail "the refused answer did not stay answered on the page"
  [ "$(jq -r '.acknowledged' <<<"$(page_item "$home" fm:testhome:work-a:1:"$STAMP")")" = true ] \
    || fail "the refused answer was never marked received"
  # Back from away, a due retry applies the same acknowledged answer.
  rm -f "$home/state/.afk" "$home/once.done"
  FM_QUARTERDECK_RETRY_SECONDS=0 run_listener_once "$home" quarterdeck-testhome >/dev/null
  show=$(tasks_in "$home" show work-a --full)
  assert_contains "$show" "Resolution mode: released" "the retried answer was not applied: $show"
  assert_result "$home" work-a "released; the held work can go ahead"
}

test_a_priority_that_could_not_be_set_is_reported
test_a_refused_release_keeps_the_previous_priority
test_drop_is_refused_for_dependents_and_live_work
test_a_refused_drop_writes_its_result_through_the_page_command
test_listener_keeps_a_release_refused_while_away
require_no_writes_outside_quarterdeck_home
