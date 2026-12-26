#!/usr/bin/env bash
# tests/fm-captain-hold-lifecycle.test.sh - end-to-end tests for captain-held
# tasks, the one primitive behind "a decision is simply a task waiting on the
# captain": placing a hold, its completion gate, and secondmate homes.
set -u

# shellcheck source=tests/captain-hold-lifecycle-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/captain-hold-lifecycle-helpers.sh"

# Reproduces the loss exactly with privacy-safe synthetic names: the investigation
# and visual review have ended, the only genuine unresolved captain call is report
# prose, no held backlog item or open status exists, and the authoritative
# Bearings view correctly omits it. Completion must now refuse before teardown can
# erase the source.
test_uninventoried_report_decision_refuses_completion() {
  local home id json rc
  home=$(make_home omitted-decision)
  id=sample-route-review
  mkdir -p "$home/data/$id"
  cat > "$home/data/backlog.md" <<EOF
## In flight
- [ ] $id - Investigate sample routing (repo: sample) (kind: scout) (since 2026-07-14)

## Queued

## Done
EOF
  write_origin_meta "$home" "$id"
  printf 'done: report and visual review complete\n' > "$home/state/$id.status"
  cat > "$home/data/$id/report.md" <<'EOF'
# Sample route review

The evidence is complete.
The captain still needs to choose route north or route south before follow-up work starts.
EOF

  json=$(run_bearings "$home") || fail "Bearings failed for unresolved-call regression"
  printf '%s' "$json" | jq -e '
    (.decisions_open | length) == 0
      and (.gates | length) == 0
      and (.reports | any(.id == "sample-route-review"))
  ' >/dev/null || fail "the pre-policy omission shape was not reproduced: $json"

  set +e
  run_teardown "$home" "$id" > "$home/teardown.out" 2> "$home/teardown.err"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "completed investigation teardown erased a report-only unresolved captain call"
  assert_present "$home/state/$id.meta" "refused completion must preserve investigation metadata"
  assert_grep "REFUSED" "$home/teardown.err" "refusal must be explicit"
  pass "report-only unresolved captain call is reproduced and completion refuses before loss"
}

# The completion gate on the collapsed primitive: an origin with open keyed
# status decisions refuses --none, refuses an inventory naming absent tasks,
# attests a verified inventory of captain-held task ids, and transfers every
# still-open status decision to that durable inventory.
test_completion_gate_attests_and_transfers() {
  local home id json open before after
  home=$(make_home completion-gate)
  id=sample-systems-review
  mkdir -p "$home/data/$id"
  tasks_in "$home" add "$id" "Investigate sample systems" --kind scout --repo sample --start >/dev/null \
    || fail "could not create investigation backlog fixture"
  write_origin_meta "$home" "$id"
  cat > "$home/state/$id.status" <<'EOF'
working: report drafted
needs-decision [key=route]: choose route north or route south
needs-decision [key=access]: choose open or restricted sample access
EOF
  cat > "$home/data/$id/report.md" <<'EOF'
# Sample systems review

Two choices remain unresolved: the route and the sample access level.
A separate recommendation is already resolved and requires no captain action.
EOF

  if run_captain "$home" complete "$id" --none > "$home/none.out" 2> "$home/none.err"; then
    fail "--none attested while captain calls were still open in the status stream"
  fi
  assert_no_grep "decisions_reviewed=1" "$home/state/$id.meta" \
    "failed completion recorded a false completion attestation"
  if run_captain "$home" complete "$id" sample-route-call > "$home/absent.out" 2> "$home/absent.err"; then
    fail "completion accepted an inventory entry that names no task"
  fi

  run_captain "$home" hold sample-route-call \
    --title "Choose route: north, south" --reason "captain route and access choices pending" \
    --repo sample --origin "$id" >/dev/null \
    || fail "could not register the captain-held task"
  run_captain "$home" hold sample-route-call \
    --title "Choose route: north, south" --reason "captain route and access choices pending" \
    --repo sample >/dev/null \
    || fail "idempotent hold retry failed"
  [ "$(grep -cE "^- \[ \] sample-route-call -" "$home/data/backlog.md")" = 1 ] \
    || fail "idempotent retry duplicated the captain-held task"
  if run_captain "$home" hold sample-route-call --title "A different title" \
    --reason "captain route and access choices pending" > "$home/title.out" 2> "$home/title.err"; then
    fail "hold accepted a changed title on an existing task"
  fi

  FM_STATE_OVERRIDE="$home/state" bash -c '
    . "$1"
    fm_wake_status_mark_current "$2" "$3"
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$home/state" "$home/state/$id.status" \
    || fail "could not prime the announced decision baseline"
  run_captain "$home" complete "$id" sample-route-call >/dev/null \
    || fail "shared investigation completion gate failed"
  FM_STATE_OVERRIDE="$home/state" bash -c '
    . "$1"; fm_wake_signal_seen_current "$2" "$3"
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$home/state" "$home/state/$id.status" \
    || fail "captain-held bookkeeping closes re-woke their own home"
  assert_grep "decisions_reviewed=1" "$home/state/$id.meta" "completion attestation missing"
  assert_grep "decision_keys=sample-route-call" "$home/state/$id.meta" "inventory was not recorded as task ids"
  open=$(bash -c '. "$1"; status_open_decisions "$2"' _ \
    "$ROOT/bin/fm-classify-lib.sh" "$home/state/$id.status")
  [ -z "$open" ] || fail "captain-held transfer did not close the live status decisions: $open"
  sed -E 's/ \[at=[0-9]+\]( \[for=[a-z]+\])?( \[class=[a-z]+\])?//' "$home/state/$id.status" | grep -F 'captain-held [key=route]: tracked by sample-route-call' >/dev/null \
    || fail "the transfer line does not name the tracking inventory"

  before=$(shasum -a 256 "$home/data/backlog.md" | awk '{print $1}')
  json=$(run_bearings "$home") || fail "Bearings failed with a captain-held task"
  after=$(shasum -a 256 "$home/data/backlog.md" | awk '{print $1}')
  [ "$before" = "$after" ] || fail "Bearings mutated the authoritative backlog"
  printf '%s' "$json" | jq -e '
    (.decisions_open | any(.id == "sample-route-call" and .verb == "captain-hold" and .owner == "(main)"))
      and (.gates | any(.id == "sample-route-call") | not)
  ' >/dev/null || fail "Bearings did not surface the captain-held task: $json"

  run_teardown "$home" "$id" >/dev/null 2> "$home/teardown.err" \
    || fail "reviewed investigation teardown failed: $(cat "$home/teardown.err")"
  tasks_in "$home" "done" "$id" --report "data/$id/report.md" --keep 0 >/dev/null \
    || fail "could not archive completed investigation"
  json=$(run_bearings "$home") || fail "Bearings failed after source teardown and archival"
  printf '%s' "$json" | jq -e '
    (.decisions_open | any(.id == "sample-route-call" and .verb == "captain-hold"))
      and (.in_flight | any(.id == "sample-systems-review") | not)
  ' >/dev/null || fail "teardown or archival erased a captain-held task: $json"
  pass "the completion gate attests captain-held inventory and transfers open status decisions"
}

