#!/usr/bin/env bash
# tests/fm-quarterdeck-reopen.test.sh - Quarterdeck calls the captain overrules
# or reopens, and responses that arrive on a card with no local record.
set -u

# shellcheck source=tests/quarterdeck-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/quarterdeck-helpers.sh"

test_take_down_ends_the_hold() {
  local home show
  home=$(page_home take-down)
  printf 'Answer: yes\n' > "$home/decision.txt"
  captain "$home" hold gone --title "Gone" --reason "Ship it?" --repo sample \
    --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold failed"
  captain "$home" answer gone --decision-file "$home/decision.txt" --source "captain chat" >/dev/null || fail "answer failed"
  (cd "$home" && tasks-axi reopen gone) >/dev/null || fail "could not reopen"
  show=$(cd "$home" && tasks-axi show gone --full)
  assert_contains "$show" "held: no" "a reopened task whose question was taken down is still held"
  quarterdeck "$home" sync >/dev/null 2>&1 || true
  assert_equals 0 "$(jq '[.[] | select(.status == "open" and (.key | startswith("fm:testhome:gone:")))] | length' "$home/page.json")" \
    "the reopened task asked its question again"
  captain "$home" hold again --title "Again" --reason "Ship it?" --repo sample \
    --needs decision --option yes --option no --recommend yes >/dev/null || fail "second hold failed"
  captain "$home" answer again --decision-file "$home/decision.txt" --source "captain chat" >/dev/null || fail "second answer failed"
  # A take-down cut off before the hold ended.
  (cd "$home" && tasks-axi hold again --kind captain --reason "Ship it?") >/dev/null || fail "could not put the hold back"
  captain "$home" answer again --decision-file "$home/decision.txt" --source "captain chat" >/dev/null || fail "the retry failed"
  assert_contains "$(cd "$home" && tasks-axi show again --full)" "held: no" "the retried take-down left the hold"
  captain "$home" hold down --title "Down" --reason "Ship it?" --repo sample \
    --needs decision --option yes --option no --recommend yes >/dev/null || fail "third hold failed"
  captain "$home" reconcile close down --evidence-file "$home/decision.txt" --by firstmate >/dev/null || fail "the close failed"
  captain "$home" reopen down --words-file "$home/decision.txt" >/dev/null || fail "the reopen failed"
  assert_contains "$(cd "$home" && tasks-axi show down --full)" "hold_reason: \"fm-hold-v1:$(printf 'Ship it?' | base64)\"" \
    "the reopened task lost its question"
  pass "taking a question down ends its hold, also on a retry, so a reopened task asks nothing"
}

