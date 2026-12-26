#!/usr/bin/env bash
# tests/fm-captain-hold-answers.test.sh - answers to captain-held tasks: recorded
# words, options, releases, and deferrals.
set -u

# shellcheck source=tests/captain-hold-lifecycle-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/captain-hold-lifecycle-helpers.sh"

# The recorded-answer rule: answering closes with the captain's exact words, an
# exact retry is idempotent, a drifted retry is rejected, dependent work routed
# behind the answered task is released by the close, and the completion gate is
# satisfied only by a recorded answer.
test_answer_records_and_closes() {
  local home id json show shape
  home=$(make_home answer-close)
  touch "$home/config/hold-answer-words"
  id=sample-guard-review
  mkdir -p "$home/data/$id"
  tasks_in "$home" add "$id" "Guard the answer path" --kind scout --repo sample --start >/dev/null \
    || fail "could not create the answer-guard origin"
  write_origin_meta "$home" "$id"
  printf 'done: report complete\n' > "$home/state/$id.status"
  printf '# Guard review\n\nOne captain choice remains.\n' > "$home/data/$id/report.md"
  run_captain "$home" hold sample-guard-call \
    --title "Choose the guard option" --reason "captain guard choice pending" --repo sample >/dev/null \
    || fail "could not register the captain-held task"
  run_captain "$home" complete "$id" sample-guard-call >/dev/null \
    || fail "completion failed for the held inventory"
  tasks_in "$home" add sample-guard-work "Apply the guard option" \
    --kind ship --repo sample --blocked-by sample-guard-call >/dev/null \
    || fail "could not route work behind the captain-held task"

  printf '' > "$home/empty.txt"
  if run_captain "$home" answer sample-guard-call --decision-file "$home/empty.txt" --source "captain chat" \
    > "$home/empty-answer.out" 2> "$home/empty-answer.err"; then
    fail "answer accepted an empty captain decision"
  fi
  for shape in A b 7 '(c)' 'D.' 'e)' 'A ' ' b'; do
    printf '%s\n' "$shape" > "$home/option-only.txt"
    if run_captain "$home" answer sample-guard-call --decision-file "$home/option-only.txt" --source "captain chat" \
      > "$home/option-answer.out" 2> "$home/option-answer.err"; then
      fail "answer accepted option $shape without its displayed meaning"
    fi
    assert_grep "include the displayed option words" "$home/option-answer.err" \
      "the refusal of option $shape did not ask for the displayed option words"
  done
  if run_captain "$home" answer sample-guard-call > "$home/bare-answer.out" 2> "$home/bare-answer.err"; then
    fail "answer accepted a close with no captain decision file at all"
  fi
  printf 'An answer the captain never gave.\n' > "$home/invented.txt"
  if run_captain "$home" answer sample-absent-call --decision-file "$home/invented.txt" --source "captain chat" \
    > "$home/absent-answer.out" 2> "$home/absent-answer.err"; then
    fail "answer invented a resolution for a task that does not exist"
  fi
  if run_captain "$home" answer sample-guard-work --decision-file "$home/invented.txt" --source "captain chat" \
    > "$home/unheld-answer.out" 2> "$home/unheld-answer.err"; then
    fail "answer closed a task that is not held for the captain"
  fi
  show=$(tasks_in "$home" show sample-guard-call --full)
  assert_contains "$show" "state: queued" "a refused answer closed the captain-held task"
  assert_contains "$show" "held: yes" "a refused answer released the captain-held task"

  printf 'Captain chose the guard option.\n' > "$home/guard-decision.txt"
  run_captain "$home" answer sample-guard-call --decision-file "$home/guard-decision.txt" --source "captain chat" >/dev/null \
    || fail "answer could not close the captain-held task"
  show=$(tasks_in "$home" show sample-guard-call --full)
  assert_contains "$show" "state: done" "an answered captain-held task did not close"
  assert_contains "$show" "Resolution recorded by fm-captain-hold" "the answered task lost the decision record"
  assert_contains "$show" "Resolution mode: answered" "the answered task did not record its close path"
  assert_contains "$show" "Captain chose the guard option." \
    "the answered task did not record the captain decision text"
  assert_contains "$show" "Selected answer: Captain chose the guard option." \
    "the answered task did not expose its deterministic selected-answer field"
  run_captain "$home" answer sample-guard-call --decision-file "$home/guard-decision.txt" --source "captain chat" >/dev/null \
    || fail "identical answer retry was not idempotent"
  printf 'Captain chose something else entirely.\n' > "$home/drifted.txt"
  if run_captain "$home" answer sample-guard-call --decision-file "$home/drifted.txt" --source "captain chat" \
    > "$home/drifted-answer.out" 2> "$home/drifted-answer.err"; then
    fail "answer retry accepted a different captain decision"
  fi
  # The answered call releases the work routed behind it: a Done blocker reads
  # as resolved everywhere.
  show=$(tasks_in "$home" show sample-guard-work --full)
  assert_contains "$show" "blocked: no" "the recorded answer did not release dependent work"
  run_captain "$home" verify "$id" >/dev/null \
    || fail "an answered captain call did not satisfy the completion gate"
  json=$(run_bearings "$home") || fail "Bearings failed after the answer"
  printf '%s' "$json" | jq -e '
    (.decisions_open | any(.id == "sample-guard-call") | not)
      and (.gates | any(.id == "sample-guard-call") | not)
      and (.landed | any(.id == "sample-guard-call") | not)
  ' >/dev/null || fail "an answered captain call still renders somewhere it should not: $json"
  pass "answer records the captain's words, closes idempotently, and releases routed work"
}