# The hold-set stamp must be durable before the captain hold becomes visible.
# A wrapper observes the real tasks-axi hold boundary, and a forced stamp-write
# failure proves the command never publishes the hold without its timestamp.
test_hold_stamp_precedes_hold_visibility() {
  local home show
  home=$(make_home hold-stamp-order)
  cat > "$home/data/backlog.md" <<'EOF'
## In flight

## Queued
- [ ] sample-old-call - Existing old task (repo: sample) (kind: ship) (since 2026-01-01)
- [ ] sample-stamp-failure - Existing task whose stamp fails (repo: sample) (kind: ship) (since 2026-01-01)

## Done
EOF
  cat > "$home/fakebin/tasks-axi" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = update ] && [ "${2:-}" = sample-stamp-failure ]; then
  exit 92
fi
if [ "${1:-}" = hold ] && [ "${2:-}" = sample-old-call ]; then
  show=$("$REAL_TASKS_AXI" show "$2" --full) || exit 93
  printf '%s\n' "$show" | grep -F 'Captain hold set: 2026-07-14T12:00:00Z' >/dev/null || exit 94
  : > "$FM_HOME/hold-observed-after-stamp"
fi
exec "$REAL_TASKS_AXI" "$@"
EOF
  chmod +x "$home/fakebin/tasks-axi"

  FM_CAPTAIN_HOLD_NOW=2026-07-14T12:00:00Z run_captain "$home" hold sample-old-call \
    --reason "captain route choice pending" >/dev/null \
    || fail "hold was published before its hold-set stamp"
  assert_present "$home/hold-observed-after-stamp" \
    "the tasks-axi hold boundary was not observed"
  show=$(tasks_in "$home" show sample-old-call --full)
  assert_contains "$show" "hold_kind: captain" "the stamped task was not captain-held"
  assert_contains "$show" "Captain hold set: 2026-07-14T12:00:00Z" \
    "the visible captain hold lost its timestamp"

  if FM_CAPTAIN_HOLD_NOW=2026-07-14T12:00:00Z run_captain "$home" hold sample-stamp-failure \
    --reason "captain route choice pending" > "$home/stamp-failure.out" 2> "$home/stamp-failure.err"; then
    fail "hold succeeded after its timestamp update failed"
  fi
  show=$(tasks_in "$home" show sample-stamp-failure --full)
  assert_contains "$show" "held: no" "a failed timestamp update still published the hold"
  assert_contains "$show" 'hold_kind: "-"' "a failed timestamp update retained captain-hold provenance"
  pass "captain holds become visible only after their hold-set timestamp is durable"
}