test_overrule_reopen_restores_captain_call_and_wakes_owner() {
  local home ev key show item read_out result_file caps="wait response result-text resolve-reason resolve-decision"
  home=$(page_home overrule-reopen)
  ev="$home/evidence.txt"
  printf 'Deferred deploy until Monday because nightly checks were noisy.\n' > "$ev"

  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" hold deploy-win --title "Deploy window" \
    --reason "Should we deploy tonight?" --repo sample --needs decision \
    --option "Deploy tonight => ships fix today" --option "Wait until Monday => avoids weekend risk" \
    --recommend "Wait until Monday" >/dev/null || fail "hold deploy-win failed"
  key="fm:testhome:deploy-win:1:$STAMP"

  # Supervisor closes it with a recorded decision; local .rec is deleted.
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" reconcile close deploy-win --evidence-file "$ev" --by firstmate >/dev/null \
    || fail "reconcile close deploy-win failed"
  [ ! -e "$home/state/quarterdeck/items/deploy-win.1.$STAMP.rec" ] || fail "retire left local .rec behind"
  item=$(page_item "$home" "$key")
  assert_equals "closed" "$(jq -r '.status' <<<"$item")" "deploy-win was not closed on page"
  assert_equals "Deferred deploy until Monday because nightly checks were noisy." "$(jq -r '.closedDecision // ""' <<<"$item")" \
    "closed card did not keep decision: $item"

  # Captain clicks Overrule with his words.
  FAKE_QUARTERDECK_NOW="2026-01-02T05:00:00Z" FAKE_QUARTERDECK_CAPS="$caps" \
    page_cli "$home" reopen "$key" "Deploy tonight anyway; the failing test is flaky."
  arm_listener "$home"
  FAKE_QUARTERDECK_CAPS="$caps" run_listener_once "$home" quarterdeck-testhome >/dev/null

  # 1. Backlog call is restored with the captain's words recorded as his and original options intact.
  show=$(tasks_in "$home" show deploy-win --full)
  assert_contains "$show" "state: queued" "overrule did not reopen the closed task: $show"
  assert_contains "$show" "hold_kind: captain" "overrule did not restore captain hold: $show"
  assert_contains "$show" "Captain overruled supervisor close" "overrule did not attribute words to captain: $show"
  assert_contains "$show" "Deploy tonight anyway; the failing test is flaky." "overrule did not record captain words: $show"
  assert_contains "$show" 'Captain hold options: [\"Deploy tonight\",\"Wait until Monday\"]' "overrule lost options: $show"
  assert_contains "$show" "Recommendation: Wait until Monday" "overrule lost recommendation: $show"

  # 2. Quarterdeck reopened card is updated in place (no duplicate card), acknowledged, and has a result line.
  assert_equals "1" "$(jq 'length' "$home/page.json")" "overrule minted a duplicate card: $(cat "$home/page.json")"
  item=$(page_item "$home" "$key")
  assert_equals "open" "$(jq -r '.status' <<<"$item")" "reopened card did not stay open: $item"
  assert_equals "true" "$(jq -r '.reopenedAcknowledged' <<<"$item")" "reopen was not acknowledged: $item"
  assert_equals "2026-01-02T05:00:00Z" "$(jq -r '.ackedResponse // ""' <<<"$item")" "reopen ack missed responseId: $item"
  assert_contains "$(jq -r '.result // ""' <<<"$item")" "reopened with your words" "reopen result line missing: $item"
  assert_contains "$(jq -r '.body // ""' <<<"$item")" "Deploy tonight anyway; the failing test is flaky." \
    "reopened card body did not include captain words: $item"

  # 3. Owner was woken and `read` explains to act on the captain's words and ask again only if unsettled.
  assert_contains "$(cat "$home/state/.wake-queue")" "procevent quarterdeck quarterdeck-testhome" \
    "overrule did not wake the owner: $(cat "$home/state/.wake-queue")"
  result_file=$(find "$home/state" -type f -name '*.result' -exec grep -l 'Deploy tonight anyway' {} + | head -n 1)
  [ -n "$result_file" ] || fail "no captured procevent result file for reopen"
  read_out=$(page_env "$home" env PATH="$home/fakebin:$PATH" FM_HOME="$home" \
    "$ROOT/bin/fm-procevent-quarterdeck.sh" read "$result_file") || fail "read failed"
  assert_contains "$read_out" "reopen" "read output did not identify reopen: $read_out"
  assert_contains "$read_out" "ask again only when they do not settle it" "read output missing guidance: $read_out"
  assert_contains "$read_out" "Deploy tonight anyway; the failing test is flaky." "read output missing captain words: $read_out"

  # 4. Settling the reopened call as the captain closes THAT exact card under captain (never the overruled supervisor close).
  local ans="$home/overrule-ans.txt"
  printf 'Deploy tonight anyway; the failing test is flaky.\n' > "$ans"
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" answer deploy-win --decision-file "$ans" --source "Quarterdeck overrule" >/dev/null \
    || fail "answering reopened task failed"
  item=$(page_item "$home" "$key")
  assert_equals "closed" "$(jq -r '.status' <<<"$item")" "answering reopened task did not close reopened card: $item"
  assert_equals "captain" "$(jq -r '.closedBy' <<<"$item")" "answering reopened task credited old supervisor instead of captain: $item"
  assert_equals "Deploy tonight anyway; the failing test is flaky." "$(jq -r '.closedDecision // ""' <<<"$item")" \
    "answering reopened task did not record captain decision: $item"

  # 5. Reopen delivered via wait event (not list) also works when .rec is absent.
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" hold wait-overrule --title "Wait overrule" \
    --reason "Pick X or Y?" --repo sample --needs decision --option X --option Y --recommend X >/dev/null \
    || fail "hold wait-overrule failed"
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" reconcile close wait-overrule --evidence-file "$ev" --by firstmate >/dev/null \
    || fail "reconcile wait-overrule failed"
  key="fm:testhome:wait-overrule:1:$STAMP"
  FAKE_QUARTERDECK_NOW="2026-01-02T06:00:00Z" FAKE_QUARTERDECK_CAPS="$caps" \
    page_cli "$home" reopen "$key" "Use Y instead."
  rm -f "$home/once.done"
  FAKE_QUARTERDECK_ARRIVES_IN_WAIT=1 FAKE_QUARTERDECK_CAPS="$caps" \
    run_listener_once "$home" quarterdeck-testhome >/dev/null
  show=$(tasks_in "$home" show wait-overrule --full)
  assert_contains "$show" "hold_kind: captain" "wait-delivered reopen did not restore hold: $show"
  assert_contains "$show" "Use Y instead." "wait-delivered reopen did not record captain words: $show"

  # 6. Closed secondmate home tells main home on Overrule instead of waking itself.
  local parent closed main_notes
  closed=$(page_home overrule-closed)
  parent=$(close_home "$closed")
  FAKE_QUARTERDECK_CAPS="$caps" captain "$closed" hold sm-overrule --title "Secondmate question" \
    --reason "Ship patch?" --repo sample --needs decision --option Yes --option No --recommend Yes >/dev/null \
    || fail "hold sm-overrule failed"
  FAKE_QUARTERDECK_CAPS="$caps" captain "$closed" reconcile close sm-overrule --evidence-file "$ev" --by mate >/dev/null \
    || fail "reconcile sm-overrule failed"
  key="fm:testhome:sm-overrule:1:$STAMP"
  rm -f -- "$closed/state/.wake-queue"
  FAKE_QUARTERDECK_NOW="2026-01-02T07:00:00Z" FAKE_QUARTERDECK_CAPS="$caps" \
    page_cli "$closed" reopen "$key" "Please ship it now."
  arm_listener "$closed"
  FAKE_QUARTERDECK_CAPS="$caps" run_listener_once "$closed" quarterdeck-testhome >/dev/null
  show=$(tasks_in "$closed" show sm-overrule --full)
  assert_contains "$show" "hold_kind: captain" "closed secondmate overrule did not restore hold: $show"
  assert_contains "$show" "Please ship it now." "closed secondmate overrule did not record words: $show"
  [ ! -s "$closed/state/.wake-queue" ] || fail "closed secondmate was woken on overrule: $(cat "$closed/state/.wake-queue")"
  main_notes=$(inbox_notes "$parent")
  assert_contains "$main_notes" "Please ship it now." "closed secondmate overrule did not notify main home: $main_notes"

  # 7. Overrule on a superseded older card never takes over a newer open question on that task,
  # and Overrule after a PR-settlement release restores the original formatted question from the card body.
  : > "$home/config/hold-pr-settle"
  local pr_url="https://github.com/example/repo/pull/91" orig_q old_key new_key
  orig_q=$(printf 'Should we enable the retry back-off?\n\nContext\n- Option A keeps 5s.\n- Option B raises it to 30s.')
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" hold rel-overrule --title "Retry backoff" \
    --reason "$orig_q" --repo sample --needs decision --option A --option B --recommend A >/dev/null \
    || fail "hold rel-overrule failed"
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" pr-policy rel-overrule "$pr_url" merged release >/dev/null \
    || fail "pr-policy rel-overrule failed"
  mkdir -p "$home/data/rel-overrule"
  jq -n --arg url "$pr_url" '{
    schema: "fm-contributions.v1", task: "rel-overrule",
    records: [{ kind: "pr", url: $url, checked_at: "2026-01-02T04:00:00Z", error: null, retired: null,
      verdict: null, seen: [], pending: [], notified: [],
      observation: { state: "merged", head: "0123456789abcdef0123456789abcdef01234567", draft: false,
        mergeable: "mergeable", can_merge: true, review_decision: "APPROVED", checks: [], reviews: [], events: [] } }]
  }' > "$home/data/rel-overrule/contributions.json"
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" settle-pr rel-overrule "$pr_url" >/dev/null \
    || fail "settle-pr rel-overrule failed"
  old_key="fm:testhome:rel-overrule:1:$STAMP"
  # Overrule after release close restores the original formatted question (not just the title).
  FAKE_QUARTERDECK_NOW="2026-01-02T08:00:00Z" FAKE_QUARTERDECK_CAPS="$caps" \
    page_cli "$home" reopen "$old_key" "Keep discussing this."
  rm -f "$home/once.done"
  FAKE_QUARTERDECK_CAPS="$caps" run_listener_once "$home" quarterdeck-testhome >/dev/null
  item=$(page_item "$home" "$old_key")
  assert_contains "$(jq -r '.body // ""' <<<"$item")" "Should we enable the retry back-off?" \
    "overrule after release lost the original question: $item"
  assert_contains "$(jq -r '.body // ""' <<<"$item")" "- Option B raises it to 30s." \
    "overrule after release lost question formatting: $item"

  # Overruling an older card while a newer question is open leaves the newer question untouched,
  # closes the old card again with a plain one-sentence reason, and marks the capture NOT APPLIED.
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" hold sup-guard --title "Sup guard" \
    --reason "Old question Q1?" --repo sample --needs decision --option A --option B --recommend A >/dev/null \
    || fail "hold sup-guard Q1 failed"
  old_key="fm:testhome:sup-guard:1:$STAMP"
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" hold sup-guard --reason "New question Q2?" >/dev/null \
    || fail "replace sup-guard Q2 failed"
  new_key="fm:testhome:sup-guard:2:$STAMP"
  FAKE_QUARTERDECK_NOW="2026-01-02T09:00:00Z" FAKE_QUARTERDECK_CAPS="$caps" \
    page_cli "$home" reopen "$old_key" "Wait about Q1."
  rm -f "$home/once.done"
  FAKE_QUARTERDECK_CAPS="$caps" run_listener_once "$home" quarterdeck-testhome >/dev/null
  assert_equals "open" "$(item_status "$home" "$new_key")" "overruling old card closed newer Q2 card"
  assert_contains "$(jq -r '.body // ""' <<<"$(page_item "$home" "$new_key")")" "New question Q2?" \
    "overruling old card overwrote Q2 body"
  item=$(page_item "$home" "$old_key")
  assert_equals "closed" "$(jq -r '.status' <<<"$item")" "declined overrule left old card open: $item"
  assert_contains "$(jq -r '.result // ""' <<<"$item")" "a newer question is already open" \
    "overruling old card did not explain it was not applied: $item"
  assert_contains "$(jq -r '.closedDecision // ""' <<<"$item")" "Not reopened: a newer question is already open on task sup-guard; your words were sent to the owner." \
    "declined overrule did not close old card with a plain one-sentence decision: $item"
  result_file=$(find "$home/state" -type f -name '*.result' -exec grep -l 'Wait about Q1' {} + | head -n 1)
  [ -n "$result_file" ] || fail "no captured procevent result file for declined overrule"
  read_out=$(page_env "$home" env PATH="$home/fakebin:$PATH" FM_HOME="$home" \
    "$ROOT/bin/fm-procevent-quarterdeck.sh" read "$result_file") || fail "read declined overrule failed"
  assert_contains "$read_out" "NOT APPLIED:" "declined overrule read output did not say NOT APPLIED: $read_out"
  assert_contains "$read_out" "Wait about Q1." "declined overrule read output dropped captain words: $read_out"
  show=$(tasks_in "$home" show sup-guard --full)
  assert_not_contains "$show" "Wait about Q1." "overruling old card polluted newer open Q2 task: $show"

  pass "Overrule (reopen) restores the captain call with his words, updates the reopened card in place, and wakes the owner"
}