test_answer_words_are_opt_in() {
  local home settings path out show answer label
  for settings in unconfigured existing-settings; do
    home=$(make_home "answer-default-$settings")
    if [ "$settings" = existing-settings ]; then
      touch "$home/config/hold-pr-settle" "$home/config/park-on-review" "$home/config/auto-land"
    fi
    for path in direct bare labelled blank free-text release; do
      run_captain "$home" hold "sample-$path" --title "Choose the start state" \
        --reason "A: Off until checks pass. B: On now." --repo sample >/dev/null \
        || fail "could not register $settings $path call"
      answer=A label=''
      case "$path" in
        direct|release)
          printf 'A\n' > "$home/decision.txt"
          if [ "$path" = release ]; then
            out=$(run_captain "$home" answer "sample-$path" --decision-file "$home/decision.txt" --source "captain chat" --release) \
              || fail "$settings release refused a bare option"
          else
            out=$(run_captain "$home" answer "sample-$path" --decision-file "$home/decision.txt" --source "captain chat") \
              || fail "$settings answer refused a bare option"
          fi
          ;;
        *)
          case "$path" in
            labelled) label='Off until checks pass.' ;;
            blank) label=' ' ;;
            free-text) answer='Keep it off for now' ;;
          esac
          out=$(printf 'sample-%s\t%s\t%s\n' "$path" "$answer" "$label" \
            | run_captain "$home" answers --source "default fixture") \
            || fail "$settings answers refused $path input"
          assert_contains "$out" "closed: sample-$path" "$settings $path did not close"
          ;;
      esac
      show=$(tasks_in "$home" show "sample-$path" --full)
      if [ "$path" = release ]; then
        assert_contains "$show" "state: queued" "default release completed the work"
        assert_contains "$show" "Resolution mode: released" "default release lost its mode"
      else
        assert_contains "$show" "state: done" "$settings $path left the call open"
        assert_contains "$show" "Resolution mode: answered" "$settings $path lost its mode"
      fi
      case "$show" in
        *"Selected answer:"*) fail "$settings $path added an opt-in resolution field" ;;
      esac
      case "$path" in
        bare|labelled|blank|free-text)
          assert_contains "$show" "Answer: $answer" "$settings $path lost the raw answer"
          if [ -n "$label" ]; then
            assert_contains "$show" "Answer as shown to the captain: $label" \
              "$settings $path changed the existing label record"
          fi
          ;;
      esac
    done
  done
  pass "answer intake and resolution records stay unchanged without the dedicated opt-in"
}

