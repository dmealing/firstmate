#!/usr/bin/env bash
# tests/fm-quarterdeck-closing.test.sh - how a Quarterdeck card is closed or replaced,
# and who is recorded as having closed it.
set -u

# shellcheck source=tests/quarterdeck-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/quarterdeck-helpers.sh"

test_retire_passes_reason_and_by_when_supported_and_falls_back_otherwise() {
  local home decision ev item key pr_url
  home=$(page_home retire-reason)
  decision="$home/decision.txt"
  ev="$home/evidence.txt"
  printf 'Go with option A.\n' > "$decision"
  printf 'Condition cleared upstream; no choice left.\n' > "$ev"

  # 1. Without resolve-reason capability: falls back to plain `resolve <key>`.
  FAKE_QUARTERDECK_CAPS="" captain "$home" hold legacy-retire --title "Legacy retire" \
    --reason "pick A or B" --repo sample --needs decision --option A --option B --recommend A >/dev/null \
    || fail "hold legacy-retire failed"
  : > "$home/page.log"
  FAKE_QUARTERDECK_CAPS="" captain "$home" answer legacy-retire --decision-file "$decision" --source "captain chat" >/dev/null \
    || fail "answer without resolve-reason capability failed"
  item=$(page_item "$home" "fm:testhome:legacy-retire:1:$STAMP")
  assert_equals "closed" "$(jq -r '.status' <<<"$item")" "legacy retire did not close item"
  assert_equals "session" "$(jq -r '.closedBy' <<<"$item")" "legacy retire passed --by unexpectedly"
  assert_not_contains "$(cat "$home/page.log")" "--reason" "legacy resolve was passed --reason"
  assert_not_contains "$(cat "$home/page.log")" "--by" "legacy resolve was passed --by"

  # 2. With resolve-reason capability: captain answer passes --by captain and --reason with source.
  FAKE_QUARTERDECK_CAPS="resolve-reason" captain "$home" hold chat-retire --title "Chat retire" \
    --reason "pick A or B" --repo sample --needs decision --option A --option B --recommend A >/dev/null \
    || fail "hold chat-retire failed"
  FAKE_QUARTERDECK_CAPS="resolve-reason" captain "$home" answer chat-retire --decision-file "$decision" --source "captain chat" >/dev/null \
    || fail "answer with resolve-reason failed"
  item=$(page_item "$home" "fm:testhome:chat-retire:1:$STAMP")
  assert_equals "closed" "$(jq -r '.status' <<<"$item")" "chat-retire did not close item"
  assert_equals "captain" "$(jq -r '.closedBy' <<<"$item")" "captain answer did not pass --by captain"
  assert_contains "$(jq -r '.closeReason // ""' <<<"$item")" "captain chat" "captain answer did not pass source in --reason: $item"

  # 3. Supervisor-initiated reconcile close passes supervisor name and evidence, never captain.
  FAKE_QUARTERDECK_CAPS="resolve-reason" captain "$home" hold sup-retire --title "Sup retire" \
    --reason "still needed?" --repo sample --needs decision --option Yes --option No --recommend No >/dev/null \
    || fail "hold sup-retire failed"
  FAKE_QUARTERDECK_CAPS="resolve-reason" captain "$home" reconcile close sup-retire --evidence-file "$ev" --by dispatcher >/dev/null \
    || fail "supervisor reconcile close failed"
  item=$(page_item "$home" "fm:testhome:sup-retire:1:$STAMP")
  assert_equals "closed" "$(jq -r '.status' <<<"$item")" "sup-retire did not close item"
  assert_equals "dispatcher" "$(jq -r '.closedBy' <<<"$item")" "reconcile close did not pass --by dispatcher"
  assert_contains "$(jq -r '.closeReason // ""' <<<"$item")" "Condition cleared upstream" \
    "reconcile close did not pass evidence in --reason: $item"

  # 4. PR settlement passes the PR event cause and --by pr-settlement.
  : > "$home/config/hold-pr-settle"
  pr_url="https://github.com/example/repo/pull/42"
  FAKE_QUARTERDECK_CAPS="resolve-reason" captain "$home" hold pr-retire --title "PR retire" \
    --reason "wait for PR 42?" --repo sample --needs decision --option Merge --option Drop --recommend Merge >/dev/null \
    || fail "hold pr-retire failed"
  FAKE_QUARTERDECK_CAPS="resolve-reason" captain "$home" pr-policy pr-retire "$pr_url" merged close >/dev/null \
    || fail "pr-policy failed"
  mkdir -p "$home/data/pr-retire"
  jq -n --arg url "$pr_url" '{
    schema: "fm-contributions.v1",
    task: "pr-retire",
    records: [{
      kind: "pr",
      url: $url,
      checked_at: "2026-01-02T04:00:00Z",
      error: null,
      retired: null,
      verdict: null,
      seen: [],
      pending: [],
      notified: [],
      observation: {
        state: "merged",
        head: "0123456789abcdef0123456789abcdef01234567",
        draft: false,
        mergeable: "mergeable",
        can_merge: true,
        review_decision: "APPROVED",
        checks: [],
        reviews: [],
        events: []
      }
    }]
  }' > "$home/data/pr-retire/contributions.json"
  FAKE_QUARTERDECK_CAPS="resolve-reason" captain "$home" settle-pr pr-retire "$pr_url" >/dev/null \
    || fail "settle-pr failed"
  item=$(page_item "$home" "fm:testhome:pr-retire:1:$STAMP")
  assert_equals "closed" "$(jq -r '.status' <<<"$item")" "pr-retire did not close item"
  assert_equals "pr-settlement" "$(jq -r '.closedBy' <<<"$item")" "PR settlement did not pass --by pr-settlement"
  assert_contains "$(jq -r '.closeReason // ""' <<<"$item")" "PR merged: $pr_url (close)" \
    "PR settlement did not pass PR cause in --reason: $item"

  # 5. `fm-captain-hold.sh supersede` passes the replacement id as --reason and supervisor as --by.
  FAKE_QUARTERDECK_CAPS="resolve-reason" captain "$home" hold old-q --title "Old question" \
    --reason "old choice?" --repo sample --needs decision --option A --option B --recommend A >/dev/null \
    || fail "hold old-q failed"
  FAKE_QUARTERDECK_CAPS="resolve-reason" captain "$home" hold new-q --title "New question" \
    --reason "replacement choice?" --repo sample --needs decision --option C --option D --recommend C >/dev/null \
    || fail "hold new-q failed"
  FAKE_QUARTERDECK_CAPS="resolve-reason" captain "$home" supersede old-q --by new-q >/dev/null \
    || fail "supersede old-q failed"
  item=$(page_item "$home" "fm:testhome:old-q:1:$STAMP")
  assert_equals "closed" "$(jq -r '.status' <<<"$item")" "supersede did not close old-q card"
  assert_equals "firstmate" "$(jq -r '.closedBy' <<<"$item")" "supersede did not pass supervisor in --by"
  assert_contains "$(jq -r '.closeReason // ""' <<<"$item")" "superseded by new-q" \
    "supersede did not pass replacement id in --reason: $item"
  item=$(tasks_in "$home" show old-q --full)
  assert_contains "$item" "Reconciled by: firstmate" "supersede left no recorded actor"
  assert_contains "$item" "Replaced by the captain question on task new-q." "supersede left no recorded evidence"

  # 6. Sync retires two missed settles on different occurrences using each
  # occurrence's own resolution block, and probes resolve --help once.
  FAKE_QUARTERDECK_CAPS="resolve-reason" captain "$home" hold super-call --title "Super call" \
    --reason "old question?" --repo sample --needs decision --option A --option B --recommend A >/dev/null \
    || fail "hold super-call failed"
  cp "$home/state/quarterdeck/items/super-call.1.$STAMP.rec" "$home/saved-super-first.rec"
  FAKE_QUARTERDECK_CAPS="resolve-reason" captain "$home" answer super-call --decision-file "$decision" --source "first chat" --release >/dev/null \
    || fail "first answer on super-call failed"
  FM_CAPTAIN_HOLD_NOW=2026-01-03T03:04:05Z FAKE_QUARTERDECK_CAPS="resolve-reason" \
    captain "$home" hold super-call --new-question --reason "new question?" --needs decision --option C --option D --recommend C >/dev/null \
    || fail "re-hold super-call failed"
  local first_key second_key
  first_key="fm:testhome:super-call:1:$STAMP"
  second_key="fm:testhome:super-call:2:20260103030405"
  cp "$home/state/quarterdeck/items/super-call.2.20260103030405.rec" "$home/saved-super-second.rec"
  FAKE_QUARTERDECK_CAPS="resolve-reason" captain "$home" reconcile close super-call --evidence-file "$ev" --by review-mate >/dev/null \
    || fail "second reconcile on super-call failed"
  jq -c --arg a "$first_key" --arg b "$second_key" \
    'map(if .key == $a or .key == $b then .status = "open" | del(.closeReason, .closedBy) else . end)' \
    "$home/page.json" > "$home/page.json.tmp" && mv "$home/page.json.tmp" "$home/page.json"
  cp "$home/saved-super-first.rec" "$home/state/quarterdeck/items/super-call.1.$STAMP.rec"
  cp "$home/saved-super-second.rec" "$home/state/quarterdeck/items/super-call.2.20260103030405.rec"
  : > "$home/page.log"
  FAKE_QUARTERDECK_CAPS="resolve-reason" quarterdeck "$home" sync || fail "sync for two missed settles failed"
  item=$(page_item "$home" "$first_key")
  assert_equals "closed" "$(jq -r '.status' <<<"$item")" "sync did not retire $first_key"
  assert_equals "captain" "$(jq -r '.closedBy' <<<"$item")" "sync used the wrong occurrence block for $first_key: $item"
  assert_contains "$(jq -r '.closeReason // ""' <<<"$item")" "first chat" \
    "sync did not preserve occurrence 1's source for $first_key: $item"
  item=$(page_item "$home" "$second_key")
  assert_equals "closed" "$(jq -r '.status' <<<"$item")" "sync did not retire $second_key"
  assert_equals "review-mate" "$(jq -r '.closedBy' <<<"$item")" "sync used the wrong occurrence block for $second_key: $item"
  assert_contains "$(jq -r '.closeReason // ""' <<<"$item")" "Condition cleared upstream" \
    "sync did not preserve occurrence 2's evidence for $second_key: $item"
  assert_equals "1" "$(grep -c '^resolve --help$' "$home/page.log")" \
    "sync probed resolve --help more than once: $(cat "$home/page.log")"

  # 7. Sync fallback after a missed settle reads the recorded resolution block.
  FAKE_QUARTERDECK_CAPS="resolve-reason" captain "$home" hold sync-rec --title "Sync rec" \
    --reason "still open?" --repo sample --needs decision --option Yes --option No --recommend No >/dev/null \
    || fail "hold sync-rec failed"
  # Close via reconcile while temporarily keeping the .rec file so sync must retire it.
  cp "$home/state/quarterdeck/items/sync-rec.1.$STAMP.rec" "$home/saved-sync-rec.rec"
  FAKE_QUARTERDECK_CAPS="resolve-reason" captain "$home" reconcile close sync-rec --evidence-file "$ev" --by review-mate >/dev/null \
    || fail "reconcile sync-rec failed"
  # Simulate missed settle: restore open status in page store and .rec file, then run sync.
  jq -c --arg k "fm:testhome:sync-rec:1:$STAMP" \
    'map(if .key == $k then .status = "open" | del(.closeReason, .closedBy) else . end)' \
    "$home/page.json" > "$home/page.json.tmp" && mv "$home/page.json.tmp" "$home/page.json"
  cp "$home/saved-sync-rec.rec" "$home/state/quarterdeck/items/sync-rec.1.$STAMP.rec"
  FAKE_QUARTERDECK_CAPS="resolve-reason" quarterdeck "$home" sync || fail "sync fallback failed"
  item=$(page_item "$home" "fm:testhome:sync-rec:1:$STAMP")
  assert_equals "closed" "$(jq -r '.status' <<<"$item")" "sync fallback did not close card"
  assert_equals "review-mate" "$(jq -r '.closedBy' <<<"$item")" "sync fallback did not preserve Reconciled by"
  assert_contains "$(jq -r '.closeReason // ""' <<<"$item")" "Condition cleared upstream" \
    "sync fallback did not preserve reconciliation evidence: $item"
  [ ! -e "$home/state/quarterdeck/items/sync-rec.1.$STAMP.rec" ] \
    || fail "sync fallback did not remove local item record after retiring sync-rec"

  # 8. Strict resolve gate: unanswered question or action refuses missing --reason
  # or --by, while notices and answered items still close without them, and sync
  # retires an unanswered action card closed by a recorded cause cleanly.
  FAKE_QUARTERDECK_CAPS="action resolve-reason" captain "$home" hold act-retire --title "Act retire" \
    --reason "confirm deploy?" --repo sample --needs action --no-follow-ups >/dev/null \
    || fail "hold act-retire failed"
  local act_key="fm:testhome:act-retire:1:$STAMP"
  local strict_rc=0
  FAKE_QUARTERDECK_CAPS="action resolve-reason" page_cli "$home" resolve "$act_key" 2>/dev/null || strict_rc=$?
  assert_equals "2" "$strict_rc" "strict fake accepted resolve on unanswered action without --reason/--by"
  strict_rc=0
  FAKE_QUARTERDECK_CAPS="action resolve-reason" page_cli "$home" resolve "$act_key" --reason "only reason" 2>/dev/null || strict_rc=$?
  assert_equals "2" "$strict_rc" "strict fake accepted resolve on unanswered action without --by"
  strict_rc=0
  FAKE_QUARTERDECK_CAPS="action resolve-reason" page_cli "$home" resolve "$act_key" --by "firstmate" 2>/dev/null || strict_rc=$?
  assert_equals "2" "$strict_rc" "strict fake accepted resolve on unanswered action without --reason"
  # Notices and answered items still close without --reason/--by under resolve-reason.
  printf 'FYI body.\n' | FAKE_QUARTERDECK_CAPS="action resolve-reason" quarterdeck "$home" fyi strict-fyi "Strict FYI" \
    || fail "fyi strict-fyi failed"
  FAKE_QUARTERDECK_CAPS="action resolve-reason" page_cli "$home" resolve "fm-news:testhome:strict-fyi" \
    || fail "strict fake refused bare resolve on a notice"
  FAKE_QUARTERDECK_CAPS="action resolve-reason" captain "$home" hold ans-retire --title "Ans retire" \
    --reason "pick one?" --repo sample --needs decision --option A --option B --recommend A >/dev/null \
    || fail "hold ans-retire failed"
  FAKE_QUARTERDECK_CAPS="action resolve-reason" page_cli "$home" answer "fm:testhome:ans-retire:1:$STAMP" "A"
  FAKE_QUARTERDECK_CAPS="action resolve-reason" page_cli "$home" resolve "fm:testhome:ans-retire:1:$STAMP" \
    || fail "strict fake refused bare resolve on an answered question"
  # Unanswered action card whose call was closed by a recorded cause is retired by sync.
  cp "$home/state/quarterdeck/items/act-retire.1.$STAMP.rec" "$home/saved-act-retire.rec"
  FAKE_QUARTERDECK_CAPS="action resolve-reason" captain "$home" reconcile close act-retire --evidence-file "$ev" --by review-mate >/dev/null \
    || fail "reconcile act-retire failed"
  jq -c --arg k "$act_key" \
    'map(if .key == $k then .status = "open" | del(.closeReason, .closedBy) else . end)' \
    "$home/page.json" > "$home/page.json.tmp" && mv "$home/page.json.tmp" "$home/page.json"
  cp "$home/saved-act-retire.rec" "$home/state/quarterdeck/items/act-retire.1.$STAMP.rec"
  FAKE_QUARTERDECK_CAPS="action resolve-reason" quarterdeck "$home" sync || fail "sync against strict fake failed for act-retire"
  item=$(page_item "$home" "$act_key")
  assert_equals "closed" "$(jq -r '.status' <<<"$item")" "sync did not close unanswered action card against strict fake: $item"
  assert_equals "review-mate" "$(jq -r '.closedBy' <<<"$item")" "sync did not store --by on unanswered action card: $item"
  assert_contains "$(jq -r '.closeReason // ""' <<<"$item")" "Condition cleared upstream" \
    "sync did not store --reason on unanswered action card: $item"
  [ ! -e "$home/state/quarterdeck/items/act-retire.1.$STAMP.rec" ] \
    || fail "sync did not remove local item record for act-retire"

  pass "retire passes --reason and --by for answer, reconcile, PR settlement, supersede, and sync fallback, and falls back when unsupported"
}

