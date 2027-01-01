#!/usr/bin/env bash
# tests/fm-captain-hold-reconcile.test.sh - closing a captain-held task without an
# answer: reconciliation with evidence, out-of-band closes, and reopening.
set -u

# shellcheck source=tests/captain-hold-lifecycle-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/captain-hold-lifecycle-helpers.sh"

# The recorded-answer guard survives an out-of-band close: a bare tasks-axi done
# fails verify until answer records the captain's word, and an ordinary finished
# task can never be dressed up as an answered captain call.
test_out_of_band_close_is_recordable() {
  local home id show
  home=$(make_home out-of-band)
  id=sample-fullrun-review
  mkdir -p "$home/data/$id"
  tasks_in "$home" add "$id" "Investigate the sample full run" --kind scout --repo sample --start >/dev/null \
    || fail "could not create out-of-band origin"
  write_origin_meta "$home" "$id"
  printf 'done: report complete\n' > "$home/state/$id.status"
  printf '# Sample full run review\n\nOne captain choice remains.\n' > "$home/data/$id/report.md"
  run_captain "$home" hold sample-submission-call --title "Choose the sample submission" \
    --reason "captain submission choice pending" --repo sample --origin "$id" >/dev/null \
    || fail "could not register the captain-held task"
  run_captain "$home" complete "$id" sample-submission-call >/dev/null \
    || fail "completion failed before the out-of-band close"

  tasks_in "$home" "done" sample-submission-call >/dev/null \
    || fail "could not reproduce the direct out-of-band close"
  if run_captain "$home" verify "$id" > "$home/broken-verify.out" 2> "$home/broken-verify.err"; then
    fail "verification passed a captain call closed with no recorded answer"
  fi
  if run_teardown "$home" "$id" > "$home/broken-teardown.out" 2> "$home/broken-teardown.err"; then
    fail "teardown proceeded while a captain call had no recorded answer"
  fi
  assert_present "$home/state/$id.meta" "refused teardown removed investigation metadata"

  printf 'Declined: do not submit the sample full run upstream.\n' > "$home/submission.txt"
  run_captain "$home" answer sample-submission-call --decision-file "$home/submission.txt" --source "captain chat" >/dev/null \
    || fail "answer could not record the missing captain decision on the closed task"
  show=$(tasks_in "$home" show sample-submission-call --full)
  assert_contains "$show" "state: done" "recording the answer reopened the closed task"
  assert_contains "$show" "Resolution mode: repaired" "the retroactive record did not name its path"
  assert_contains "$show" "Declined: do not submit the sample full run upstream." \
    "the retroactive record lost the captain decision text"
  run_captain "$home" verify "$id" >/dev/null \
    || fail "the recorded answer did not satisfy the completion gate"
  run_captain "$home" answer sample-submission-call --decision-file "$home/submission.txt" --source "captain chat" >/dev/null \
    || fail "identical retroactive retry was not idempotent"
  printf 'A different answer entirely.\n' > "$home/drifted.txt"
  if run_captain "$home" answer sample-submission-call --decision-file "$home/drifted.txt" --source "captain chat" \
    > "$home/drifted.out" 2> "$home/drifted.err"; then
    fail "a drifted retry overwrote the recorded captain decision"
  fi
  run_teardown "$home" "$id" >/dev/null 2> "$home/teardown.err" \
    || fail "teardown still refused after the answer was recorded: $(cat "$home/teardown.err")"

  # An ordinary finished task was never the captain's item; recording an
  # invented answer on it must be refused.
  tasks_in "$home" add sample-ordinary-work "Ordinary finished work" --kind ship --repo sample >/dev/null
  tasks_in "$home" "done" sample-ordinary-work >/dev/null
  printf 'An answer the captain never gave.\n' > "$home/invented.txt"
  if run_captain "$home" answer sample-ordinary-work --decision-file "$home/invented.txt" --source "captain chat" \
    > "$home/never-held.out" 2> "$home/never-held.err"; then
    fail "an ordinary finished task was dressed up as an answered captain call"
  fi
  assert_grep "never held for the captain" "$home/never-held.err" \
    "the refusal must say the task carries no captain-hold provenance"
  pass "an out-of-band close is recordable with the captain's word and nothing else"
}

