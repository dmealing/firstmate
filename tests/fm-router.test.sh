#!/usr/bin/env bash
# Behavioral coverage for bin/fm-router.sh: the rule table through `classify`,
# queue rows classed against their task's status and metadata, and log-only
# verdict logging into the fleet ledger once per wake sequence.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

ROUTER="$ROOT/bin/fm-router.sh"
TMP_ROOT=$(fm_test_tmproot fm-router)
trap fm_test_cleanup EXIT
command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }

expect() {  # <expected class/rule> <classify args...>
  local want=$1 got
  shift
  got=$(bash "$ROUTER" classify "$@") || fail "classify $* exited non-zero"
  [ "$got" = "$want" ] || fail "classify $* gave '$got', expected '$want'"
}

test_rule_table() {
  expect 'class=model rule=heartbeat-review' heartbeat heartbeat
  expect 'class=script rule=stale-peek' stale task.status
  expect 'class=script rule=deploy-ready' check deploy-ready:demo
  expect 'class=model rule=captain-message' check inbox:12
  # A re-raise of an unanswered captain note rides the note's own key with a
  # reason suffix; the class must not change.
  expect 'class=model rule=captain-message' check inbox:1798008706-abc '' ship '' 'check: captain inbox note 1798008706-abc - no answer yet: where is the deploy status?'
  expect 'class=model rule=contribution-signal' check contribution-issue-7
  expect 'class=script rule=merged-refresh' check merged-task-https://example.test/pr/1
  expect 'class=script rule=pr-register' check pr-register
  expect 'class=show rule=pr-follow-notice' check pr-follow:task
  expect 'class=show rule=host-return' check supervision-host-return:9
  expect 'class=script rule=host-handoff' check supervision-handoff:3
  expect 'class=show rule=hold-due' check captain-hold-due:task:2027-01-01
  expect 'class=script rule=priority-reorder' check quarterdeck-priority:task
  expect 'class=script rule=priority-reorder' check quarterdeck-queue-order:task
  expect 'class=model rule=unknown-check' check something-new
  expect 'class=model rule=unknown-kind' surprise key
  expect 'class=script rule=turn-ended-peek' signal task.turn-ended
  expect 'class=model rule=unreadable-signal' signal task.status ''
  expect 'class=record rule=progress' signal task.status 'working: building'
  expect 'class=record rule=progress' signal task.status 'paused [wait=job]: tests'
  # A second mate reports its own fleet, so its progress line can hold a finding.
  expect 'class=model rule=mate-progress' signal mate.status 'working [at=5]: the audit found a gap, say the word and I fix it' secondmate
  expect 'class=model rule=mate-progress' signal mate.status 'paused [at=5]: waiting on the renewal' secondmate
  expect 'class=record rule=progress' signal mate.status 'working [at=5] [for=none] [class=progress]: step 2 of 4' secondmate
  expect 'class=model rule=mate-progress' signal mate.status 'working [at=5]: they said [for=none] is fine' secondmate
  expect 'class=record rule=progress' signal mate.status 'done [key=child-pr-x] [for=none] [class=progress] [at=5]: child x PR ready: u' secondmate
  expect 'class=model rule=done-review' signal mate.status 'done [key=child-outcome-x] [at=5]: child x done: PR u checks green, one gap left' secondmate
  expect 'class=model rule=done-review' signal task.status 'done [for=none] [at=5]: nothing to review' ship
  expect 'class=record rule=held-receipt' signal task.status 'captain-held [key=k]: parked'
  expect 'class=script rule=resolved-key' signal task.status 'resolved [key=k]: answered'
  expect 'class=model rule=done-review' signal task.status 'done [corr=0123456789abcdef]: reply ready'
  expect 'class=show rule=captain-outcome' signal task.status 'done [for=captain] [class=outcome]: shipped'
  expect 'class=show rule=captain-question' signal task.status 'needs-decision [for=captain] [key=merge]: merge the PR?'
  expect 'class=model rule=firstmate-question' signal task.status 'needs-decision [key=merge]: merge the PR?'
  expect 'class=model rule=captain-question-malformed' signal task.status 'needs-decision [for=captain]: which one?'
  expect 'class=model rule=captain-question-malformed' signal task.status "needs-decision [for=captain] [key=long]: $(printf 'x%.0s' $(seq 1 301))"
  expect 'class=model rule=firstmate-question' signal task.status 'needs-decision [for=firstmate] [key=k]: which base?'
  expect 'class=model rule=blocked' signal task.status 'blocked [key=b]: credential missing'
  expect 'class=model rule=failed' signal task.status 'failed: build broke'
  expect 'class=model rule=scout-done' signal task.status 'done: report written checks green' scout on
  expect 'class=script rule=ship-done-green-approved' signal task.status 'done: PR https://example.test/pr/2 checks green' ship on
  expect 'class=model rule=done-review' signal task.status 'done: PR https://example.test/pr/2 checks green' ship off
  expect 'class=model rule=done-review' signal task.status 'done: PR https://example.test/pr/2 opened' ship on
  expect 'class=record rule=tagged-receipt' signal task.status 'note [for=none] [class=receipt]: recorded'
  expect 'class=model rule=unknown-signal' signal task.status 'note: something unlisted'
  expect 'class=model rule=blocked' signal task.status $'blocked [key=b]: credential missing\nworking: meanwhile'
  expect 'class=model rule=needs-decision-marker' signal task.status 'working: building' ship off 'needs-decision: task.status'
  pass "router rule table classes every listed event and sends unknown events to a model"
}