# A post-teardown visual review completes against the surviving report and
# durable tasks, with no volatile task metadata and no second decision database.
test_visual_review_uses_shared_completion_owner() {
  local home id json
  home=$(make_home visual-review)
  id=sample-board-review
  mkdir -p "$home/data/$id"
  tasks_in "$home" add "$id" "Review the sample board" --kind scout --repo sample --start >/dev/null
  write_origin_meta "$home" "$id"
  printf 'done: investigation complete\n' > "$home/state/$id.status"
  printf '# Sample board investigation\n\nThe initial findings need no captain choice.\n' > "$home/data/$id/report.md"
  run_captain "$home" complete "$id" --none >/dev/null \
    || fail "initial investigation could not pass the shared completion owner"
  run_teardown "$home" "$id" >/dev/null 2> "$home/visual-teardown.err" \
    || fail "completed investigation teardown failed: $(cat "$home/visual-teardown.err")"
  tasks_in "$home" "done" "$id" --report "data/$id/report.md" --keep 0 >/dev/null

  mkdir -p "$home/.lavish"
  printf '<html><body>Synthetic sample board</body></html>\n' > "$home/.lavish/sample-board.html"
  run_captain "$home" hold sample-layout-call --title "Choose the sample layout" \
    --reason "captain layout choice pending" --repo sample --origin "$id" >/dev/null \
    || fail "post-teardown visual review could not use the shared hold owner"
  run_captain "$home" complete "$id" sample-layout-call >/dev/null \
    || fail "post-teardown visual review could not use the shared completion owner"
  json=$(run_bearings "$home") || fail "Bearings failed after the ended visual review"
  printf '%s' "$json" | jq -e '
    .decisions_open | any(.id == "sample-layout-call" and .verb == "captain-hold")
  ' >/dev/null || fail "ended visual review did not leave its durable Captain Call: $json"
  [ ! -e "$home/data/visual-review-decisions.json" ] \
    || fail "visual review created a second decision database"
  pass "ended visual review follows the same captain-hold completion owner"
}

test_none_inventory_and_resolved_prose_do_not_create_holds() {
  local home id json
  home=$(make_home no-false-holds)
  id=sample-resolved-review
  mkdir -p "$home/data/$id"
  tasks_in "$home" add "$id" "Review a resolved sample finding" --kind scout --repo sample --start >/dev/null
  write_origin_meta "$home" "$id"
  printf 'resolved [key=old-choice]: the sample choice was already recorded\ndone: report complete\n' \
    > "$home/state/$id.status"
  cat > "$home/data/$id/report.md" <<'EOF'
# Resolved sample finding

Decision record: the earlier choice is resolved.
The recommendation is informational and needs no captain action.
EOF
  run_captain "$home" complete "$id" --none >/dev/null \
    || fail "explicit no-call inventory failed"
  json=$(run_bearings "$home") || fail "Bearings failed for no-call inventory"
  printf '%s' "$json" | jq -e '
    (.decisions_open | any(.id | startswith("sample-resolved-review")) | not)
  ' >/dev/null || fail "resolved findings or decision-like prose created a false captain call: $json"
  pass "resolved findings and decision-like prose do not create captain-held tasks"
}

test_completion_keeps_an_armed_pr_identity_last() {
  local home id url=https://github.com/example/sample/pull/7
  home=$(make_home armed-pr-completion)
  id=sample-armed-review
  mkdir -p "$home/data/$id"
  tasks_in "$home" add "$id" "Review an armed sample change" --kind scout --repo sample --start >/dev/null
  write_origin_meta "$home" "$id"
  printf 'pr=%s\n' "$url" >> "$home/state/$id.meta"
  printf 'done: review complete\n' > "$home/state/$id.status"
  run_captain "$home" complete "$id" --none >/dev/null \
    || fail "completion with an armed PR identity failed"
  assert_grep "decisions_reviewed=1" "$home/state/$id.meta" "completion attestation missing"
  bash -c '. "$1"; fm_pr_metadata_identity_parse "$2" && [ "$FM_PR_META_URL" = "$3" ]' _ \
    "$ROOT/bin/fm-pr-lib.sh" "$home/state/$id.meta" "$url" \
    || fail "completion broke the armed PR identity the merge poll authenticates:"$'\n'"$(cat "$home/state/$id.meta")"
  pass "completion keeps an armed PR identity last in the task record"
}

test_completion_replaces_a_pair_recorded_after_pr() {
  local home id=sample-legacy-review url=https://github.com/example/sample/pull/8 meta
  home=$(make_home legacy-completion-after-pr)
  mkdir -p "$home/data/$id"
  tasks_in "$home" add "$id" "Review a legacy sample change" --kind scout --repo sample --start >/dev/null
  write_origin_meta "$home" "$id"
  for out in old-call new-call; do
    run_captain "$home" hold "$out" --title "Call $out" --reason "Choose" --origin "$id" --separate-question >/dev/null \
      || fail "could not create $out"
  done
  meta="$home/state/$id.meta"
  # The previous writer appended the completion pair after an armed pr= line.
  printf 'pr=%s\ndecisions_reviewed=1\ndecision_keys=old-call\n' "$url" >> "$meta"
  printf 'done: review complete\n' > "$home/state/$id.status"
  run_captain "$home" complete "$id" new-call >/dev/null \
    || fail "completion over a legacy record failed"
  assert_equals "decision_keys=new-call,old-call" "$(grep '^decision_keys=' "$meta")" \
    "completion kept a stale inventory alongside the new one"
  assert_equals 1 "$(grep -c '^decisions_reviewed=' "$meta")" "completion duplicated the attestation"
  run_captain "$home" verify "$id" >/dev/null || fail "the rewritten inventory did not verify"
  bash -c '. "$1"; fm_pr_metadata_identity_parse "$2" && [ "$FM_PR_META_URL" = "$3" ]' _ \
    "$ROOT/bin/fm-pr-lib.sh" "$meta" "$url" \
    || fail "completion left a legacy pair after the armed PR identity:"$'\n'"$(cat "$meta")"
  pass "completion replaces a completion pair recorded after pr= by the previous writer"
}