# The opt-in must preserve the displayed words without inferring missing labels.
test_option_answers_keep_their_displayed_words() {
  local home show out rc shape n=0
  home=$(make_home option-words)
  touch "$home/config/hold-answer-words"
  for shape in A b 7 '(c)' 'D.' 'e)' 'A ' ' b'; do
    n=$((n + 1))
    run_captain "$home" hold "sample-option-$n" --title "Choose the start state" \
      --reason "Should the feature start enabled? A: Off until checks pass. B: On now." \
      --repo sample >/dev/null || fail "could not register option call $n"
    rc=0
    out=$(printf 'sample-option-%s\t%s\t\n' "$n" "$shape" \
      | run_captain "$home" answers --source "option fixture") || rc=$?
    [ "$rc" -ne 0 ] || fail "answers reported success for option $shape without its displayed meaning"
    assert_contains "$out" "skipped: sample-option-$n (option $shape requires its displayed meaning)" \
      "answers did not name the missing meaning for option $shape"
    show=$(tasks_in "$home" show "sample-option-$n" --full)
    assert_contains "$show" "held: yes" "option $shape without its meaning released the call"
    assert_contains "$show" "state: queued" "option $shape without its meaning closed the call"
  done

  rc=0
  out=$(printf 'sample-option-1\tA\t \n' \
    | run_captain "$home" answers --source "option fixture") || rc=$?
  [ "$rc" -ne 0 ] || fail "answers reported success for option A with a blank label"
  assert_contains "$out" "skipped: sample-option-1 (option A requires its displayed meaning)" \
    "answers did not name the missing meaning for option A with a blank label"
  show=$(tasks_in "$home" show sample-option-1 --full)
  assert_contains "$show" "held: yes" "option A with a blank label released the call"

  out=$(printf 'sample-option-1\tA\tOff until checks pass.\n' \
    | run_captain "$home" answers --source "option fixture") \
    || fail "answers refused an option with its displayed meaning"
  assert_contains "$out" "closed: sample-option-1" "the labelled option did not close its call"
  show=$(tasks_in "$home" show sample-option-1 --full)
  assert_contains "$show" "state: done" "the labelled option left its call open"
  assert_contains "$show" "Answer: A" "the labelled option lost the raw selection"
  assert_contains "$show" "Answer as shown to the captain: Off until checks pass." \
    "the labelled option lost its displayed meaning"
  assert_contains "$show" "Selected answer: Off until checks pass." \
    "the labelled option did not expose its selected-answer field"

  out=$(printf 'sample-option-2\tKeep it off for now\t\n' \
    | run_captain "$home" answers --source "option fixture") \
    || fail "answers refused a free-text answer without a label"
  assert_contains "$out" "closed: sample-option-2" "the free-text answer did not close its call"
  show=$(tasks_in "$home" show sample-option-2 --full)
  assert_contains "$show" "state: done" "the free-text answer left its call open"
  assert_contains "$show" "Selected answer: Keep it off for now" \
    "the free-text answer did not expose its selected-answer field"

  out=$(printf 'sample-option-6\tKeep it off for now\t \n' \
    | run_captain "$home" answers --source "option fixture") \
    || fail "answers refused a free-text answer with a blank label"
  assert_contains "$out" "closed: sample-option-6" "the blank-label free-text answer did not close its call"
  show=$(tasks_in "$home" show sample-option-6 --full)
  assert_contains "$show" "Selected answer: Keep it off for now" \
    "a blank label hid the free-text selected answer"
  case "$show" in
    *"Answer as shown to the captain:"*) fail "a blank label was recorded as displayed words: $show" ;;
  esac

  printf 'From chat:\nAnswer: Off until checks pass.\nBecause the gate is flaky.\n' > "$home/multi.txt"
  run_captain "$home" answer sample-option-3 --decision-file "$home/multi.txt" --source "captain chat" >/dev/null \
    || fail "answer refused a multi-line decision"
  show=$(tasks_in "$home" show sample-option-3 --full)
  case "$show" in
    *"Selected answer: Off until checks pass."*"Because the gate is flaky."*)
      fail "the selected-answer field carried a second line: $show" ;;
  esac
  assert_contains "$show" "Selected answer: Off until checks pass." \
    "the multi-line decision did not expose its selected answer"

  printf 'Answer: Off until checks pass.\nBecause the gate is flaky.\n' > "$home/first-line.txt"
  run_captain "$home" answer sample-option-4 --decision-file "$home/first-line.txt" --source "captain chat" >/dev/null \
    || fail "answer refused a decision whose first line is the answer marker"
  show=$(tasks_in "$home" show sample-option-4 --full)
  assert_contains "$show" "Selected answer: Off until checks pass." \
    "a first-line answer marker did not expose its selected answer"

  printf 'Answer as shown to the captain: Off until checks pass.\nAnswer: A\n' > "$home/first-line-label.txt"
  run_captain "$home" answer sample-option-5 --decision-file "$home/first-line-label.txt" --source "captain chat" >/dev/null \
    || fail "answer refused a decision whose first line is the displayed-answer marker"
  show=$(tasks_in "$home" show sample-option-5 --full)
  assert_contains "$show" "Selected answer: Off until checks pass." \
    "a first-line displayed-answer marker lost priority to a later raw answer"
  pass "option answers keep their displayed words and expose one selected-answer line"
}