test_secondmate_reconcile_publishes_before_request_retirement() {
  local parent mate channel evidence out show rc request
  parent=$(make_home reconcile-parent-channel)
  mate=$(make_home reconcile-channel-mate)
  printf 'reconcile-channel-mate\n' > "$mate/.fm-secondmate-home"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$parent" \
    > "$mate/.fm-secondmate-parent"
  channel="$parent/state/reconcile-channel-mate.status"
  evidence="$mate/reconcile-evidence.txt"

  tasks_in "$mate" add reconcile-channel-call "Verify the mate call" --kind ship --repo sample >/dev/null \
    || fail "could not create the reconcile channel call"
  run_captain "$mate" hold reconcile-channel-call --reason "verify current release state" >/dev/null \
    || fail "could not hold the reconcile channel call"
  request_reconciles "$mate" reconcile-board reconcile-channel-call \
    || fail "could not request the channel reconciliation"
  printf 'The release has already landed.\n' > "$evidence"
  request="$mate/state/reconcile-requests/reconcile-channel-call.request"

  chmod 0500 "$mate/state/reconcile-requests"
  set +e
  out=$(run_captain "$mate" reconcile close reconcile-channel-call \
    --evidence-file "$evidence" 2>&1)
  rc=$?
  set -e
  chmod 0700 "$mate/state/reconcile-requests"
  [ "$rc" -ne 0 ] || fail "failed reconcile request retirement reported success"
  assert_contains "$out" "reconcile-channel-call" \
    "the reconcile retirement failure did not name its task: $out"
  show=$(tasks_in "$mate" show reconcile-channel-call --full)
  assert_contains "$show" "state: done" "request retirement failure reversed the reconciled close"
  assert_contains "$show" "Resolution mode: reconciled" \
    "request retirement failure lost the reconciled resolution mode"
  [ -f "$request" ] || fail "the request retired despite its forced retirement failure"
  [ "$(grep -c 'resolved \[key=captain-hold-reconcile-channel-call-1\]: captain hold reconcile-channel-call: reconciled' \
    <(sed -E 's/ \[at=[0-9]+\]( \[for=[a-z]+\])?( \[class=[a-z]+\])?//' "$channel"))" -eq 1 ] \
    || fail "the parent resolution was not published before retirement failed: $(cat "$channel")"

  run_captain "$mate" reconcile close reconcile-channel-call --evidence-file "$evidence" >/dev/null \
    || fail "the closed reconciliation could not finish publication and retirement"
  [ ! -e "$request" ] || fail "the retry did not retire the published reconcile request"
  [ "$(grep -c 'resolved \[key=captain-hold-reconcile-channel-call-1\]: captain hold reconcile-channel-call: reconciled' \
    <(sed -E 's/ \[at=[0-9]+\]( \[for=[a-z]+\])?( \[class=[a-z]+\])?//' "$channel"))" -eq 1 ] \
    || fail "the reconciliation retry duplicated or changed its parent resolution: $(cat "$channel")"
  tasks_in "$mate" add answer-channel-call "Answer the mate call" --kind ship --repo sample >/dev/null \
    || fail "could not create the normal-answer channel call"
  run_captain "$mate" hold answer-channel-call --reason "captain answer needed" >/dev/null \
    || fail "could not hold the normal-answer channel call"
  request_reconciles "$mate" reconcile-board answer-channel-call \
    || fail "could not create the normal-answer retry trigger"
  printf 'Proceed with the release.\n' > "$mate/answer.txt"
  request="$mate/state/reconcile-requests/answer-channel-call.request"
  chmod 0500 "$mate/state/reconcile-requests"
  set +e
  out=$(run_captain "$mate" answer answer-channel-call --decision-file "$mate/answer.txt" --source "captain chat" 2>&1)
  rc=$?
  set -e
  chmod 0700 "$mate/state/reconcile-requests"
  [ "$rc" -ne 0 ] || fail "failed normal-answer request retirement reported success"
  show=$(tasks_in "$mate" show answer-channel-call --full)
  assert_contains "$show" "state: done" "request retirement failure reversed the captain answer"
  [ -f "$request" ] || fail "the normal-answer retry trigger retired after its forced failure"
  [ "$(grep -c 'resolved \[key=captain-hold-answer-channel-call-1\]: captain hold answer-channel-call: answered' \
    <(sed -E 's/ \[at=[0-9]+\]( \[for=[a-z]+\])?( \[class=[a-z]+\])?//' "$channel"))" -eq 1 ] \
    || fail "the normal answer did not publish before retirement failed: $(cat "$channel")"
  run_captain "$mate" answer answer-channel-call --decision-file "$mate/answer.txt" --source "captain chat" >/dev/null \
    || fail "the normal-answer retry could not finish request retirement"
  [ ! -e "$request" ] || fail "the normal-answer retry left its request pending"
  [ "$(grep -c 'resolved \[key=captain-hold-answer-channel-call-1\]: captain hold answer-channel-call: answered' \
    <(sed -E 's/ \[at=[0-9]+\]( \[for=[a-z]+\])?( \[class=[a-z]+\])?//' "$channel"))" -eq 1 ] \
    || fail "the normal-answer retry duplicated its parent resolution: $(cat "$channel")"
  pass "secondmate resolutions publish before retiring durable retry triggers"
}

