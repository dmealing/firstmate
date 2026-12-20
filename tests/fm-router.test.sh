#!/usr/bin/env bash
# Behavioral coverage for bin/fm-router.sh: the rule table through `classify`,
# row classification against a task's status and metadata, and log-only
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
  expect 'class=script rule=heartbeat-reconcile' heartbeat heartbeat
  expect 'class=script rule=stale-peek' stale task.status
  expect 'class=model rule=captain-message' check inbox:12
  expect 'class=model rule=contribution-signal' check contribution-issue-7
  expect 'class=script rule=merged-refresh' check merged-task-https://example.test/pr/1
  expect 'class=script rule=pr-register' check pr-register
  expect 'class=show rule=pr-follow-notice' check pr-follow:task
  expect 'class=show rule=host-return' check supervision-host-return:9
  expect 'class=script rule=host-handoff' check supervision-handoff:3
  expect 'class=show rule=hold-due' check captain-hold-due:task:2027-01-01
  expect 'class=script rule=priority-reorder' check attention-priority:task
  expect 'class=model rule=unknown-check' check something-new
  expect 'class=model rule=unknown-kind' surprise key
  expect 'class=script rule=turn-ended-peek' signal task.turn-ended
  expect 'class=model rule=unreadable-signal' signal task.status ''
  expect 'class=record rule=progress' signal task.status 'working: building'
  expect 'class=record rule=progress' signal task.status 'paused [wait=job]: tests'
  expect 'class=record rule=held-receipt' signal task.status 'captain-held [key=k]: parked'
  expect 'class=script rule=resolved-key' signal task.status 'resolved [key=k]: answered'
  expect 'class=script rule=correlated-receipt' signal task.status 'done: corr=abc123 reply ready'
  expect 'class=show rule=captain-outcome' signal task.status 'done [for=captain] [class=outcome]: shipped'
  expect 'class=show rule=captain-question' signal task.status 'needs-decision [key=merge]: merge the PR?'
  expect 'class=model rule=captain-question-malformed' signal task.status 'needs-decision: which one?'
  expect 'class=model rule=captain-question-malformed' signal task.status "needs-decision [key=long]: $(printf 'x%.0s' $(seq 1 301))"
  expect 'class=model rule=firstmate-question' signal task.status 'needs-decision [for=firstmate] [key=k]: which base?'
  expect 'class=model rule=blocked' signal task.status 'blocked [key=b]: credential missing'
  expect 'class=model rule=failed' signal task.status 'failed: build broke'
  expect 'class=model rule=scout-done' signal task.status 'done: report written checks green' scout on
  expect 'class=script rule=ship-done-green-approved' signal task.status 'done: PR https://example.test/pr/2 checks green' ship on
  expect 'class=model rule=done-review' signal task.status 'done: PR https://example.test/pr/2 checks green' ship off
  expect 'class=model rule=done-review' signal task.status 'done: PR https://example.test/pr/2 opened' ship on
  expect 'class=record rule=tagged-receipt' signal task.status 'note [for=none] [class=receipt]: recorded'
  expect 'class=model rule=unknown-signal' signal task.status 'note: something unlisted'
  pass "router rule table classes every listed event and sends unknown events to a model"
}

test_row_reads_status_and_meta() {
  local home=$TMP_ROOT/row got tab=$'\t'
  mkdir -p "$home/state" "$home/config"
  printf 'kind=ship\nyolo=on\n' > "$home/state/task.meta"
  printf 'working: start\ndone: PR https://example.test/pr/3 checks green\n' > "$home/state/task.status"
  got=$(FM_HOME=$home bash "$ROUTER" classify-row "1${tab}4${tab}signal${tab}task.status${tab}signal:task.status")
  assert_equals "class=script rule=ship-done-green-approved" "$got" "row classification read the latest line and yolo"
  printf 'kind=scout\n' > "$home/state/task.meta"
  got=$(FM_HOME=$home bash "$ROUTER" classify-row "1${tab}5${tab}signal${tab}task.status${tab}signal:task.status")
  assert_equals "class=model rule=scout-done" "$got" "row classification read the task kind"
  got=$(FM_HOME=$home bash "$ROUTER" classify-row "1${tab}6${tab}signal${tab}gone.status${tab}signal:gone.status")
  assert_equals "class=model rule=unreadable-signal" "$got" "a missing status file needs a model"
  pass "row classification reads the task's latest status line and metadata"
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
  assert_equals 'script heartbeat-reconcile null branch' \
    "$(jq -rs '.[0] | "\(.class) \(.rule) \(.task) \(.actor)"' "$ledger")" "heartbeat verdict"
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

fm_test_run test_rule_table
fm_test_run test_row_reads_status_and_meta
fm_test_run test_log_queue_is_once_per_sequence_and_opt_in
fm_test_run test_drain_logs_without_changing_its_output