# --release lifts the hold instead of closing, preserving the work item's own
# body under the record; a re-held task later accepts a new answer.
test_release_frees_held_work() {
  local home show out snap
  home=$(make_home release-work)
  cat > "$home/widget-body.txt" <<'EOF'
The widget plan body. Literal escape: \n. Unicode: café.
Captain hold set: 2025-01-02T03:04:05Z
EOF
  tasks_in "$home" add sample-widget "Ship the sample widget" --kind ship --repo sample \
    --body-file "$home/widget-body.txt" >/dev/null \
    || fail "could not create the held work item"
  FM_CAPTAIN_HOLD_NOW=2026-06-01T12:00:00Z run_captain "$home" hold sample-widget \
    --reason "captain go needed before shipping" >/dev/null \
    || fail "could not hold the work item for the captain"
  printf 'Not urgent; ship it as planned.\n' > "$home/go.txt"
  run_captain "$home" answer sample-widget --decision-file "$home/go.txt" --source "captain chat" --release >/dev/null \
    || fail "answer --release failed on the held work item"
  show=$(tasks_in "$home" show sample-widget --full)
  assert_contains "$show" "state: queued" "a released work item did not stay queued"
  assert_contains "$show" "held: no" "a released work item kept its hold"
  assert_contains "$show" "Resolution mode: released" "the release did not record its close path"
  assert_contains "$show" "Not urgent; ship it as planned." "the release lost the captain's words"
  assert_contains "$show" "The widget plan body." "the release destroyed the work item body"
  assert_contains "$show" 'Literal escape: \\n. Unicode: café.' \
    "the release corrupted escaped or Unicode body text"
  assert_contains "$show" "Captain hold set: 2025-01-02T03:04:05Z" \
    "hold stamping deleted matching user content outside the leading stamp"
  run_captain "$home" answer sample-widget --decision-file "$home/go.txt" --source "captain chat" --release >/dev/null \
    || fail "identical release retry was not idempotent"
  if run_captain "$home" answer sample-widget --decision-file "$home/go.txt" --source "captain chat" \
    > "$home/wrong-mode.out" 2> "$home/wrong-mode.err"; then
    fail "a released answer replay without --release reported completion"
  fi
  assert_grep "mode released" "$home/wrong-mode.err" \
    "the mismatched replay did not name the recorded release mode"
  show=$(tasks_in "$home" show sample-widget --full)
  assert_contains "$show" "state: queued" "a mismatched release replay closed the work item"
  assert_contains "$show" "held: no" "a mismatched release replay re-held the work item"

  tasks_in "$home" add sample-empty-label-widget "Ship without a display label" \
    --kind ship --repo sample >/dev/null
  run_captain "$home" hold sample-empty-label-widget --reason "captain go needed" >/dev/null
  out=$(printf 'sample-empty-label-widget\tgo\t\trelease\n' \
    | run_captain "$home" answers --source "empty-label release fixture") \
    || fail "an empty answer label shifted the release close mode"
  assert_contains "$out" "closed: sample-empty-label-widget" \
    "the empty-label release was not accepted"
  show=$(tasks_in "$home" show sample-empty-label-widget --full)
  assert_contains "$show" "state: queued" "an empty-label release completed its work item"
  assert_contains "$show" "held: no" "an empty-label release did not lift the hold"
  assert_contains "$show" "Resolution mode: released" \
    "an empty-label release recorded the wrong close mode"

  # A NEW captain gate on the same task later takes a NEW answer.
  FM_CAPTAIN_HOLD_NOW=2026-07-14T12:00:00Z run_captain "$home" hold sample-widget \
    --reason "captain pricing call needed" >/dev/null \
    || fail "could not re-hold the released work item"
  snap=$(PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    FM_PROJECTS_OVERRIDE="$home/projects" FM_SNAPSHOT_NOW=2026-07-14T12:00:00Z \
    "$ROOT/bin/fm-fleet-snapshot.sh" --json) || fail "fleet snapshot failed after re-hold"
  printf '%s' "$snap" | jq -e '
    .backlog.records[] | select(.id == "sample-widget")
    | .hold_set == "2026-07-14T12:00:00Z"
      and .hold_age_days == 0
      and .hold_bucket == "live"
  ' >/dev/null || fail "a new hold lifecycle reused historical timestamp or answer text: $snap"
  printf 'Price it at nine dollars.\n' > "$home/price.txt"
  run_captain "$home" answer sample-widget --decision-file "$home/price.txt" --source "captain chat" --release >/dev/null \
    || fail "a re-held task refused a new answer"
  show=$(tasks_in "$home" show sample-widget --full)
  assert_contains "$show" "Price it at nine dollars." "the new answer was not recorded"
  assert_contains "$show" "Not urgent; ship it as planned." "the new answer erased the earlier record"

  tasks_in "$home" "done" sample-widget >/dev/null \
    || fail "could not complete the released work item normally"
  if run_captain "$home" answer sample-widget --decision-file "$home/price.txt" --source "captain chat" \
    > "$home/closed-wrong-mode.out" 2> "$home/closed-wrong-mode.err"; then
    fail "a completed release replay without --release reported an answer"
  fi
  assert_grep "mode released" "$home/closed-wrong-mode.err" \
    "the completed replay did not name the recorded release mode"
  show=$(tasks_in "$home" show sample-widget --full)
  assert_contains "$show" "state: done" "a refused completed replay changed task state"
  pass "release frees held work with the captain's words recorded and the body preserved"
}