# logged <home> <kind> <key>: queue one row and print its logged "class rule task".
logged() {
  local home=$1 seq tab=$'\t'
  seq=$(($(cat "$home/seq" 2>/dev/null || echo 0) + 1))
  printf '%s\n' "$seq" > "$home/seq"
  printf '100%s%s%s%s%s%s%s%s: %s\n' "$tab" "$seq" "$tab" "$2" "$tab" "$3" "$tab" "$2" "$3" >> "$home/state/.wake-queue"
  FM_HOME=$home bash "$ROUTER" log-queue || fail "log-queue exited non-zero"
  jq -rs 'last | "\(.class) \(.rule) \(.task)"' "$home/state/fleet-ledger.jsonl"
}

test_rows_read_the_task_they_name() {
  local home=$TMP_ROOT/row
  mkdir -p "$home/state" "$home/config"
  : > "$home/config/fleet-ledger"
  printf 'kind=ship\nyolo=on\nwindow=fleet:fm-task\n' > "$home/state/task.meta"
  printf 'working: start\ndone: PR https://example.test/pr/3 checks green\n' > "$home/state/task.status"
  assert_equals 'script ship-done-green-approved task' "$(logged "$home" signal task.status)" \
    "a signal row read the status lines and yolo"
  printf 'needs-decision [key=k]: which base?\nworking: meanwhile\n' > "$home/state/task.status"
  assert_equals 'model firstmate-question task' "$(logged "$home" signal task.status)" \
    "an earlier unread question outranks the latest line"
  assert_equals 'script stale-peek task' "$(logged "$home" stale fleet:fm-task)" \
    "a stale row is attributed through the metadata window"
  assert_equals 'script stale-peek null' "$(logged "$home" stale fleet:fm-other)" \
    "a window no metadata records names no task"
  assert_equals 'show pr-follow-notice task' "$(logged "$home" check pr-follow:task)" "a keyed check row names its task"
  assert_equals 'script merged-refresh task' "$(logged "$home" check merged-task-https://example.test/pr/3)" \
    "a merge check row names its task"
  assert_equals 'model unknown-check task' "$(logged "$home" check local-gate-task-run1)" \
    "a gate check row names its task"
  assert_equals 'model unreadable-signal gone' "$(logged "$home" signal gone.status)" \
    "a missing status file needs a model"
  pass "queue rows are attributed to their task and classed by every unread line"
}