test_only_a_resolution_for_this_question_closes_its_card() {
  local home decision first second third before out verb item
  home=$(page_home own-resolution)
  decision="$home/decision.txt"
  printf 'Go.\n' > "$decision"
  captain "$home" hold reask --title "Reask" --reason "first question?" --repo sample \
    --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold failed"
  first=fm:testhome:reask:1:$STAMP
  before=$(cat "$home/data/backlog.md")
  for verb in "answer --release" answer park; do
    # shellcheck disable=SC2086 # Intentional word splitting for subcommand and flag.
    out=$(captain "$home" ${verb%% *} reask --decision-file "$decision" ${verb#"${verb%% *}"} 2>&1) \
      && fail "$verb without --source settled an open captain call: $out"
    assert_contains "$out" "--source" "$verb refusal did not ask for --source: $out"
    assert_equals "$before" "$(cat "$home/data/backlog.md")" "refused $verb changed the backlog"
    [ "$(item_status "$home" "$first")" = open ] || fail "refused $verb closed the card"
  done
  captain "$home" answer reask --decision-file "$decision" --source "captain chat" --release >/dev/null \
    || fail "release answer failed"
  FM_CAPTAIN_HOLD_NOW=2026-02-03T04:05:06Z captain "$home" hold reask --new-question --reason "second question?" \
    --needs decision --option yes --option no --recommend yes >/dev/null || fail "second hold failed"
  second=fm:testhome:reask:2:20260203040506
  [ "$(item_status "$home" "$second")" = open ] || fail "the second question was not published: $(cat "$home/page.json")"
  (cd "$home" && tasks-axi unhold reask) >/dev/null || fail "could not unhold"
  quarterdeck "$home" sync || fail "sync failed"
  [ "$(item_status "$home" "$second")" = open ] \
    || fail "the answer to the first question closed the second card: $(cat "$home/page.json")"
  assert_equals 1 "$(grep -c 'card-unrecorded reask' "$home/state/.wake-queue")" \
    "sync did not report the uncovered second card"
  assert_contains "$(cat "$home/state/.wake-queue")" "first hold it again with bin/fm-captain-hold.sh hold reask" \
    "card-unrecorded notice did not put re-holding first for an unheld task"
  assert_contains "$(cat "$home/state/.wake-queue")" "--needs action" \
    "card-unrecorded notice did not include --needs action --no-follow-ups in the re-hold command"
  assert_contains "$(cat "$home/state/.wake-queue")" "--new-question" \
    "card-unrecorded notice did not note --new-question in the re-hold command"
  # Re-holding reask records a reconcile and closes the kept occurrence-2 card.
  FM_CAPTAIN_HOLD_NOW=2026-02-04T05:06:07Z FAKE_QUARTERDECK_CAPS="resolve-reason" \
    captain "$home" hold reask --new-question --reason "third question?" \
    --needs decision --option yes --option no --recommend yes >/dev/null || fail "third hold failed"
  third=fm:testhome:reask:3:20260204050607
  assert_equals "open" "$(item_status "$home" "$third")" "the replacement card was not published"
  item=$(page_item "$home" "$second")
  assert_equals "closed" "$(jq -r '.status' <<<"$item")" "re-holding did not supersede the kept occurrence-2 card: $item"
  assert_equals "firstmate" "$(jq -r '.closedBy' <<<"$item")" "superseded occurrence-2 card did not record supervisor: $item"
  assert_equals "reconciled: Replaced by a new captain question on this task: third question?" \
    "$(jq -r '.closeReason // ""' <<<"$item")" "replaced occurrence-2 card did not record what replaced it: $item"
  pass "a card closes only on a resolution recorded for its own question, and settling needs --source"
}

test_a_replied_card_released_without_answer_sends_no_wake() {
  local home key rec
  home=$(page_home replied-release)
  captain "$home" hold replied --title "Replied" --reason "Pick A or B?" --repo sample \
    --needs decision --option A --option B --recommend A >/dev/null || fail "hold failed"
  key=fm:testhome:replied:1:$STAMP
  rec=$(find "$home/state/quarterdeck/items" -name 'replied.1.*.rec' 2>/dev/null | head -1)
  [ -n "$rec" ] || fail "no item record for the card"
  printf 'captain_replied=1\n' >> "$rec"
  (cd "$home" && tasks-axi unhold replied) >/dev/null || fail "could not unhold"
  quarterdeck "$home" sync || fail "sync failed"
  assert_not_contains "$(cat "$home/state/.wake-queue" 2>/dev/null)" "card-unrecorded replied" \
    "a card the captain replied on still told the team it is unrecorded"
  grep -q 'captain_replied' "$rec" 2>/dev/null || fail "the reply record was not kept"
  quarterdeck "$home" publish replied >/dev/null 2>&1 || true
  assert_equals 1 "$(jq --arg k "$key" '[.[] | select(.key == $k)] | length' "$home/page.json")" "the question was asked again"
  pass "a replied card whose task is released with no answer sends the team no message and keeps its reply record"
}

test_an_unapplied_answer_refuses_a_replacement() {
  local home key decision before out show
  home=$(page_home unapplied)
  key=fm:testhome:pending:1:$STAMP
  captain "$home" hold pending --title "Pending" --reason "Pick A or B?" --repo sample \
    --needs decision --option A --option B --recommend A >/dev/null || fail "hold failed"
  page_cli "$home" answer "$key" "A"
  before=$(cat "$home/data/backlog.md")
  out=$(captain "$home" hold pending --reason "Pick X or Y?" 2>&1) \
    && fail "an in-place replacement dropped an unapplied answer: $out"
  assert_contains "$out" "waiting to be applied" "the refusal did not name the waiting answer: $out"
  assert_equals "$before" "$(cat "$home/data/backlog.md")" "the refused replacement changed the backlog"
  assert_equals "answered" "$(item_status "$home" "$key")" "the refused replacement touched the card"

  (cd "$home" && tasks-axi unhold pending) >/dev/null || fail "could not unhold"
  before=$(cat "$home/data/backlog.md")
  out=$(captain "$home" hold pending --reason "Pick X or Y?" --needs action --no-follow-ups 2>&1) \
    && fail "a re-hold dropped an unapplied answer: $out"
  assert_contains "$out" "waiting to be applied" "the re-hold refusal did not name the waiting answer: $out"
  assert_equals "$before" "$(cat "$home/data/backlog.md")" "the refused re-hold changed the backlog"

  (cd "$home" && tasks-axi hold pending --reason "Pick A or B?" --kind captain) >/dev/null || fail "could not restore the hold"
  arm_listener "$home"
  run_listener_once "$home" quarterdeck-testhome >/dev/null
  show=$(tasks_in "$home" show pending --full)
  assert_contains "$show" "state: done" "the listener did not apply the kept answer: $show"
  assert_equals "closed" "$(item_status "$home" "$key")" "the applied answer left its card open"

  key=fm:testhome:unread:1:$STAMP
  captain "$home" hold unread --title "Unread" --reason "Pick A or B?" --repo sample \
    --needs decision --option A --option B --recommend A >/dev/null || fail "hold failed"
  mv "$home/fakebin/firstmate-quarterdeck" "$home/real-page"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$home/fakebin/firstmate-quarterdeck"
  chmod +x "$home/fakebin/firstmate-quarterdeck"
  before=$(cat "$home/data/backlog.md")
  out=$(captain "$home" hold unread --reason "Pick X or Y?" 2>&1) \
    && fail "a replacement went ahead with an unreadable card: $out"
  assert_contains "$out" "could not be read" "the refusal did not say the status was unreadable: $out"
  assert_equals "$before" "$(cat "$home/data/backlog.md")" "the refused replacement changed the backlog"
  mv "$home/real-page" "$home/fakebin/firstmate-quarterdeck"

  cat > "$home/late-answer" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = resolve ] || [ "\${1:-}" = show ]; then
  if [ -e "$home/checked" ]; then
    "$home/real-page" answer "$key" "B"
    rm -f "$home/checked"
  elif [ "\$1" = show ] && [ ! -e "$home/answered-late" ]; then
    : > "$home/checked"; : > "$home/answered-late"
  fi
fi
exec "$home/real-page" "\$@"
SH
  mv "$home/fakebin/firstmate-quarterdeck" "$home/real-page"
  mv "$home/late-answer" "$home/fakebin/firstmate-quarterdeck"
  chmod +x "$home/fakebin/firstmate-quarterdeck"
  captain "$home" hold unread --reason "Pick X or Y?" >/dev/null || fail "replacement failed"
  quarterdeck "$home" sync || fail "sync failed"
  assert_equals "answered" "$(item_status "$home" "$key")" "a late answer was closed by the replacement"
  [ -e "$home/state/quarterdeck/items/unread.1.$STAMP.rec" ] || fail "a late answer lost its record"
  assert_equals "false" "$(jq -r '.acknowledged' <<<"$(page_item "$home" "$key")")" "a late answer was acknowledged"
  pass "a question is not replaced over an answer the captain already gave"
}

test_a_failed_settle_never_reuses_a_replaced_card() {
  local home first second item
  home=$(page_home failed-settle)
  first=fm:testhome:swap:1:$STAMP
  second=fm:testhome:swap:2:$STAMP
  FAKE_QUARTERDECK_CAPS="resolve-reason" captain "$home" hold swap --title "Swap" --reason "Pick A or B?" \
    --repo sample --needs decision --option A --option B --recommend A >/dev/null || fail "hold failed"
  mv "$home/fakebin/firstmate-quarterdeck" "$home/real-page"
  cat > "$home/fakebin/firstmate-quarterdeck" <<SH
#!/usr/bin/env bash
[ "\${1:-}" != resolve ] || [ "\${2:-}" = --help ] || exit 1
exec "$home/real-page" "\$@"
SH
  chmod +x "$home/fakebin/firstmate-quarterdeck"
  FAKE_QUARTERDECK_CAPS="resolve-reason" captain "$home" hold swap --reason "Pick X or Y?" >/dev/null 2>&1 \
    || fail "replacement hold failed"
  assert_contains "$(jq -r '.body' <<<"$(page_item "$home" "$first")")" "Pick A or B?" \
    "the new question was published on the old key"
  assert_contains "$(jq -r '.body' <<<"$(page_item "$home" "$second")")" "Pick X or Y?" \
    "the new question did not get the next key"
  mv "$home/real-page" "$home/fakebin/firstmate-quarterdeck"
  FAKE_QUARTERDECK_CAPS="resolve-reason" quarterdeck "$home" sync || fail "sync failed"
  item=$(page_item "$home" "$first")
  assert_equals "closed" "$(jq -r '.status' <<<"$item")" "sync did not retire the replaced card: $item"
  assert_equals "firstmate" "$(jq -r '.closedBy' <<<"$item")" "the replaced card lost its closer: $item"
  assert_equals "open" "$(item_status "$home" "$second")" "sync closed the new card"
  pass "a card recorded as replaced is never reused and sync retires it with its cause"
}

test_settle_never_credits_an_older_card_to_the_captain() {
  local home first item
  home=$(page_home older-cause)
  first=fm:testhome:older:1:$STAMP
  FAKE_QUARTERDECK_CAPS="resolve-reason" captain "$home" hold older --title "Older" --reason "Pick A or B?" \
    --repo sample --needs decision --option A --option B --recommend A >/dev/null || fail "hold failed"
  cp "$home/state/quarterdeck/items/older.1.$STAMP.rec" "$home/saved.rec"
  FAKE_QUARTERDECK_CAPS="resolve-reason" captain "$home" hold older --reason "Pick X or Y?" >/dev/null \
    || fail "replacement hold failed"
  jq -c --arg k "$first" 'map(if .key == $k then .status = "open" | del(.closeReason, .closedBy) else . end)' \
    "$home/page.json" > "$home/page.json.tmp" && mv "$home/page.json.tmp" "$home/page.json"
  cp "$home/saved.rec" "$home/state/quarterdeck/items/older.1.$STAMP.rec"
  FAKE_QUARTERDECK_CAPS="resolve-reason" quarterdeck "$home" settle older 2 --reason "captain answered" --by captain \
    || fail "settle failed"
  item=$(page_item "$home" "$first")
  assert_equals "firstmate" "$(jq -r '.closedBy' <<<"$item")" "an older card was credited to the captain: $item"
  assert_contains "$(jq -r '.closeReason' <<<"$item")" "Replaced question" "the older card lost its own cause: $item"
  pass "settle closes an older card only under its own recorded cause"
}

test_failed_rehold_leaves_kept_card_open_with_no_record() {
  local home first second wrapbin out show item
  home=$(page_home failed-rehold)
  FAKE_QUARTERDECK_CAPS="resolve-reason" captain "$home" hold fail-rehold --title "Fail rehold" \
    --reason "original question?" --repo sample --needs decision --option A --option B --recommend A >/dev/null \
    || fail "initial hold failed"
  first="fm:testhome:fail-rehold:1:$STAMP"
  (cd "$home" && tasks-axi unhold fail-rehold) >/dev/null || fail "bare unhold failed"
  FAKE_QUARTERDECK_CAPS="resolve-reason" quarterdeck "$home" sync || fail "sync failed"
  assert_equals "open" "$(item_status "$home" "$first")" "sync did not keep card after bare unhold"

  # Fail `tasks-axi hold` during the re-hold; no reconcile record may be left behind.
  wrapbin="$home/failhold-bin"
  mkdir -p "$wrapbin"
  cat > "$wrapbin/tasks-axi" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = hold ] && [ "\${2:-}" = fail-rehold ]; then
  echo "simulated hold failure" >&2
  exit 1
fi
exec "$TASKS_AXI_BIN" "\$@"
SH
  chmod +x "$wrapbin/tasks-axi"
  if out=$(PATH="$wrapbin:$PATH" FM_CAPTAIN_HOLD_NOW=2026-02-04T05:06:07Z FAKE_QUARTERDECK_CAPS="resolve-reason" \
    captain "$home" hold fail-rehold --reason "replacement question?" --needs action --no-follow-ups 2>&1); then
    fail "re-hold succeeded despite simulated tasks-axi hold failure: $out"
  fi
  show=$(tasks_in "$home" show fail-rehold --full)
  assert_not_contains "$show" "Resolution recorded by" \
    "failed re-hold left a reconcile record behind: $show"
  FAKE_QUARTERDECK_CAPS="resolve-reason" quarterdeck "$home" sync || fail "sync after failed re-hold failed"
  assert_equals "open" "$(item_status "$home" "$first")" \
    "sync closed the kept card after a failed re-hold: $(cat "$home/page.json")"

  # Retrying without --new-question succeeds because no resolution was recorded on the failed hold.
  FM_CAPTAIN_HOLD_NOW=2026-02-04T05:06:07Z FAKE_QUARTERDECK_CAPS="resolve-reason" \
    captain "$home" hold fail-rehold --reason "replacement question?" --needs action --no-follow-ups >/dev/null \
    || fail "retry after failed re-hold was refused"
  second="fm:testhome:fail-rehold:2:20260204050607"
  assert_equals "open" "$(item_status "$home" "$second")" "retry did not publish replacement card"
  item=$(page_item "$home" "$first")
  assert_equals "closed" "$(jq -r '.status' <<<"$item")" "retry did not close kept card"
  assert_equals "firstmate" "$(jq -r '.closedBy' <<<"$item")" "retry did not record supervisor on closed card"
  pass "a failed re-hold writes no reconcile record, leaves the kept card open across sync, and allows retry without --new-question"
}