# A captain hold is released only in an attended session: the away posture
# record and the away daemon flag each refuse --release, through `answer` and
# the keyed-answer intake alike, before anything is written. No record and a
# quiet record both release, and a closing answer is not gated by posture.
test_release_is_attended_only() {
  local home show out rc
  home=$(make_home release-attended)
  tasks_in "$home" add sample-widget "Ship the sample widget" --kind ship --repo sample >/dev/null \
    || fail "could not create the held work item"
  run_captain "$home" hold sample-widget --reason "captain go needed before shipping" >/dev/null \
    || fail "could not hold the work item for the captain"
  printf 'Not urgent; ship it as planned.\n' > "$home/go.txt"
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" "$ROOT/bin/fm-afk-contract.sh" enter \
    --words 'merge green work' >/dev/null 2>&1 || fail "away entry failed"

  rc=0
  run_captain "$home" answer sample-widget --decision-file "$home/go.txt" --source "captain chat" --release \
    >/dev/null 2>"$home/away.err" || rc=$?
  [ "$rc" -ne 0 ] || fail "answer --release succeeded while the away record exists"
  assert_grep "attended session" "$home/away.err" \
    "the away refusal did not name the attended-session requirement"
  show=$(tasks_in "$home" show sample-widget --full)
  assert_contains "$show" "held: yes" "the away refusal lifted the hold"
  assert_not_contains "$show" "Resolution mode" "the away refusal wrote a resolution record"

  out=$(printf 'sample-widget\tgo\t\trelease\n' \
    | run_captain "$home" answers --source "away release fixture") \
    && fail "the keyed-answer intake released held work while away"
  assert_contains "$out" "refused: sample-widget" "the intake did not report the away refusal"
  show=$(tasks_in "$home" show sample-widget --full)
  assert_contains "$show" "held: yes" "the intake lifted the hold while away"

  run_captain "$home" hold sample-question --title "Pick the widget colour" \
    --reason "captain must pick the colour" --repo sample >/dev/null \
    || fail "could not hold the question for the captain"
  printf 'Blue.\n' > "$home/blue.txt"
  run_captain "$home" answer sample-question --decision-file "$home/blue.txt" --source "captain chat" >/dev/null \
    || fail "a closing answer was refused while away"
  show=$(tasks_in "$home" show sample-question --full)
  assert_contains "$show" "state: done" "a closing answer while away did not close the question"

  rm -f "$home/state/.afk-contract"
  printf 'away\n%s\n' "$(date +%s)" > "$home/state/.afk"
  rc=0
  run_captain "$home" answer sample-widget --decision-file "$home/go.txt" --source "captain chat" --release \
    >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "answer --release succeeded while the away daemon flag exists"
  show=$(tasks_in "$home" show sample-widget --full)
  assert_contains "$show" "held: yes" "the daemon-flag refusal lifted the hold"

  rm -f "$home/state/.afk"
  run_captain "$home" answer sample-widget --decision-file "$home/go.txt" --source "captain chat" --release >/dev/null \
    || fail "answer --release failed with no away record"
  show=$(tasks_in "$home" show sample-widget --full)
  assert_contains "$show" "held: no" "an attended release kept the hold"
  assert_contains "$show" "Resolution mode: released" "an attended release recorded no release"

  run_captain "$home" hold sample-widget --reason "second captain go needed" >/dev/null \
    || fail "could not re-hold the released work item"
  printf 'quiet\n%s\n' "$(date +%s)" > "$home/state/.afk"
  FM_AFK_MODE=quiet FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    "$ROOT/bin/fm-afk-contract.sh" enter --words 'keep routine wakes off my main' >/dev/null 2>&1 \
    || fail "quiet entry failed"
  printf 'Still ship it.\n' > "$home/go-quiet.txt"
  run_captain "$home" answer sample-widget --decision-file "$home/go-quiet.txt" --source "captain chat" --release >/dev/null \
    || fail "answer --release failed in quiet mode"
  show=$(tasks_in "$home" show sample-widget --full)
  assert_contains "$show" "held: no" "a quiet-mode release kept the hold"
  pass "a captain hold is released only in an attended session: away refuses, quiet and no record release"
}

