#!/usr/bin/env bash
# Behavior tests for handing a worker's check answers to the Plan when its task
# finishes (bin/fm-plan-checks-lib.sh), through every command that finishes one:
# bin/fm-teardown.sh for ships and scouts, the session-start replay of an
# interrupted close, bin/fm-tasks-axi.sh done, and bin/fm-captain-hold.sh
# answer. The launch half is covered beside the other Plan launch checks in
# tests/fm-plan-start-lib.test.sh.
# The Plan is a stand-in work-axi over one JSON file in the case directory, with
# the store's contract: one transaction, refused while an open check is unnamed,
# --not-met keeps the check open and the stage where it was, and --not-confirmed
# keeps an unanswered check open with no reason while letting the stage finish.
set -u

# shellcheck source=tests/teardown-helpers.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/teardown-helpers.sh"

command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; exit 0; }
command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }
cd "$TMP_ROOT" || exit 1

PR=https://github.com/example/repo/pull/7

# A finished task in a home the Plan lists, with two open checks and one met.
plan_case() {  # <name> <ship|scout>
  local case_dir
  case_dir=$(make_case "$1")
  write_meta "$case_dir" no-mistakes "$2"
  seed_backlog_in_flight "$case_dir" "$2"
  mkdir -p "$case_dir/qd" "$case_dir/data/task-x1"
  printf '{"fleetHomes": ["Main=%s"]}\n' "$case_dir" > "$case_dir/qd/config.json"
  : > "$case_dir/work-store.sqlite"
  if [ "$2" = ship ]; then
    printf 'pr=%s\n' "$PR" >> "$case_dir/state/task-x1.meta"
    mark_merge_confirmed "$case_dir" "$PR"
  else
    printf '# Report\n' > "$case_dir/data/task-x1/report.md"
  fi
  cat > "$case_dir/item.json" <<'JSON'
{"item":{"key":"task-x1","level":"task","stage":"merged","closed_as":null},"home":{"name":"Main"},
 "criteria":[{"position":1,"text":"The list loads","met_at":null,"evidence":null},
             {"position":2,"text":"Already seen","met_at":"2026-01-01","evidence":"before"},
             {"position":4,"text":"The page\nshows it","met_at":null,"evidence":null}]}
JSON
  cat > "$case_dir/fakebin/work-axi" <<'SH'
#!/usr/bin/env bash
dir=$(cd "$(dirname "$0")/.." && pwd)
printf '%s\n' "$*" >> "$dir/work-axi.log"
[ ! -e "$dir/plan-down" ] || { echo "error: database is locked" >&2; exit 1; }
case "$1 $2" in
  "show task-x1") cat "$dir/item.json"; exit 0 ;;
  "show "*) echo "error: unknown work item \"$2\"" >&2; exit 1 ;;
  "stage --help")
    echo "usage: work-axi stage <key> <stage> --evidence <text>"
    if [ ! -e "$dir/old-tool" ]; then
      printf '  --met <v>  number=proof\n  --not-met <v>  number=reason\n'
      [ -e "$dir/no-not-confirmed" ] || printf '  --not-confirmed <v>  number\n'
    fi
    exit 0 ;;
  "criterion meet")
    [ "$3" = task-x1 ] && [ "$5" = --evidence ] || { echo "unexpected call: $*" >&2; exit 64; }
    item=$(jq --argjson n "$4" --arg text "$6" \
      '(.criteria[] | select(.position == $n)) |= (.met_at = "now" | .evidence = $text)' "$dir/item.json")
    printf '%s\n' "$item" > "$dir/item.json"
    exit 0 ;;
  "stage task-x1")
    [ "$3" != planned ] || {
      item=$(jq --arg e "$5" '.item.stage = "planned" | .item.evidence = $e' "$dir/item.json")
      printf '%s\n' "$item" > "$dir/item.json"
      exit 0
    } ;;
  *) echo "unexpected call: $*" >&2; exit 64 ;;
esac
[ ! -e "$dir/refuse" ] || { echo "error: the Plan says no" >&2; exit 1; }
item=$(cat "$dir/item.json"); stage=$3; shift 3
named=' '; unmet=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --evidence) evidence=$2 ;;
    --met|--not-met)
      case "$2" in *=*) ;; *) echo "error: bad $1 $2" >&2; exit 2 ;; esac
      n=${2%%=*}; text=${2#*=}
      [ -n "$text" ] || { echo "error: empty proof" >&2; exit 1; }
      case "$named" in *" $n "*) echo "error: $n named twice" >&2; exit 1 ;; esac
      named="$named$n "
      if [ "$1" = --met ]; then at='"now"'; else at=null; unmet=1; fi
      item=$(jq --argjson n "$n" --arg text "$text" --argjson at "$at" \
        '(.criteria[] | select(.position == $n)) |= (.met_at = $at | .evidence = $text)' <<<"$item") ;;
    --not-confirmed)
      [ ! -e "$dir/no-not-confirmed" ] || { echo "error: unknown option --not-confirmed" >&2; exit 2; }
      case "$2" in ''|*[!0-9]*) echo "error: bad --not-confirmed $2: give only the check's number" >&2; exit 2 ;; esac
      n=$2
      case "$named" in *" $n "*) echo "error: $n named twice" >&2; exit 1 ;; esac
      if jq -e --argjson n "$n" '.criteria[] | select(.position == $n) | .met_at != null' <<<"$item" >/dev/null; then
        echo "error: check $n is already met" >&2; exit 1
      fi
      if jq -e --argjson n "$n" '.criteria[] | select(.position == $n) | (.evidence // "") | gsub("^\\s+|\\s+$"; "") != ""' <<<"$item" >/dev/null; then
        echo "error: check $n is recorded as not met" >&2; exit 1
      fi
      named="$named$n " ;;
    *) echo "error: unknown flag $1" >&2; exit 2 ;;
  esac
  shift 2