test_terminal_single_owner_status_decision_does_not_block_empty_inventory() {
  local home id open secondmate
  home=$(make_home stale-terminal-decision)
  id=sample-terminal-review
  mkdir -p "$home/data/$id"
  tasks_in "$home" add "$id" "Review a terminal sample finding" --kind scout --repo sample --start >/dev/null
  write_origin_meta "$home" "$id"
  printf 'blocked [key=access]: waiting\ndone: report complete\nnote: cleanup complete\n' \
    > "$home/state/$id.status"
  printf '# Terminal sample review\n\nNo unresolved captain choice remains.\n' > "$home/data/$id/report.md"
  open=$(bash -c '. "$1"; status_open_decisions "$2"' _ \
    "$ROOT/bin/fm-classify-lib.sh" "$home/state/$id.status")
  [ -z "$open" ] || fail "the shared fold retained a pre-terminal blocker"
  run_captain "$home" complete "$id" --none >/dev/null \
    || fail "terminal single-owner stale status decision blocked empty inventory completion"
  run_captain "$home" verify "$id" >/dev/null \
    || fail "terminal single-owner stale status decision blocked inventory verification"
  printf 'blocked [key=access]: reopened\nnote: more cleanup\n' >> "$home/state/$id.status"
  if run_captain "$home" complete "$id" --none > "$home/reopened.out" 2> "$home/reopened.err"; then
    fail "completion accepted a genuinely reopened post-terminal decision"
  fi
  if run_captain "$home" verify "$id" > "$home/reopened-verify.out" 2> "$home/reopened-verify.err"; then
    fail "verification accepted a genuinely reopened post-terminal decision"
  fi
  printf 'resolved [key=access]: answered\nfailed: investigation ended\nnote: final cleanup\n' >> "$home/state/$id.status"
  run_captain "$home" complete "$id" --none >/dev/null || fail "resolved reopening blocked completion"
  run_captain "$home" verify "$id" >/dev/null || fail "resolved reopening blocked verification"
  run_teardown "$home" "$id" >/dev/null 2> "$home/terminal-teardown.err" \
    || fail "terminal single-owner stale status decision blocked teardown: $(cat "$home/terminal-teardown.err")"

  secondmate=sample-secondmate
  write_origin_meta "$home" "$secondmate" secondmate
  printf 'blocked [key=route]: waiting\ndone: heartbeat complete\nnote: cleanup complete\n' \
    > "$home/state/$secondmate.status"
  if run_captain "$home" complete "$secondmate" --none \
    > "$home/secondmate-terminal.out" 2> "$home/secondmate-terminal.err"; then
    fail "secondmate terminal status decision was incorrectly cleared"
  fi
  pass "terminal single-owner stale status decisions do not block empty inventory"
}