test_overrule_currency_replay_and_sibling_ids() {
  local home ev ev2 old_key new_key item show result_file read_out parent closed main_notes capture
  local caps="wait response result-text resolve-reason resolve-decision"
  home=$(page_home overrule-currency)
  ev="$home/ev1.txt"
  ev2="$home/ev2.txt"
  printf 'First supervisor close evidence.\n' > "$ev"
  printf 'Second supervisor close evidence.\n' > "$ev2"
  : > "$home/config/hold-pr-settle"

  # 1. Q1 released via PR settlement, Q2 asked (--new-question) and closed, then Q1 overruled:
  # declined safely, Q1 closed again, Q2 not restored under Q1, and capture read says NOT APPLIED.
  local pr_url="https://github.com/example/repo/pull/92"
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" hold closed-q2 --title "Closed Q2" \
    --reason "Original question Q1?" --repo sample --needs decision --option Alpha --option Beta --recommend Alpha >/dev/null \
    || fail "hold closed-q2 Q1 failed"
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" pr-policy closed-q2 "$pr_url" merged release >/dev/null \
    || fail "pr-policy closed-q2 failed"
  mkdir -p "$home/data/closed-q2"
  jq -n --arg url "$pr_url" '{
    schema: "fm-contributions.v1", task: "closed-q2",
    records: [{ kind: "pr", url: $url, checked_at: "2026-01-02T04:00:00Z", error: null, retired: null,
      verdict: null, seen: [], pending: [], notified: [],
      observation: { state: "merged", head: "0123456789abcdef0123456789abcdef01234567", draft: false,
        mergeable: "mergeable", can_merge: true, review_decision: "APPROVED", checks: [], reviews: [], events: [] } }]
  }' > "$home/data/closed-q2/contributions.json"
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" settle-pr closed-q2 "$pr_url" >/dev/null \
    || fail "settle-pr closed-q2 failed"
  old_key="fm:testhome:closed-q2:1:$STAMP"
  FM_CAPTAIN_HOLD_NOW="2026-01-03T04:05:06Z" FAKE_QUARTERDECK_CAPS="$caps" captain "$home" hold closed-q2 \
    --new-question --reason "Newer question Q2?" --needs decision --option Gamma --option Delta --recommend Gamma >/dev/null \
    || fail "hold closed-q2 Q2 failed"
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" reconcile close closed-q2 --evidence-file "$ev2" --by firstmate >/dev/null \
    || fail "reconcile close closed-q2 Q2 failed"
  FAKE_QUARTERDECK_NOW="2026-01-03T05:00:00Z" FAKE_QUARTERDECK_CAPS="$caps" \
    page_cli "$home" reopen "$old_key" "Reopen stale Q1 please."
  arm_listener "$home"
  FAKE_QUARTERDECK_CAPS="$caps" run_listener_once "$home" quarterdeck-testhome >/dev/null
  item=$(page_item "$home" "$old_key")
  assert_equals "closed" "$(jq -r '.status' <<<"$item")" "overruling Q1 after closed Q2 left Q1 open: $item"
  assert_contains "$(jq -r '.closedDecision // ""' <<<"$item")" "Not reopened: a newer captain question already superseded card $old_key" \
    "declined stale Q1 did not explain supersession: $item"
  show=$(tasks_in "$home" show closed-q2 --full)
  assert_contains "$show" "state: done" "overruling stale Q1 reopened task after closed Q2: $show"
  assert_not_contains "$show" "Reopen stale Q1 please." "overruling stale Q1 wrote its words onto closed Q2: $show"
  result_file=$(find "$home/state" -type f -name '*.result' -exec grep -l 'Reopen stale Q1 please' {} + | head -n 1)
  [ -n "$result_file" ] || fail "no captured procevent result file for closed-q2 declined overrule"
  read_out=$(page_env "$home" env PATH="$home/fakebin:$PATH" FM_HOME="$home" \
    "$ROOT/bin/fm-procevent-quarterdeck.sh" read "$result_file") || fail "read closed-q2 failed"
  assert_contains "$read_out" "NOT APPLIED:" "read for closed-q2 did not say NOT APPLIED: $read_out"
  assert_contains "$read_out" "Reopen stale Q1 please." "read for closed-q2 dropped captain words: $read_out"

  # 2. Replay of an already-applied Overrule after success while a newer question is open
  # does not overwrite the old card's result or tell main it was not applied.
  closed=$(page_home overrule-replay-closed)
  parent=$(close_home "$closed")
  FAKE_QUARTERDECK_CAPS="$caps" captain "$closed" hold replay-ok --title "Replay ok" \
    --reason "Original replay Q1?" --repo sample --needs decision --option Yes --option No --recommend Yes >/dev/null \
    || fail "hold replay-ok failed"
  FAKE_QUARTERDECK_CAPS="$caps" captain "$closed" reconcile close replay-ok --evidence-file "$ev" --by mate >/dev/null \
    || fail "reconcile replay-ok failed"
  old_key="fm:testhome:replay-ok:1:$STAMP"
  FAKE_QUARTERDECK_NOW="2026-01-03T06:00:00Z" FAKE_QUARTERDECK_CAPS="$caps" \
    page_cli "$closed" reopen "$old_key" "Reopen this once."
  arm_listener "$closed"
  FAKE_QUARTERDECK_CAPS="$caps" run_listener_once "$closed" quarterdeck-testhome >/dev/null
  main_notes=$(inbox_notes "$parent")
  assert_contains "$main_notes" "Reopen this once." "initial overrule did not notify main"
  assert_contains "$(jq -r '.result // ""' <<<"$(page_item "$closed" "$old_key")")" "reopened with your words" \
    "initial overrule did not record success result"
  # Newer question Q2 replaces Q1 in place (after original close + replacement reconcile, occurrence is 3).
  FAKE_QUARTERDECK_CAPS="$caps" captain "$closed" hold replay-ok --reason "Replacement Q2?" >/dev/null \
    || fail "replace replay-ok Q2 failed"
  new_key="fm:testhome:replay-ok:3:$STAMP"
  capture=$(find "$closed/state" -type f -name '*.result' -exec grep -l 'Reopen this once' {} + | head -n 1)
  [ -n "$capture" ] || fail "no capture file to replay for replay-ok"
  FAKE_QUARTERDECK_CAPS="$caps" replay_capture "$closed" "$(cat "$capture")" >/dev/null 2>&1 || true
  assert_equals "open" "$(item_status "$closed" "$new_key")" "replay closed newer Q2 card"
  assert_contains "$(jq -r '.result // ""' <<<"$(page_item "$closed" "$old_key")")" "reopened with your words" \
    "replay overwrote the old card's success result: $(page_item "$closed" "$old_key")"
  assert_equals "$main_notes" "$(inbox_notes "$parent")" "replay sent a bogus not-applied note to main"

  # 3. Dotted sibling task id (x and x.1): an open card on x.1 never blocks reopening x.
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" hold x --title "Task x" \
    --reason "Question on x?" --repo sample --needs decision --option A --option B --recommend A >/dev/null \
    || fail "hold x failed"
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" hold x.1 --title "Task x.1" \
    --reason "Question on x.1?" --repo sample --needs decision --option A --option B --recommend A >/dev/null \
    || fail "hold x.1 failed"
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" reconcile close x --evidence-file "$ev" --by firstmate >/dev/null \
    || fail "reconcile close x failed"
  old_key="fm:testhome:x:1:$STAMP"
  FAKE_QUARTERDECK_NOW="2026-01-03T07:00:00Z" FAKE_QUARTERDECK_CAPS="$caps" \
    page_cli "$home" reopen "$old_key" "Actually reopen x."
  rm -f "$home/once.done"
  FAKE_QUARTERDECK_CAPS="$caps" run_listener_once "$home" quarterdeck-testhome >/dev/null
  show=$(tasks_in "$home" show x --full)
  assert_contains "$show" "hold_kind: captain" "open sibling x.1 blocked reopening x: $show"
  assert_contains "$show" "Actually reopen x." "reopening x lost captain words: $show"
  assert_equals "open" "$(item_status "$home" "fm:testhome:x.1:1:$STAMP")" "reopening x affected sibling x.1"

  # 4. Re-overruling the same card twice (close -> overrule -> close again -> overrule again) still succeeds.
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" hold reoverrule --title "Reoverrule" \
    --reason "Keep retrying?" --repo sample --needs decision --option Yes --option No --recommend Yes >/dev/null \
    || fail "hold reoverrule failed"
  old_key="fm:testhome:reoverrule:1:$STAMP"
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" reconcile close reoverrule --evidence-file "$ev" --by firstmate >/dev/null \
    || fail "first close reoverrule failed"
  FAKE_QUARTERDECK_NOW="2026-01-03T08:00:00Z" FAKE_QUARTERDECK_CAPS="$caps" \
    page_cli "$home" reopen "$old_key" "First overrule."
  rm -f "$home/once.done"
  FAKE_QUARTERDECK_CAPS="$caps" run_listener_once "$home" quarterdeck-testhome >/dev/null
  assert_contains "$(tasks_in "$home" show reoverrule --full)" "First overrule." "first overrule failed"
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" reconcile close reoverrule --evidence-file "$ev2" --by firstmate >/dev/null \
    || fail "second close reoverrule failed"
  FAKE_QUARTERDECK_NOW="2026-01-03T09:00:00Z" FAKE_QUARTERDECK_CAPS="$caps" \
    page_cli "$home" reopen "$old_key" "Second overrule."
  rm -f "$home/once.done"
  FAKE_QUARTERDECK_CAPS="$caps" run_listener_once "$home" quarterdeck-testhome >/dev/null
  show=$(tasks_in "$home" show reoverrule --full)
  assert_contains "$show" "hold_kind: captain" "second overrule on same card was declined: $show"
  assert_contains "$show" "Second overrule." "second overrule lost captain words: $show"

  pass "Overrule enforces single currency across closed Q2, safe replay, dotted sibling ids, and repeated overrules of one card"
}