done
for n in $(jq -r '.criteria[] | select(.met_at == null) | .position' "$dir/item.json"); do
  case "$named" in *" $n "*) ;; *) echo "error: check $n is open" >&2; exit 1 ;; esac
done
[ "$unmet" = 1 ] || item=$(jq --arg s "$stage" --arg e "$evidence" '.item.stage = $s | .item.evidence = $e' <<<"$item")
printf '%s\n' "$item" > "$dir/item.json"
SH
  chmod +x "$case_dir/fakebin/work-axi"
  printf '%s\n' "$case_dir"
}

answer_all() {  # <case-dir>
  printf '1\tmet\tran the list test\n4\tmet\tfirst try\n4\tmet\topened the page = ok\n' \
    > "$1/data/task-x1/checks.tsv"
}

in_plan() {  # <case-dir> <command...>
  local case_dir=$1
  shift
  QUARTERDECK_HOME="$case_dir/qd" WORK_DB_PATH="$case_dir/work-store.sqlite" "$@"
}

run_home_script() {  # <case-dir> <script> [args...]
  local case_dir=$1 script=$2
  shift 2
  in_plan "$case_dir" env FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$case_dir" \
    FM_STATE_OVERRIDE="$case_dir/state" FM_DATA_OVERRIDE="$case_dir/data" \
    FM_CONFIG_OVERRIDE="$case_dir/config" PATH="$case_dir/fakebin:$PATH" "$ROOT/bin/$script" "$@"
}

plan_get() { jq -r "$2" "$1/item.json"; }
# Matching lines in a file that may not exist: an absent record holds none.
count_lines() { { cat "$2" 2>/dev/null || true; } | grep -c "$1" || true; }
notices() { count_lines $'\tcheck\tplan-checks-' "$1/state/.wake-queue"; }
stage_calls() { count_lines '^stage task-x1 ' "$1/work-axi.log"; }

assert_finished() {  # <case-dir> <evidence> <label>
  assert_equals accepted "$(plan_get "$1" .item.stage)" "$3: the task did not finish in the Plan"
  assert_equals "$2" "$(plan_get "$1" .item.evidence)" "$3: wrong evidence"
  assert_equals "ran the list test|opened the page = ok" \
    "$(plan_get "$1" '[.criteria[] | select(.position != 2) | .evidence] | join("|")')" \
    "$3: the worker's proof is not beside each check"
  assert_equals before "$(plan_get "$1" '.criteria[1].evidence')" "$3: a met check was answered again"
  assert_equals 0 "$(notices "$1")" "$3: a finished task sent a notice"
}

assert_cleaned() {  # <case-dir> <label>
  assert_absent "$1/state/task-x1.meta" "$2: cleanup left the task record"
  assert_absent "$1/state/task-x1.backlog-close" "$2: cleanup left its pending close"
  assert_equals "done" "$(backlog_row_state "$1")" "$2: cleanup did not close the row"
}

# Park task-x1, whose worker reported <status>, with the Plan item at <stage>.
park_case() {  # <name> <ship|scout> <stage> <status-line>
  local case_dir
  case_dir=$(plan_case "$1" "$2")
  rm -f "$case_dir/data/task-x1/report.md"
  grep -v '^pr=' "$case_dir/state/task-x1.meta" > "$case_dir/meta" && mv "$case_dir/meta" "$case_dir/state/task-x1.meta"
  jq --arg s "$3" '.item.stage = $s | .item.stage_since = "2026-01-01T00:00:00Z" | .pullRequests = []' \
    "$case_dir/item.json" > "$case_dir/item" && mv "$case_dir/item" "$case_dir/item.json"
  printf '%s\n' "$4" > "$case_dir/state/task-x1.status"
  printf '%s\n' "$case_dir"
}

run_park() {  # <case-dir>
  in_plan "$1" run_teardown "$1" --keep-branch --reason "waits for the vendor" > "$1/out" 2>&1 \
    || fail "parking failed: $(cat "$1/out")"
  assert_absent "$1/state/task-x1.meta" "parking left the task record"
  assert_absent "$1/state/task-x1.backlog-close" "parking left its pending record"
}

park_again() {  # <case-dir>
  # shellcheck disable=SC2016 # The inner shell expands its own arguments.
  in_plan "$1" env PATH="$1/fakebin:$PATH" bash -c '
    . "$1/bin/fm-plan-checks-lib.sh"; fm_plan_checks_park "$2/data" "$2/state" task-x1 quiet
  ' _ "$ROOT" "$1" 2>> "$1/out"
}