test_repeated_hold_question_change_records_replacement_and_identical_is_noop() {
  local home first second wrapbin out show item
  home=$(page_home repeat-replace)
  FAKE_QUARTERDECK_CAPS="resolve-reason" captain "$home" hold in-place --title "In place" \
    --reason "Pick A or B?" --repo sample --needs decision --option A --option B --recommend A >/dev/null \
    || fail "initial hold failed"
  first="fm:testhome:in-place:1:$STAMP"

  # 1. Identical question adds no resolution record and keeps the same card.
  FAKE_QUARTERDECK_CAPS="resolve-reason" captain "$home" hold in-place --reason "Pick A or B?" --until 2099-01-01 >/dev/null \
    || fail "identical repeat hold failed"
  show=$(tasks_in "$home" show in-place --full)
  assert_not_contains "$show" "Resolution recorded by" "identical repeat hold wrote a resolution record: $show"
  assert_equals "open" "$(item_status "$home" "$first")" "identical repeat hold closed the card"

  # 2. Failed record write rolls back the hold and leaves the old question and card unchanged.
  wrapbin="$home/failrec-bin"
  mkdir -p "$wrapbin"
  cat > "$wrapbin/tasks-axi" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = update ] && [ "\${2:-}" = in-place ]; then
  for a in "\$@"; do
    if [ "\$a" = "--archive-body" ]; then
      echo "simulated record write failure" >&2
      exit 1
    fi
  done