test_normal_answers_retire_pending_reconcile_requests() {
  local home list id
  home=$(make_home reconcile-normal-answer)
  for id in sample-direct-close sample-direct-release sample-keyed-close; do
    tasks_in "$home" add "$id" "Captain call $id" --repo sample >/dev/null
    run_captain "$home" hold "$id" --reason "waiting for the captain" >/dev/null
  done
  request_reconciles "$home" board-src sample-direct-close sample-direct-release sample-keyed-close \
    || fail "could not create reconcile requests before normal answers"

  printf 'Captain said close.\n' > "$home/close.txt"
  printf 'Captain said release.\n' > "$home/release.txt"
  run_captain "$home" answer sample-direct-close --decision-file "$home/close.txt" --source "captain chat" >/dev/null \
    || fail "a direct close answer failed"
  run_captain "$home" answer sample-direct-release --decision-file "$home/release.txt" --source "captain chat" --release >/dev/null \
    || fail "a direct release answer failed"
  printf 'sample-keyed-close\tyes\tYes\n' \
    | run_captain "$home" answers --source "board sequence 2" >/dev/null \
    || fail "a keyed normal answer failed"
  list=$(run_captain "$home" reconcile list)
  assert_contains "$list" "reconcile-requests: 0" \
    "normal answers left stranded reconcile requests: $list"

  run_captain "$home" answer sample-direct-close --decision-file "$home/close.txt" --source "captain chat" >/dev/null \
    || fail "a direct close replay failed"
  run_captain "$home" answer sample-direct-release --decision-file "$home/release.txt" --source "captain chat" --release >/dev/null \
    || fail "a direct release replay failed"
  printf 'sample-keyed-close\tyes\tYes\n' \
    | run_captain "$home" answers --source "board sequence 2" >/dev/null \
    || fail "a keyed answer replay failed"
  list=$(run_captain "$home" reconcile list)
  assert_contains "$list" "reconcile-requests: 0" \
    "an idempotent normal-answer replay restored a reconcile request: $list"
  pass "normal answers and their replays retire reconcile requests"
}