test_parked_job_goes_back_to_planned() {
  local kind case_dir
  for kind in ship scout; do
    case_dir=$(park_case "park-$kind" "$kind" review "paused [at=1]: waiting")
    printf '1\tmet\tran the list test\n' > "$case_dir/data/task-x1/checks.tsv"
    run_park "$case_dir"
    assert_equals planned "$(plan_get "$case_dir" .item.stage)" "$kind: a parked job still reads as in review"
    assert_equals "parked: waits for the vendor" "$(plan_get "$case_dir" .item.evidence)" "$kind: the Plan does not say why"
    assert_equals "ran the list test" "$(plan_get "$case_dir" '.criteria[0].evidence')" "$kind: a met check was lost"
    assert_equals null "$(plan_get "$case_dir" '.criteria[2].met_at')" "$kind: an unanswered check was marked met"
    assert_equals 0 "$(notices "$case_dir")" "$kind: a paused job sent a notice"
    assert_grep "plan_stage: planned" "$case_dir/data/task-x1/resume.md" "$kind: the resume notes do not record it"
    # The same step again, after somebody moved the job on, changes nothing.
    jq '.item.stage = "building"' "$case_dir/item.json" > "$case_dir/item" && mv "$case_dir/item" "$case_dir/item.json"
    park_again "$case_dir" || fail "$kind: the second step failed"
    assert_equals building "$(plan_get "$case_dir" .item.stage)" "$kind: a settled job was moved a second time"
  done
  pass "a parked ship or scout goes back to planned once, with its reason and its met checks"
}

test_parked_job_keeps_a_stage_that_still_holds() {
  local mode case_dir want
  for mode in open merged closed later accepted; do
    case_dir=$(park_case "park-keep-$mode" ship review "paused [at=1]: waiting")
    want=review
    case "$mode" in
      open|merged) jq --arg s "$mode" '.pullRequests = [{"url":"u","state":$s}]' "$case_dir/item.json" ;;
      closed) want=planned; jq '.pullRequests = [{"url":"u","state":"closed"}]' "$case_dir/item.json" ;;
      later) jq '.item.stage_since = "2999-01-01T00:00:00Z"' "$case_dir/item.json" ;;
      accepted) want=accepted; jq '.item.stage = "accepted"' "$case_dir/item.json" ;;
    esac > "$case_dir/item" && mv "$case_dir/item" "$case_dir/item.json"
    run_park "$case_dir"
    assert_equals "$want" "$(plan_get "$case_dir" .item.stage)" "$mode: wrong stage after parking"
  done
  pass "a parked job keeps its stage with an open or merged pull request, a later change, or a finished stage"
}

test_park_survives_an_unreachable_plan() {
  local case_dir
  case_dir=$(park_case park-down ship building "paused [at=1]: waiting")
  : > "$case_dir/plan-down"
  run_park "$case_dir"
  assert_grep "the next progress sweep asks again" "$case_dir/out" "cleanup did not say the Plan was away"
  assert_no_grep "plan_stage" "$case_dir/data/task-x1/resume.md" "an unanswered hand-over was marked settled"
  ! park_again "$case_dir" || fail "an unreachable Plan was reported as reached"
  rm "$case_dir/plan-down"
  park_again "$case_dir" || fail "the later try failed"
  assert_equals planned "$(plan_get "$case_dir" .item.stage)" "the later try did not move the job"
  pass "parking succeeds without the Plan, and a later try settles it"
}

test_finished_parked_job_names_its_open_checks_once() {
  local case_dir line
  case_dir=$(park_case park-done ship review "done [at=1]: branch ready")
  printf '1\tmet\tran the list test\n' > "$case_dir/data/task-x1/checks.tsv"
  run_park "$case_dir"
  assert_equals 1 "$(notices "$case_dir")" "a finished parked job did not send one notice"
  line=$(grep $'\tplan-checks-' "$case_dir/state/.wake-queue")
  assert_contains "$line" "4. The page shows it" "the notice does not name the open check"
  assert_not_contains "$line" "The list loads" "the notice names a met check"
  assert_contains "$line" "work-axi criterion meet task-x1" "the notice does not say what to do"
  assert_contains "$line" "--hand-over" "the notice leaves out moving a check"
  park_again "$case_dir" || fail "the second step failed"
  assert_equals 1 "$(notices "$case_dir")" "the notice was repeated"
  pass "a finished job kept for later names its open checks once, with the choices"
}

test_ship_and_scout_cleanup_pass_the_answers() {
  local kind case_dir evidence
  for kind in ship scout; do
    case_dir=$(plan_case "finish-$kind" "$kind")
    answer_all "$case_dir"
    [ "$kind" = ship ] || run_home_script "$case_dir" fm-captain-hold.sh complete task-x1 --none >/dev/null \
      || fail "could not record that the scout left no captain call"
    in_plan "$case_dir" run_teardown "$case_dir" > "$case_dir/out" 2>&1 \
      || fail "$kind cleanup failed: $(cat "$case_dir/out")"
    evidence=$PR
    [ "$kind" = ship ] || evidence=data/task-x1/report.md
    assert_cleaned "$case_dir" "$kind"
    assert_finished "$case_dir" "$evidence" "$kind"
  done
  pass "cleaning up a ship or scout puts the worker's proof beside each check"
}

test_replayed_close_passes_the_answers() {
  local case_dir
  case_dir=$(plan_case finish-replay ship)
  answer_all "$case_dir"
  rm "$case_dir/state/task-x1.meta"
  printf 'id=task-x1\ndata=%s\nspawn_gen=teardown-test-task-x1\narg=--pr\narg=%s\n' \
    "$case_dir/data" "$PR" > "$case_dir/state/task-x1.backlog-close"
  # shellcheck disable=SC2016 # The inner shell expands its own arguments.
  in_plan "$case_dir" env PATH="$case_dir/fakebin:$PATH" bash -c '
    . "$1/bin/fm-tasks-axi-lib.sh"; . "$1/bin/fm-backlog-transition-lib.sh"
    fm_backlog_close_marker_replay "$2/state" "$2/state/task-x1.backlog-close" "$2/data" \
      || { printf "%s\n" "$FM_BACKLOG_TRANSITION_ERROR"; exit 1; }
  ' _ "$ROOT" "$case_dir" > "$case_dir/out" 2>&1 || fail "the replay failed: $(cat "$case_dir/out")"
  assert_cleaned "$case_dir" replay
  assert_finished "$case_dir" "$PR" replay
  pass "a close finished after an interrupted cleanup passes the answers too"
}