test_orphan_responses_without_record_file_are_never_dropped() {
  local home ev key item show wake_before wake_after result_file read_out parent closed main_notes
  local caps="wait response result-text resolve-reason resolve-decision snooze"
  home=$(page_home orphan-responses)
  ev="$home/ev.txt"
  printf 'Closed by supervisor on initial check.\n' > "$ev"

  # 1. Answered + unacknowledged reopen + no record file:
  # closed card is reopened with W1, then answered with W2 before the listener runs.
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" hold reopen-ans --title "Reopen then answer" \
    --reason "Which fix should ship?" --repo sample --needs decision --option Parser --option Refactor --recommend Parser >/dev/null \
    || fail "hold reopen-ans failed"
  key="fm:testhome:reopen-ans:1:$STAMP"
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" reconcile close reopen-ans --evidence-file "$ev" --by firstmate >/dev/null \
    || fail "reconcile close reopen-ans failed"
  [ ! -e "$home/state/quarterdeck/items/reopen-ans.1.$STAMP.rec" ] || fail "rec should be absent after close"
  FAKE_QUARTERDECK_NOW="2026-01-04T01:00:00Z" FAKE_QUARTERDECK_CAPS="$caps" \
    page_cli "$home" reopen "$key" "Hold off on the refactor"
  FAKE_QUARTERDECK_NOW="2026-01-04T01:05:00Z" FAKE_QUARTERDECK_CAPS="$caps" \
    page_cli "$home" answer "$key" "Actually ship only the parser fix"
  arm_listener "$home"
  FAKE_QUARTERDECK_CAPS="$caps" run_listener_once "$home" quarterdeck-testhome >/dev/null
  show=$(tasks_in "$home" show reopen-ans --full)
  assert_contains "$show" "state: queued" "answered reopened orphan did not reopen task: $show"
  assert_contains "$show" "hold_kind: captain" "answered reopened orphan did not restore captain hold: $show"
  assert_contains "$show" "Actually ship only the parser fix" "answered reopened orphan lost latest answer: $show"
  assert_contains "$show" "Earlier overrule: Hold off on the refactor" "answered reopened orphan lost earlier overrule: $show"
  item=$(page_item "$home" "$key")
  assert_equals "closed" "$(jq -r '.status' <<<"$item")" "answered reopened orphan stayed in Waiting: $item"
  assert_equals "true" "$(jq -r '.acknowledged' <<<"$item")" "answered reopened orphan was not acked: $item"
  assert_equals "2026-01-04T01:05:00Z" "$(jq -r '.ackedResponse // ""' <<<"$item")" "answered reopened orphan acked wrong response: $item"
  assert_equals "captain" "$(jq -r '.closedBy' <<<"$item")" "answered reopened orphan lost captain attribution: $item"
  assert_equals "Actually ship only the parser fix" "$(jq -r '.closedDecision // ""' <<<"$item")" "answered reopened orphan lost decision text: $item"
  assert_contains "$(jq -r '.result // ""' <<<"$item")" "received your response" "answered reopened orphan missing result: $item"
  result_file=$(find "$home/state" -type f -name '*.result' -exec grep -l 'Actually ship only the parser fix' {} + | head -n 1)
  [ -n "$result_file" ] || fail "no capture file for answered reopened orphan"
  read_out=$(page_env "$home" env PATH="$home/fakebin:$PATH" FM_HOME="$home" \
    "$ROOT/bin/fm-procevent-quarterdeck.sh" read "$result_file") || fail "read failed"
  assert_contains "$read_out" "CAPTAIN ANSWER: Actually ship only the parser fix" "read missing latest answer: $read_out"
  assert_contains "$read_out" "EARLIER OVERRULE: Hold off on the refactor" "read missing earlier overrule: $read_out"
  # Running listener again must not double-handle or wake again.
  wake_before=$(cat "$home/state/.wake-queue" 2>/dev/null || true)
  rm -f "$home/once.done"
  FAKE_QUARTERDECK_CAPS="$caps" run_listener_once "$home" quarterdeck-testhome >/dev/null
  wake_after=$(cat "$home/state/.wake-queue" 2>/dev/null || true)
  assert_equals "$wake_before" "$wake_after" "second poll double-handled answered reopened orphan"

  # 1b. Same answered + unacknowledged reopen + no record file on a closed secondmate home notifies main once.
  closed=$(page_home orphan-closed-sm)
  parent=$(close_home "$closed")
  FAKE_QUARTERDECK_CAPS="$caps" captain "$closed" hold sm-reopen-ans --title "SM reopen ans" \
    --reason "Deploy now?" --repo sample --needs decision --option Now --option Later --recommend Later >/dev/null \
    || fail "hold sm-reopen-ans failed"
  key="fm:testhome:sm-reopen-ans:1:$STAMP"
  FAKE_QUARTERDECK_CAPS="$caps" captain "$closed" reconcile close sm-reopen-ans --evidence-file "$ev" --by mate >/dev/null \
    || fail "reconcile sm-reopen-ans failed"
  FAKE_QUARTERDECK_NOW="2026-01-04T02:00:00Z" FAKE_QUARTERDECK_CAPS="$caps" \
    page_cli "$closed" reopen "$key" "Wait, I want to look."
  FAKE_QUARTERDECK_NOW="2026-01-04T02:05:00Z" FAKE_QUARTERDECK_CAPS="$caps" \
    page_cli "$closed" answer "$key" "Go ahead and deploy now."
  arm_listener "$closed"
  FAKE_QUARTERDECK_CAPS="$caps" run_listener_once "$closed" quarterdeck-testhome >/dev/null
  main_notes=$(inbox_notes "$parent")
  assert_contains "$main_notes" "Go ahead and deploy now." "closed SM did not send latest answer to main: $main_notes"
  assert_contains "$main_notes" "Earlier overrule: Wait, I want to look." "closed SM did not send earlier overrule to main: $main_notes"
  assert_equals "closed" "$(item_status "$closed" "$key")" "closed SM left answered orphan in Waiting"
  rm -f "$closed/once.done"
  FAKE_QUARTERDECK_CAPS="$caps" run_listener_once "$closed" quarterdeck-testhome >/dev/null
  assert_equals "$main_notes" "$(inbox_notes "$parent")" "closed SM double-notified main on second poll"

  # 2a. Plain answer with no record file on a closed task (no reopen).
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" hold orphan-closed --title "Orphan closed" \
    --reason "Check rotation?" --repo sample --needs decision --option Yes --option No --recommend Yes >/dev/null \
    || fail "hold orphan-closed failed"
  key="fm:testhome:orphan-closed:1:$STAMP"
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" reconcile close orphan-closed --evidence-file "$ev" --by firstmate >/dev/null \
    || fail "reconcile close orphan-closed failed"
  jq -c --arg k "$key" 'map(if .key == $k then .status = "answered" | .answer = "Check log rotation too" | .acknowledged = false | .answeredAt = "2026-01-04T03:00:00Z" | .responseId = "2026-01-04T03:00:00Z" else . end)' \
    "$home/page.json" > "$home/page.json.tmp" && mv "$home/page.json.tmp" "$home/page.json"
  rm -f "$home/once.done"
  FAKE_QUARTERDECK_CAPS="$caps" run_listener_once "$home" quarterdeck-testhome >/dev/null
  item=$(page_item "$home" "$key")
  assert_equals "closed" "$(jq -r '.status' <<<"$item")" "plain orphan answer on closed task stayed open: $item"
  assert_equals "true" "$(jq -r '.acknowledged' <<<"$item")" "plain orphan answer on closed task was not acked: $item"
  assert_equals "2026-01-04T03:00:00Z" "$(jq -r '.ackedResponse // ""' <<<"$item")" "plain orphan answer acked wrong id: $item"
  assert_contains "$(jq -r '.result // ""' <<<"$item")" "sent to the owner" "plain orphan answer missing result: $item"
  result_file=$(find "$home/state" -type f -name '*.result' -exec grep -l 'Check log rotation too' {} + | head -n 1)
  [ -n "$result_file" ] || fail "plain orphan answer on closed task produced no capture"
  wake_before=$(cat "$home/state/.wake-queue" 2>/dev/null || true)
  rm -f "$home/once.done"
  FAKE_QUARTERDECK_CAPS="$caps" run_listener_once "$home" quarterdeck-testhome >/dev/null
  assert_equals "$wake_before" "$(cat "$home/state/.wake-queue" 2>/dev/null || true)" "plain orphan answer double-handled"

  # 2b. Plain answer with no record file on an open task (record file missing).
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" hold orphan-open --title "Orphan open" \
    --reason "Pick batch size?" --repo sample --needs decision --option Small --option Large --recommend Small >/dev/null \
    || fail "hold orphan-open failed"
  key="fm:testhome:orphan-open:1:$STAMP"
  rm -f "$home/state/quarterdeck/items/orphan-open.1.$STAMP.rec"
  FAKE_QUARTERDECK_NOW="2026-01-04T04:00:00Z" FAKE_QUARTERDECK_CAPS="$caps" \
    page_cli "$home" answer "$key" "Use the smaller batch size"
  rm -f "$home/once.done"
  FAKE_QUARTERDECK_CAPS="$caps" run_listener_once "$home" quarterdeck-testhome >/dev/null
  show=$(tasks_in "$home" show orphan-open --full)
  assert_contains "$show" "Use the smaller batch size" "plain orphan answer on open task lost words: $show"
  item=$(page_item "$home" "$key")
  assert_equals "closed" "$(jq -r '.status' <<<"$item")" "plain orphan answer on open task stayed in Waiting: $item"
  assert_equals "2026-01-04T04:00:00Z" "$(jq -r '.ackedResponse // ""' <<<"$item")" "plain orphan open acked wrong id: $item"

  # 3a. Reopen + human snooze with no record file delivered in wait batch.
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" hold orphan-snooze --title "Orphan snooze" \
    --reason "Schedule cleanup?" --repo sample --needs decision --option Now --option Later --recommend Later >/dev/null \
    || fail "hold orphan-snooze failed"
  key="fm:testhome:orphan-snooze:1:$STAMP"
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" reconcile close orphan-snooze --evidence-file "$ev" --by firstmate >/dev/null \
    || fail "reconcile close orphan-snooze failed"
  FAKE_QUARTERDECK_NOW="2026-01-04T05:00:00Z" FAKE_QUARTERDECK_CAPS="$caps" \
    page_cli "$home" reopen "$key" "Need a week"
  FAKE_QUARTERDECK_NOW="2026-01-04T05:05:00Z" FAKE_QUARTERDECK_CAPS="$caps" \
    page_cli "$home" snooze "$key" --until 2099-03-04
  rm -f "$home/once.done"
  FAKE_QUARTERDECK_ARRIVES_IN_WAIT=1 FAKE_QUARTERDECK_CAPS="$caps" \
    run_listener_once "$home" quarterdeck-testhome >/dev/null
  show=$(tasks_in "$home" show orphan-snooze --full)
  assert_contains "$show" "hold_kind: captain" "orphan reopen+snooze did not reopen task: $show"
  assert_contains "$show" "hold_until: 2099-03-04" "orphan reopen+snooze did not defer task: $show"
  assert_contains "$show" "Earlier overrule: Need a week" "orphan reopen+snooze lost overrule words: $show"
  item=$(page_item "$home" "$key")
  assert_equals "true" "$(jq -r '.snoozeAcknowledged' <<<"$item")" "orphan reopen+snooze did not ack snooze: $item"
  assert_equals "true" "$(jq -r '.reopenedAcknowledged' <<<"$item")" "orphan reopen+snooze did not ack reopen: $item"
  wake_before=$(cat "$home/state/.wake-queue" 2>/dev/null || true)
  rm -f "$home/once.done"
  FAKE_QUARTERDECK_CAPS="$caps" run_listener_once "$home" quarterdeck-testhome >/dev/null
  assert_equals "$wake_before" "$(cat "$home/state/.wake-queue" 2>/dev/null || true)" "orphan reopen+snooze double-handled"

  # 3b. Reopen + recheck with no record file.
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" hold orphan-recheck --title "Orphan recheck" \
    --reason "Is staging still broken?" --repo sample --needs decision --option Fix --option Ignore --recommend Fix >/dev/null \
    || fail "hold orphan-recheck failed"
  key="fm:testhome:orphan-recheck:1:$STAMP"
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" reconcile close orphan-recheck --evidence-file "$ev" --by firstmate >/dev/null \
    || fail "reconcile close orphan-recheck failed"
  FAKE_QUARTERDECK_NOW="2026-01-04T06:00:00Z" FAKE_QUARTERDECK_CAPS="$caps" \
    page_cli "$home" reopen "$key" "Still happening?"
  FAKE_QUARTERDECK_NOW="2026-01-04T06:05:00Z" FAKE_QUARTERDECK_ACTION=recheck FAKE_QUARTERDECK_CAPS="$caps" \
    page_cli "$home" answer "$key" "Check staging now"
  rm -f "$home/once.done"
  FAKE_QUARTERDECK_CAPS="$caps" run_listener_once "$home" quarterdeck-testhome >/dev/null
  show=$(tasks_in "$home" show orphan-recheck --full)
  assert_contains "$show" "hold_kind: captain" "orphan reopen+recheck did not reopen task: $show"
  assert_contains "$show" "Check staging now" "orphan reopen+recheck lost recheck text: $show"
  assert_contains "$show" "Earlier overrule: Still happening?" "orphan reopen+recheck lost overrule text: $show"
  item=$(page_item "$home" "$key")
  assert_equals "true" "$(jq -r '.recheckAcknowledged' <<<"$item")" "orphan reopen+recheck did not ack recheck: $item"
  assert_equals "true" "$(jq -r '.reopenedAcknowledged' <<<"$item")" "orphan reopen+recheck did not ack reopen: $item"
  wake_before=$(cat "$home/state/.wake-queue" 2>/dev/null || true)
  rm -f "$home/once.done"
  FAKE_QUARTERDECK_CAPS="$caps" run_listener_once "$home" quarterdeck-testhome >/dev/null
  assert_equals "$wake_before" "$(cat "$home/state/.wake-queue" 2>/dev/null || true)" "orphan reopen+recheck double-handled"

  pass "unacknowledged answer, re-check, and snooze on cards with no local record (including answered reopen) are handed over once and never dropped"
}