test_secondmate_hold_stays_in_authoritative_home() {
  local parent mate fakebin origin json
  parent=$(make_home main-routing)
  mate="$TMP_ROOT/sample-mate-home"
  mkdir -p "$mate/data" "$mate/state" "$mate/config" "$mate/projects" "$mate/bin"
  fm_test_tasks_toml "$mate/.tasks.toml"
  printf '# Synthetic secondmate home\n' > "$mate/AGENTS.md"
  printf 'sample-mate\n' > "$mate/.fm-secondmate-home"
  # A seeded home always carries its parent binding; teardown delivers the
  # scout's final line through it before removing the record.
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$parent" \
    > "$mate/.fm-secondmate-parent"
  cat > "$mate/data/backlog.md" <<'EOF'
## In flight

## Queued

## Done
EOF
  fakebin=$(fm_fakebin "$mate")
  fm_fake_exit0 "$fakebin" tmux treehouse no-mistakes gh gh-axi
  origin=sample-mate-review
  mkdir -p "$mate/data/$origin"
  tasks_in "$mate" add "$origin" "Investigate secondmate sample" --kind scout --repo sample --start >/dev/null
  write_origin_meta "$mate" "$origin"
  printf 'done: report and visual review complete\n' > "$mate/state/$origin.status"
  printf '# Sample secondmate review\n\nOne captain choice remains.\n' > "$mate/data/$origin/report.md"
  run_captain "$mate" hold sample-release-call --title "Choose the sample release" \
    --reason "captain release choice pending" --repo sample --origin "$origin" >/dev/null \
    || fail "secondmate-owned hold creation failed"
  run_captain "$mate" complete "$origin" sample-release-call >/dev/null \
    || fail "secondmate-owned completion failed"
  # The parent registers the mate before its children are ever torn down;
  # teardown resolves that registration to deliver the scout's final line.
  printf -- '- sample-mate - synthetic scope (home: %s; scope: sample reviews; projects: sample; added 2026-07-14)\n' \
    "$mate" > "$parent/data/secondmates.md"
  fm_write_secondmate_meta "$parent/state/sample-mate.meta" "$mate" \
    "firstmate:fm-sample-mate" sample
  run_teardown "$mate" "$origin" >/dev/null 2> "$mate/teardown.err" \
    || fail "secondmate investigation teardown failed: $(cat "$mate/teardown.err")"
  tasks_in "$mate" "done" "$origin" --report "data/$origin/report.md" --keep 0 >/dev/null
  grep -Eq "^done \\[key=child-outcome-$origin-done-[0-9a-f]{8}\\] \\[at=[0-9]+\\]( \\[for=[a-z]+\\])?( \\[class=[a-z]+\\])?: child $origin done: report and visual review complete mode=scout report=data/$origin/report.md$" \
    "$parent/state/sample-mate.status" \
    || fail "the scout's final line did not reach the parent at teardown"

  json=$(run_bearings "$parent") || fail "parent Bearings could not read the secondmate captain call"
  printf '%s' "$json" | jq -e '
    .decisions_open | any(.owner == "sample-mate" and .verb == "captain-hold"
      and (.id | endswith("sample-release-call")))
  ' >/dev/null || fail "secondmate captain call did not surface with authoritative owner: $json"
  assert_no_grep "sample-release-call" "$parent/data/backlog.md" "secondmate call leaked into the main backlog"
  assert_grep "sample-release-call" "$mate/data/backlog.md" "secondmate call left its authoritative backlog"
  pass "main-home and secondmate-home captain calls remain correctly routed"
}