wait_plan_refresh_idle() {  # <case-dir>
  local i=0
  while [ -e "$1/state/.plan-refresh.wanted" ] || [ -e "$1/state/.plan-refresh.lock" ]; do
    i=$((i + 1))
    [ "$i" -lt 100 ] || fail "plan refresh did not finish within 10s"
    sleep 0.1
  done
}

test_done_command_passes_the_answers() {
  local case_dir
  case_dir=$(plan_case finish-done ship)
  answer_all "$case_dir"
  run_home_script "$case_dir" fm-tasks-axi.sh "done" task-x1 --pr "$PR" > "$case_dir/out" 2>&1 \
    || fail "done failed: $(cat "$case_dir/out")"
  assert_equals "done" "$(backlog_row_state "$case_dir")" "the row did not close"
  assert_finished "$case_dir" "$PR" "done"
  # A command that does not close the row reaches no Plan write.
  wait_plan_refresh_idle "$case_dir"
  : > "$case_dir/work-axi.log"
  ! run_home_script "$case_dir" fm-tasks-axi.sh "done" no-such-task > /dev/null 2>&1 \
    || fail "closing an unknown row succeeded"
  assert_equals 0 "$(grep -vc "^home list" "$case_dir/work-axi.log")" "a failed close still asked the Plan"
  pass "closing a row by hand passes the answers"
}

test_answered_hold_passes_the_answers() {
  local case_dir
  case_dir=$(plan_case finish-hold scout)
  answer_all "$case_dir"
  run_home_script "$case_dir" fm-captain-hold.sh hold task-x1 --reason "pick one" > "$case_dir/out" 2>&1 \
    || fail "hold failed: $(cat "$case_dir/out")"
  printf 'the first\n' > "$case_dir/decision"
  run_home_script "$case_dir" fm-captain-hold.sh answer task-x1 --decision-file "$case_dir/decision" --source "a test" > "$case_dir/out" 2>&1 \
    || fail "answer failed: $(cat "$case_dir/out")"
  assert_equals "done" "$(backlog_row_state "$case_dir")" "the answered row did not close"
  assert_finished "$case_dir" data/task-x1/report.md "answered hold"
  pass "answering the question that held a finished task passes the answers"
}

test_open_check_leaves_the_task_open_with_one_notice() {
  local case_dir line
  case_dir=$(plan_case open-check ship)
  # Check 4 is explicitly not-met by the worker, so the task stays open.
  printf '1\tmet\tran the list test\n4\tnot-met\tthe page is blank\n' > "$case_dir/data/task-x1/checks.tsv"
  in_plan "$case_dir" run_teardown "$case_dir" > "$case_dir/out" 2>&1 \
    || fail "an open check stopped cleanup: $(cat "$case_dir/out")"
  assert_cleaned "$case_dir" "open check"
  assert_equals merged "$(plan_get "$case_dir" .item.stage)" "the task finished with a not-met check"
  assert_equals "ran the list test" "$(plan_get "$case_dir" '.criteria[0].evidence')" \
    "the proof for the met check was lost"
  assert_equals null "$(plan_get "$case_dir" '.criteria[2].met_at')" "the open check was marked met"
  assert_equals "the page is blank" "$(plan_get "$case_dir" '.criteria[2].evidence')" \
    "the worker's not-met reason was lost"
  assert_equals 1 "$(notices "$case_dir")" "wrong number of notices after cleanup"
  line=$(grep $'\tplan-checks-' "$case_dir/state/.wake-queue")
  assert_contains "$line" "4. The page shows it" "the notice does not name the open check"
  assert_not_contains "$line" "The list loads" "the notice names a met check"

  run_home_script "$case_dir" fm-tasks-axi.sh "done" task-x1 > "$case_dir/out" 2>&1 \
    || fail "a retry with a check open failed: $(cat "$case_dir/out")"
  assert_equals 1 "$(notices "$case_dir")" "a retry repeated the notice"

  answer_all "$case_dir"
  run_home_script "$case_dir" fm-tasks-axi.sh "done" task-x1 > "$case_dir/out" 2>&1 \
    || fail "the corrected retry failed: $(cat "$case_dir/out")"
  assert_equals accepted "$(plan_get "$case_dir" .item.stage)" "the corrected answers did not finish the task"
  pass "a not-met check keeps the task open with one notice, and cleanup finishes"
}

# A merged feature that lacks a document is named, with or without an open check.
test_missing_document_is_said_once() {
  local case_dir open
  for open in none answered unanswered; do
    case_dir=$(plan_case "missing-document-$open" ship)
    : > "$case_dir/data/task-x1/launch-brief.md"
    jq --arg open "$open" '.missingDocuments = [{kind: "test_plan"}]
      | if $open == "none" then .criteria |= map(.met_at = "2026-01-01") else . end' \
      "$case_dir/item.json" > "$case_dir/next.json" && mv "$case_dir/next.json" "$case_dir/item.json"
    [ "$open" != answered ] || answer_all "$case_dir"
    in_plan "$case_dir" run_teardown "$case_dir" >/dev/null 2>"$case_dir/err" || fail "$open: cleanup failed: $(cat "$case_dir/err")"
    assert_contains "$(cat "$case_dir/err")" "without an approved document (test plan)" "$open: cleanup ended without naming the document"
    assert_contains "$(cat "$case_dir/state/.wake-queue")" "work-axi document list task-x1" "$open: the notice does not say where to look"
    assert_equals 1 "$(notices "$case_dir")" "$open: wrong number of notices"
  done
  pass "cleanup of a merged feature names the document it lacks"
}

