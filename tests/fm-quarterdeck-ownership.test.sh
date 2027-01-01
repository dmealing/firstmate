#!/usr/bin/env bash
# tests/fm-quarterdeck-ownership.test.sh - Quarterdeck configuration: declared and
# parked holds, the legacy command names, and which home owns a ledger id.
set -u

# shellcheck source=tests/quarterdeck-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/quarterdeck-helpers.sh"

test_now_and_next_update_explicit_queue_order() {
  local home task out
  home=$(page_home queue-order-priority)
  for task in q-a q-b; do
    (cd "$home" && tasks-axi add "$task" "Queued $task" --kind ship --repo sample) >/dev/null || fail "add $task"
  done
  for task in call-now call-next; do
    (cd "$home" && tasks-axi add "$task" "Build $task" --kind ship --repo sample) >/dev/null || fail "add $task"
    captain "$home" hold "$task" --reason "captain must decide on $task" --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold $task"
  done
  printf 'q-b\nq-a\n' > "$home/data/queue-order"

  # Do it now moves call-now to position 1 ahead of the existing explicit order.
  FAKE_QUARTERDECK_ACTION=now page_cli "$home" answer "fm:testhome:call-now:1:$STAMP" "Do it now"
  arm_listener "$home"
  run_listener_once "$home" quarterdeck-testhome >/dev/null
  assert_equals $'call-now\nq-b\nq-a' "$(cat "$home/data/queue-order")" "Do it now did not move to position 1"
  [ "$(ready_ids_in "$home")" = "call-now q-b q-a " ] || fail "ready did not put Do it now first: $(ready_ids_in "$home")"

  # Next lands right after leading priority-0 work (position 2), ahead of q-b and q-a.
  FAKE_QUARTERDECK_ACTION=next page_cli "$home" answer "fm:testhome:call-next:1:$STAMP" "Next"
  rm -f "$home/once.done"
  run_listener_once "$home" quarterdeck-testhome >/dev/null
  assert_equals $'call-now\ncall-next\nq-b\nq-a' "$(cat "$home/data/queue-order")" "Next did not land after leading Do it now"
  [ "$(ready_ids_in "$home")" = "call-now call-next q-b q-a " ] \
    || fail "ready did not put Next right after Do it now: $(ready_ids_in "$home")"

  # A later explicit reorder via fm-settings.sh beats the earlier priority 0.
  printf 'q-a\ncall-next\ncall-now\nq-b\n' \
    | FM_HOME="$home" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
      "$ROOT/bin/fm-settings.sh" set queue-order - --actor quarterdeck >/dev/null \
    || fail "fm-settings.sh set queue-order failed"
  [ "$(ready_ids_in "$home")" = "q-a call-next call-now q-b " ] \
    || fail "explicit reorder did not override earlier Do it now priority: $(ready_ids_in "$home")"

  # With no data/queue-order yet, Next preserves an existing manual priority-0 item ahead of itself.
  home=$(page_home queue-order-manual-p0)
  (cd "$home" && tasks-axi add manual-p0 "Urgent" --kind ship --repo sample \
    && tasks-axi update manual-p0 --priority 0 \
    && tasks-axi add plain-q "Normal" --kind ship --repo sample \
    && tasks-axi add call-next "Next item" --kind ship --repo sample) >/dev/null || fail "seed manual-p0"
  captain "$home" hold call-next --reason "captain must decide" --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold call-next"
  FAKE_QUARTERDECK_ACTION=next page_cli "$home" answer "fm:testhome:call-next:1:$STAMP" "Next"
  arm_listener "$home"
  run_listener_once "$home" quarterdeck-testhome >/dev/null
  assert_equals $'manual-p0\ncall-next' "$(cat "$home/data/queue-order")" "Next jumped ahead of an existing priority-0 task"
  [ "$(ready_ids_in "$home")" = "manual-p0 call-next plain-q " ] \
    || fail "ready order with manual-p0 and Next wrong: $(ready_ids_in "$home")"

  # A refused Do it now (while away) never touches an existing data/queue-order.
  home=$(page_home queue-order-refused-away)
  (cd "$home" && tasks-axi add q-a "Queued A" --kind ship --repo sample \
    && tasks-axi add call-now "Held now" --kind ship --repo sample) >/dev/null || fail "seed away"
  printf 'q-a\n' > "$home/data/queue-order"
  captain "$home" hold call-now --reason "captain must decide" --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold call-now"
  FAKE_QUARTERDECK_ACTION=now page_cli "$home" answer "fm:testhome:call-now:1:$STAMP" "Do it now"
  printf 'away\n%s\n' "$(date +%s)" > "$home/state/.afk"
  arm_listener "$home"
  run_listener_once "$home" quarterdeck-testhome >/dev/null
  assert_equals "q-a" "$(cat "$home/data/queue-order")" "refused Do it now modified data/queue-order"

  # An unwritable/symlink data/queue-order reports the failure and wakes firstmate.
  home=$(page_home queue-order-symlink-fail)
  (cd "$home" && tasks-axi add call-now "Held now" --kind ship --repo sample) >/dev/null || fail "seed symlink"
  ln -s "$home/data/backlog.md" "$home/data/queue-order"
  captain "$home" hold call-now --reason "captain must decide" --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold call-now"
  FAKE_QUARTERDECK_ACTION=now page_cli "$home" answer "fm:testhome:call-now:1:$STAMP" "Do it now"
  arm_listener "$home"
  run_listener_once "$home" quarterdeck-testhome >/dev/null
  out=$(jq -r '.body' <<<"$(page_item "$home" "fm:testhome:call-now:1:$STAMP")")
  assert_contains "$out" "released, but its queue order could not be updated" "page did not report queue-order failure: $out"
  assert_contains "$(cat "$home/state/.wake-queue" 2>/dev/null)" "quarterdeck-queue-order call-now" \
    "firstmate was not woken on queue-order failure"
  assert_equals 0 "$(find "$home/state" -name 'call-now.*.rec' | wc -l | tr -d ' ')" \
    "the released call's card was not retired after the queue-order failure"
  pass "Do it now and Next update data/queue-order coherently, respect later explicit reorders, and report update failures"
}