# A release that waits behind another task action must recheck the away posture
# once it holds the task control lock: the captain can enter away mode during
# the wait, and the release then refuses with the hold still in place.
test_release_rechecks_away_after_waiting_on_task_lock() {
  local home show rc holder i
  home=$(make_home release-race)
  tasks_in "$home" add sample-widget "Ship the sample widget" --kind ship --repo sample >/dev/null \
    || fail "could not create the held work item"
  run_captain "$home" hold sample-widget --reason "captain go needed before shipping" >/dev/null \
    || fail "could not hold the work item for the captain"
  printf 'Ship it.\n' > "$home/go-race.txt"

  bash -c '. "$1/bin/fm-wake-lib.sh"; fm_lock_acquire_wait "$2" && : > "$3" && sleep 30' _ \
    "$ROOT" "$home/state/.control-sample-widget.lock" "$home/control-held" &
  holder=$!
  for i in $(seq 1 100); do [ -e "$home/control-held" ] && break; sleep 0.1; done
  [ -e "$home/control-held" ] || fail "the task control lock was not taken"

  rc=0
  run_captain "$home" answer sample-widget --decision-file "$home/go-race.txt" --source "captain chat" --release \
    >/dev/null 2>"$home/race.err" &
  local release_pid=$!
  sleep 1
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" "$ROOT/bin/fm-afk-contract.sh" enter \
    --words 'merge green work' >/dev/null 2>&1 || fail "away entry failed"
  kill "$holder" 2>/dev/null || true
  pkill -P "$holder" 2>/dev/null || true
  rm -rf "$home/state/.control-sample-widget.lock"
  wait "$release_pid" || rc=$?
  [ "$rc" -ne 0 ] || fail "a release that waited on the task lock lifted the hold after away entry"
  assert_grep "attended session" "$home/race.err" "the late refusal did not name the attended-session requirement"
  show=$(tasks_in "$home" show sample-widget --full)
  assert_contains "$show" "held: yes" "the waiting release lifted the hold while the away record exists"
  pass "a release waiting on the task lock rechecks the away posture under the lock"
}

test_interrupted_answer_preserves_hold_age() {
  local home snap show
  home=$(make_home interrupted-answer-age)
  cat > "$home/data/backlog.md" <<'EOF'
## In flight

## Queued
- [ ] sample-interrupted-call - Existing old task (repo: sample) (kind: ship) (since 2026-01-01)

## Done
EOF
  FM_CAPTAIN_HOLD_NOW=2026-07-14T12:00:00Z run_captain "$home" hold sample-interrupted-call \
    --reason "captain route choice pending" >/dev/null \
    || fail "could not hold the interrupted-answer fixture"
  printf 'Not urgent in the historical answer.\n' > "$home/interrupted-answer.txt"
  mkdir -p "$home/at-close"
  cat > "$home/fakebin/tasks-axi" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = done ] && [ "${2:-}" = sample-interrupted-call ] \
  && [ ! -e "$FM_HOME/close-failed-once" ]; then
  cp "$FM_HOME/data/backlog.md" "$FM_HOME/at-close/backlog.md" || exit 93
  : > "$FM_HOME/close-failed-once"
  exit 92