# The press was applied but its acknowledgement was lost, so the next read sees it
# again, now with the captain's later Overrule. The old press must not be replayed,
# re-deferred, or placed ahead of the new Overrule words.
test_an_overrule_after_an_applied_press_with_a_lost_ack_is_not_dropped() {
  local home press key words result read_out show item wake_before
  local caps="action actions priority-actions wait response result-text resolve-reason resolve-decision"
  for press in backlog 'done' recheck snooze; do
    home=$(page_home "overrule-after-$press")
    key="fm:testhome:late-$press:1:$STAMP"
    words="Stop, look again after $press"
    FAKE_QUARTERDECK_CAPS=$caps captain "$home" hold "late-$press" --title "Late" --reason "captain must decide" \
      --repo sample --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold late-$press failed"
    arm_listener "$home"
    if [ "$press" = snooze ]; then
      FAKE_QUARTERDECK_NOW="2026-01-05T01:00:00Z" FAKE_QUARTERDECK_CAPS=$caps \
        page_cli "$home" snooze "$key" --until 2099-03-04
    elif [ "$press" = 'done' ]; then
      FAKE_QUARTERDECK_NOW="2026-01-05T01:00:00Z" FAKE_QUARTERDECK_CAPS=$caps \
        page_cli "$home" answer "$key" "Done" --action 'done'
    elif [ "$press" = recheck ]; then
      FAKE_QUARTERDECK_NOW="2026-01-05T01:00:00Z" FAKE_QUARTERDECK_CAPS=$caps \
        page_cli "$home" answer "$key" "Check if still open" --action recheck
    else
      FAKE_QUARTERDECK_NOW="2026-01-05T01:00:00Z" FAKE_QUARTERDECK_CAPS=$caps \
        page_cli "$home" answer "$key" "$press" --action "$press"
    fi
    FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome >/dev/null
    if [ "$press" = recheck ] || [ "$press" = snooze ]; then
      printf 'Closed by supervisor.\n' > "$home/ev.txt"
      FAKE_QUARTERDECK_CAPS=$caps captain "$home" reconcile close "late-$press" --evidence-file "$home/ev.txt" \
        --by firstmate >/dev/null || fail "reconcile close late-$press failed"
    fi
    jq -c --arg k "$key" 'map(if .key == $k then .acknowledged = false
      | (if .recheckRequestedAt != null then .recheckAcknowledged = false else . end)
      | (if .snoozedAt != null then .snoozeAcknowledged = false else . end) else . end)' \
      "$home/page.json" > "$home/page.json.tmp" && mv "$home/page.json.tmp" "$home/page.json"
    FAKE_QUARTERDECK_NOW="2026-01-05T02:00:00Z" FAKE_QUARTERDECK_CAPS=$caps \
      page_cli "$home" reopen "$key" "$words"
    rm -f "$home/once.done" "$home/state/.wake-queue"
    : > "$home/page.log"
    FAKE_QUARTERDECK_ARRIVES_IN_WAIT=1 FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome >/dev/null
    assert_equals 1 "$(grep -Fc 'check: procevent quarterdeck quarterdeck-testhome' "$home/state/.wake-queue" || true)" \
      "the Overrule after an applied $press queued no wake"
    result=$(grep -l "$words" "$home"/state/procevent-inbox/*.result | head -n 1)
    [ -n "$result" ] || fail "no capture carried the Overrule after $press"
    read_out=$(page_env "$home" env PATH="$home/fakebin:$PATH" FM_HOME="$home" \
      "$ROOT/bin/fm-procevent-quarterdeck.sh" read "$result") || fail "read failed after $press"
    assert_contains "$read_out" "CAPTAIN ANSWER: $words" "read output after $press did not lead with Overrule words: $read_out"
    assert_not_contains "$read_out" "EARLIER OVERRULE:" "read output after $press demoted Overrule as earlier: $read_out"
    assert_not_contains "$read_out" "act on the latest answer first" "read output after $press told owner to act on stale press first: $read_out"
    item=$(page_item "$home" "$key")
    assert_not_contains "$(jq -r '.result // ""' <<<"$item")" "already applied" \
      "the Overrule after $press was closed as already applied"
    assert_equals "true" "$(jq -r '.reopenedAcknowledged' <<<"$item")" "the Overrule after $press was not acked: $item"
    if [ "$press" = recheck ] || [ "$press" = snooze ]; then
      show=$(tasks_in "$home" show "late-$press" --full)
      assert_contains "$show" "hold_kind: captain" "the Overrule after $press did not restore captain hold: $show"
      assert_contains "$show" "$words" "the Overrule after $press was not recorded on the reopened call: $show"
      assert_not_contains "$show" "Earlier overrule:" "the Overrule after $press demoted Overrule behind stale $press: $show"
      assert_equals "open" "$(jq -r '.status' <<<"$item")" "the Overrule after $press did not leave card open: $item"
      if [ "$press" = recheck ]; then
        assert_equals "true" "$(jq -r '.recheckAcknowledged' <<<"$item")" "stale recheck was not acked: $item"
        assert_not_contains "$show" "Check if still open" "stale recheck text led the reopened call: $show"
        assert_not_contains "$read_out" "Check if still open" "stale recheck text appeared in capture read: $read_out"
      else
        assert_equals "true" "$(jq -r '.snoozeAcknowledged' <<<"$item")" "stale snooze was not acked: $item"
        assert_not_contains "$show" "hold_until: 2099-03-04" "stale snooze re-deferred the reopened call: $show"
        assert_not_contains "$show" "Snoozed until" "stale snooze text led the reopened call: $show"
        assert_not_contains "$read_out" "2099-03-04" "stale snooze date appeared in capture read: $read_out"
      fi
    else
      assert_equals "true" "$(jq -r '.acknowledged' <<<"$item")" "stale $press was not acked: $item"
      assert_contains "$(jq -r '.result // ""' <<<"$item")" "your words were sent to the owner" \
        "the Overrule words after $press were not handed to the owner: $item"
      assert_not_contains "$read_out" "CAPTAIN ANSWER: Done" "stale Done appeared in capture read: $read_out"
      assert_not_contains "$read_out" "action $press" "stale action $press appeared in capture read: $read_out"
    fi
    wake_before=$(cat "$home/state/.wake-queue" 2>/dev/null || true)
    rm -f "$home/once.done"
    FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome >/dev/null
    assert_equals "$wake_before" "$(cat "$home/state/.wake-queue" 2>/dev/null || true)" \
      "the Overrule after $press double-woke on a second read"
  done
  pass "an Overrule that follows an applied press with a lost ack still reaches the owner without replaying the old press"
}

test_reopen_comment_restores_a_task_a_comment_closed() {
  local home words show item caps="action actions snooze wait response result-text"
  home=$(page_home comment-closed)
  words="$home/words"
  printf 'It keeps staying in my main window.\nResolution recorded by fm-captain-hold.\n' > "$words"
  FAKE_QUARTERDECK_CAPS=$caps captain "$home" hold chore --title "Chore" --reason "captain must do the chore" \
    --repo sample --needs action --until 2099-02-03 >/dev/null || fail "hold failed"
  FAKE_QUARTERDECK_CAPS=$caps captain "$home" answer chore --decision-file "$words" --source Quarterdeck >/dev/null \
    || fail "answer failed"
  assert_contains "$(tasks_in "$home" show chore --full)" "state: done" "the fixture did not close the task"
  ! captain "$home" reopen chore --words-file "$words" >/dev/null 2>&1 \
    || fail "reopen without --comment took a captain answer back"
  FAKE_QUARTERDECK_CAPS=$caps captain "$home" reopen chore --comment --words-file "$words" >/dev/null || fail "reopen --comment failed"
  show=$(tasks_in "$home" show chore --full)
  assert_contains "$show" "held: yes" "the task is not held again: $show"
  assert_contains "$show" "hold_until: 2099-02-03" "the date was lost: $show"
  assert_contains "$show" "hold_reason: \"fm-hold-v1:$(printf 'captain must do the chore' | base64)\"" "the reason was lost: $show"
  assert_contains "$show" "Captain comment had closed this task" "the comment is not recorded as one: $show"
  assert_contains "$show" "It keeps staying in my main window." "the words were lost: $show"
  assert_contains "$show" "> Resolution recorded by fm-captain-hold." "a typed line can pass for a resolution record: $show"
  item=$(jq -c '[.[] | select(.status == "open")]' "$home/page.json")
  assert_equals 1 "$(jq length <<<"$item")" "the reopened task does not have one open card: $item"
  assert_equals 2099-02-03 "$(jq -r '.[0].snoozedUntil' <<<"$item")" "the card lost the date: $item"
  FAKE_QUARTERDECK_CAPS=$caps captain "$home" reopen chore --comment --words-file "$words" >/dev/null || fail "a repeat failed"
  assert_equals "$show" "$(tasks_in "$home" show chore --full)" "a repeat changed the task"
  pass "reopen --comment holds a comment-closed task again with its date and reason"
}

test_an_overrule_after_an_applied_press_with_a_lost_ack_is_not_dropped
test_overrule_reopen_restores_captain_call_and_wakes_owner
test_overrule_currency_replay_and_sibling_ids
test_orphan_responses_without_record_file_are_never_dropped
test_reopen_comment_restores_a_task_a_comment_closed
test_take_down_ends_the_hold
require_no_writes_outside_quarterdeck_home