# The two verification outcomes, and the honesty of the record each writes.
test_reconcile_closes_with_evidence_or_keeps_the_call_open() {
  local home show list rc out
  home=$(make_home reconcile-outcomes)
  touch "$home/config/hold-answer-words"
  tasks_in "$home" add sample-moot-call "Captain call: ship 0.1.37?" --repo sample >/dev/null
  tasks_in "$home" add sample-active-call "Captain call: which admission order?" --repo sample >/dev/null
  tasks_in "$home" add sample-mode-call "Captain call: verify replay mode?" --repo sample >/dev/null
  run_captain "$home" hold sample-moot-call --reason "ship 0.1.37?" >/dev/null
  run_captain "$home" hold sample-active-call --reason "which admission order?" >/dev/null
  run_captain "$home" hold sample-mode-call --reason "verify replay mode?" >/dev/null
  printf '0.1.38 was published on 2026-09-05, so the 0.1.37 question is moot.\n' > "$home/evidence.txt"
  printf 'Still open: nothing has shipped and the choice is unchanged.\n' > "$home/note.txt"

  set +e
  out=$(run_captain "$home" reconcile close sample-moot-call --evidence-file "$home/evidence.txt" 2>&1)
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "reconcile closed a call without a pending board request"
  assert_contains "$out" "no pending board-created reconcile request" \
    "the ungated close refusal did not name the missing board request: $out"
  set +e
  out=$(run_captain "$home" reconcile note sample-active-call --note-file "$home/note.txt" 2>&1)
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "reconcile annotated a call without a pending board request"
  assert_contains "$out" "no pending board-created reconcile request" \
    "the ungated note refusal did not name the missing board request: $out"

  request_reconciles "$home" board-src sample-moot-call sample-active-call sample-mode-call \
    || fail "could not file the reconcile requests"

  set +e
  out=$(run_captain "$home" reconcile close sample-moot-call 2>&1)
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "a reconcile close was accepted with no evidence"
  assert_contains "$out" "evidence" "the refusal did not name the missing evidence: $out"

  cp "$home/state/reconcile-requests/sample-mode-call.request" "$home/mode-request.backup"
  run_captain "$home" answer sample-mode-call --decision-file "$home/evidence.txt" --source "captain chat" >/dev/null \
    || fail "could not record the normal answer for the mode fixture"
  cp "$home/mode-request.backup" "$home/state/reconcile-requests/sample-mode-call.request"
  set +e
  out=$(run_captain "$home" reconcile close sample-mode-call --evidence-file "$home/evidence.txt" 2>&1)
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "a normal captain answer replayed as a reconciliation"
  assert_contains "$out" "was not closed by reconciliation" \
    "the reconcile replay refusal did not identify the incompatible resolution mode: $out"
  run_captain "$home" answer sample-mode-call --decision-file "$home/evidence.txt" --source "captain chat" >/dev/null \
    || fail "the normal answer replay did not retire its restored pending request"

  run_captain "$home" reconcile close sample-moot-call --evidence-file "$home/evidence.txt" >/dev/null \
    || fail "could not close the moot call with evidence"
  show=$(tasks_in "$home" show sample-moot-call --full)
  assert_contains "$show" "state: done" "the moot call did not close"
  assert_contains "$show" "Resolution mode: reconciled" "the moot call did not record how it closed"
  assert_contains "$show" "Reconciliation evidence:" "the moot call did not record the evidence"
  assert_contains "$show" "0.1.38 was published" "the recorded evidence was lost"
  case "$show" in
    *"Captain decision:"*) fail "a reconciled close was recorded as the captain's own words" ;;
    *"Selected answer:"*) fail "a reconciled close presented its evidence as the captain's selected answer" ;;
  esac
  set +e
  out=$(run_captain "$home" answer sample-moot-call --decision-file "$home/evidence.txt" --source "captain chat" 2>&1)
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "a reconciled resolution replayed as a captain answer"
  assert_contains "$out" "not a captain-answer replay" \
    "the answer replay refusal did not identify the incompatible resolution mode: $out"

  run_captain "$home" reconcile note sample-active-call --note-file "$home/note.txt" >/dev/null \
    || fail "could not annotate the still-active call"
  show=$(tasks_in "$home" show sample-active-call --full)
  assert_contains "$show" "state: queued" "annotating a still-active call closed it"
  assert_contains "$show" "held: yes" "annotating a still-active call released it"
  assert_contains "$show" "Captain hold reconciled:" "the re-check left no dated note"
  assert_contains "$show" "Still open: nothing has shipped" "the note body was lost"
  case "$show" in
    *"Resolution recorded by"*) fail "annotating a still-active call wrote a resolution record" ;;
  esac
  set +e
  out=$(run_captain "$home" reconcile note sample-active-call --note-file "$home/note.txt" 2>&1)
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "a retired reconcile request appended a duplicate note"
  assert_contains "$out" "no pending board-created reconcile request" \
    "the duplicate-note refusal did not name the retired request: $out"

  printf 'sample-active-call\n' \
    | FM_CAPTAIN_HOLD_NOW=2026-09-07T06:00:00Z run_captain "$home" reconcile-requests \
        --source-id board-src --source "captured board result sequence 2" >/dev/null \
    || fail "could not create the second reconcile request"
  FM_CAPTAIN_HOLD_NOW=2026-09-07T06:01:00Z run_captain "$home" reconcile note sample-active-call \
    --note-file "$home/note.txt" >/dev/null \
    || fail "the second request with the same finding was not recorded"
  show=$(tasks_in "$home" show sample-active-call --full)
  [ "$(printf '%s\n' "$show" | grep -o 'Captain hold reconciled:' | wc -l | tr -d ' ')" -eq 2 ] \
    || fail "a later reconcile request with the same note did not append its own record"
  assert_contains "$show" "Captain hold reconciled: 2026-09-07T06:01:00Z" \
    "the second reconcile request lost its own dated note"

  list=$(run_captain "$home" reconcile list)
  assert_contains "$list" "reconcile-requests: 0" "the verified requests were not retired: $list"
  pass "reconcile closes a moot call with evidence and keeps an active one open with a note"
}

test_reconcile_outcomes_retry_partial_failures_once() {
  local home out show list rc
  home=$(make_home reconcile-partial-retry)
  tasks_in "$home" add sample-reconcile-close-retry "Close retry" --repo sample >/dev/null
  tasks_in "$home" add sample-reconcile-note-retry "Note retry" --repo sample >/dev/null
  tasks_in "$home" add sample-reconcile-retire-retry "Retire retry" --repo sample >/dev/null
  tasks_in "$home" add sample-reconcile-close-retire "Close retire" --repo sample >/dev/null
  tasks_in "$home" add sample-answer-retire "Answer retire" --repo sample >/dev/null
  run_captain "$home" hold sample-reconcile-close-retry --reason "verify close" >/dev/null
  run_captain "$home" hold sample-reconcile-note-retry --reason "verify note" >/dev/null
  run_captain "$home" hold sample-reconcile-retire-retry --reason "verify retire" >/dev/null
  run_captain "$home" hold sample-reconcile-close-retire --reason "verify close retirement" >/dev/null
  run_captain "$home" hold sample-answer-retire --reason "verify answer retirement" >/dev/null
  request_reconciles "$home" board-src sample-reconcile-close-retry sample-reconcile-note-retry \
    sample-reconcile-retire-retry sample-reconcile-close-retire sample-answer-retire \
    || fail "could not create partial-retry requests"
  printf 'Verified moot.\n' > "$home/retry-evidence.txt"
  printf 'Verified active.\n' > "$home/retry-note.txt"
  printf 'Verified retirement retry.\n' > "$home/retry-retire-note.txt"
  printf 'Verified close retirement.\n' > "$home/close-retire-evidence.txt"
  printf 'Captain answered despite retirement failure.\n' > "$home/answer-retire.txt"
  cat > "$home/fakebin/tasks-axi" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = done ] && [ "${2:-}" = sample-reconcile-close-retry ] \
  && [ ! -e "$FM_HOME/reconcile-close-failed" ]; then
  : > "$FM_HOME/reconcile-close-failed"
  exit 92
