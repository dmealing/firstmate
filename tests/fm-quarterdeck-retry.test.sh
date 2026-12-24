#!/usr/bin/env bash
# tests/fm-quarterdeck-retry.test.sh - Quarterdeck answers that were refused,
# interrupted, or replaced, and the response ids that acknowledge each one.
set -u

# shellcheck source=tests/quarterdeck-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/quarterdeck-helpers.sh"

test_later_keeps_the_hold_and_reports_a_refusal_once() {
  local home key body policy
  home=$(page_home later-keeps)
  key=fm:testhome:expired:1:$STAMP
  FAKE_QUARTERDECK_CAPS=snooze captain "$home" hold expired --title "Expired" --reason "captain must decide (soon)" \
    --repo sample --option north --option south --recommend north --until 2000-01-01 >/dev/null || fail "hold failed"
  mkdir -p "$home/data/expired"
  policy="$home/data/expired/hold-pr-policy.json"
  printf '{}\n' > "$policy"
  page_cli "$home" snooze "$key" --until 2099-02-03
  arm_listener "$home"
  FAKE_QUARTERDECK_CAPS=snooze run_listener_once "$home" quarterdeck-testhome >/dev/null
  assert_contains "$(tasks_in "$home" show expired --full)" "hold_until: 2099-02-03" "Later did not move the date"
  [ -f "$policy" ] || fail "Later dropped the PR settlement policy"
  [ "$(jq -c '.options' <<<"$(page_item "$home" "$key")")" = '["north","south"]' ] || fail "Later dropped the options"
  [ "$(item_status "$home" "$key")" = open ] || fail "Later replaced the item"

  (cd "$home" && tasks-axi unhold expired) >/dev/null || fail "could not unhold"
  page_cli "$home" snooze "$key" --until 2099-03-04
  rm -f "$home/once.done"
  FAKE_QUARTERDECK_CAPS=snooze run_listener_once "$home" quarterdeck-testhome >/dev/null
  body=$(jq -r '.body' <<<"$(page_item "$home" "$key")")
  assert_contains "$body" "Result: not applied: task expired is not held for the captain" \
    "the refused Later does not say why: $body"
  : > "$home/page.log"
  rm -f "$home/once.done"
  FAKE_QUARTERDECK_CAPS=snooze run_listener_once "$home" quarterdeck-testhome >/dev/null
  if grep -q '^add fm:' "$home/page.log"; then
    fail "a refused Later was retried at once: $(cat "$home/page.log")"
  fi
  pass "Later moves only the date, and a refused one says why and waits before retrying"
}

test_an_old_answer_never_reaches_a_newer_question() {
  local home show old new item
  home=$(page_home stale)
  old=fm:testhome:asked:1:$STAMP
  new=fm:testhome:asked:2:20260203040506
  captain "$home" hold asked --title "Asked" --reason "captain must decide the first thing" --repo sample \
    --needs decision --option yes --option no --recommend yes >/dev/null \
    || fail "hold failed"
  page_cli "$home" answer "$old" "yes to the first"
  (cd "$home" && tasks-axi unhold asked) >/dev/null || fail "could not unhold"
  mv "$home/config/quarterdeck" "$home/flag"
  FM_CAPTAIN_HOLD_NOW=2026-02-03T04:05:06Z captain "$home" hold asked --reason "captain must decide the second thing" \
    >/dev/null || fail "second hold failed"
  mv "$home/flag" "$home/config/quarterdeck"
  arm_listener "$home"
  run_listener_once "$home" quarterdeck-testhome >/dev/null
  show=$(tasks_in "$home" show asked --full)
  assert_contains "$show" "hold_kind: captain" "an old answer resolved a newer question: $show"
  case "$show" in *"yes to the first"*) fail "an old answer was recorded on a newer question: $show" ;; esac
  assert_contains "$(jq -r '.body' <<<"$(page_item "$home" "$old")")" "Result: not applied: a newer question" \
    "the old item does not say its answer was dropped"
  FAKE_QUARTERDECK_CAPS="resolve-reason" quarterdeck "$home" sync || fail "sync after stale answer failed"
  item=$(page_item "$home" "$old")
  assert_equals "closed" "$(jq -r '.status' <<<"$item")" "sync did not retire the superseded old card: $item"
  assert_equals "firstmate" "$(jq -r '.closedBy' <<<"$item")" "sync did not attribute supersede to the acting supervisor: $item"
  assert_equals "reconciled: Replaced by a new captain question on this task: captain must decide the second thing" \
    "$(jq -r '.closeReason // ""' <<<"$item")" "sync did not pass the recorded replacement cause: $item"
  assert_equals "open" "$(item_status "$home" "$new")" "sync did not leave the newer card open"
  pass "an answer to a replaced question is never applied to the newer one"
}