test_unanswered_check_uses_not_confirmed() {
  local case_dir line stage_line
  case_dir=$(plan_case unanswered-not-confirmed ship)
  # Check 4 is unanswered (empty proof answers nothing), as for a check only
  # visible once live.
  printf '1\tmet\tran the list test\n4\tmet\t\n' > "$case_dir/data/task-x1/checks.tsv"
  in_plan "$case_dir" run_teardown "$case_dir" > "$case_dir/out" 2>&1 \
    || fail "unanswered check stopped cleanup: $(cat "$case_dir/out")"
  assert_cleaned "$case_dir" "unanswered not-confirmed"
  assert_equals accepted "$(plan_get "$case_dir" .item.stage)" "an unanswered check held the task open"
  assert_equals "$PR" "$(plan_get "$case_dir" .item.evidence)" "wrong finish evidence"
  assert_equals "ran the list test" "$(plan_get "$case_dir" '.criteria[0].evidence')" \
    "the proof for the met check was lost"
  assert_equals null "$(plan_get "$case_dir" '.criteria[2].met_at')" "the unanswered check was marked met"
  assert_equals null "$(plan_get "$case_dir" '.criteria[2].evidence')" \
    "the unanswered check stored a failure reason"
  stage_line=$(grep '^stage task-x1 ' "$case_dir/work-axi.log")
  assert_contains "$stage_line" "--met 1=ran the list test" "met check flag missing"
  assert_contains "$stage_line" "--not-confirmed 4" "unanswered check did not use --not-confirmed <n>"
  assert_not_contains "$stage_line" "--not-met" "unanswered check used --not-met"
  assert_equals 1 "$(notices "$case_dir")" "wrong number of notices after cleanup"
  line=$(grep $'\tplan-checks-' "$case_dir/state/.wake-queue")
  assert_contains "$line" "4. The page shows it" "the notice does not name the open check"
  assert_not_contains "$line" "The list loads" "the notice names a met check"
  pass "with --not-confirmed available, an unanswered check stays open with no reason and the task finishes"
}

test_worker_not_met_and_met_preserved_with_not_confirmed() {
  local case_dir stage_line
  case_dir=$(plan_case mixed-answers-not-confirmed ship)
  cat > "$case_dir/item.json" <<'JSON'
{"item":{"key":"task-x1","level":"task","stage":"merged","closed_as":null},"home":{"name":"Main"},
 "criteria":[{"position":1,"text":"The list loads","met_at":null,"evidence":null},
             {"position":2,"text":"Already seen","met_at":"2026-01-01","evidence":"before"},
             {"position":3,"text":"The button works","met_at":null,"evidence":null},
             {"position":4,"text":"The page\nshows it","met_at":null,"evidence":null}]}
JSON
  # Check 1 is met, check 3 is explicitly not-met, check 4 is unanswered.
  printf '1\tmet\tran the list test\n3\tnot-met\tbutton returned 500\n' > "$case_dir/data/task-x1/checks.tsv"
  in_plan "$case_dir" run_teardown "$case_dir" > "$case_dir/out" 2>&1 \
    || fail "mixed answers stopped cleanup: $(cat "$case_dir/out")"
  assert_cleaned "$case_dir" "mixed answers"
  assert_equals merged "$(plan_get "$case_dir" .item.stage)" "a worker not-met check still let the task finish"
  assert_equals "ran the list test" "$(plan_get "$case_dir" '.criteria[0].evidence')" \
    "met check proof was lost"
  assert_equals null "$(plan_get "$case_dir" '.criteria[2].met_at')" "not-met check was marked met"
  assert_equals "button returned 500" "$(plan_get "$case_dir" '.criteria[2].evidence')" \
    "not-met reason was not stored"
  assert_equals null "$(plan_get "$case_dir" '.criteria[3].met_at')" "unanswered check was marked met"
  assert_equals null "$(plan_get "$case_dir" '.criteria[3].evidence')" \
    "unanswered check stored a reason"
  stage_line=$(grep '^stage task-x1 ' "$case_dir/work-axi.log")
  assert_contains "$stage_line" "--met 1=ran the list test" "met check flag missing"
  assert_contains "$stage_line" "--not-met 3=button returned 500" "worker not-met flag missing"
  assert_contains "$stage_line" "--not-confirmed 4" "unanswered check did not use --not-confirmed <n>"
  assert_not_contains "$stage_line" "the worker gave no answer for this check" \
    "unanswered check fell back to synthetic not-met text"
  pass "with --not-confirmed available, met keeps --met, worker not-met keeps --not-met, and unanswered uses --not-confirmed"
}