fi
if [ "${1:-}" = update ] && [ "${2:-}" = sample-reconcile-note-retry ]; then
  "$REAL_TASKS_AXI" "$@" || exit $?
  : > "$FM_HOME/reconcile-note-updated"
  exit 0
fi
if [ "${1:-}" = show ] && [ "${2:-}" = sample-reconcile-note-retry ] \
  && [ -e "$FM_HOME/reconcile-note-updated" ] && [ ! -e "$FM_HOME/reconcile-note-show-failed" ]; then
  : > "$FM_HOME/reconcile-note-show-failed"
  exit 93
fi
exec "$REAL_TASKS_AXI" "$@"
SH
  chmod +x "$home/fakebin/tasks-axi"

  set +e
  out=$(run_captain "$home" reconcile close sample-reconcile-close-retry \
    --evidence-file "$home/retry-evidence.txt" 2>&1)
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "the forced reconcile close failure reported success"
  run_captain "$home" reconcile close sample-reconcile-close-retry \
    --evidence-file "$home/retry-evidence.txt" >/dev/null \
    || fail "reconcile close did not recover from its partial failure"
  show=$(tasks_in "$home" show sample-reconcile-close-retry --full)
  [ "$(printf '%s\n' "$show" | grep -c 'Resolution mode: reconciled')" -eq 1 ] \
    || fail "reconcile close duplicated its resolution record on retry"

  set +e
  out=$(run_captain "$home" reconcile note sample-reconcile-note-retry \
    --note-file "$home/retry-note.txt" 2>&1)
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "the forced post-note probe failure reported success"
  set +e
  out=$(run_captain "$home" reconcile note sample-reconcile-note-retry \
    --note-file "$home/retry-note.txt" 2>&1)
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "a note retry succeeded after the request was retired"
  show=$(tasks_in "$home" show sample-reconcile-note-retry --full)
  [ "$(printf '%s\n' "$show" | grep -c 'Captain hold reconciled:')" -eq 1 ] \
    || fail "reconcile note duplicated its durable annotation"

  chmod 0500 "$home/state/reconcile-requests"
  set +e
  out=$(run_captain "$home" reconcile close sample-reconcile-close-retire \
    --evidence-file "$home/close-retire-evidence.txt" 2>&1)
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "a failed close request retirement reported success"
  assert_contains "$out" "sample-reconcile-close-retire" \
    "the close retirement failure did not name its task: $out"
  list=$(run_captain "$home" reconcile list)
  assert_contains "$list" "sample-reconcile-close-retire" \
    "the failed close retirement hid its pending request"
  chmod 0700 "$home/state/reconcile-requests"
  run_captain "$home" reconcile close sample-reconcile-close-retire \
    --evidence-file "$home/close-retire-evidence.txt" >/dev/null \
    || fail "the closed reconciliation could not finish request retirement"

  chmod 0500 "$home/state/reconcile-requests"
  set +e
  out=$(run_captain "$home" answer sample-answer-retire \
    --decision-file "$home/answer-retire.txt" --source "captain chat" 2>&1)
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "a failed answer-boundary retirement reported success"
  show=$(tasks_in "$home" show sample-answer-retire --full)
  assert_contains "$show" "state: done" "retirement failure reversed the durable captain answer"
  assert_contains "$show" "Captain answered despite retirement failure" \
    "retirement failure lost the durable captain answer"
  chmod 0700 "$home/state/reconcile-requests"
  run_captain "$home" answer sample-answer-retire --decision-file "$home/answer-retire.txt" --source "captain chat" >/dev/null \
    || fail "the answer replay could not finish request retirement"

  chmod 0500 "$home/state/reconcile-requests"
  set +e
  out=$(run_captain "$home" reconcile note sample-reconcile-retire-retry \
    --note-file "$home/retry-retire-note.txt" 2>&1)
  rc=$?
  set -e
  chmod 0700 "$home/state/reconcile-requests"
  [ "$rc" -ne 0 ] || fail "a failed request retirement reported note success"
  assert_not_contains "$out" "still-open:" "failed retirement reported a successful outcome"
  run_captain "$home" reconcile note sample-reconcile-retire-retry \
    --note-file "$home/retry-retire-note.txt" >/dev/null \
    || fail "the applied note could not finish request retirement on retry"
  show=$(tasks_in "$home" show sample-reconcile-retire-retry --full)
  [ "$(printf '%s\n' "$show" | grep -c 'Captain hold reconciled:')" -eq 1 ] \
    || fail "failed request retirement duplicated the reconcile note"
  list=$(run_captain "$home" reconcile list)
  assert_contains "$list" "reconcile-requests: 0" "partial retries left a reconcile request pending"
  pass "reconcile outcomes apply durable mutations once across partial failures"
}