test_reconcile_note_replaces_the_recheck_result() {
  local home key body note
  home=$(page_home recheck-note)
  key=fm:testhome:check:1:$STAMP
  captain "$home" hold check --title "Check" --reason "captain must confirm" --repo sample \
    --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold failed"
  FAKE_QUARTERDECK_ACTION=recheck page_cli "$home" answer "$key" "still open?"
  arm_listener "$home"
  run_listener_once "$home" quarterdeck-testhome >/dev/null
  note="$home/note.txt"
  printf 'The question still stands.\n' > "$note"
  captain "$home" reconcile note check --note-file "$note" >/dev/null || fail "reconcile note failed"
  body=$(jq -r '.body' <<<"$(page_item "$home" "$key")")
  [ "$(tail -n 1 <<<"$body")" = "Result: still open (checked 2026-01-02): The question still stands." ] \
    || fail "the re-check outcome did not replace the pending line: $body"
  case "$body" in *"Task note: "*) fail "re-check bookkeeping shows as the task note: $body" ;; esac
  pass "a reconcile note replaces the pending re-check line"
}

test_auto_recheck_retries_a_request_that_was_not_filed() {
  local home
  home=$(page_home auto 'home-id=testhome
auto-recheck-days=7')
  FM_CAPTAIN_HOLD_NOW=2020-01-01T00:00:00Z captain "$home" hold old-call --title "Old" --reason "captain must decide" \
    --repo sample --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold failed"
  : > "$home/state/reconcile-requests"
  if quarterdeck "$home" sync >/dev/null 2>&1; then
    fail "sync reported success although the request was not filed"
  fi
  rm -f "$home/state/reconcile-requests"
  quarterdeck "$home" sync || fail "second sync failed"
  [ -f "$home/state/reconcile-requests/old-call.request" ] || fail "the failed re-check was not retried"
  [ "$(grep -c 'check: reconcile-request old-call' "$home/state/.wake-queue")" = 1 ] \
    || fail "the new re-check request did not raise one wake: $(cat "$home/state/.wake-queue" 2>/dev/null)"
  sed -i.bak 's/^rechecked_at=.*/rechecked_at=0/' "$home"/state/quarterdeck/items/old-call.*.rec
  quarterdeck "$home" sync || fail "third sync failed"
  [ "$(grep -c 'check: reconcile-request old-call' "$home/state/.wake-queue")" = 1 ] \
    || fail "an already-filed re-check raised another wake: $(cat "$home/state/.wake-queue")"
  pass "an automatic re-check that was not filed is retried, and a new request wakes once"
}

test_an_interrupted_park_is_finished_not_asked_again() {
  local home key show
  home=$(page_home park-interrupted)
  key=fm:testhome:idea:1:$STAMP
  captain "$home" hold idea --title "Idea" --reason "captain must decide on the idea" --repo sample \
    --needs decision --option yes --option no --recommend yes >/dev/null \
    || fail "hold failed"
  FAKE_QUARTERDECK_ACTION=someday page_cli "$home" answer "$key" "never mind"
  arm_listener "$home"
  fail_tasks_once "$home" "--kind parked"
  run_listener_once "$home" quarterdeck-testhome >/dev/null
  [ ! -e "$home/fail-once" ] || fail "the injected park failure never fired"
  show=$(tasks_in "$home" show idea --full)
  assert_contains "$show" "hold_kind: captain" "the park was not interrupted: $show"
  assert_contains "$show" "Resolution mode: parked" "the interrupted park left no resolution record: $show"
  quarterdeck "$home" sync || fail "sync failed"
  [ "$(item_status "$home" "$key")" = answered ] || fail "sync retired the interrupted call's item"
  if jq -e '.[] | select(.key | startswith("fm:testhome:idea:2:"))' "$home/page.json" >/dev/null; then
    fail "sync asked the interrupted call again under a new key: $(cat "$home/page.json")"
  fi
  rm -f "$home/once.done"
  FM_QUARTERDECK_RETRY_SECONDS=0 run_listener_once "$home" quarterdeck-testhome >/dev/null
  show=$(tasks_in "$home" show idea --full)
  assert_contains "$show" "hold_kind: parked" "the retry did not finish the park: $show"
  [ "$(grep -o 'Resolution recorded by fm-captain-hold[.]' <<<"$show" | wc -l | tr -d ' ')" = 1 ] \
    || fail "the retry wrote a second resolution record: $show"
  [ "$(item_status "$home" "$key")" = closed ] || fail "the finished park left its item open"
  assert_result_key "$home" "$key" "parked; it stays in the backlog and is not asked again"
  pass "an interrupted park is finished by its retry, never asked again"
}

test_an_interrupted_answer_close_is_finished() {
  local home key show
  home=$(page_home answer-interrupted)
  key=fm:testhome:pick:1:$STAMP
  captain "$home" hold pick --title "Pick" --reason "captain must pick" --repo sample --option north --option south --recommend north >/dev/null \
    || fail "hold failed"
  page_cli "$home" answer "$key" north
  arm_listener "$home"
  fail_tasks_once "$home" "done pick"
  run_listener_once "$home" quarterdeck-testhome >/dev/null
  [ ! -e "$home/fail-once" ] || fail "the injected close failure never fired"
  show=$(tasks_in "$home" show pick --full)
  assert_contains "$show" "state: done" "the listener did not finish the interrupted close: $show"
  [ "$(item_status "$home" "$key")" = closed ] || fail "the finished answer left its item open"
  assert_result_key "$home" "$key" "closed; your answer is recorded"
  pass "an answer whose close was interrupted is finished by the listener's replay"
}

test_a_failed_later_keeps_the_captains_date() {
  local caps
  for caps in snooze 'snooze wait'; do
    check_failed_later_is_retried "later-failed-${caps// /-}" "$caps"
  done
  pass "a Later that failed keeps the captain's date on the page until its retry applies it, with or without wait"
}

check_failed_later_is_retried() {  # <name> <caps>
  local home key caps=$2
  home=$(page_home "$1")
  key=fm:testhome:dated:1:$STAMP
  FAKE_QUARTERDECK_CAPS=$caps captain "$home" hold dated --title "Dated" --reason "captain must decide" --repo sample \
    --needs decision --option yes --option no --recommend yes --until 2099-01-01 >/dev/null || fail "hold failed"
  page_cli "$home" snooze "$key" --until 2099-02-03
  arm_listener "$home"
  fail_tasks_once "$home" "2099-02-03"
  FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome >/dev/null
  [ ! -e "$home/fail-once" ] || fail "the injected re-hold failure never fired"
  assert_contains "$(jq -r '.body' <<<"$(page_item "$home" "$key")")" "Result: not applied:" \
    "the failed Later does not say so"
  FAKE_QUARTERDECK_CAPS=$caps quarterdeck "$home" sync || fail "sync failed"
  [ "$(jq -r '.snoozedUntil' <<<"$(page_item "$home" "$key")")" = 2099-02-03 ] \
    || fail "sync overwrote the captain's pending date: $(page_item "$home" "$key")"
  rm -f "$home/once.done"
  FAKE_QUARTERDECK_CAPS=$caps FM_QUARTERDECK_RETRY_SECONDS=0 run_listener_once "$home" quarterdeck-testhome >/dev/null
  assert_contains "$(tasks_in "$home" show dated --full)" "hold_until: 2099-02-03" "the retried Later was not applied"
}

test_a_failed_later_never_outlives_a_new_date() {
  local home key next today real_date
  # One fixed day for the script and the check, so midnight cannot fall between them.
  today=2098-05-06
  real_date=$(command -v date)
  for next in redated later; do
    home=$(page_home "later-overtaken-$next")
    cat > "$home/fakebin/date" <<SH
#!/usr/bin/env bash
[ "\$*" != "-u +%Y-%m-%d" ] || { echo $today; exit 0; }
exec "$real_date" "\$@"
SH
    chmod +x "$home/fakebin/date"
    key=fm:testhome:dated:1:$STAMP
    FAKE_QUARTERDECK_CAPS=snooze captain "$home" hold dated --title "Dated" --reason "captain must decide" --repo sample \
      --needs decision --option yes --option no --recommend yes --until 2099-01-01 >/dev/null || fail "hold failed"
    page_cli "$home" snooze "$key" --until 2099-02-03
    arm_listener "$home"
    fail_tasks_once "$home" "2099-02-03"
    FAKE_QUARTERDECK_CAPS=snooze run_listener_once "$home" quarterdeck-testhome >/dev/null
    [ ! -e "$home/fail-once" ] || fail "the injected re-hold failure never fired"
    [ "$(jq -r '.acknowledged' <<<"$(page_item "$home" "$key")")" = true ] \
      || fail "a refused Later was never marked received"
    if [ "$next" = redated ]; then
      FAKE_QUARTERDECK_CAPS=snooze captain "$home" hold dated --reason "captain must decide" --until 2099-03-04 >/dev/null \
        || fail "re-dating hold failed"
    else
      page_cli "$home" snooze "$key" --until 2099-03-04
      rm -f "$home/once.done"
      FAKE_QUARTERDECK_CAPS=snooze run_listener_once "$home" quarterdeck-testhome >/dev/null
    fi
    FAKE_QUARTERDECK_CAPS=snooze captain "$home" hold dated --reason "captain must decide" >/dev/null \
      || fail "undated hold failed"
    [ "$(jq -r '.snoozedUntil' <<<"$(page_item "$home" "$key")")" = "$today" ] \
      || fail "an overtaken Later ($next) kept a live call snoozed: $(page_item "$home" "$key")"
  done
  pass "a re-date or a newer Later ends a failed Later, and a refused one is acknowledged"
}

test_response_ids_reach_ack_and_result_when_offered() {
  local home key item body
  home=$(page_home response-ids)
  key=fm:testhome:pick:1:$STAMP
  captain "$home" hold pick --title "Pick" --reason "captain must pick" --repo sample --option north --option south --recommend north >/dev/null \
    || fail "hold failed"
  FAKE_QUARTERDECK_CAPS=response page_cli "$home" answer "$key" north
  arm_listener "$home"
  FAKE_QUARTERDECK_CAPS=response run_listener_once "$home" quarterdeck-testhome >/dev/null
  item=$(page_item "$home" "$key")
  [ -n "$(jq -r '.responseId // empty' <<<"$item")" ] || fail "the fake page sent no response id: $item"
  [ "$(jq -r '.ackedResponse' <<<"$item")" = "$(jq -r '.responseId' <<<"$item")" ] \
    || fail "received was not acknowledged with the response id: $item"
  [ "$(jq -r '.resultResponse' <<<"$item")" = "$(jq -r '.responseId' <<<"$item")" ] \
    || fail "the result did not carry the response id: $item"
  [ "$(jq -r '.result' <<<"$item")" = "closed; your answer is recorded" ] || fail "the result went astray: $item"
  body=$(jq -r '.body' <<<"$item")
  case "$body" in *"Result: "*) fail "a page with a result command still got a body result line: $body" ;; esac
  pass "response ids reach ack and result when the page command offers them"
}