test_older_work_axi_without_not_confirmed_keeps_not_met_fallback() {
  local case_dir stage_line
  case_dir=$(plan_case older-no-not-confirmed ship)
  : > "$case_dir/no-not-confirmed"
  printf '1\tmet\tran the list test\n4\tmet\t\n' > "$case_dir/data/task-x1/checks.tsv"
  in_plan "$case_dir" run_teardown "$case_dir" > "$case_dir/out" 2>&1 \
    || fail "older work-axi without --not-confirmed stopped cleanup: $(cat "$case_dir/out")"
  assert_cleaned "$case_dir" "older without not-confirmed"
  assert_equals merged "$(plan_get "$case_dir" .item.stage)" "older work-axi moved the stage on an unanswered check"
  assert_equals "ran the list test" "$(plan_get "$case_dir" '.criteria[0].evidence')" \
    "met check proof was lost on older work-axi"
  assert_equals null "$(plan_get "$case_dir" '.criteria[2].met_at')" "unanswered check was marked met on older work-axi"
  assert_equals "the worker gave no answer for this check" "$(plan_get "$case_dir" '.criteria[2].evidence')" \
    "older work-axi did not keep the previous not-met reason"
  stage_line=$(grep '^stage task-x1 ' "$case_dir/work-axi.log")
  assert_contains "$stage_line" "--met 1=ran the list test" "met check flag missing on older work-axi"
  assert_contains "$stage_line" "--not-met 4=the worker gave no answer for this check" \
    "older work-axi did not fall back to --not-met with the previous text"
  assert_not_contains "$stage_line" "--not-confirmed" "older work-axi was passed --not-confirmed"
  assert_equals 1 "$(notices "$case_dir")" "wrong number of notices on older work-axi"
  pass "an older work-axi without --not-confirmed keeps the previous --not-met fallback"
}

test_refusal_and_unreadable_plan_never_stop_cleanup() {
  local mode case_dir
  for mode in refuse plan-down; do
    case_dir=$(plan_case "never-stops-$mode" ship)
    answer_all "$case_dir"
    : > "$case_dir/$mode"
    jq '.item.needs_approval = 1' "$case_dir/item.json" > "$case_dir/item" && mv "$case_dir/item" "$case_dir/item.json"
    in_plan "$case_dir" run_teardown "$case_dir" > "$case_dir/out" 2>&1 \
      || fail "$mode stopped cleanup: $(cat "$case_dir/out")"
    assert_cleaned "$case_dir" "$mode"
    assert_equals merged "$(plan_get "$case_dir" .item.stage)" "$mode moved the task"
    assert_equals 1 "$(notices "$case_dir")" "$mode: wrong number of notices"
    [ "$mode" != refuse ] || {
      assert_equals 1 "$(stage_calls "$case_dir")" "a refusal was retried in a loop"
      assert_grep "the Plan says no" "$case_dir/state/.wake-queue" "the notice lost the Plan's reason"
      assert_grep "work-axi ask task-x1 --key <new-key> --needs approval" "$case_dir/state/.wake-queue" \
        "the notice does not say how to get the missing approval"
    }
  done
  pass "a refusal or an unreadable Plan never stops cleanup and is told once"
}

test_old_tool_says_so_once_per_home() {
  local case_dir
  case_dir=$(plan_case old-tool ship)
  answer_all "$case_dir"
  : > "$case_dir/old-tool"
  in_plan "$case_dir" run_teardown "$case_dir" > "$case_dir/out" 2>&1 \
    || fail "an old work-axi stopped cleanup: $(cat "$case_dir/out")"
  run_home_script "$case_dir" fm-tasks-axi.sh "done" task-x1 > "$case_dir/out" 2>&1 \
    || fail "done failed with an old work-axi: $(cat "$case_dir/out")"
  assert_cleaned "$case_dir" "old tool"
  assert_equals 0 "$(stage_calls "$case_dir")" "an old work-axi was asked to take the answers"
  assert_equals 1 "$(notices "$case_dir")" "an old work-axi was not named exactly once"
  pass "a work-axi without the options behaves as before and is named once"
}

test_home_without_the_plan_gets_nothing_new() {
  local mode case_dir sans
  for mode in missing-tool unlisted-home foreign-item; do
    case_dir=$(plan_case "silent-$mode" ship)
    answer_all "$case_dir"
    sans=$PATH
    case "$mode" in
      missing-tool) rm "$case_dir/fakebin/work-axi"; sans=$(fm_test_base_path_sans "$PATH" work-axi) ;;
      unlisted-home) printf '{"fleetHomes": []}\n' > "$case_dir/qd/config.json" ;;
      foreign-item) sed -i.bak 's/"Main"/"Other"/' "$case_dir/item.json" ;;
    esac
    FM_TEARDOWN_TEST_PATH=$sans in_plan "$case_dir" run_teardown "$case_dir" > "$case_dir/out" 2>&1 \
      || fail "$mode: cleanup failed: $(cat "$case_dir/out")"
    assert_cleaned "$case_dir" "$mode"
    assert_equals 0 "$(stage_calls "$case_dir")" "$mode: the Plan was written"
    assert_equals 0 "$(notices "$case_dir")" "$mode: a notice was sent"
    assert_not_contains "$(cat "$case_dir/out")" "plan-checks" "$mode: cleanup said something new"
    [ "$mode" != unlisted-home ] || assert_absent "$case_dir/work-axi.log" "an unlisted home called the Plan"
  done
  pass "a home or task outside the Plan gets no call, message, or failure"
}