test_supervisor_initiated_reconcile_close_and_answer_source() {
  local home ev ans out rc show
  home=$(make_home supervisor-reconcile)
  tasks_in "$home" add sup-moot "Captain call: moot by evidence" --repo sample >/dev/null
  tasks_in "$home" add chat-ans "Captain call: answered in chat" --repo sample >/dev/null
  run_captain "$home" hold sup-moot --reason "need decision on X?" >/dev/null
  run_captain "$home" hold chat-ans --reason "pick A or B?" >/dev/null
  ev="$home/sup-evidence.txt"
  printf 'Upstream PR #99 already landed the change, making this choice moot.\n' > "$ev"
  ans="$home/chat-answer.txt"
  printf 'Go with option A.\n' > "$ans"

  # Bare reconcile close without a pending request still refuses and points to --by.
  set +e
  out=$(run_captain "$home" reconcile close sup-moot --evidence-file "$ev" 2>&1)
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "bare reconcile close succeeded without a pending request"
  assert_contains "$out" "--by <supervisor>" "refusal did not mention --by <supervisor>: $out"

  # --by captain is refused (case-insensitive) so a reconcile can never claim captain authority.
  for actor in captain Captain CAPTAIN; do
    set +e
    out=$(run_captain "$home" reconcile close sup-moot --evidence-file "$ev" --by "$actor" 2>&1)
    rc=$?
    set -e
    [ "$rc" -ne 0 ] || fail "reconcile close accepted --by $actor"
    assert_contains "$out" "never the captain" "refusal for --by $actor did not explain the boundary: $out"
  done

  # Supervisor-initiated reconcile close works without a prior board request and
  # records under the supervisor's name, never as the captain's words.
  out=$(run_captain "$home" reconcile close sup-moot --evidence-file "$ev" --by firstmate) \
    || fail "supervisor-initiated reconcile close failed: $out"
  assert_contains "$out" "reconciled: sup-moot" "unexpected reconcile output: $out"
  show=$(tasks_in "$home" show sup-moot --full)
  assert_contains "$show" "state: done" "supervisor-initiated reconcile did not close the task"
  assert_contains "$show" "Resolution mode: reconciled" "missing reconciled resolution mode"
  assert_contains "$show" "Reconciled by: firstmate" "missing supervisor actor record: $show"
  assert_contains "$show" "Reconciliation evidence:" "missing reconciliation evidence label"
  assert_contains "$show" "Upstream PR #99 already landed" "missing evidence body"
  case "$show" in
    *"Captain decision:"*) fail "supervisor reconcile wrote a Captain decision block" ;;
    *"Selected answer:"*) fail "supervisor reconcile wrote a Selected answer line" ;;
  esac

  # Exact replay is idempotent; changed evidence and answer-replay refuse.
  run_captain "$home" reconcile close sup-moot --evidence-file "$ev" --by firstmate >/dev/null \
    || fail "supervisor-initiated reconcile replay failed"
  printf 'Different evidence.\n' > "$home/other-ev.txt"
  ! run_captain "$home" reconcile close sup-moot --evidence-file "$home/other-ev.txt" --by firstmate >/dev/null 2>&1 \
    || fail "changed evidence replayed on closed reconciled task"
  ! run_captain "$home" answer sup-moot --decision-file "$ev" --source "captain chat" >/dev/null 2>&1 \
    || fail "answer replayed on supervisor-reconciled task"

  # Direct answer with --source records Answer source:.
  run_captain "$home" answer chat-ans --decision-file "$ans" --source "captain chat" >/dev/null \
    || fail "answer --source failed"
  show=$(tasks_in "$home" show chat-ans --full)
  assert_contains "$show" "Answer source: captain chat" "answer --source did not record Answer source: $show"
  assert_contains "$show" "Captain decision:" "answer --source lost Captain decision label"
  pass "supervisor-initiated reconcile close records evidence under supervisor name and answer --source records provenance"
}