test_result_passes_the_line_as_text_when_the_page_command_requires_it() {
  local home key item
  home=$(page_home result-text)
  captain "$home" hold pick --title "Pick" --reason "captain must pick" --repo sample --option north --option south --recommend north >/dev/null \
    || fail "hold failed"
  key=fm:testhome:pick:1:$STAMP
  FAKE_QUARTERDECK_CAPS="response result-text" quarterdeck "$home" result "$key" "closed; your answer is recorded" \
    || fail "the result command failed against a page command that requires --text"
  item=$(page_item "$home" "$key")
  [ "$(jq -r '.result' <<<"$item")" = "closed; your answer is recorded" ] \
    || fail "the result line did not reach the page command: $item"
  case "$(cat "$home/page.log")" in
    *'--text '*) ;;
    *) fail "the result line was not passed as --text: $(cat "$home/page.log")" ;;
  esac
  pass "the result command passes its line as --text to a page command that requires it"
}

test_removing_the_flag_retires_the_listener() {
  local home out
  home=$(page_home turned-off)
  quarterdeck "$home" listen >/dev/null || fail "listen failed"
  rm -f "$home/config/quarterdeck"
  fm_test_track_procevent_home "$home" "$home/procevent-claims"
  out=$(run_listener_once "$home" quarterdeck-testhome)
  assert_contains "$out" "retired: quarterdeck-testhome" "the listener stayed registered: $out"
  [ ! -s "$home/state/.wake-queue" ] || fail "turning the page off raised a wake: $(cat "$home/state/.wake-queue")"
  pass "removing the flag retires the listener quietly"
}

