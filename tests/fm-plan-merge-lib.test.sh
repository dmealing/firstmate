#!/usr/bin/env bash
# Behavior tests for bin/fm-plan-merge-lib.sh, the question to the Plan before a
# merge, through bin/fm-pr-merge.sh. Tests 2 and 3 of the plan "documents before
# work"; tests/fm-merge-local.test.sh holds the local landing, and
# tests/fm-plan-start-lib.test.sh the start that goes on without an answer.
# The Plan is a stand-in work-axi: the contract is its JSON answer and its exit.
set -u

# shellcheck source=tests/pr-merge-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/pr-merge-helpers.sh"

command -v jq >/dev/null 2>&1 || { printf 'ok - skipped (jq is not installed; the Plan check needs it)\n'; exit 0; }

# A pull request that is ready to merge, in a home that the Plan lists.
make_merge_case() {  # <name> <answer> [<exit>]
  CASE=$(make_case "$1")
  add_gh_mocks "$CASE" 2323232323232323232323232323232323232323
  plan_answers "${@:2}"
}

# Only the home and the Plan, for a question without the merge around it.
make_ask_case() {  # <name> <answer> [<exit> [<command before the answer>]]
  CASE="$TMP_ROOT/$1"
  mkdir -p "$CASE/home" "$CASE/state" "$CASE/fakebin"
  plan_answers "${@:2}"
}

plan_answers() {  # <answer> [<exit> [<command before the answer>]]
  mkdir -p "$CASE/qd" "$CASE/home/data"
  printf '{"fleetHomes": ["Main=%s/home"]}\n' "$CASE" > "$CASE/qd/config.json"
  : > "$CASE/work.sqlite"
  printf '%s\n' "$1" > "$CASE/answer"
  cat > "$CASE/fakebin/work-axi" <<SH
#!/usr/bin/env bash
case "\$*" in
  "may-merge task-x1 --json") echo 'a runtime warning' >&2; ${3:-} cat "$CASE/answer"; exit ${2:-0} ;;
  *) exit 64 ;;
esac
SH
  chmod +x "$CASE/fakebin/work-axi"
}

merge() {
  RC=0
  QUARTERDECK_HOME="$CASE/qd" WORK_DB_PATH="$CASE/work.sqlite" \
    run_pr_merge "$CASE" task-x1 https://github.com/example/repo/pull/57 "$@" > "$CASE/stdout" 2> "$CASE/stderr" || RC=$?
}

ask() {
  RC=0
  # shellcheck disable=SC2016 # The inner shell expands its own arguments.
  QUARTERDECK_HOME="$CASE/qd" WORK_DB_PATH="$CASE/work.sqlite" FM_PLAN_MERGE_TIMEOUT="${LIMIT:-30}" \
    PATH="$CASE/fakebin:$PATH" bash -c '. "$0/bin/fm-plan-merge-lib.sh"; fm_plan_merge_check "$1/home" "$1/home/data" "$1/state" task-x1' \
    "$ROOT" "$CASE" > "$CASE/stdout" 2> "$CASE/stderr" || RC=$?
}

logged() { jq -r "$1" "$CASE/state/plan-merge-checks.jsonl" 2>/dev/null; }

assert_stopped() {  # <verdict> <words on stderr> <case>
  expect_code 1 "$RC" "$3 must stop the merge"
  [ ! -e "$CASE/gh.log" ] || assert_no_grep 'pr merge' "$CASE/gh.log" "$3: the merge command was called"
  assert_grep "$2" "$CASE/stderr" "$3: the reason is missing"
  assert_equals "task-x1 $1" "$(logged '"\(.task) \(.verdict)"')" "$3: the record"
}

assert_merged() {  # <verdict, or nothing when no line is written> <case>
  expect_code 0 "$RC" "$2 must let the merge go on: $(cat "$CASE/stderr")"
  [ ! -e "$CASE/gh.log" ] || assert_grep 'pr merge' "$CASE/gh.log" "$2: the merge command was not called"
  assert_equals "$1" "$(logged .verdict)" "$2: the record"
}

# 2. On a no the merge command is never called, whatever the caller insists on.
test_a_no_stops_the_merge() {
  make_merge_case refused '{"known":true,"may_merge":false,"reason":"FM-4 may not be merged: its documents are not approved. Devops plan is not written yet."}'
  merge
  assert_stopped refused 'FM-4 may not be merged: its documents are not approved. Devops plan is not written yet.' 'a no'
  rm "$CASE/state/plan-merge-checks.jsonl"
  merge --captain-merge
  assert_stopped refused 'Devops plan is not written yet' 'a no with --captain-merge'
  pass 'a no from the Plan stops the merge before the merge command'
}

test_a_yes_merges() {
  make_merge_case allowed '{"known":true,"may_merge":true,"reason":""}'
  merge
  assert_merged '' 'a yes'
  pass 'a yes from the Plan merges and records nothing'
}

# 3. A Plan that should answer and does not, stops the merge.
test_no_readable_answer_stops_the_merge() {
  make_merge_case failed '{"error":"the database is busy"}' 1
  merge
  assert_stopped unread 'could not read the Plan; try again' 'a busy Plan'
  make_ask_case usage '{"error":"unknown option --json"}' 2
  ask
  assert_stopped unread 'could not read the Plan; try again' 'another usage error'
  make_ask_case words 'not json'
  ask
  assert_stopped unread 'could not read the Plan; try again' 'an answer that is no JSON'
  make_ask_case half '{"known":true,"reason":"x"}'
  ask
  assert_stopped unread 'could not read the Plan; try again' 'an answer without a verdict'
  make_ask_case empty ''
  ask
  assert_stopped unread 'could not read the Plan; try again' 'an empty answer'
  make_ask_case slow '{"known":true,"may_merge":true,"reason":""}' 0 'sleep 20;'
  LIMIT=1 ask
  assert_stopped unread 'could not read the Plan; try again' 'no answer in time'
  make_ask_case config '{"known":true,"may_merge":true,"reason":""}'
  printf '{"fleetHomes": [' > "$CASE/qd/config.json"
  ask
  assert_stopped unread 'could not read the Plan; try again' 'a config that cannot be read'
  pass 'a Plan that gives no readable answer stops the merge'
}

# 3. A Plan that cannot know changes nothing, and one line says so.
test_no_plan_merges_as_before() {
  make_ask_case old '{"error":"unknown command may-merge","help":"x"}' 2
  ask
  assert_merged skipped 'a work-axi without the command'
  make_merge_case unknown '{"known":false,"may_merge":false,"reason":"not in the Plan"}'
  merge
  assert_merged skipped 'a task the Plan does not hold'
  make_ask_case elsewhere '{"known":true,"may_merge":false,"reason":"x"}'
  printf '{"fleetHomes": []}\n' > "$CASE/qd/config.json"
  ask
  assert_merged skipped 'a home the Plan does not list'
  make_ask_case absent '{"known":true,"may_merge":false,"reason":"x"}'
  rm "$CASE/fakebin/work-axi"
  PATH=$(fm_test_base_path_sans "$PATH" work-axi) ask
  assert_merged skipped 'a machine without work-axi'
  pass 'without a Plan that can answer, the merge goes on with one line in the record'
}

test_a_no_stops_the_merge
test_a_yes_merges
test_no_readable_answer_stops_the_merge
test_no_plan_merges_as_before