test_reconcile_close_requires_non_blank_evidence_and_reopen_restores_call() {
  local home blank_ev ev words out show rc
  home=$(make_home reconcile-decision-reopen)
  blank_ev="$home/blank-ev.txt"
  ev="$home/ev.txt"
  words="$home/overrule.txt"
  printf '   \n\t\n' > "$blank_ev"
  printf 'Kept option A because benchmarks already passed.\n' > "$ev"
  printf 'Please use option B instead.\nKeep the flag behind a config toggle.\n' > "$words"

  run_captain "$home" hold sup-close-q --title "Supervisor close" --reason "Pick A or B?" \
    --needs decision --option "A => fast" --option "B => safe" --recommend "A" >/dev/null \
    || fail "hold sup-close-q failed"

  # Missing or whitespace-only evidence refuses with plain sentence guidance.
  set +e
  out=$(run_captain "$home" reconcile close sup-close-q --by firstmate 2>&1)
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "reconcile close succeeded without --evidence-file"
  assert_contains "$out" "write what was decided as one short sentence the captain can read" \
    "missing evidence refusal did not state the plain rule: $out"

  set +e
  out=$(run_captain "$home" reconcile close sup-close-q --evidence-file "$blank_ev" --by firstmate 2>&1)
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "reconcile close succeeded with whitespace-only evidence"
  assert_contains "$out" "write what was decided as one short sentence the captain can read" \
    "blank evidence refusal did not state the plain rule: $out"

  # Valid close, then reopen restores captain hold with exact words and replays idempotently.
  run_captain "$home" reconcile close sup-close-q --evidence-file "$ev" --by firstmate >/dev/null \
    || fail "reconcile close failed"
  out=$(run_captain "$home" reopen sup-close-q --words-file "$words" --source "Quarterdeck overrule") \
    || fail "reopen failed: $out"
  assert_contains "$out" "reopened: sup-close-q" "unexpected reopen output: $out"
  show=$(tasks_in "$home" show sup-close-q --full)
  assert_contains "$show" "state: queued" "reopen did not reopen closed task: $show"
  assert_contains "$show" "hold_kind: captain" "reopen did not restore captain hold: $show"
  assert_contains "$show" "Please use option B instead." "reopen lost first line of captain words: $show"
  assert_contains "$show" "Keep the flag behind a config toggle." "reopen lost second line of captain words: $show"
  assert_contains "$show" 'Captain hold options: [\"A\",\"B\"]' "reopen lost options: $show"
  assert_contains "$show" "Recommendation: A" "reopen lost recommendation: $show"

  # Idempotent replay does not duplicate the overrule note.
  run_captain "$home" reopen sup-close-q --words-file "$words" --source "Quarterdeck overrule" >/dev/null \
    || fail "reopen replay failed"
  show=$(tasks_in "$home" show sup-close-q --full)
  assert_equals "1" "$(printf '%s\n' "$show" | grep -c 'Captain overruled supervisor close')" \
    "reopen replay duplicated the overrule note: $show"

  run_captain "$home" hold sup-again-q --title "Asked again" --reason "Pick A or B?" \
    --needs decision --option "A => fast" --option "B => safe" --recommend "A" >/dev/null \
    || fail "hold sup-again-q failed"
  run_captain "$home" answer sup-again-q --decision-file "$ev" --source "captain chat" --release >/dev/null \
    || fail "release sup-again-q failed"
  run_captain "$home" hold sup-again-q --reason "Run the migration." --needs action --no-follow-ups --new-question >/dev/null \
    || fail "re-hold sup-again-q failed"
  run_captain "$home" reconcile close sup-again-q --evidence-file "$words" --by firstmate >/dev/null \
    || fail "reconcile close sup-again-q failed"
  run_captain "$home" reopen sup-again-q --words-file "$words" --overrule-id click-1 >/dev/null \
    || fail "reopen sup-again-q failed"
  show=$(tasks_in "$home" show sup-again-q --full)
  assert_not_contains "${show%%Captain overruled*}" "Captain hold options" \
    "reopen restored an older question's options: $show"
  assert_not_contains "${show%%Captain overruled*}" "Recommendation:" \
    "reopen restored an older question's recommendation: $show"

  run_captain "$home" reopen sup-again-q --words-file "$words" --overrule-id click-2 >/dev/null \
    || fail "second overrule failed"
  show=$(tasks_in "$home" show sup-again-q --full)
  assert_equals "2" "$(printf '%s\n' "$show" | grep -o 'Captain overruled supervisor close' | wc -l | tr -d ' ')" \
    "a later overrule with the same words was dropped as a replay: $show"
  tasks_in "$home" unhold sup-again-q >/dev/null || fail "unhold sup-again-q failed"
  run_captain "$home" reopen sup-again-q --words-file "$words" --overrule-id click-2 >/dev/null \
    || fail "retry of an interrupted reopen failed"
  show=$(tasks_in "$home" show sup-again-q --full)
  assert_contains "$show" "hold_kind: captain" "an interrupted reopen was not finished: $show"
  assert_equals "2" "$(printf '%s\n' "$show" | grep -o 'Captain overruled supervisor close' | wc -l | tr -d ' ')" \
    "finishing an interrupted reopen added a second note: $show"
  run_captain "$home" answer sup-again-q --decision-file "$ev" --source "captain chat" >/dev/null \
    || fail "answer sup-again-q failed"
  run_captain "$home" reopen sup-again-q --words-file "$words" --overrule-id click-2 >/dev/null \
    || fail "replay after the answer failed"
  assert_contains "$(tasks_in "$home" show sup-again-q --full)" "state: done" \
    "a replayed overrule reopened an answered call"

  pass "reconcile close enforces non-blank decision text and reopen restores closed captain calls idempotently"
}