test_wait_events_shape_handles_answer_snooze_and_recheck() {
  local home caps out show item
  caps="action actions snooze wait response"
  home=$(page_home wait-events)
  (cd "$home" && tasks-axi add work-a "Build widget" --kind ship --repo sample) >/dev/null || fail "could not add work-a"
  FAKE_QUARTERDECK_CAPS=$caps captain "$home" hold pick-route --title "Pick a route" --reason "captain must pick" \
    --repo sample --option A --option B --recommend A >/dev/null || fail "hold pick-route failed"
  FAKE_QUARTERDECK_CAPS=$caps captain "$home" hold work-a --reason "captain must say whether to build it" \
    --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold work-a failed"
  FAKE_QUARTERDECK_CAPS=$caps captain "$home" hold later-call --title "Later" --reason "captain must decide later" \
    --repo sample --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold later-call failed"
  FAKE_QUARTERDECK_CAPS=$caps captain "$home" hold check-c --title "Check" --reason "captain must confirm" \
    --repo sample --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold check-c failed"
  FAKE_QUARTERDECK_CAPS=$caps page_cli "$home" answer "fm:testhome:pick-route:1:$STAMP" "A"
  FAKE_QUARTERDECK_CAPS=$caps page_cli "$home" answer "fm:testhome:work-a:1:$STAMP" "queue it" --action backlog
  FAKE_QUARTERDECK_CAPS=$caps page_cli "$home" snooze "fm:testhome:later-call:1:$STAMP" --until 2099-02-03
  FAKE_QUARTERDECK_CAPS=$caps page_cli "$home" answer "fm:testhome:check-c:1:$STAMP" "is this still open?" --action recheck
  : > "$home/page.log"
  arm_listener "$home"
  out=$(FAKE_QUARTERDECK_ARRIVES_IN_WAIT=1 FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome)
  grep -q '^wait --session testhome ' "$home/page.log" \
    || fail "the listener did not use wait --json: $(cat "$home/page.log")"
  assert_contains "$out" "answers-fed: quarterdeck-testhome" "wait events never reached the answers intake: $out"
  assert_contains "$out" "autohandled: quarterdeck-testhome" "wait events were not autohandled: $out"
  show=$(tasks_in "$home" show pick-route --full)
  assert_contains "$show" "state: done" "wait answer did not close the decision: $show"
  assert_contains "$show" "Answer: A" "wait answer lost the selected answer: $show"
  item=$(page_item "$home" "fm:testhome:pick-route:1:$STAMP")
  [ "$(jq -r '.status' <<<"$item")" = closed ] || fail "wait answer left its page item open: $item"
  [ "$(jq -r '.acknowledged' <<<"$item")" = true ] || fail "wait answer was not acknowledged: $item"
  [ "$(jq -r '.ackedResponse' <<<"$item")" = "$(jq -r '.responseId' <<<"$item")" ] \
    || fail "wait answer ack lost the responseId: $item"
  show=$(tasks_in "$home" show work-a --full)
  assert_contains "$show" "Resolution mode: released" "wait backlog answer did not release work-a: $show"
  [ "$(jq -r '.status' <<<"$(page_item "$home" "fm:testhome:work-a:1:$STAMP")")" = closed ] \
    || fail "wait backlog answer left work-a open"
  show=$(tasks_in "$home" show later-call --full)
  assert_contains "$show" "hold_until: 2099-02-03" "wait snooze event did not defer later-call: $show"
  item=$(page_item "$home" "fm:testhome:later-call:1:$STAMP")
  [ "$(jq -r '.snoozeAcknowledged' <<<"$item")" = true ] || fail "wait snooze was not acknowledged: $item"
  [ "$(jq -r '.ackedResponse' <<<"$item")" = "$(jq -r '.responseId' <<<"$item")" ] \
    || fail "wait snooze ack lost the responseId: $item"
  [ -f "$home/state/reconcile-requests/check-c.request" ] \
    || fail "wait recheck event did not file a reconcile request"
  item=$(page_item "$home" "fm:testhome:check-c:1:$STAMP")
  [ "$(jq -r '.status' <<<"$item")" = open ] || fail "wait recheck closed check-c instead of keeping it open: $item"
  [ "$(jq -r '.recheckAcknowledged' <<<"$item")" = true ] || fail "wait recheck was not acknowledged: $item"
  [ "$(jq -r '.ackedResponse' <<<"$item")" = "$(jq -r '.responseId' <<<"$item")" ] \
    || fail "wait recheck ack lost the responseId: $item"
  pass "wait --json events carry answer, snooze, and recheck triggers back through the listener"
}