test_forced_cleanup_of_a_merged_ship_passes_the_answers() {
  local case_dir
  case_dir=$(plan_case forced-merged ship)
  answer_all "$case_dir"
  in_plan "$case_dir" run_teardown "$case_dir" --force > "$case_dir/out" 2>&1 \
    || fail "forced cleanup failed: $(cat "$case_dir/out")"
  assert_cleaned "$case_dir" "forced merged"
  assert_finished "$case_dir" "$PR" "forced merged"
  pass "a forced cleanup of merged work still passes the answers"
}

test_replay_remembers_a_forced_discard() {
  local case_dir
  case_dir=$(plan_case discarded-replay ship)
  answer_all "$case_dir"
  printf 'pr=https://github.com/example/repo/pull/8\n' >> "$case_dir/state/task-x1.meta"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$case_dir/fakebin/gh"
  cat > "$case_dir/fakebin/tasks-axi" <<SH
#!/usr/bin/env bash
[ "\$1" != done ] || [ ! -e "$case_dir/close-fails" ] || { echo "error: disk full" >&2; exit 1; }
exec "$(command -v tasks-axi)" "\$@"
SH
  chmod +x "$case_dir/fakebin/gh" "$case_dir/fakebin/tasks-axi"
  : > "$case_dir/close-fails"
  ! in_plan "$case_dir" run_teardown "$case_dir" --force > "$case_dir/out" 2>&1 \
    || fail "the interrupted close reported success"
  assert_present "$case_dir/state/task-x1.backlog-close" "no pending close was left to replay"
  rm "$case_dir/close-fails"
  # shellcheck disable=SC2016 # The inner shell expands its own arguments.
  in_plan "$case_dir" env PATH="$case_dir/fakebin:$PATH" bash -c '
    . "$1/bin/fm-tasks-axi-lib.sh"; . "$1/bin/fm-backlog-transition-lib.sh"
    fm_backlog_close_marker_replay "$2/state" "$2/state/task-x1.backlog-close" "$2/data" \
      || { printf "%s\n" "$FM_BACKLOG_TRANSITION_ERROR"; exit 1; }
  ' _ "$ROOT" "$case_dir" > "$case_dir/out" 2>&1 || fail "the replay failed: $(cat "$case_dir/out")"
  assert_cleaned "$case_dir" "discarded replay"
  assert_equals 0 "$(stage_calls "$case_dir")" "a replayed discard was reported as finished"
  assert_equals 0 "$(notices "$case_dir")" "a replayed discard sent a notice"
  pass "a forced discard of unverified work stays discarded across a replay"
}

test_done_as_discarded_passes_nothing() {
  local case_dir
  case_dir=$(plan_case done-discarded ship)
  answer_all "$case_dir"
  run_home_script "$case_dir" fm-tasks-axi.sh "done" task-x1 --note discarded > "$case_dir/out" 2>&1 \
    || fail "done failed: $(cat "$case_dir/out")"
  assert_equals 0 "$(stage_calls "$case_dir")" "discarded work was reported as finished"
  assert_equals 0 "$(notices "$case_dir")" "discarded work sent a notice"
  pass "closing a row as discarded passes no answers"
}

test_answer_on_a_never_started_task_passes_nothing() {
  local case_dir started
  for started in 0 1; do
    case_dir=$(plan_case "declined-$started" scout)
    rm "$case_dir/data/task-x1/report.md"
    [ "$started" = 0 ] || printf 'brief\n' > "$case_dir/data/task-x1/launch-brief.md"
    run_home_script "$case_dir" fm-captain-hold.sh hold task-x1 --reason "pick one" > "$case_dir/out" 2>&1 \
      || fail "hold failed: $(cat "$case_dir/out")"
    printf 'no\n' > "$case_dir/decision"
    run_home_script "$case_dir" fm-captain-hold.sh answer task-x1 --decision-file "$case_dir/decision" --source "a test" > "$case_dir/out" 2>&1 \
      || fail "answer failed: $(cat "$case_dir/out")"
    assert_equals "done" "$(backlog_row_state "$case_dir")" "the answered row did not close"
    assert_equals "$started" "$(stage_calls "$case_dir")" "started=$started: wrong Plan writes"
    assert_equals "$started" "$(notices "$case_dir")" "started=$started: wrong notices"
  done
  pass "answering a task no worker was started on passes nothing"
}

test_superseded_task_passes_nothing() {
  local case_dir id
  case_dir=$(plan_case superseded scout)
  answer_all "$case_dir"
  tasks-axi update task-x1 --kind captain --file "$case_dir/data/backlog.md" >/dev/null
  tasks-axi add task-next "the newer question" --kind captain --file "$case_dir/data/backlog.md" >/dev/null
  for id in task-x1 task-next; do
    run_home_script "$case_dir" fm-captain-hold.sh hold "$id" --reason "pick one" > "$case_dir/out" 2>&1 \
      || fail "hold failed: $(cat "$case_dir/out")"
  done
  run_home_script "$case_dir" fm-captain-hold.sh supersede task-x1 --by task-next > "$case_dir/out" 2>&1 \
    || fail "supersede failed: $(cat "$case_dir/out")"
  assert_equals "done" "$(backlog_row_state "$case_dir")" "the superseded row did not close"
  assert_equals 0 "$(stage_calls "$case_dir")" "a superseded task was reported as finished"
  assert_equals 0 "$(notices "$case_dir")" "a superseded task sent a notice"
  pass "superseding a task passes no answers"
}