test_isolation_blocks_real_ledger_and_detects_outside_writes() {
  local home sub_guard sub_log cli out probe qd aa xdg fake_home err lib_env
  home=$(page_home isolation)
  sub_guard="$TMP_ROOT/sub-guardbin"
  sub_log="$TMP_ROOT/sub-guard.log"
  install_guard_bin "$sub_guard" "$sub_log"

  # Without the fixture fakebin on PATH, both CLI names and serve hit the
  # fail-closed guard rather than reaching any real host binary or port 4380.
  captain "$home" hold guard-call --title "Guard call" --reason "captain must decide" --repo sample \
    --needs decision --option yes --option no --recommend yes >/dev/null \
    || fail "hold failed for isolation guard check"
  for cli in firstmate-quarterdeck attention-axi; do
    printf 'home-id=testhome\ncli=%s\nport=1\n' "$cli" > "$home/config/quarterdeck"
    rm -rf "$home/state/quarterdeck/items"
    : > "$sub_log"
    if out=$(PATH="$sub_guard:$PATH" QUARTERDECK_HOME="$home/ledger" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
      FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
      FM_PROCEVENT_CLAIM_ROOT="$home/procevent-claims" \
      "$ROOT/bin/fm-quarterdeck.sh" publish guard-call 2>&1); then
      fail "publish without fakebin should have been blocked by the isolation guard ($cli): $out"
    fi
    assert_contains "$(cat "$sub_log")" "$cli " \
      "isolation guard did not intercept $cli when fakebin was omitted from PATH"
  done

  : > "$sub_log"
  if out=$(PATH="$sub_guard:$PATH" QUARTERDECK_HOME='' FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    FM_PROCEVENT_CLAIM_ROOT="$home/procevent-claims" \
    "$ROOT/bin/fm-quarterdeck.sh" serve 2>&1); then
    fail "serve without fakebin should have been blocked by the isolation guard: $out"
  fi
  assert_contains "$(cat "$sub_log")" "systemctl " \
    "isolation guard did not intercept serve when fakebin was omitted from PATH"

  # A default page_home running serve uses its fakebin stubs and port=1, never
  # reaching the shared port 4380 server or the host guard.
  home=$(page_home isolation-serve)
  if quarterdeck "$home" serve >/dev/null 2>&1; then
    fail "default page_home serve unexpectedly succeeded against a live server"
  fi

  # Prove the outside-write check passes for writes inside QUARTERDECK_HOME and
  # fails when anything lands in ATTENTION_AXI_HOME, XDG_DATA_HOME, or HOME.
  probe="$TMP_ROOT/leak-probe"
  qd="$probe/quarterdeck"
  aa="$probe/attention-axi"
  xdg="$probe/xdg-data"
  fake_home="$probe/user-home"
  mkdir -p "$qd" "$xdg" "$fake_home"
  : > "$qd/ledger.db"
  check_no_writes_outside_quarterdeck_home "$qd" "$probe/empty.log" "$aa" "$xdg" "$fake_home" \
    || fail "check rejected a write inside QUARTERDECK_HOME"

  mkdir -p "$aa"
  : > "$aa/events.jsonl"
  if err=$(check_no_writes_outside_quarterdeck_home "$qd" "$probe/empty.log" "$aa" "$xdg" "$fake_home" 2>&1); then
    fail "check did not fail on a write to ATTENTION_AXI_HOME outside QUARTERDECK_HOME"
  fi
  assert_contains "$err" "$aa/events.jsonl" "check failure did not name the ATTENTION_AXI_HOME leak: $err"
  rm -rf "$aa"

  mkdir -p "$xdg/firstmate-quarterdeck"
  : > "$xdg/firstmate-quarterdeck/ledger.db"
  if err=$(check_no_writes_outside_quarterdeck_home "$qd" "$probe/empty.log" "$aa" "$xdg" "$fake_home" 2>&1); then
    fail "check did not fail on a write to XDG_DATA_HOME outside QUARTERDECK_HOME"
  fi
  assert_contains "$err" "$xdg/firstmate-quarterdeck/ledger.db" "check failure did not name the XDG_DATA_HOME leak: $err"
  rm -rf "$xdg/firstmate-quarterdeck"

  mkdir -p "$fake_home/.local/share/firstmate-quarterdeck"
  : > "$fake_home/.local/share/firstmate-quarterdeck/ledger.db"
  if err=$(check_no_writes_outside_quarterdeck_home "$qd" "$probe/empty.log" "$aa" "$xdg" "$fake_home" 2>&1); then
    fail "check did not fail on a write to HOME outside QUARTERDECK_HOME"
  fi
  assert_contains "$err" "$fake_home/.local/share/firstmate-quarterdeck/ledger.db" \
    "check failure did not name the HOME leak: $err"

  # Every test suite sourcing tests/lib.sh overrides ambient ledger env vars to
  # temporary paths so no suite can write to an operator's real ledger.
  lib_env=$(QUARTERDECK_HOME=/host/real/qd ATTENTION_AXI_HOME=/host/real/aa \
    FM_QUARTERDECK_RUNTIME_DIR=/host/real/rt \
    ATTENTION_AXI_WEB_PORT=4380 QUARTERDECK_WEB_PORT=4380 \
    bash -c '. "$1" && printf "%s\n%s\n%s\n%s\n%s\n" "$QUARTERDECK_HOME" "$ATTENTION_AXI_HOME" "$FM_QUARTERDECK_RUNTIME_DIR" "$ATTENTION_AXI_WEB_PORT" "$QUARTERDECK_WEB_PORT"' \
    _ "$ROOT/tests/lib.sh") || fail "tests/lib.sh failed to isolate quarterdeck env vars"
  case "$lib_env" in
    */host/real/*|*4380*) fail "tests/lib.sh leaked ambient quarterdeck ledger/server env: $lib_env" ;;
  esac
  pass "isolation guard blocks host CLIs/server, detects writes outside QUARTERDECK_HOME, and lib.sh isolates all suites"
}

test_raised_at_is_passed_when_supported_and_omitted_when_unsupported_or_unknown() {
  local home key item
  home=$(page_home raised-at-supported)
  key="fm:testhome:pick-route:1:$STAMP"

  # 1. Command declares --raised-at: every post passes the hold's own recorded time.
  FAKE_QUARTERDECK_CAPS='action actions snooze raised-at' \
    captain "$home" hold pick-route --title "Pick a route" --repo demo --reason "Which way?" --option north --option south --recommend north >/dev/null \
    || fail "hold failed when command supports --raised-at"
  item=$(page_item "$home" "$key")
  assert_equals "$FM_CAPTAIN_HOLD_NOW" "$(jq -r '.raisedAt // empty' <<<"$item")" \
    "publish did not send the hold's recorded timestamp via --raised-at: $item"
  grep -F -- "--raised-at $FM_CAPTAIN_HOLD_NOW" "$home/page.log" >/dev/null \
    || fail "add invocation did not pass --raised-at $FM_CAPTAIN_HOLD_NOW"

  # 2. Command does NOT declare --raised-at: posts cleanly without the flag.
  home=$(page_home raised-at-unsupported)
  FAKE_QUARTERDECK_CAPS='action actions snooze' \
    captain "$home" hold pick-route --title "Pick a route" --repo demo --reason "Which way?" --option north --option south --recommend north >/dev/null \
    || fail "hold failed when command does not support --raised-at"
  item=$(page_item "$home" "$key")
  assert_equals "Pick a route" "$(jq -r '.title // empty' <<<"$item")" \
    "item was not posted when --raised-at is unsupported"
  assert_equals "" "$(jq -r '.raisedAt // empty' <<<"$item")" \
    "raisedAt was set although the command does not support --raised-at"
  ! grep -F -- '--raised-at' "$home/page.log" >/dev/null \
    || fail "add passed --raised-at to a command that does not declare it"

  # 3. Command declares --raised-at, but the hold recorded no timestamp: omit --raised-at; never invent one.
  home=$(page_home raised-at-unknown)
  cat > "$home/data/backlog.md" <<'EOF'
# Backlog

## In flight

## Queued
- [ ] legacy-hold - Legacy hold without timestamp (kind: captain, repo: demo, hold: "Needs a choice", hold-kind: captain)

## Done
EOF
  FAKE_QUARTERDECK_CAPS='action actions snooze raised-at' quarterdeck "$home" sync >/dev/null \
    || fail "sync failed for a hold with unknown raised time"
  item=$(page_item "$home" "fm:testhome:legacy-hold:1:0")
  assert_equals "Legacy hold without timestamp" "$(jq -r '.title // empty' <<<"$item")" \
    "legacy hold without timestamp was not published"
  assert_equals "" "$(jq -r '.raisedAt // empty' <<<"$item")" \
    "raisedAt was invented when the hold recorded no timestamp: $item"
  ! grep -F -- '--raised-at' "$home/page.log" >/dev/null \
    || fail "add passed --raised-at when the hold's raised time was unknown"

  pass "publish and sync pass --raised-at when supported and known, and omit it when unsupported or unknown"
}

# The card asked for a look and listed four fixes, and nothing on it said
# whether those fixes would go ahead.
test_look_card_says_if_its_follow_up_work_goes_ahead() {
  local home out item show fixes flags
  home=$(page_home look-card)
  fixes=$'Look at the new sign.\n\n- The letters are too small.\n- The arrow points the wrong way.'
  if out=$(captain "$home" hold sign-look --title "New sign" --reason "$fixes" --repo sample --needs action 2>&1); then
    fail "a look card that says nothing about its follow-up jobs was accepted: $out"
  fi
  assert_contains "$out" "--goes-ahead" "refusal did not name --goes-ahead: $out"
  assert_contains "$out" "--option" "refusal did not offer the yes as a button: $out"
  assert_contains "$out" "--no-follow-ups" "refusal did not name --no-follow-ups: $out"
  ! tasks_in "$home" show sign-look --full >/dev/null 2>&1 || fail "the refused look card created its task"
  if captain "$home" hold sign-look --reason "$fixes" --needs action --check >/dev/null 2>&1; then
    fail "--check accepted a look card that says nothing about its follow-up jobs"
  fi
  for flags in '--goes-ahead X --no-follow-ups' '--goes-ahead X --needs decision' '--goes-ahead'; do
    # shellcheck disable=SC2086 # Each case is a list of flags.
    if captain "$home" hold sign-look --title "New sign" --reason "$fixes" --repo sample --needs action $flags >/dev/null 2>&1; then
      fail "accepted: $flags"
    fi
  done

  FAKE_QUARTERDECK_CAPS="action" captain "$home" hold sign-look --title "New sign" --reason "$fixes" --repo sample --needs action \
    --goes-ahead "Make the letters larger" --goes-ahead "Turn the arrow" >/dev/null || fail "a look card that names its follow-up jobs was refused"
  item=$(page_item "$home" "fm:testhome:sign-look:1:$STAMP")
  [ "$(jq -r '.kind' <<<"$item")" = action ] || fail "the look card is not an action: $item"
  assert_contains "$(jq -r '.body' <<<"$item")" $'These follow-up jobs go ahead without a yes from you:\n- Make the letters larger\n- Turn the arrow' \
    "the card does not say its follow-up jobs go ahead: $item"

  # Repeating it keeps the statement, and a new wording does too.
  FAKE_QUARTERDECK_CAPS="action" captain "$home" hold sign-look --reason "Look at the sign once more." >/dev/null || fail "repeating the look card failed"
  show=$(tasks_in "$home" show sign-look --full)
  assert_contains "$show" 'Captain hold goes ahead: [' "a new wording lost the follow-up jobs: $show"
  assert_not_contains "$show" 'Task note' "the statement was read as a note: $show"

  FAKE_QUARTERDECK_CAPS="action" captain "$home" hold sign-yes --title "Sign fixes" --reason "$fixes" --repo sample --needs action \
    --option "Do the two fixes => both start today" --option "Leave it as it is" >/dev/null || fail "a look card with the yes as a button was refused"
  [ "$(jq -c '.options' <<<"$(page_item "$home" "fm:testhome:sign-yes:1:$STAMP")")" = '["Do the two fixes","Leave it as it is"]' ] \
    || fail "the yes is not a button"

  FAKE_QUARTERDECK_CAPS="action" captain "$home" hold sign-only --title "Sign" --reason "Look at the sign." --repo sample --needs action \
    --no-follow-ups >/dev/null || fail "a look card without follow-up jobs was refused"
  assert_contains "$(jq -r '.body' <<<"$(page_item "$home" "fm:testhome:sign-only:1:$STAMP")")" "No follow-up jobs come from this." \
    "the card does not say there are no follow-up jobs"

  # Turned into a question, the card no longer says that jobs go ahead.
  FAKE_QUARTERDECK_CAPS="action" captain "$home" hold sign-look --reason "Which sign?" --needs decision \
    --option "Large" --option "Small" --recommend "Large" >/dev/null || fail "turning a look card into a question failed"
  show=$(tasks_in "$home" show sign-look --full)
  # The replaced question stays in the record below the first resolution.
  assert_not_contains "${show%%Resolution recorded*}" 'Captain hold goes ahead' "a question kept the follow-up jobs of the look card"
  if captain "$home" hold sign-look --reason "Which sign?" --goes-ahead "Turn the arrow" >/dev/null 2>&1; then
    fail "a question accepted jobs that go ahead"
  fi

  # An open card from before this rule keeps working until its words change.
  mv "$home/config/quarterdeck" "$home/config/quarterdeck-off"
  captain "$home" hold sign-old --title "Old sign" --reason "Look at the old sign." --repo sample --needs action >/dev/null || fail "setup hold failed"
  mv "$home/config/quarterdeck-off" "$home/config/quarterdeck"
  captain "$home" hold sign-old --reason "Look at the old sign." >/dev/null || fail "repeating an older look card was refused"
  if captain "$home" hold sign-old --reason "$fixes" >/dev/null 2>&1; then
    fail "new words on an older look card were accepted without a word on its follow-up jobs"
  fi
  assert_contains "$(tasks_in "$home" show sign-old --full)" "$(printf 'Look at the old sign.' | base64)" "the refused words replaced the old ones"
  pass "a look card names the follow-up jobs that go ahead, offers the yes as a button, or is refused"
}

test_new_hold_requires_declaration_when_quarterdeck_flag_present() {
  local home out show item
  home=$(page_home require-declaration)

  # 1. Missing task without --needs or --option: refused before creating the row.
  if out=$(captain "$home" hold brand-new --title "Paused thing" --reason "waiting until next week" --repo sample 2>&1); then
    fail "undeclared new hold on missing task succeeded with quarterdeck present: $out"
  fi
  assert_contains "$out" "--needs action" "refusal did not name --needs action: $out"
  assert_contains "$out" "--option" "refusal did not name --option: $out"
  assert_contains "$out" "--recommend" "refusal did not name --recommend: $out"
  assert_contains "$out" "the same --origin" "refusal did not explain sharing a card: $out"
  assert_contains "$out" "fm-captain-hold.sh pause" "refusal did not point to pause: $out"
  if tasks_in "$home" show brand-new --full >/dev/null 2>&1; then
    fail "refused undeclared hold still created task brand-new"
  fi
  [ ! -e "$home/page.json" ] || [ -z "$(page_item "$home" "fm:testhome:brand-new:1:$STAMP")" ] \
    || fail "refused undeclared hold published a page item"

  # 1b. Decision without two options or without --recommend: refused before creating the row (also under --check).
  if out=$(captain "$home" hold dec-no-opts --title "Dec" --reason "Pick one" --repo sample --needs decision 2>&1); then
    fail "decision hold with no options succeeded: $out"
  fi
  assert_contains "$out" "at least two --option values and a --recommend value" "refusal did not reuse ready check: $out"
  assert_contains "$out" "--document" "refusal did not mention --document: $out"
  assert_contains "$out" "Example: bin/fm-captain-hold.sh hold" "refusal did not print example command: $out"
  ! tasks_in "$home" show dec-no-opts --full >/dev/null 2>&1 || fail "refused decision hold created task"
  if out=$(captain "$home" hold dec-one-opt --title "Dec" --reason "Pick one" --repo sample --option A --recommend A 2>&1); then
    fail "decision hold with one option succeeded: $out"
  fi
  assert_contains "$out" "at least two --option values" "one-option refusal did not name missing options: $out"
  if out=$(captain "$home" hold dec-no-rec --title "Dec" --reason "Pick one" --repo sample --option A --option B 2>&1); then
    fail "decision hold without --recommend succeeded: $out"
  fi
  assert_contains "$out" "a --recommend value" "no-recommend refusal did not name --recommend: $out"
  if out=$(captain "$home" hold dec-check --reason "Pick one" --needs decision --check 2>&1); then
    fail "--check accepted decision without options or recommend: $out"
  fi

  # 1c. Local file or folder under data/ in reason, option, consequence, or recommendation.
  mkdir -p "$home/data/review-pack/subdir"
  printf '# Review\n' > "$home/data/review-pack/report.md"
  if out=$(captain "$home" hold ref-file --title "Review" --reason "See data/review-pack/report.md and decide." \
    --repo sample --option A --option B --recommend A 2>&1); then
    fail "unattached local file under data/ in reason was accepted: $out"
  fi
  assert_contains "$out" "data/review-pack/report.md" "refusal did not name unattached file: $out"
  assert_contains "$out" "--document" "file refusal did not mention --document: $out"
  assert_contains "$out" "the same --origin" "file refusal did not explain sharing a card: $out"
  ! tasks_in "$home" show ref-file --full >/dev/null 2>&1 || fail "refused local-file hold created task"
  if out=$(captain "$home" hold ref-file --reason "See data/review-pack/report.md" --option A --option B --recommend A --check 2>&1); then
    fail "--check accepted unattached local file under data/: $out"
  fi
  for flag_pair in "--option|Use data/review-pack/report.md" "--option|A => updates data/review-pack/report.md" "--recommend|Follow data/review-pack/report.md"; do
    if [ "${flag_pair%%|*}" = "--option" ]; then
      if captain "$home" hold ref-in-field --title "Review" --reason "Which?" --repo sample \
        "${flag_pair%%|*}" "${flag_pair#*|}" --option "Other" --recommend "Other" >/dev/null 2>&1; then
        fail "unattached data/ file accepted in $flag_pair"
      fi
    else
      if captain "$home" hold ref-in-field --title "Review" --reason "Which?" --repo sample \
        --option A --option B --recommend "${flag_pair#*|}" >/dev/null 2>&1; then
        fail "unattached data/ file accepted in $flag_pair"
      fi
    fi
  done
  if out=$(captain "$home" hold ref-dir --title "Review" --reason "Check data/review-pack/subdir for answers." \
    --repo sample --option A --option B --recommend A 2>&1); then
    fail "local folder under data/ was accepted: $out"
  fi
  assert_contains "$out" "folders cannot be attached" "folder refusal did not say folders cannot be attached: $out"
  # Attaching the file with --document allows it; non-existent path is not refused.
  captain "$home" hold ref-file --title "Review" --reason "See data/review-pack/report.md and data/no-such/file.md." \
    --repo sample --option A --option B --recommend A \
    --document "markdown:Review report=$home/data/review-pack/report.md" >/dev/null \
    || fail "attached data/ file or non-existent path was refused"
  # Several questions of one topic: one hold per question, all with the same origin.
  captain "$home" hold ref-file-q2 --title "Second question" --origin ref-file \
    --reason "Second choice?" --repo sample --option X --option Y --recommend X >/dev/null \
    || fail "a second question of the topic was refused"

  # 2. Existing unheld open task without --needs or --option: refused before writing anything.
  (cd "$home" && tasks-axi add existing-work "Existing work" --kind ship --repo sample --body "Original work body.") >/dev/null \
    || fail "could not add existing-work"
  if out=$(captain "$home" hold existing-work --reason "waiting on another PR" 2>&1); then
    fail "undeclared new hold on existing task succeeded with quarterdeck present: $out"
  fi
  assert_contains "$out" "--needs action" "refusal on existing task did not name --needs action: $out"
  assert_contains "$out" "fm-captain-hold.sh pause" "refusal on existing task did not point to pause: $out"
  show=$(tasks_in "$home" show existing-work --full)
  assert_contains "$show" "held: no" "refused hold still held existing-work: $show"
  assert_contains "$show" 'hold_kind: "-"' "refused hold set hold_kind on existing-work: $show"
  assert_contains "$show" "body: Original work body." "refused hold modified the body of existing-work: $show"

  # 3. Existing parked task without --needs or --option: refused and stays parked untouched.
  captain "$home" pause existing-work --reason "paused in queue" >/dev/null || fail "pause failed"
  if out=$(captain "$home" hold existing-work --reason "still waiting" 2>&1); then
    fail "undeclared hold over parked task succeeded: $out"
  fi
  show=$(FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" FM_DATA_OVERRIDE="$home/data" \
    "$ROOT/bin/fm-tasks-axi.sh" show existing-work --full)
  assert_contains "$show" "hold_kind: parked" "refused hold changed hold_kind on parked task: $show"
  assert_contains "$show" 'hold_reason: "paused in queue"' "refused hold changed reason on parked task: $show"

  # 4. --needs decision (with options + recommend), --needs action, and --option + --recommend all succeed.
  captain "$home" hold ask-dec --title "Ask decision" --reason "paused or proceed?" --repo sample \
    --needs decision --option proceed --option pause --recommend proceed >/dev/null || fail "hold with --needs decision failed"
  show=$(tasks_in "$home" show ask-dec --full)
  assert_contains "$show" "hold_kind: captain" "ask-dec was not held for captain: $show"
  assert_contains "$show" "Captain hold needs: decision" "ask-dec lost Captain hold needs: $show"
  [ "$(jq -r '.kind' <<<"$(page_item "$home" "fm:testhome:ask-dec:1:$STAMP")")" = question ] \
    || fail "ask-dec did not publish as kind question"

  FAKE_QUARTERDECK_CAPS="action" captain "$home" hold ask-act --title "Ask action" --reason "plug in the key" \
    --repo sample --needs action --no-follow-ups >/dev/null || fail "hold with --needs action failed"
  show=$(tasks_in "$home" show ask-act --full)
  assert_contains "$show" "Captain hold needs: action" "ask-act lost Captain hold needs: $show"
  [ "$(jq -r '.kind' <<<"$(page_item "$home" "fm:testhome:ask-act:1:$STAMP")")" = action ] \
    || fail "ask-act did not publish as kind action"

  captain "$home" hold ask-opt --title "Ask option" --reason "paused until chosen" --repo sample \
    --option ship --option wait --recommend ship >/dev/null || fail "hold with --option failed"
  item=$(page_item "$home" "fm:testhome:ask-opt:1:$STAMP")
  [ "$(jq -r '.kind' <<<"$item")" = question ] || fail "ask-opt did not publish as question: $item"
  [ "$(jq -c '.options' <<<"$item")" = '["ship","wait"]' ] || fail "ask-opt lost options: $item"

  # 5. Repeating an already-open captain hold keeps working without --needs or --option
  # (both active and date-expired captain holds).
  captain "$home" hold ask-dec --reason "updated question text" >/dev/null \
    || fail "repeating an open captain hold failed without --needs/--option"
  assert_equals "closed" "$(item_status "$home" "fm:testhome:ask-dec:1:$STAMP")" \
    "changing the question on a repeated open captain hold did not close the old card"
  assert_contains "$(jq -r '.body' <<<"$(page_item "$home" "fm:testhome:ask-dec:2:$STAMP")")" \
    "updated question text" "repeated open captain hold did not update the page item"

  captain "$home" hold exp-call --title "Expired call" --reason "initial question" --repo sample \
    --needs decision --option yes --option no --recommend yes --until 2000-01-01 >/dev/null || fail "expired captain hold failed"
  assert_contains "$(tasks_in "$home" show exp-call --full)" "held: no" "fixture must be date-expired"
  captain "$home" hold exp-call --reason "refreshed expired question" >/dev/null \
    || fail "repeating a date-expired open captain hold failed without --needs/--option"
  assert_contains "$(FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" FM_DATA_OVERRIDE="$home/data" \
    "$ROOT/bin/fm-tasks-axi.sh" show exp-call --full)" 'hold_reason: "refreshed expired question"' \
    "repeating a date-expired captain hold did not update its reason"

  # 6. With config/quarterdeck absent, behaviour is unchanged (no flags required).
  rm -f "$home/config/quarterdeck"
  captain "$home" hold no-flag-new --title "No flag" --reason "plain captain hold" --repo sample >/dev/null \
    || fail "new captain hold without --needs/--option failed when config/quarterdeck is absent"
  assert_contains "$(tasks_in "$home" show no-flag-new --full)" "hold_kind: captain" \
    "flag-absent hold did not set hold_kind: captain"
  (cd "$home" && tasks-axi add no-flag-existing "No flag existing" --kind ship --repo sample) >/dev/null \
    || fail "could not add no-flag-existing"
  captain "$home" hold no-flag-existing --reason "plain existing hold" >/dev/null \
    || fail "existing task hold without --needs/--option failed when config/quarterdeck is absent"
  assert_contains "$(tasks_in "$home" show no-flag-existing --full)" "hold_kind: captain" \
    "flag-absent hold on existing task did not set hold_kind: captain"

  pass "with config/quarterdeck new captain holds require --needs or --option, repeats stay allowed, and flag-absent is unchanged"
}

test_pause_uses_parked_hold_and_never_publishes() {
  local home out show decoded
  home=$(page_home pause-cmd)
  (cd "$home" && tasks-axi add pause-me "Queued work" --kind ship --repo sample --body "Keep this body.") >/dev/null \
    || fail "could not add pause-me"

  # 1. Pause existing open work with parentheses/semicolon reason -> encoded parked hold, no resolution, no page item.
  out=$(captain "$home" pause pause-me --reason 'Paused (waiting on dep); check later') || fail "pause failed: $out"
  assert_equals "paused: pause-me" "$out" "pause did not report paused: pause-me"
  show=$(tasks_in "$home" show pause-me --full)
  assert_contains "$show" "state: queued" "pause changed state: $show"
  assert_contains "$show" "held: yes" "pause did not hold task: $show"
  assert_contains "$show" "hold_kind: parked" "pause did not set hold_kind: parked: $show"
  assert_contains "$show" 'hold_until: "-"' "undated pause set a date: $show"
  assert_contains "$show" "body: Keep this body." "pause modified the task body: $show"
  assert_not_contains "$show" "Resolution recorded by" "pause wrote a resolution record: $show"
  assert_not_contains "$show" "Captain hold set:" "pause wrote a Captain hold set stamp: $show"
  decoded=$(FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" FM_DATA_OVERRIDE="$home/data" \
    "$ROOT/bin/fm-tasks-axi.sh" show pause-me --full)
  assert_contains "$decoded" 'hold_reason: "Paused (waiting on dep); check later"' \
    "pause did not encode/decode the reason cleanly: $decoded"
  [ ! -e "$home/page.log" ] || fail "pause talked to Quarterdeck: $(cat "$home/page.log")"
  [ ! -e "$home/page.json" ] || fail "pause wrote an item to Quarterdeck: $(cat "$home/page.json")"

  # 2. Repeat pause is idempotent and updates reason and --until, and later clears --until.
  out=$(captain "$home" pause pause-me --reason "Paused until June" --until 2099-06-15) || fail "dated repeat pause failed: $out"
  assert_equals "paused: pause-me" "$out" "repeat pause did not report paused: pause-me"
  show=$(FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" FM_DATA_OVERRIDE="$home/data" \
    "$ROOT/bin/fm-tasks-axi.sh" show pause-me --full)
  assert_contains "$show" "hold_kind: parked" "dated repeat pause lost hold_kind: parked: $show"
  assert_contains "$show" "hold_until: 2099-06-15" "dated repeat pause did not set hold_until: $show"
  assert_contains "$show" 'hold_reason: "Paused until June"' "dated repeat pause did not update reason: $show"
  assert_not_contains "$show" "Resolution recorded by" "repeat pause wrote a resolution record: $show"

  captain "$home" pause pause-me --reason "Paused without date" >/dev/null || fail "undated repeat pause failed"
  show=$(FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" FM_DATA_OVERRIDE="$home/data" \
    "$ROOT/bin/fm-tasks-axi.sh" show pause-me --full)
  assert_contains "$show" "hold_kind: parked" "undated repeat pause lost hold_kind: parked: $show"
  assert_contains "$show" 'hold_until: "-"' "undated repeat pause did not clear hold_until: $show"
  assert_contains "$show" 'hold_reason: "Paused without date"' "undated repeat pause did not update reason: $show"

  # 3. Refusal: missing task (must not create it).
  if out=$(captain "$home" pause no-such-task --reason "cannot pause missing" 2>&1); then
    fail "pause accepted a missing task: $out"
  fi
  assert_contains "$out" "no-such-task" "missing-task refusal did not name the task: $out"
  if tasks_in "$home" show no-such-task --full >/dev/null 2>&1; then
    fail "pause created a missing task"
  fi

  # 4. Refusal: closed task.
  (cd "$home" && tasks-axi add done-task "Done work" --kind ship --repo sample && tasks-axi "done" done-task) >/dev/null \
    || fail "could not add/close done-task"
  if out=$(captain "$home" pause done-task --reason "cannot pause closed" 2>&1); then
    fail "pause accepted a closed task: $out"
  fi
  assert_contains "$out" "already closed" "closed-task refusal did not say already closed: $out"
  show=$(tasks_in "$home" show done-task --full)
  assert_contains "$show" "state: done" "refused pause reopened done-task: $show"
  assert_contains "$show" 'hold_kind: "-"' "refused pause set hold_kind on done-task: $show"

  # 5. Refusal: open captain hold (active and date-expired); must say to answer or defer first.
  captain "$home" hold open-call --title "Open call" --reason "Which way?" --repo sample \
    --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold open-call failed"
  if out=$(captain "$home" pause open-call --reason "trying to pause a question" 2>&1); then
    fail "pause silently withdrew an open captain hold: $out"
  fi
  assert_contains "$out" "answer" "open-captain-hold refusal did not mention answering: $out"
  assert_contains "$out" "park" "open-captain-hold refusal did not mention parking: $out"
  show=$(FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" FM_DATA_OVERRIDE="$home/data" \
    "$ROOT/bin/fm-tasks-axi.sh" show open-call --full)
  assert_contains "$show" "hold_kind: captain" "refused pause overwrote open captain hold: $show"
  assert_contains "$show" 'hold_reason: "Which way?"' "refused pause overwrote captain hold reason: $show"
  [ "$(item_status "$home" "fm:testhome:open-call:1:$STAMP")" = open ] \
    || fail "refused pause closed the open captain call on the page"

  captain "$home" hold expired-call --title "Expired call" --reason "Still open question?" --repo sample \
    --needs decision --option yes --option no --recommend yes --until 2000-01-01 >/dev/null || fail "hold expired-call failed"
  if out=$(captain "$home" pause expired-call --reason "trying to pause an expired question" 2>&1); then
    fail "pause silently withdrew a date-expired open captain hold: $out"
  fi
  assert_contains "$out" "answer" "expired-captain-hold refusal did not mention answering: $out"
  assert_contains "$out" "park" "expired-captain-hold refusal did not mention parking: $out"
  assert_contains "$(tasks_in "$home" show expired-call --full)" "hold_kind: captain" \
    "refused pause overwrote date-expired captain hold"

  pass "pause holds open work as parked, repeats idempotently, never publishes, and refuses missing/closed/captain-held tasks"
}

test_undeclared_older_captain_holds_stay_published_while_parked_never_do() {
  local home item parked_count
  home=$(make_home legacy-vs-parked)
  write_fake_page "$home"

  # Create an older undeclared captain hold (no --needs, no --option) before quarterdeck is enabled,
  # and a paused task in the same home.
  captain "$home" hold legacy-q --title "Legacy question" --reason "Should we ship v2?" --repo sample >/dev/null \
    || fail "flag-absent legacy hold failed"
  (cd "$home" && tasks-axi add queued-p "Queued pause" --kind ship --repo sample) >/dev/null \
    || fail "could not add queued-p"
  captain "$home" pause queued-p --reason "waiting for bandwidth" >/dev/null || fail "pause queued-p failed"

  # Now turn on Quarterdeck and sync.
  printf 'home-id=testhome\nlabel=Test home\nport=1\nurl=http://127.0.0.1:4999/\n' > "$home/config/quarterdeck"
  quarterdeck "$home" sync || fail "sync failed"

  item=$(page_item "$home" "fm:testhome:legacy-q:1:$STAMP")
  [ -n "$item" ] || fail "older undeclared captain hold disappeared from the page: $(cat "$home/page.json" 2>/dev/null)"
  assert_equals "open" "$(jq -r '.status' <<<"$item")" "older undeclared captain hold was not open on the page"
  assert_equals "question" "$(jq -r '.kind' <<<"$item")" "older undeclared captain hold did not publish as question"
  assert_contains "$(jq -r '.body' <<<"$item")" "Should we ship v2?" "older undeclared hold lost its question text"

  parked_count=$(jq '[.[] | select(.key | contains(":queued-p:"))] | length' "$home/page.json")
  assert_equals "0" "$parked_count" "parked hold was published by sync: $(cat "$home/page.json")"

  quarterdeck "$home" publish queued-p || fail "publish on parked hold exited nonzero"
  parked_count=$(jq '[.[] | select(.key | contains(":queued-p:"))] | length' "$home/page.json")
  assert_equals "0" "$parked_count" "parked hold was published by direct publish: $(cat "$home/page.json")"

  # Repeating the older undeclared captain hold keeps working without --needs/--option and updates the page.
  captain "$home" hold legacy-q --reason "Should we ship v2 this week?" >/dev/null \
    || fail "repeating an older undeclared captain hold failed"
  assert_equals "closed" "$(item_status "$home" "fm:testhome:legacy-q:1:$STAMP")" \
    "changing the question on a repeat legacy hold did not close the old card"
  assert_contains "$(jq -r '.body' <<<"$(page_item "$home" "fm:testhome:legacy-q:2:$STAMP")")" \
    "Should we ship v2 this week?" "repeating an older undeclared captain hold did not refresh the page"

  pass "older undeclared captain holds stay published and repeatable while parked holds never publish"
}

test_items_stored_under_the_old_name_are_migrated() {
  local home key out
  home=$(page_home old-items)
  captain "$home" hold live-call --title "Live call" --reason "captain must pick" --repo sample \
    --needs decision --option north --option south --recommend north >/dev/null || fail "hold live-call failed"
  key="fm:testhome:live-call:1:$STAMP"
  mkdir -p "$home/state/attention/items"
  mv "$home/state/quarterdeck/items/"*.rec "$home/state/attention/items/"
  rm -rf "$home/state/quarterdeck"

  quarterdeck "$home" sync || fail "sync failed with items stored under the old name"
  [ -f "$home/state/quarterdeck/items/live-call.1.$STAMP.rec" ] \
    || fail "legacy item record was not migrated to state/quarterdeck/items"
  [ ! -d "$home/state/attention/items" ] \
    || fail "legacy state/attention/items directory was left behind after migration"

  # A migrated item still takes its answer.
  page_cli "$home" answer "$key" north
  arm_listener "$home"
  out=$(run_listener_once "$home" quarterdeck-testhome)
  assert_contains "$out" "answers-fed: quarterdeck-testhome" "the answer to a migrated item was not fed: $out"
  assert_contains "$(tasks_in "$home" show live-call --full)" "state: done" "the answer did not close the migrated call"
  assert_equals "closed" "$(item_status "$home" "$key")" "the migrated item was not settled"
  pass "items stored under state/attention/items are migrated and still take their answers"
}

# An ordinary captain hold, its output in <home>/hold.out.
claim_hold() {  # <home> <task>
  captain "$1" hold "$2" --title "$2" --reason "captain must decide" --repo sample --needs decision --option yes --option no --recommend yes \
    > "$1/hold.out" 2>&1
}

poll_once() {  # <home>
  page_env "$1" env PATH="$1/fakebin:$PATH" FM_QUARTERDECK_WAIT_SECONDS=1 FM_QUARTERDECK_POLL_SECONDS=1 \
    "$ROOT/bin/fm-procevent-quarterdeck.sh" poll --home "$1" --state "$1/state" --config "$1/config"
}

test_a_second_home_cannot_use_a_claimed_id() {
  local first second out key command
  local SHARED_LEDGER="$TMP_ROOT/claims/refused"
  first=$(page_home claim-first)
  second=$(page_home claim-second)
  claim_hold "$first" one || fail "the first home's hold failed: $(cat "$first/hold.out")"
  [ "$(cat "$SHARED_LEDGER.homes/testhome")" = "$(cd -P "$first" && pwd -P)" ] || fail "the first home did not claim its id"

  claim_hold "$second" two || fail "a refused publish failed the hold: $(cat "$second/hold.out")"
  grep -q 'two' "$second/data/backlog.md" || fail "a refused publish undid the hold"
  out=$(cat "$second/hold.out")
  assert_contains "$out" "$first" "the refusal does not name the owner: $out"
  assert_contains "$out" "QUARTERDECK_HOME" "the refusal does not offer a separate ledger: $out"
  assert_contains "$out" "home-id=" "the refusal does not offer another id: $out"
  for command in "publish two" sync listen "fyi note Title" "settle two 1"; do
    # shellcheck disable=SC2086 # Each entry is a command and its arguments.
    if out=$(printf 'Body.\n' | quarterdeck "$second" $command 2>&1); then
      fail "a home without the id ran $command"
    fi
    [ "$(grep -c 'belongs to another home' <<<"$out")" = 1 ] || fail "$command did not give exactly one refusal: $out"
  done
  [ ! -s "$second/page.log" ] || fail "a refused home reached the page: $(cat "$second/page.log")"
  assert_not_contains "$(run_procevent "$second" list)" "quarterdeck-testhome" "a refused home registered a listener"
  out=$(poll_once "$second" 2>/dev/null) || fail "a refused listener did not end cleanly"
  [ "$out" = '{"items":[],"off":true}' ] || fail "a refused listener does not retire: $out"

  claim_hold "$first" three || fail "the owner's next hold failed"
  quarterdeck "$first" sync || fail "the owner's sync failed after a refusal"
  for key in one three; do
    [ "$(item_status "$first" "fm:testhome:$key:1:$STAMP")" = open ] || fail "the owner's item $key is not on the page"
  done
  pass "a second home using a claimed id publishes nothing and listens to nothing, while the owner keeps working"
}

test_a_separate_ledger_or_id_is_allowed() {
  local first second mate
  first=$(page_home claim-ledger-a)
  second=$(page_home claim-ledger-b)
  claim_hold "$first" one || fail "the first home's hold failed"
  claim_hold "$second" two || fail "the second home's hold failed"
  [ "$(item_status "$second" "fm:testhome:two:1:$STAMP")" = open ] || fail "a home with its own ledger was refused"

  local SHARED_LEDGER="$TMP_ROOT/claims/mates"
  first=$(page_home claim-main 'port=1')
  claim_hold "$first" one || fail "the main home's hold failed"
  for mate in alpha beta; do
    second=$(page_home "claim-$mate" 'port=1')
    printf '%s\n' "$mate" > "$second/.fm-secondmate-home"
    claim_hold "$second" two || fail "$mate's hold failed"
    [ "$(item_status "$second" "fm:$mate:two:1:$STAMP")" = open ] || fail "second mate $mate was refused: $(cat "$second/hold.out")"
  done
  [ "$(item_status "$first" "fm:main:one:1:$STAMP")" = open ] || fail "the main home did not publish as main"
  pass "a separate ledger, and second mates with their own identities, are unaffected"
}

test_a_claim_is_taken_over_once_its_home_is_gone() {
  local first second
  local SHARED_LEDGER="$TMP_ROOT/claims/takeover"
  first=$(page_home claim-gone)
  second=$(page_home claim-heir)
  claim_hold "$first" one || fail "the first hold failed"
  ! quarterdeck "$second" sync 2>/dev/null || fail "the id was taken from a home that still exists"
  rm -rf -- "${first:?}"
  claim_hold "$second" two || fail "the heir's hold failed"
  [ "$(item_status "$second" "fm:testhome:two:1:$STAMP")" = open ] || fail "a deleted home still owns the id: $(cat "$second/hold.out")"
  pass "an id whose home was deleted can be claimed by another"
}

test_a_symlink_to_the_owner_is_the_same_home() {
  local home link out
  local SHARED_LEDGER="$TMP_ROOT/claims/symlink"
  home=$(page_home claim-real)
  link="$TMP_ROOT/claim-link"
  ln -s "$home" "$link"
  claim_hold "$home" one || fail "the hold failed"
  out=$(quarterdeck "$link" sync 2>&1) || fail "a symlink to the owner was refused: $out"
  # The ledger may be reached by another path as well.
  mkdir -p "$SHARED_LEDGER"
  ln -s "$TMP_ROOT/claims" "$TMP_ROOT/claims-link"
  out=$(page_home claim-other-path)
  ! SHARED_LEDGER="$TMP_ROOT/claims-link/symlink/" quarterdeck "$out" sync 2>/dev/null \
    || fail "another path to the same ledger hid the claim"
  pass "a home or ledger reached through a symlink is the same one"
}

test_only_one_of_many_simultaneous_claims_wins() {
  local i won=0 homes=() pids=()
  local ledger="$TMP_ROOT/claims/race"
  for i in 1 2 3 4 5 6; do
    mkdir -p "$TMP_ROOT/race-$i/state"
    homes+=("$TMP_ROOT/race-$i")
  done
  for i in "${homes[@]}"; do
    QUARTERDECK_HOME="$ledger" FM_HOME="$i" FM_STATE_OVERRIDE="$i/state" bash -c \
      '. "$1/bin/fm-wake-lib.sh"; . "$1/bin/fm-quarterdeck-lib.sh"; fm_quarterdeck_claim "$2" main' _ "$ROOT" "$i" 2>/dev/null &
    pids+=("$!")
  done
  for i in "${pids[@]}"; do ! wait "$i" || won=$((won + 1)); done
  [ "$won" = 1 ] || fail "$won homes claimed one id at once"
  pass "homes that claim an id together get exactly one owner"
}

test_a_separate_ledger_isolates_every_page_command() {
  local home out
  home=$(page_home separate)
  cat > "$home/fakebin/firstmate-quarterdeck" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$QUARTERDECK_HOME" >> "$home/ledgers.log"
SH
  rm -f "$home/fakebin/systemctl"
  cat > "$home/fakebin/systemctl" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$home/systemctl.log"
echo active
SH
  chmod +x "$home/fakebin/firstmate-quarterdeck" "$home/fakebin/systemctl"
  printf 'home-id=testhome\n' > "$home/config/quarterdeck"
  ( cd "$home" && printf 'Body.\n' | SHARED_LEDGER=relative-ledger quarterdeck "$home" fyi note Title ) \
    || fail "fyi on a separate ledger failed"
  [ "$(sort -u "$home/ledgers.log")" = "$home/relative-ledger" ] \
    || fail "the page command was not given the separate ledger: $(cat "$home/ledgers.log")"

  if out=$(QUARTERDECK_WEB_PORT=4380 quarterdeck "$home" serve 2>&1); then
    fail "a separate ledger used the shared page server: $out"
  fi
  assert_contains "$out" "port=" "the refusal does not say how to serve a separate ledger: $out"
  [ ! -e "$home/systemctl.log" ] || fail "a separate ledger touched the shared user services: $(cat "$home/systemctl.log")"
  pass "a separate ledger reaches the page command and never uses the shared server"
}

test_raised_at_is_passed_when_supported_and_omitted_when_unsupported_or_unknown
test_look_card_says_if_its_follow_up_work_goes_ahead
test_new_hold_requires_declaration_when_quarterdeck_flag_present
test_pause_uses_parked_hold_and_never_publishes
test_undeclared_older_captain_holds_stay_published_while_parked_never_do
test_items_stored_under_the_old_name_are_migrated
test_now_and_next_update_explicit_queue_order
test_isolation_blocks_real_ledger_and_detects_outside_writes
test_a_second_home_cannot_use_a_claimed_id
test_a_separate_ledger_or_id_is_allowed
test_a_claim_is_taken_over_once_its_home_is_gone
test_a_symlink_to_the_owner_is_the_same_home
test_only_one_of_many_simultaneous_claims_wins
test_a_separate_ledger_isolates_every_page_command
require_no_writes_outside_quarterdeck_home