test_wait_event_fields_take_precedence_and_bare_array_still_works() {
  local home key_ans key_snz out
  home=$(page_home wait-precedence)
  key_ans="fm:testhome:pick-ev:1:$STAMP"
  key_snz="fm:testhome:later-ev:1:$STAMP"
  captain "$home" hold pick-ev --title "Pick ev" --reason "captain must pick" --repo sample --option A --option B --recommend A >/dev/null \
    || fail "hold pick-ev failed"
  captain "$home" hold later-ev --title "Later ev" --reason "captain must decide" --repo sample \
    --needs decision --option yes --option no --recommend yes >/dev/null \
    || fail "hold later-ev failed"

  # Event-level trigger, responseId, answer, answeredAt, and snoozedUntil take
  # precedence over the nested item's fields.
  cat > "$home/fakebin/firstmate-quarterdeck" <<SH
#!/usr/bin/env bash
case "\$1 \${2:-}" in
  "wait --help") exit 0 ;;
  "list "*) printf '{"count":0,"items":[]}\n'; exit 0 ;;
esac
cat <<'JSON'
{"session":"testhome","timedOut":false,"events":[
  {"trigger":"answer","key":"$key_ans","responseId":"ev-resp-1","answer":"event-choice","answeredAt":"2026-01-02T05:00:00Z",
   "item":{"key":"$key_ans","status":"open","answer":"item-choice","answeredAt":"2026-01-02T04:00:00Z","acknowledged":false,"responseId":"item-resp-1","snoozedUntil":"2099-01-01"}},
  {"trigger":"snooze","key":"$key_snz","responseId":"ev-resp-2","snoozedUntil":"2099-05-06",
   "item":{"key":"$key_snz","status":"open","snoozedUntil":"2099-01-01","responseId":"item-resp-2"}}
]}
JSON
SH
  chmod +x "$home/fakebin/firstmate-quarterdeck"
  out=$(PATH="$home/fakebin:$PATH" FM_QUARTERDECK_WAIT_SECONDS=2 FM_QUARTERDECK_POLL_SECONDS=1 \
    "$ROOT/bin/fm-procevent-quarterdeck.sh" poll --home "$home" --state "$home/state" --config "$home/config") \
    || fail "poll failed on wait events with precedence overrides: $out"
  [ "$(jq -r '.items | length' <<<"$out")" = 2 ] || fail "expected 2 items from wait events: $out"
  [ "$(jq -r '.items[0] | [.trigger,.answer,.answeredAt,.responseId] | join("|")' <<<"$out")" \
    = "answer|event-choice|2026-01-02T05:00:00Z|ev-resp-1" ] \
    || fail "event fields did not take precedence on answer event: $out"
  [ "$(jq -r '.items[1] | [.trigger,.snoozedUntil,.responseId] | join("|")' <<<"$out")" \
    = "snooze|2099-05-06|ev-resp-2" ] \
    || fail "event fields did not take precedence on snooze event: $out"

  # Bare JSON array from list --json is still accepted.
  cat > "$home/fakebin/firstmate-quarterdeck" <<SH