fi
exec "$TASKS_AXI_BIN" "\$@"
SH
  chmod +x "$wrapbin/tasks-axi"
  if out=$(PATH="$wrapbin:$PATH" FAKE_QUARTERDECK_CAPS="resolve-reason" \
    captain "$home" hold in-place --reason "Pick X or Y?" 2>&1); then
    fail "repeat hold succeeded despite failed replacement record write: $out"
  fi
  assert_contains "$out" "old question kept unchanged" "failed record write did not report keeping the old question: $out"
  show=$(FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" FM_DATA_OVERRIDE="$home/data" \
    "$ROOT/bin/fm-tasks-axi.sh" show in-place --full)
  assert_contains "$show" 'hold_reason: "Pick A or B?"' "failed record write overwrote the old question: $show"
  assert_not_contains "$show" "Resolution recorded by" "failed record write left a resolution record: $show"
  assert_equals "open" "$(item_status "$home" "$first")" "failed record write closed the old card"
  assert_contains "$(jq -r '.body' <<<"$(page_item "$home" "$first")")" "Pick A or B?" \
    "failed record write altered the published card"

  # 3. Changing the question records a reconcile, closes the old card, opens the new card,
  # and rejects any answer typed on the old card.
  FAKE_QUARTERDECK_CAPS="resolve-reason" captain "$home" hold in-place --reason "Pick X or Y?" >/dev/null \
    || fail "changed repeat hold failed"
  second="fm:testhome:in-place:2:$STAMP"
  item=$(page_item "$home" "$first")
  assert_equals "closed" "$(jq -r '.status' <<<"$item")" "changed repeat hold did not close the old card: $item"
  assert_equals "firstmate" "$(jq -r '.closedBy' <<<"$item")" "changed repeat hold did not record supervisor: $item"
  assert_equals "reconciled: Replaced question (Pick A or B?) with: Pick X or Y?" \
    "$(jq -r '.closeReason // ""' <<<"$item")" "changed repeat hold recorded wrong close reason: $item"
  assert_equals "open" "$(item_status "$home" "$second")" "changed repeat hold did not publish the new card"
  assert_contains "$(jq -r '.body' <<<"$(page_item "$home" "$second")")" "Pick X or Y?" \
    "replacement card did not carry the new question"
  show=$(tasks_in "$home" show in-place --full)
  assert_contains "$show" "Reconciled by: firstmate" "changed repeat hold did not record supervisor in backlog: $show"
  assert_contains "$show" "Replaced question (Pick A or B?) with: Pick X or Y?" \
    "changed repeat hold did not record old and new questions in backlog: $show"

  # An answer typed on the old card (same stamp, lower occurrence) is never applied to the new card.
  jq -c --arg k "$first" 'map(if .key == $k then .status = "answered" | .answer = "A" | .acknowledged = false | .answeredAt = "2026-01-02T03:05:00Z" else . end)' \
    "$home/page.json" > "$home/page.json.tmp" && mv "$home/page.json.tmp" "$home/page.json"
  printf 'key=%s\nmode=done\n' "$first" > "$home/state/quarterdeck/items/in-place.1.$STAMP.rec"
  arm_listener "$home"
  run_listener_once "$home" quarterdeck-testhome >/dev/null
  show=$(tasks_in "$home" show in-place --full)
  assert_contains "$show" "hold_kind: captain" "stale answer on old in-place card resolved the replacement question: $show"
  assert_equals "open" "$(item_status "$home" "$second")" "stale answer closed the replacement card"
  pass "repeated hold records replacement on changed question, rolls back on record failure, ignores identical repeats, and blocks stale answers"
}