# --release takes back a question and leaves its job where it was.
test_reconcile_release_keeps_the_job() {
  local home ev out show before
  home=$(make_home reconcile-release)
  ev="$home/evidence.txt"
  printf 'The route no longer matters: both ends moved to one server.\n' > "$ev"
  tasks_in "$home" add moving-job "Move the server" --kind ship --repo sample --start >/dev/null || fail "add failed"
  before=$(tasks_in "$home" show moving-job --full | sed -n 's/^ *state: //p')
  run_captain "$home" hold moving-job --reason "North or south?" >/dev/null || fail "hold failed"

  ! run_captain "$home" reconcile close moving-job --release --by firstmate >/dev/null 2>&1 \
    || fail "a question was taken back without evidence"
  printf 'mode=away\n' > "$home/state/.afk"
  ! out=$(run_captain "$home" reconcile close moving-job --evidence-file "$ev" --by firstmate --release 2>&1) \
    || fail "a hold was released while the captain is away"
  assert_contains "$out" "attended session" "the away refusal does not say why: $out"
  rm -f -- "$home/state/.afk"
  show=$(tasks_in "$home" show moving-job --full)
  assert_contains "$show" "hold_kind: captain" "a refusal touched the hold: $show"
  assert_not_contains "$show" "Resolution recorded by" "a refusal wrote a record: $show"

  out=$(run_captain "$home" reconcile close moving-job --evidence-file "$ev" --by firstmate --release) || fail "the release failed: $out"
  show=$(tasks_in "$home" show moving-job --full)
  assert_equals "$before" "$(sed -n 's/^ *state: //p' <<<"$show")" "taking back the question moved the job"
  assert_contains "$show" "held: no" "the job is still held: $show"
  assert_contains "$show" "Reconciled by: firstmate" "the record does not name the team: $show"
  assert_contains "$show" "both ends moved to one server" "the evidence is not in the record: $show"
  assert_not_contains "$show" "Captain decision:" "the record reads as the captain's words: $show"
  ! run_captain "$home" answered-with moving-job --any >/dev/null 2>&1 || fail "a taken-back question counts as answered"

  run_captain "$home" reconcile close moving-job --evidence-file "$ev" --by firstmate --release >/dev/null || fail "a repeat failed"
  assert_equals 1 "$(tasks_in "$home" show moving-job --full | grep -o 'Reconciled by: firstmate' | wc -l | tr -d ' ')" \
    "a repeat wrote a second record"
  printf 'Something else.\n' > "$home/other.txt"
  ! run_captain "$home" reconcile close moving-job --evidence-file "$home/other.txt" --by firstmate --release >/dev/null 2>&1 \
    || fail "a job with no open question took another reconcile"

  # Cut off between the record and the unhold: the repeat finishes it.
  tasks_in "$home" hold moving-job --reason "North or south?" --kind captain >/dev/null || fail "hold again failed"
  run_captain "$home" reconcile close moving-job --evidence-file "$ev" --by firstmate --release >/dev/null || fail "the retry failed"
  show=$(tasks_in "$home" show moving-job --full)
  assert_contains "$show" "held: no" "the retry left the hold: $show"
  assert_equals 1 "$(grep -o 'Reconciled by: firstmate' <<<"$show" | wc -l | tr -d ' ')" "the retry wrote a second record"

  run_captain "$home" hold only-a-question --title "Pick a name" --reason "Which name?" --repo sample >/dev/null || fail "hold failed"
  ! out=$(run_captain "$home" reconcile close only-a-question --evidence-file "$ev" --by firstmate --release 2>&1) \
    || fail "a row that is only a question was left open"
  assert_contains "$out" "without --release" "the refusal names no next step: $out"
  run_captain "$home" reconcile close only-a-question --evidence-file "$ev" --by firstmate >/dev/null || fail "the plain close failed"
  assert_contains "$(tasks_in "$home" show only-a-question --full)" "state: done" "the plain close left the row open"
  ! run_captain "$home" reconcile close only-a-question --evidence-file "$ev" --by firstmate --release >/dev/null 2>&1 \
    || fail "--release accepted a closed task"
  pass "reconcile close --release takes back a question and leaves the job in its place"
}

test_out_of_band_close_is_recordable
test_secondmate_reconcile_publishes_before_request_retirement
test_normal_answers_retire_pending_reconcile_requests
test_reconcile_closes_with_evidence_or_keeps_the_call_open
test_supervisor_initiated_reconcile_close_and_answer_source
test_reconcile_outcomes_retry_partial_failures_once
test_reconcile_close_requires_non_blank_evidence_and_reopen_restores_call
test_reconcile_release_keeps_the_job