#!/usr/bin/env bash
case "\$1 \${2:-}" in
  "wait --help") exit 2 ;;
esac
cat <<'JSON'
[{"key":"$key_ans","status":"answered","answer":"bare-choice","answeredAt":"2026-01-02T06:00:00Z","acknowledged":false,"responseId":"bare-resp"}]
JSON
SH
  chmod +x "$home/fakebin/firstmate-quarterdeck"
  out=$(PATH="$home/fakebin:$PATH" FM_QUARTERDECK_WAIT_SECONDS=2 FM_QUARTERDECK_POLL_SECONDS=1 \
    "$ROOT/bin/fm-procevent-quarterdeck.sh" poll --home "$home" --state "$home/state" --config "$home/config") \
    || fail "poll failed on bare array: $out"
  [ "$(jq -r '.items[0] | [.trigger,.answer,.answeredAt,.responseId] | join("|")' <<<"$out")" \
    = "answer|bare-choice|2026-01-02T06:00:00Z|bare-resp" ] \
    || fail "bare array item was not read cleanly: $out"
  pass "wait event fields take precedence over item fields, and bare arrays still work"
}

test_list_read_recheck_and_later_use_per_response_ids() {
  local home caps key item show wait_out
  caps="action actions snooze wait response"

  # Recheck at T1 followed by Later at T2 on the same item, read through list:
  # item.responseId is T2, so recheck must ack T1 and leave Later for the next pass.
  home=$(page_home recheck-then-later)
  key="fm:testhome:both-a:1:$STAMP"
  FAKE_QUARTERDECK_CAPS=$caps captain "$home" hold both-a --title "Both A" --reason "captain must decide" \
    --repo sample --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold both-a failed"
  FAKE_QUARTERDECK_CAPS=$caps FAKE_QUARTERDECK_NOW=2026-01-02T04:00:01Z \
    page_cli "$home" answer "$key" "still open?" --action recheck
  FAKE_QUARTERDECK_CAPS=$caps FAKE_QUARTERDECK_NOW=2026-01-02T04:00:02Z \
    page_cli "$home" snooze "$key" --until 2099-02-03
  arm_listener "$home"
  FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome >/dev/null
  [ -f "$home/state/reconcile-requests/both-a.request" ] || fail "recheck-then-Later lost the re-check request"
  item=$(page_item "$home" "$key")
  [ "$(jq -r '.recheckAcknowledged' <<<"$item")" = true ] \
    || fail "recheck-then-Later acked the wrong response id; recheck stayed unacked: $item"
  [ "$(jq -r '.snoozeAcknowledged' <<<"$item")" = false ] \
    || fail "recheck-then-Later prematurely acked the snooze: $item"
  rm -f "$home/once.done"
  FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome >/dev/null
  show=$(tasks_in "$home" show both-a --full)
  assert_contains "$show" "hold_until: 2099-02-03" "recheck-then-Later never applied the Later snooze: $show"
  item=$(page_item "$home" "$key")
  [ "$(jq -r '.snoozeAcknowledged' <<<"$item")" = true ] || fail "Later was not acknowledged on pass 2: $item"
  wait_out=$(FAKE_QUARTERDECK_CAPS=$caps page_env "$home" "$home/fakebin/firstmate-quarterdeck" wait --session testhome --json)
  [ "$(jq -r '.events | length' <<<"$wait_out")" = 0 ] \
    || fail "recheck-then-Later left pending wait events: $wait_out"

  # Later at T1 followed by recheck at T2 on the same item:
  # recheck acks T2 first, then Later must ack T1 (not item.responseId T2).
  home=$(page_home later-then-recheck)
  key="fm:testhome:both-b:1:$STAMP"
  FAKE_QUARTERDECK_CAPS=$caps captain "$home" hold both-b --title "Both B" --reason "captain must decide" \
    --repo sample --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold both-b failed"
  FAKE_QUARTERDECK_CAPS=$caps FAKE_QUARTERDECK_NOW=2026-01-02T05:00:01Z \
    page_cli "$home" snooze "$key" --until 2099-03-04
  FAKE_QUARTERDECK_CAPS=$caps FAKE_QUARTERDECK_NOW=2026-01-02T05:00:02Z \
    page_cli "$home" answer "$key" "still open?" --action recheck
  arm_listener "$home"
  FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome >/dev/null
  [ -f "$home/state/reconcile-requests/both-b.request" ] || fail "Later-then-recheck lost the re-check request"
  item=$(page_item "$home" "$key")
  [ "$(jq -r '.recheckAcknowledged' <<<"$item")" = true ] || fail "Later-then-recheck did not ack recheck: $item"
  [ "$(jq -r '.snoozeAcknowledged' <<<"$item")" = false ] || fail "Later-then-recheck prematurely acked snooze: $item"
  rm -f "$home/once.done"
  FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome >/dev/null
  show=$(tasks_in "$home" show both-b --full)
  assert_contains "$show" "hold_until: 2099-03-04" "Later-then-recheck never applied the Later snooze: $show"
  item=$(page_item "$home" "$key")
  [ "$(jq -r '.snoozeAcknowledged' <<<"$item")" = true ] \
    || fail "Later-then-recheck acked the wrong response id; snooze stayed unacked: $item"
  wait_out=$(FAKE_QUARTERDECK_CAPS=$caps page_env "$home" "$home/fakebin/firstmate-quarterdeck" wait --session testhome --json)
  [ "$(jq -r '.events | length' <<<"$wait_out")" = 0 ] \
    || fail "Later-then-recheck left pending wait events: $wait_out"
  pass "list-read re-check and Later on the same item each acknowledge their own response id"
}

test_later_keeps_the_hold_and_reports_a_refusal_once
test_an_old_answer_never_reaches_a_newer_question
test_reconcile_note_replaces_the_recheck_result
test_auto_recheck_retries_a_request_that_was_not_filed
test_removing_the_flag_retires_the_listener
test_an_interrupted_park_is_finished_not_asked_again
test_an_interrupted_answer_close_is_finished
test_a_failed_later_keeps_the_captains_date
test_a_failed_later_never_outlives_a_new_date
test_response_ids_reach_ack_and_result_when_offered
test_result_passes_the_line_as_text_when_the_page_command_requires_it
test_wait_events_shape_handles_answer_snooze_and_recheck
test_wait_event_fields_take_precedence_and_bare_array_still_works
test_list_read_recheck_and_later_use_per_response_ids
require_no_writes_outside_quarterdeck_home