test_pr_settlement_passes_answers_only_when_merged() {
  local state case_dir url=https://github.com/example/repo/pull/7
  for state in closed merged; do
    case_dir=$(plan_case "settle-$state" ship)
    answer_all "$case_dir"
    : > "$case_dir/config/hold-pr-settle"
    run_home_script "$case_dir" fm-captain-hold.sh hold task-x1 --reason "waits on the PR" > "$case_dir/out" 2>&1 \
      || fail "hold failed: $(cat "$case_dir/out")"
    run_home_script "$case_dir" fm-captain-hold.sh pr-policy task-x1 "$url" terminal close > "$case_dir/out" 2>&1 \
      || fail "policy failed: $(cat "$case_dir/out")"
    jq -n --arg url "$url" --arg state "$state" '
      {schema:"fm-contributions.v1",task:"task-x1",records:[{
        url:$url,kind:"pr",checked_at:"2026-01-02T00:00:00Z",error:null,pending:[],seen:[],verdict:null,
        observation:{head:("a" * 40),state:$state,draft:false,mergeable:"unknown",
          review_decision:"",can_merge:false,checks:[],reviews:[],events:[]}}]}' \
      > "$case_dir/data/task-x1/contributions.json"
    run_home_script "$case_dir" fm-captain-hold.sh settle-pr task-x1 "$url" > "$case_dir/out" 2>&1 \
      || fail "settlement failed: $(cat "$case_dir/out")"
    assert_equals "done" "$(backlog_row_state "$case_dir")" "$state: the row did not close"
    if [ "$state" = merged ]; then
      assert_equals accepted "$(plan_get "$case_dir" .item.stage)" "merged: the task did not finish"
    else
      assert_equals 0 "$(stage_calls "$case_dir")" "a rejected PR was reported as finished"
      assert_equals 0 "$(notices "$case_dir")" "a rejected PR sent a notice"
    fi
  done
  pass "a PR settlement passes the answers only for a merged PR"
}

test_discarded_work_proves_nothing() {
  local case_dir
  case_dir=$(plan_case discarded scout)
  answer_all "$case_dir"
  in_plan "$case_dir" run_teardown "$case_dir" --force > "$case_dir/out" 2>&1 \
    || fail "forced cleanup failed: $(cat "$case_dir/out")"
  assert_equals 0 "$(stage_calls "$case_dir")" "discarded work was reported to the Plan as finished"
  pass "discarding a task passes no answers"
}

test_notice_keeps_caller_globals_and_targets_given_state() {
  local case_dir other_state target_state out
  case_dir=$(make_case notice-globals)
  other_state="$case_dir/other-state"
  target_state="$case_dir/target-state"
  mkdir -p "$other_state" "$target_state"
  # shellcheck disable=SC2016 # The inner shell expands its own variables.
  out=$(bash -u -e -c '
    STATE="$2"
    FM_HOME="$3/other-home"
    FM_WAKE_QUEUE="$2/.wake-queue"
    FM_WAKE_QUEUE_LOCK="$2/.wake-queue.lock"
    . "$1/bin/fm-plan-checks-lib.sh"
    fm_plan_checks_notice "$4" task-1 "first notice"
    [ "$STATE" = "$2" ] || { echo "STATE changed: $STATE"; exit 1; }
    [ "$FM_HOME" = "$3/other-home" ] || { echo "FM_HOME changed: $FM_HOME"; exit 1; }
    [ "$FM_WAKE_QUEUE" = "$2/.wake-queue" ] || { echo "FM_WAKE_QUEUE changed: $FM_WAKE_QUEUE"; exit 1; }
    [ "$FM_WAKE_QUEUE_LOCK" = "$2/.wake-queue.lock" ] || { echo "FM_WAKE_QUEUE_LOCK changed: $FM_WAKE_QUEUE_LOCK"; exit 1; }
    # Call again now that fm-wake-lib.sh is already loaded for this shell.
    fm_plan_checks_notice "$4" task-2 "second notice"
    [ "$STATE" = "$2" ] || { echo "STATE changed on second call: $STATE"; exit 1; }
  ' _ "$ROOT" "$other_state" "$case_dir" "$target_state" 2>&1) \
    || fail "notice altered caller globals: $out"
  assert_absent "$other_state/.wake-queue" "notice leaked into the caller's state queue"
  assert_equals 2 "$(count_lines $'\tcheck\tplan-checks-' "$target_state/.wake-queue")" \
    "both notices did not land in the requested state queue"
  pass "recording a Plan notice keeps caller globals intact and writes to the given state dir"
}

test_parked_job_goes_back_to_planned
test_parked_job_keeps_a_stage_that_still_holds
test_park_survives_an_unreachable_plan
test_finished_parked_job_names_its_open_checks_once
test_ship_and_scout_cleanup_pass_the_answers
test_replayed_close_passes_the_answers
test_done_command_passes_the_answers
test_answered_hold_passes_the_answers
test_open_check_leaves_the_task_open_with_one_notice
test_missing_document_is_said_once
test_unanswered_check_uses_not_confirmed
test_worker_not_met_and_met_preserved_with_not_confirmed
test_older_work_axi_without_not_confirmed_keeps_not_met_fallback
test_refusal_and_unreadable_plan_never_stop_cleanup
test_old_tool_says_so_once_per_home
test_home_without_the_plan_gets_nothing_new
test_discarded_work_proves_nothing
test_forced_cleanup_of_a_merged_ship_passes_the_answers
test_replay_remembers_a_forced_discard
test_done_as_discarded_passes_nothing
test_answer_on_a_never_started_task_passes_nothing
test_superseded_task_passes_nothing
test_pr_settlement_passes_answers_only_when_merged
test_notice_keeps_caller_globals_and_targets_given_state