# Inside a secondmate home a hold and its answer reach the parent channel from
# the script itself, keyed per hold occurrence, so a re-held task opens and
# closes a distinct parent decision and a retry never duplicates a line. A main
# home publishes nothing anywhere.
test_secondmate_home_publishes_holds_and_answers() {
  local parent mate fakebin channel decision out
  parent=$(make_home parent-channel)
  mate="$TMP_ROOT/channel-mate-home"
  mkdir -p "$mate/data" "$mate/state" "$mate/config" "$mate/projects"
  fm_test_tasks_toml "$mate/.tasks.toml"
  printf '# Synthetic secondmate home\n' > "$mate/AGENTS.md"
  printf 'channel-mate\n' > "$mate/.fm-secondmate-home"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$parent" \
    > "$mate/.fm-secondmate-parent"
  cat > "$mate/data/backlog.md" <<'EOF'
## In flight

## Queued

## Done
EOF
  fakebin=$(fm_fakebin "$mate")
  fm_fake_exit0 "$fakebin" tmux treehouse no-mistakes gh gh-axi
  channel="$parent/state/channel-mate.status"
  decision="$mate/decision.txt"

  tasks_in "$mate" add quoted-record-call "Choose quoted record handling" --kind ship --repo sample \
    --body 'Documentation quote: Resolution recorded by fm-captain-hold.' >/dev/null \
    || fail "could not create quoted-record captain call"
  run_captain "$mate" hold quoted-record-call --reason "quoted record choice pending" \
    --origin quoted-origin >/dev/null || fail "quoted-record hold failed"
  assert_grep 'needs-decision [key=captain-hold-quoted-record-call-1] [for=captain]: captain hold quoted-record-call: quoted record choice pending' \
    <(sed -E 's/ \[at=[0-9]+\]( \[for=[a-z]+\])?( \[class=[a-z]+\])?//' "$channel") "body prose was incorrectly counted as a resolution record"

  run_captain "$mate" hold dated-call --title "Choose the dated release" \
    --reason "dated choice pending" --repo sample --until 2099-01-01 >/dev/null \
    || fail "dated mate hold failed"
  assert_grep 'needs-decision [key=captain-hold-dated-call-1] [until=2099-01-01] [for=captain]: captain hold dated-call: dated choice pending' \
    <(sed -E 's/ \[at=[0-9]+\]( \[for=[a-z]+\])?( \[class=[a-z]+\])?//' "$channel") "a dated hold did not publish its structured deferral date"
  # Re-holding A -> B -> A keeps one key, and the parent fold reads that key's
  # latest line, so the final A must reach the channel; an exact retry of the
  # latest state stays suppressed.
  run_captain "$mate" hold dated-call --reason "dated choice pending" --until 2099-02-01 >/dev/null \
    || fail "re-dated mate hold failed"
  run_captain "$mate" hold dated-call --reason "dated choice pending" --until 2099-01-01 >/dev/null \
    || fail "restored-date mate hold failed"
  assert_equals 'needs-decision [key=captain-hold-dated-call-1] [until=2099-01-01] [for=captain]: captain hold dated-call: dated choice pending' \
    "$(grep -F 'captain-hold-dated-call-1' "$channel" | tail -n 1 | sed -E 's/ \[at=[0-9]+\]( \[for=[a-z]+\])?( \[class=[a-z]+\])?//')" \
    "a hold restored to an earlier date did not reach the parent channel"
  run_captain "$mate" hold dated-call --reason "dated choice pending" --until 2099-01-01 >/dev/null \
    || fail "retried dated mate hold failed"
  assert_equals 3 "$(grep -c 'captain-hold-dated-call-1' "$channel")" \
    "an exact retry of the latest hold state duplicated the parent line: $(cat "$channel")"

  run_captain "$mate" hold mate-call --title "Choose the mate release" \
    --reason "release choice pending" --repo sample >/dev/null \
    || fail "mate hold failed"
  assert_grep 'needs-decision [key=captain-hold-mate-call-1] [for=captain]: captain hold mate-call: release choice pending' \
    <(sed -E 's/ \[at=[0-9]+\]( \[for=[a-z]+\])?( \[class=[a-z]+\])?//' "$channel") "the mate's hold did not reach the parent channel"
  run_captain "$mate" hold mate-call --reason "release choice pending" >/dev/null \
    || fail "repeated mate hold failed"
  [ "$(grep -c 'captain-hold-mate-call-1' "$channel")" = 1 ] \
    || fail "a repeated hold duplicated the parent decision: $(cat "$channel")"

  printf 'ship it later\n' > "$decision"
  run_captain "$mate" answer mate-call --decision-file "$decision" --source "captain chat" --release >/dev/null \
    || fail "mate release answer failed"
  assert_grep 'resolved [key=captain-hold-mate-call-1]: captain hold mate-call: released' \
    <(sed -E 's/ \[at=[0-9]+\]( \[for=[a-z]+\])?( \[class=[a-z]+\])?//' "$channel") "the released answer did not close the parent decision"

  run_captain "$mate" hold mate-call --reason "second release choice" >/dev/null \
    || fail "re-hold after release failed"
  assert_grep 'needs-decision [key=captain-hold-mate-call-2] [for=captain]: captain hold mate-call: second release choice' \
    <(sed -E 's/ \[at=[0-9]+\]( \[for=[a-z]+\])?( \[class=[a-z]+\])?//' "$channel") "a re-held task did not open a distinct parent decision"
  printf 'ship it\n' > "$decision"
  run_captain "$mate" answer mate-call --decision-file "$decision" --source "captain chat" >/dev/null \
    || fail "mate close answer failed"
  assert_grep 'resolved [key=captain-hold-mate-call-2]: captain hold mate-call: answered' \
    <(sed -E 's/ \[at=[0-9]+\]( \[for=[a-z]+\])?( \[class=[a-z]+\])?//' "$channel") "the closing answer did not close the second parent decision"
  run_captain "$mate" answer mate-call --decision-file "$decision" --source "captain chat" >/dev/null \
    || fail "idempotent answer retry failed"
  [ "$(grep -c 'captain-hold-mate-call-2' "$channel")" = 2 ] \
    || fail "an answer retry duplicated a parent line: $(cat "$channel")"
  [ "$(grep -c 'captain-hold-mate-call' "$channel")" = 4 ] \
    || fail "unexpected parent channel contents: $(cat "$channel")"

  run_captain "$mate" hold batch-call --title "Choose the batch release" \
    --reason "batch choice pending" --repo sample >/dev/null \
    || fail "batch hold failed"
  mv "$channel" "$channel.saved"
  mkdir "$channel"
  out=$(printf 'batch-call\tship now\t\n' \
    | run_captain "$mate" answers --source "batch retry fixture" 2>&1) \
    || fail "batch answer did not preserve its durable close: $out"
  printf '%s\n' "$out" | grep -Fq 'actionable:' \
    || fail "failed batch parent delivery was not actionable: $out"
  rmdir "$channel"
  mv "$channel.saved" "$channel"
  printf 'batch-call\tship now\t\n' \
    | run_captain "$mate" answers --source "batch retry fixture" >/dev/null \
    || fail "idempotent batch answer retry failed"
  [ "$(grep -c 'resolved \[key=captain-hold-batch-call-1\]' "$channel")" = 1 ] \
    || fail "batch retry did not restore exactly one parent resolution: $(cat "$channel")"

  run_captain "$parent" hold main-call --title "Choose the main release" \
    --reason "main choice pending" --repo sample >/dev/null || fail "main hold failed"
  [ ! -e "$parent/state/parent-replies.status" ] || fail "a main home wrote a parent reply"
  assert_no_grep 'captain-hold-main-call' "$channel" "a main home's hold leaked onto a mate channel"
  pass "a secondmate home publishes each hold occurrence and its answer on the parent channel"
}