fi
if [ "${1:-}" = update ] && [ "${2:-}" = sample-interrupted-call ] \
  && [ ! -e "$FM_HOME/normalize-failed-once" ]; then
  state=$("$REAL_TASKS_AXI" show "$2" --full | sed -n 's/^  state: //p' | head -1)
  if [ "$state" = done ]; then
    : > "$FM_HOME/normalize-failed-once"
    exit 94
  fi
fi
exec "$REAL_TASKS_AXI" "$@"
EOF
  chmod +x "$home/fakebin/tasks-axi"

  if run_captain "$home" answer sample-interrupted-call \
    --decision-file "$home/interrupted-answer.txt" --source "captain chat" > "$home/answer.out" 2> "$home/answer.err"; then
    fail "the forced answer close failure reported success"
  fi
  snap=$(PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/at-close" FM_CONFIG_OVERRIDE="$home/config" \
    FM_PROJECTS_OVERRIDE="$home/projects" FM_SNAPSHOT_NOW=2026-07-14T12:00:00Z \
    "$ROOT/bin/fm-fleet-snapshot.sh" --json) || fail "fleet snapshot failed at interrupted close boundary"
  printf '%s' "$snap" | jq -e '
    .backlog.records[] | select(.id == "sample-interrupted-call")
    | .captain_actionable == true
      and .hold_set == "2026-07-14T12:00:00Z"
      and .hold_age_days == 0
      and .hold_bucket == "live"
  ' >/dev/null || fail "an interrupted answer lost the fresh hold age basis: $snap"

  if run_captain "$home" answer sample-interrupted-call \
    --decision-file "$home/interrupted-answer.txt" --source "captain chat" > "$home/normalize.out" 2> "$home/normalize.err"; then
    fail "the forced post-close normalization failure reported success"
  fi
  show=$(tasks_in "$home" show sample-interrupted-call --full)
  assert_contains "$show" "state: done" "the normalization failure undid the successful close"
  run_captain "$home" answer sample-interrupted-call \
    --decision-file "$home/interrupted-answer.txt" --source "captain chat" >/dev/null \
    || fail "the closed answer could not normalize on retry"
  show=$(tasks_in "$home" show sample-interrupted-call --full)
  assert_contains "$show" 'body: "Resolution recorded by fm-captain-hold.' \
    "the matching done retry did not restore resolution-first body ordering"
  pass "an interrupted answer preserves its hold age until close retry"
}