test_close_paths_send_decision_when_supported_and_omit_otherwise() {
  local home decision ev item out pr_url caps="resolve-reason resolve-decision"
  home=$(page_home close-decision)
  decision="$home/decision.txt"
  ev="$home/evidence.txt"
  printf 'Ship option A on Monday.\n' > "$decision"
  printf 'Kept existing retry window because CI stayed green.\n' > "$ev"

  # 1. Without resolve-decision capability, --decision is never sent.
  FAKE_QUARTERDECK_CAPS="resolve-reason" captain "$home" hold no-dec-cap --title "No dec cap" \
    --reason "Pick A or B?" --repo sample --needs decision --option A --option B --recommend A >/dev/null \
    || fail "hold no-dec-cap failed"
  : > "$home/page.log"
  FAKE_QUARTERDECK_CAPS="resolve-reason" captain "$home" reconcile close no-dec-cap --evidence-file "$ev" --by firstmate >/dev/null \
    || fail "reconcile close without resolve-decision cap failed"
  assert_not_contains "$(cat "$home/page.log")" "--decision" "passed --decision to a page without the flag"
  assert_equals "closed" "$(item_status "$home" "fm:testhome:no-dec-cap:1:$STAMP")" "no-dec-cap was not closed"

  # 2. Supervisor reconcile close passes recorded evidence in --decision.
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" hold sup-dec --title "Sup dec" \
    --reason "Still needed?" --repo sample --needs decision --option Yes --option No --recommend No >/dev/null \
    || fail "hold sup-dec failed"
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" reconcile close sup-dec --evidence-file "$ev" --by dispatcher >/dev/null \
    || fail "reconcile close sup-dec failed"
  item=$(page_item "$home" "fm:testhome:sup-dec:1:$STAMP")
  assert_equals "dispatcher" "$(jq -r '.closedBy' <<<"$item")" "sup-dec wrong closedBy"
  assert_equals "Kept existing retry window because CI stayed green." "$(jq -r '.closedDecision // ""' <<<"$item")" \
    "reconcile close did not pass evidence as --decision: $item"

  # 3. Captain answer keeps --by captain and sends the recorded answer as --decision.
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" hold cap-dec --title "Cap dec" \
    --reason "Pick A or B?" --repo sample --needs decision --option A --option B --recommend A >/dev/null \
    || fail "hold cap-dec failed"
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" answer cap-dec --decision-file "$decision" --source "captain chat" >/dev/null \
    || fail "answer cap-dec failed"
  item=$(page_item "$home" "fm:testhome:cap-dec:1:$STAMP")
  assert_equals "captain" "$(jq -r '.closedBy' <<<"$item")" "captain answer lost --by captain"
  assert_equals "Ship option A on Monday." "$(jq -r '.closedDecision // ""' <<<"$item")" \
    "captain answer did not pass decision text: $item"

  # 4. Supersede passes the superseding question's title as --decision (direct and sync fallback).
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" hold old-dec --title "Old question" \
    --reason "Old choice?" --repo sample --needs decision --option A --option B --recommend A >/dev/null \
    || fail "hold old-dec failed"
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" hold new-dec --title "Choose the Monday rollout order" \
    --reason "New choice?" --repo sample --needs decision --option C --option D --recommend C >/dev/null \
    || fail "hold new-dec failed"
  cp "$home/state/quarterdeck/items/old-dec.1.$STAMP.rec" "$home/saved-old-dec.rec"
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" supersede old-dec --by new-dec >/dev/null \
    || fail "supersede old-dec failed"
  item=$(page_item "$home" "fm:testhome:old-dec:1:$STAMP")
  assert_equals "Superseded by: Choose the Monday rollout order" "$(jq -r '.closedDecision // ""' <<<"$item")" \
    "supersede did not pass replacement title as --decision: $item"
  # Sync fallback for supersede also passes replacement title.
  jq -c --arg k "fm:testhome:old-dec:1:$STAMP" \
    'map(if .key == $k then .status = "open" | del(.closeReason, .closedBy, .closedDecision) else . end)' \
    "$home/page.json" > "$home/page.json.tmp" && mv "$home/page.json.tmp" "$home/page.json"
  cp "$home/saved-old-dec.rec" "$home/state/quarterdeck/items/old-dec.1.$STAMP.rec"
  FAKE_QUARTERDECK_CAPS="$caps" quarterdeck "$home" sync || fail "sync fallback for supersede failed"
  item=$(page_item "$home" "fm:testhome:old-dec:1:$STAMP")
  assert_equals "Superseded by: Choose the Monday rollout order" "$(jq -r '.closedDecision // ""' <<<"$item")" \
    "sync fallback for supersede did not pass replacement title: $item"

  # 5. In-place hold replacement passes the replacement evidence in --decision.
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" hold rep-dec --title "Rep dec" \
    --reason "Old question?" --repo sample --needs decision --option A --option B --recommend A >/dev/null \
    || fail "hold rep-dec failed"
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" hold rep-dec --reason "New question?" >/dev/null \
    || fail "replace rep-dec failed"
  item=$(page_item "$home" "fm:testhome:rep-dec:1:$STAMP")
  assert_contains "$(jq -r '.closedDecision // ""' <<<"$item")" "Replaced question (Old question?) with: New question?" \
    "in-place replacement did not pass decision text: $item"

  # 6. PR settlement passes the forge outcome in --decision.
  : > "$home/config/hold-pr-settle"
  pr_url="https://github.com/example/repo/pull/88"
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" hold pr-dec --title "PR dec" \
    --reason "Wait for PR 88?" --repo sample --needs decision --option Merge --option Drop --recommend Merge >/dev/null \
    || fail "hold pr-dec failed"
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" pr-policy pr-dec "$pr_url" merged close >/dev/null \
    || fail "pr-policy failed"
  mkdir -p "$home/data/pr-dec"
  jq -n --arg url "$pr_url" '{
    schema: "fm-contributions.v1", task: "pr-dec",
    records: [{ kind: "pr", url: $url, checked_at: "2026-01-02T04:00:00Z", error: null, retired: null,
      verdict: null, seen: [], pending: [], notified: [],
      observation: { state: "merged", head: "0123456789abcdef0123456789abcdef01234567", draft: false,
        mergeable: "mergeable", can_merge: true, review_decision: "APPROVED", checks: [], reviews: [], events: [] } }]
  }' > "$home/data/pr-dec/contributions.json"
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" settle-pr pr-dec "$pr_url" >/dev/null \
    || fail "settle-pr pr-dec failed"
  item=$(page_item "$home" "fm:testhome:pr-dec:1:$STAMP")
  assert_equals "Forge PR merged: $pr_url" "$(jq -r '.closedDecision // ""' <<<"$item")" \
    "PR settlement did not pass forge outcome as --decision: $item"

  # 7. Supervisor fm-quarterdeck.sh settle requires --decision; captain settle may omit it.
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" hold manual-settle --title "Manual settle" \
    --reason "Pick one?" --repo sample --needs decision --option A --option B --recommend A >/dev/null \
    || fail "hold manual-settle failed"
  if out=$(FAKE_QUARTERDECK_CAPS="$caps" quarterdeck "$home" settle manual-settle 1 --reason "done" --by firstmate 2>&1); then
    fail "supervisor settle succeeded without --decision: $out"
  fi
  assert_contains "$out" "write what was decided as one short sentence the captain can read" \
    "supervisor settle refusal missing plain guidance: $out"
  assert_equals "open" "$(item_status "$home" "fm:testhome:manual-settle:1:$STAMP")" \
    "refused supervisor settle closed the card"
  FAKE_QUARTERDECK_CAPS="$caps" quarterdeck "$home" settle manual-settle 1 --reason "done" --by firstmate \
    --decision "Chose option A after benchmark matched budget." >/dev/null \
    || fail "supervisor settle with --decision failed"
  item=$(page_item "$home" "fm:testhome:manual-settle:1:$STAMP")
  assert_equals "Chose option A after benchmark matched budget." "$(jq -r '.closedDecision // ""' <<<"$item")" \
    "supervisor settle did not record --decision: $item"

  # 8. Sync sends NO --decision when a resolution block recorded no decision text.
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" hold blank-rec --title "Blank rec" \
    --reason "Pick one?" --repo sample --needs decision --option A --option B --recommend A >/dev/null \
    || fail "hold blank-rec failed"
  printf 'Resolution recorded by fm-captain-hold.\nResolution mode: reconciled\nReconciled by: firstmate\n\nReconciliation evidence:\n\n' > "$home/blank-body.txt"
  tasks_in "$home" update blank-rec --body-file "$home/blank-body.txt" >/dev/null || fail "update blank-rec failed"
  tasks_in "$home" "done" blank-rec >/dev/null || fail "done blank-rec failed"
  : > "$home/page.log"
  FAKE_QUARTERDECK_CAPS="$caps" quarterdeck "$home" sync || fail "sync blank-rec failed"
  assert_not_contains "$(cat "$home/page.log")" "--decision" "sync fabricated a --decision when none was recorded"
  item=$(page_item "$home" "fm:testhome:blank-rec:1:$STAMP")
  assert_equals "closed" "$(jq -r '.status' <<<"$item")" "blank-rec was not closed"
  assert_equals "" "$(jq -r '.closedDecision // ""' <<<"$item")" "blank-rec got a fabricated closedDecision"

  # 9. Sync reads past a leading blank line in the recorded evidence.
  FAKE_QUARTERDECK_CAPS="$caps" captain "$home" hold led-blank --title "Led blank" \
    --reason "Pick one?" --repo sample --needs decision --option A --option B --recommend A >/dev/null \
    || fail "hold led-blank failed"
  printf 'Resolution recorded by fm-captain-hold.\nResolution mode: reconciled\nReconciled by: firstmate\n\nReconciliation evidence:\n\nKept the old window.\n' > "$home/led-body.txt"
  tasks_in "$home" update led-blank --body-file "$home/led-body.txt" >/dev/null || fail "update led-blank failed"
  tasks_in "$home" "done" led-blank >/dev/null || fail "done led-blank failed"
  FAKE_QUARTERDECK_CAPS="$caps" quarterdeck "$home" sync || fail "sync led-blank failed"
  item=$(page_item "$home" "fm:testhome:led-blank:1:$STAMP")
  assert_equals "Kept the old window." "$(jq -r '.closedDecision // ""' <<<"$item")" \
    "sync lost the evidence behind a leading blank line: $item"

  pass "every close path sends recorded --decision when supported, omits when unsupported or unrecorded, and refuses supervisor settle without one"
}

test_retire_passes_reason_and_by_when_supported_and_falls_back_otherwise
test_only_a_resolution_for_this_question_closes_its_card
test_a_replied_card_released_without_answer_sends_no_wake
test_an_unapplied_answer_refuses_a_replacement
test_a_failed_settle_never_reuses_a_replaced_card
test_settle_never_credits_an_older_card_to_the_captain
test_failed_rehold_leaves_kept_card_open_with_no_record
test_repeated_hold_question_change_records_replacement_and_identical_is_noop
test_close_paths_send_decision_when_supported_and_omit_otherwise
require_no_writes_outside_quarterdeck_home