test_origin_slug_validation_precedes_path_construction() {
  local home
  home=$(make_home slug-validation)
  if run_captain "$home" complete "../escape" --none > "$home/escape.out" 2> "$home/escape.err"; then
    fail "complete accepted a path-escaping origin id"
  fi
  assert_grep "privacy-safe slug" "$home/escape.err" "the refusal must name the slug contract"
  if run_captain "$home" verify "../escape" > "$home/escape-verify.out" 2> "$home/escape-verify.err"; then
    fail "verify accepted a path-escaping origin id"
  fi
  if run_captain "$home" hold "bad id" --title "x" --reason "y" > "$home/bad-hold.out" 2> "$home/bad-hold.err"; then
    fail "hold accepted an invalid task id"
  fi
  pass "completion and verification validate origins before constructing paths"
}

test_pause_holds_as_parked_without_parent_channel_or_resolution() {
  local parent mate fakebin channel out show
  parent=$(make_home pause-parent)
  mate=$(make_home pause-mate)
  printf 'pause-mate\n' > "$mate/.fm-secondmate-home"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$parent" \
    > "$mate/.fm-secondmate-parent"
  fakebin=$(fm_fakebin "$mate")
  fm_fake_exit0 "$fakebin" tmux treehouse no-mistakes gh gh-axi
  channel="$parent/state/pause-mate.status"

  tasks_in "$mate" add mate-work "Queued mate work" --kind ship --repo sample --body "Mate task body." >/dev/null \
    || fail "could not create mate-work"
  out=$(run_captain "$mate" pause mate-work --reason "paused (waiting on upstream)" --until 2099-07-01) \
    || fail "mate pause failed: $out"
  assert_equals "paused: mate-work" "$out" "mate pause did not report paused: mate-work"
  show=$(tasks_in "$mate" show mate-work --full)
  assert_contains "$show" "hold_kind: parked" "mate pause did not set hold_kind: parked: $show"
  assert_contains "$show" "hold_until: 2099-07-01" "mate pause did not set hold_until: $show"
  assert_contains "$show" "body: Mate task body." "mate pause altered task body: $show"
  assert_not_contains "$show" "Resolution recorded by" "mate pause recorded a resolution: $show"
  [ ! -e "$channel" ] || fail "pause published onto the secondmate parent channel: $(cat "$channel")"
  if run_captain "$mate" open mate-work >/dev/null 2>&1; then
    fail "a paused task reported open as a captain hold"
  fi

  # Repeat pause updates reason and removes the date, still publishing nothing.
  run_captain "$mate" pause mate-work --reason "paused indefinitely" >/dev/null \
    || fail "repeat mate pause failed"
  show=$(FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$mate" FM_DATA_OVERRIDE="$mate/data" \
    "$ROOT/bin/fm-tasks-axi.sh" show mate-work --full)
  assert_contains "$show" "hold_kind: parked" "repeat mate pause lost hold_kind: parked: $show"
  assert_contains "$show" 'hold_until: "-"' "repeat mate pause kept old hold_until: $show"
  assert_contains "$show" 'hold_reason: "paused indefinitely"' "repeat mate pause did not update reason: $show"
  [ ! -e "$channel" ] || fail "repeat pause published onto the secondmate parent channel: $(cat "$channel")"

  # Refuses pausing an open captain hold and leaves both the hold and parent channel intact.
  run_captain "$mate" hold mate-call --title "Choose mate route" --reason "mate route choice" --repo sample >/dev/null \
    || fail "mate captain hold failed without quarterdeck"
  assert_equals "1" "$(grep -c 'captain-hold-mate-call-1' "$channel")" \
    "captain hold did not publish once on parent channel"
  if out=$(run_captain "$mate" pause mate-call --reason "trying to pause captain call" 2>&1); then
    fail "pause silently withdrew a mate captain hold: $out"
  fi
  assert_contains "$out" "answer" "refusal did not mention answer: $out"
  assert_contains "$out" "park" "refusal did not mention park: $out"
  assert_contains "$(tasks_in "$mate" show mate-call --full)" "hold_kind: captain" \
    "refused pause changed hold_kind on mate-call"
  assert_equals "1" "$(grep -c 'captain-hold-mate-call-1' "$channel")" \
    "refused pause wrote to the parent channel"
  show=$(tasks_in "$mate" show mate-call --full)
  for out in '' '  '; do
    ! run_captain "$mate" pause mate-call --reason "$out" >/dev/null 2>&1 || fail "pause accepted a blank reason"
    ! run_captain "$mate" hold mate-call --reason "$out" >/dev/null 2>&1 || fail "hold accepted a blank reason"
  done
  assert_equals "$show" "$(tasks_in "$mate" show mate-call --full)" "a refused blank reason changed the held task"
  pass "pause holds open work as parked without recording a resolution or publishing on the parent channel"
}

test_hold_refuses_long_single_line_question_and_accepts_formatted() {
  local home exact300 over301 formatted plain_broken before out rc
  home=$(make_home hold-layout-rule)
  exact300=$(printf '%0300d' 0 | tr '0' 'a')
  over301="${exact300}b"
  formatted=$(printf 'Should we keep the nightly retry window?\n\n- Option A keeps the current 5 minute retry.\n- Option B extends it to 15 minutes so flaky mirrors settle before failing.\n- Current failure rate is 3 percent across overnight builds, mostly from registry timeouts on the first pull.\n- Switching takes one config line and needs no migration.')
  plain_broken=$(printf '%s\n%s' "$exact300" "Extra context on a second line without any bullets or special wording.")

  # 300 characters on one line is accepted (both --check and real hold).
  run_captain "$home" hold exact-300 --title "Exact 300" --reason "$exact300" --check >/dev/null \
    || fail "hold --check refused a 300-character single-line question"
  run_captain "$home" hold exact-300 --title "Exact 300" --reason "$exact300" >/dev/null \
    || fail "hold refused a 300-character single-line question"

  # 301 characters with no line break is refused (both --check and real hold)
  # even if it contains "- " prose, because the check is length and line breaks only.
  local over_with_dash="${exact300}- "
  before=$(cat "$home/data/backlog.md")
  set +e
  out=$(run_captain "$home" hold over-301 --title "Over 301" --reason "$over301" --check 2>&1)
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "hold --check accepted a 301-character single-line question"
  assert_contains "$out" "the question on the first line, a blank line, then two to four short points" \
    "hold --check refusal did not print the layout: $out"

  set +e
  out=$(run_captain "$home" hold over-301 --title "Over 301" --reason "$over_with_dash" 2>&1)
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "hold accepted a 302-character single-line question"
  assert_contains "$out" "the question on the first line, a blank line, then two to four short points" \
    "hold refusal did not print the layout: $out"
  assert_equals "$before" "$(cat "$home/data/backlog.md")" "refused long single-line hold changed the backlog"

  # Over 300 characters WITH line breaks is accepted regardless of wording.
  run_captain "$home" hold formatted-q --title "Formatted question" --reason "$formatted" >/dev/null \
    || fail "hold refused a formatted multi-line question over 300 characters"
  run_captain "$home" hold plain-broken-q --title "Plain broken" --reason "$plain_broken" >/dev/null \
    || fail "hold refused a plain multi-line question over 300 characters"

  # pause is not a captain question and still accepts a single-line reason over 300 characters.
  tasks_in "$home" add long-pause "Long pause" --repo sample >/dev/null || fail "add long-pause failed"
  run_captain "$home" pause long-pause --reason "$over301" >/dev/null \
    || fail "pause refused a long single-line pause reason"

  pass "hold refuses questions over 300 characters with no line break and accepts multi-line ones"
}

# Each recorded hold and answer reaches the Plan at once; a read does not.
test_holds_and_answers_reach_the_plan_at_once() {
  local home
  home=$(make_home plan-refresh)
  fm_fake_plan "$home" "$home"
  (
    export QUARTERDECK_HOME="$home/deck" WORK_DB_PATH="$home/work.sqlite"
    settled() { fm_wait_until 15 fm_plan_refresh_idle "$home/state" || fail "the import never finished: $1"; }
    run_captain "$home" hold plan-call --title "Pick one" --reason "A or B?" \
      --needs decision --option "A => fast" --option "B => safe" --recommend A >/dev/null || fail "hold failed"
    settled hold
    assert_contains "$(cat "$home/seen.backlog")" "plan-call" "the hold did not reach the import"
    : > "$home/imports"
    run_captain "$home" open plan-call >/dev/null || fail "open failed"
    fm_plan_refresh_idle "$home/state" || fail "a read asked for an import"
    printf 'Take B, the safe one.\n' > "$home/answer.txt"
    run_captain "$home" answer plan-call --decision-file "$home/answer.txt" --source "captain chat" >/dev/null \
      || fail "answer failed"
    settled answer
    assert_grep 'start import' "$home/imports" "an answer did not start an import"
    assert_contains "$(sed -n '/^## Done/,$p' "$home/seen.backlog")" "plan-call" \
      "the import ran before the answer was recorded"
    tasks_in "$home" add plan-work "Queued work" --kind ship --repo sample >/dev/null || fail "add failed"
    fm_plan_refresh_idle "$home/state" || settled "add"
    : > "$home/imports"
    run_captain "$home" pause plan-work --reason "after the release" >/dev/null || fail "pause failed"
    settled pause
    assert_grep 'start import' "$home/imports" "a pause did not start an import"
  ) || exit 1
  pass "holds and answers start the Plan import after their record is written"
}

test_uninventoried_report_decision_refuses_completion
test_completion_gate_attests_and_transfers
test_hold_stamp_precedes_hold_visibility
test_visual_review_uses_shared_completion_owner
test_none_inventory_and_resolved_prose_do_not_create_holds
test_completion_keeps_an_armed_pr_identity_last
test_completion_replaces_a_pair_recorded_after_pr
test_terminal_single_owner_status_decision_does_not_block_empty_inventory
test_secondmate_hold_stays_in_authoritative_home
test_secondmate_home_publishes_holds_and_answers
test_pause_holds_as_parked_without_parent_channel_or_resolution
test_origin_slug_validation_precedes_path_construction
test_holds_and_answers_reach_the_plan_at_once
test_hold_refuses_long_single_line_question_and_accepts_formatted