test_log_queue_is_once_per_sequence_and_opt_in() {
  local home=$TMP_ROOT/log ledger tab=$'\t' count
  mkdir -p "$home/state" "$home/config"
  ledger=$home/state/fleet-ledger.jsonl
  printf 'working: start\n' > "$home/state/task.status"
  printf '100%s1%sheartbeat%sheartbeat%sheartbeat\n100%s2%ssignal%stask.status%ssignal:task.status\n' \
    "$tab" "$tab" "$tab" "$tab" "$tab" "$tab" "$tab" "$tab" > "$home/state/.wake-queue"
  FM_HOME=$home bash "$ROUTER" log-queue || fail "log-queue exited non-zero with the ledger off"
  [ ! -e "$ledger" ] || fail "log-queue wrote a ledger while the fleet ledger was off"
  : > "$home/config/fleet-ledger"
  FM_HOME=$home FM_SUPERVISION_ACTOR=branch bash "$ROUTER" log-queue || fail "log-queue exited non-zero"
  count=$(jq -s '[.[] | select(.event == "router.verdict")] | length' "$ledger")
  assert_equals 2 "$count" "one verdict per queued row"
  assert_equals 'model heartbeat-review null branch 100' \
    "$(jq -rs '.[0] | "\(.class) \(.rule) \(.task) \(.actor) \(.woke)"' "$ledger")" "heartbeat verdict, with the time its row was queued"
  assert_equals 'record progress task 2' \
    "$(jq -rs '.[1] | "\(.class) \(.rule) \(.task) \(.seq)"' "$ledger")" "signal verdict"
  FM_HOME=$home bash "$ROUTER" log-queue
  assert_equals 2 "$(jq -s length "$ledger")" "a second pass logs nothing new"
  printf '101%s3%scheck%snew-key%scheck: new\n' "$tab" "$tab" "$tab" "$tab" >> "$home/state/.wake-queue"
  FM_HOME=$home bash "$ROUTER" log-queue
  assert_equals 'model unknown-check 3' \
    "$(jq -rs '.[2] | "\(.class) \(.rule) \(.seq)"' "$ledger")" "a new row is logged once"
  pass "log-queue is opt-in, logs each wake sequence once, and records the draining actor"
}

test_drain_logs_without_changing_its_output() {
  local home=$TMP_ROOT/drain tab=$'\t' with without
  mkdir -p "$home/state" "$home/config"
  printf '100%s1%sheartbeat%sheartbeat%sheartbeat\n' "$tab" "$tab" "$tab" "$tab" > "$home/state/.wake-queue"
  without=$(FM_HOME=$home bash "$ROOT/bin/fm-wake-drain.sh" 2>/dev/null | grep -v '^WAKE_ACK_REQUIRED')
  : > "$home/config/fleet-ledger"
  with=$(FM_HOME=$home bash "$ROOT/bin/fm-wake-drain.sh" 2>/dev/null | grep -v '^WAKE_ACK_REQUIRED')
  assert_equals "$without" "$with" "the drain presents the same rows with the router logging"
  assert_equals 1 "$(jq -s '[.[] | select(.event == "router.verdict")] | length' "$home/state/fleet-ledger.jsonl")" \
    "the drain logged the presented row"
  pass "the wake drain logs router verdicts without changing what it presents"
}

test_bare_pause_with_ready_pr_routes_as_done() {
  local home=$TMP_ROOT/ready-pr-route
  mkdir -p "$home/state" "$home/config"
  : > "$home/config/fleet-ledger"
  printf 'kind=ship\nyolo=off\nwindow=fleet:fm-task\npr=https://github.com/example/sample/pull/7\n' > "$home/state/task.meta"
  printf 'working: start\npaused [key=pr-ready] [at=50]: PR https://github.com/example/sample/pull/7 open and ready, not merging per brief\n' > "$home/state/task.status"
  assert_equals 'model done-review task' "$(logged "$home" signal task.status)" \
    "a bare pause with a recorded ready PR must route as done-review, not record progress"
  printf 'paused [wait=job] [at=60]: running tests\n' > "$home/state/task.status"
  assert_equals 'record progress task' "$(logged "$home" signal task.status)" \
    "a tagged wait on a task with a ready PR must still route as progress"
  grep -v '^pr=' "$home/state/task.meta" > "$home/state/task.meta.tmp" && mv "$home/state/task.meta.tmp" "$home/state/task.meta"
  printf 'paused [key=pr-ready] [at=70]: waiting without a recorded PR\n' > "$home/state/task.status"
  assert_equals 'record progress task' "$(logged "$home" signal task.status)" \
    "a bare pause with no recorded PR must stay progress"
  pass "the router routes a bare pause with a recorded open ready PR as done-review while keeping real waits as progress"
}

fm_test_run test_rule_table
fm_test_run test_rows_read_the_task_they_name
fm_test_run test_log_queue_is_once_per_sequence_and_opt_in
fm_test_run test_drain_logs_without_changing_its_output
fm_test_run test_bare_pause_with_ready_pr_routes_as_done