# Deferral is a date, not a live card: hold --until keeps the task out of
# captain_actionable until due, tasks-axi's own date-gate expiry keeps the task
# answerable, and Bearings renders the wait as a dated gate.
test_deferral_leaves_captains_call_until_due() {
  local home json snap show
  home=$(make_home deferral)
  cat > "$home/data/backlog.md" <<'EOF'
## In flight

## Queued
- [ ] sample-existing-call - Decide an existing sample task (repo: sample) (kind: captain) (since 2026-06-01)
- [ ] sample-near-marker - Decide a deferred sample route (repo: sample) (kind: captain) (since 2026-07-14) (hold: choose the sample route) (hold-kind: captain)
  Captain hold set: 2026-07-14T12:00:00Z
  abcdefghij abcdefghij abcdefghij abcdefghij abcdefghij abcdefghij abcdefghij abcdefghij abcdefghij abcdefghij abcdefghij abcdefghij abcdefghij abcdefghij abcdefghij abcdefghij abcdefghij abcdefghij abcdefghij abcdefghij DEFERRED
- [ ] sample-late-marker - Decide a documented sample route (repo: sample) (kind: captain) (since 2026-07-14) (hold: choose the sample route) (hold-kind: captain)
  This deliberately long decision context fills the bounded display excerpt without changing the durable classification contract. Additional synthetic context keeps extending the body beyond that display boundary while remaining ordinary task prose. More synthetic context places the presentation marker after the excerpt cutoff. DEFERRED

## Done
EOF
  FM_CAPTAIN_HOLD_NOW=2026-07-14T12:00:00Z run_captain "$home" hold sample-existing-call \
    --reason "captain choice on existing work" >/dev/null \
    || fail "could not hold the existing task"
  FM_CAPTAIN_HOLD_NOW=2026-07-20T12:00:00Z run_captain "$home" hold sample-existing-call \
    --reason "captain choice on existing work" >/dev/null \
    || fail "could not repeat the existing task hold"
  run_captain "$home" hold sample-later-call --title "Revisit the sample plan" \
    --reason "captain deferred revisit later" --repo sample --until 2026-08-01 >/dev/null \
    || fail "could not register the deferred captain call"
  run_captain "$home" hold sample-now-call --title "Decide the sample cut" \
    --reason "captain cut choice pending" --repo sample >/dev/null \
    || fail "could not register the live captain call"
  if run_captain "$home" hold sample-bad-date --title "Bad date" \
    --reason "captain choice" --until 2026-8-1 > "$home/bad-date.out" 2> "$home/bad-date.err"; then
    fail "hold accepted a malformed --until date"
  fi

  snap=$(PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    FM_PROJECTS_OVERRIDE="$home/projects" FM_SNAPSHOT_NOW=2026-07-14T12:00:00Z \
    "$ROOT/bin/fm-fleet-snapshot.sh" --json) || fail "fleet snapshot failed"
  printf '%s' "$snap" | jq -e '
    ([.backlog.records[] | select(.id == "sample-later-call")][0]) as $later
    | ([.backlog.records[] | select(.id == "sample-now-call")][0]) as $now
    | ([.backlog.records[] | select(.id == "sample-existing-call")][0]) as $existing
    | $later.captain_actionable == false and $later.hold_until == "2026-08-01"
      and $now.captain_actionable == true and $now.hold_until == null
      and $existing.since == "2026-06-01" and $existing.hold_set == "2026-07-14T12:00:00Z"
      and $existing.hold_age_days == 0 and $existing.hold_bucket == "live"
      and ([.backlog.records[] | select(.id == "sample-near-marker")][0].hold_bucket == "live")
      and ([.backlog.records[] | select(.id == "sample-late-marker")][0].hold_bucket == "live")
      and ($later.title | contains("hold-until") | not)
  ' >/dev/null || fail "the due gate, hold-set age, or hold-until parsing is wrong: $snap"

  json=$(run_bearings "$home") || fail "Bearings failed with a deferred call"
  printf '%s' "$json" | jq -e '
    (.decisions_open | any(.id == "sample-now-call"))
      and (.decisions_open | any(.id == "sample-existing-call"))
      and (.decisions_open | any(.id == "sample-later-call") | not)
      and (.gates | any(.id == "sample-later-call" and (.reason | startswith("until 2026-08-01"))))
  ' >/dev/null || fail "the deferred call did not render as a dated gate: $json"

  # On its date the call is due again - and still answerable even though
  # tasks-axi reports the expired hold as no longer held.
  snap=$(PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    FM_PROJECTS_OVERRIDE="$home/projects" FM_SNAPSHOT_NOW=2026-08-01T12:00:00Z \
    "$ROOT/bin/fm-fleet-snapshot.sh" --json) || fail "fleet snapshot failed at the due date"
  printf '%s' "$snap" | jq -e '
    ([.backlog.records[] | select(.id == "sample-later-call")][0]) as $later
    | ([.backlog.records[] | select(.id == "sample-existing-call")][0]) as $existing
    | $later.captain_actionable == true
      and $existing.hold_age_days == 18 and $existing.hold_bucket == "aged"
  ' >/dev/null || fail "a due deferral did not resurface or a stamped hold did not age from its hold date"
  show=$(tasks_in "$home" show sample-later-call --full)
  assert_contains "$show" "hold_kind: captain" "the expired deferral lost its captain-hold annotations"
  printf 'Answered on the due date.\n' > "$home/due.txt"
  run_captain "$home" answer sample-later-call --decision-file "$home/due.txt" --source "captain chat" >/dev/null \
    || fail "an expired deferral was not answerable"
  pass "a deferred captain call leaves the live Captain's Call until its date and stays answerable"
}

test_answer_words_are_opt_in
test_answer_records_and_closes
test_option_answers_keep_their_displayed_words
test_release_frees_held_work
test_release_is_attended_only
test_release_rechecks_away_after_waiting_on_task_lock
test_interrupted_answer_preserves_hold_age
test_deferral_leaves_captains_call_until_due
