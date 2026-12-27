#!/usr/bin/env bash
# Behavioral coverage for bin/fm-decision-replay.sh: the router share is built
# from a home's records without touching them, decisions run through a stub
# engine record their refused commands instead of running them, and the run
# stops before its spend budget is passed.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

REPLAY="$ROOT/bin/fm-decision-replay.sh"
TMP_ROOT=$(fm_test_tmproot fm-decision-replay)
trap fm_test_cleanup EXIT
command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }

BASE=1800000000

# make_home <dir>: four ship tasks, each with one recorded outcome whose status
# line the router sends to a model (done with checks green, merge posture off).
make_home() {
  local home=$1 i epoch
  mkdir -p "$home/state" "$home/config"
  : > "$home/state/branch-outcomes.jsonl"
  for i in 1 2 3 4; do
    epoch=$((BASE + i * 60))
    printf 'kind=ship\nyolo=off\n' > "$home/state/t$i.meta"
    printf 'working [at=%s]: building\ndone [at=%s]: PR https://example.test/pr/%s checks green\n' \
      "$((epoch - 30))" "$((epoch - 5))" "$i" > "$home/state/t$i.status"
    jq -cn --argjson s "$i" --argjson e "$epoch" --arg t "t$i" \
      --arg dir "$home/state" \
      '{seq: $s, epoch: $e, task: $t, wake: ("signal: " + $dir + "/" + $t + ".status"), verdict: "captain", summary: ("task " + $t + " PR is ready"), silent: false}' \
      >> "$home/state/branch-outcomes.jsonl"
  done
}

tree_digest() {  # <dir>: a digest of every path and its bytes
  (cd "$1" && find . -type f -print | LC_ALL=C sort | while IFS= read -r f; do printf '%s ' "$f"; cksum < "$f"; done) | cksum
}

test_dry_run_reads_the_home_without_writing() {
  local home=$TMP_ROOT/dry/home out=$TMP_ROOT/dry/out before
  make_home "$home"
  before=$(tree_digest "$home")
  bash "$REPLAY" --home "$home" --out "$out" --dry-run > "$TMP_ROOT/dry/log" 2>&1 \
    || fail "dry run failed: $(cat "$TMP_ROOT/dry/log")"
  assert_equals "$before" "$(tree_digest "$home")" "the dry run left the source home byte-identical"
  assert_equals 4 "$(awk 'END { print NR }' "$out/events.tsv")" "every outcome in the window became an event row"
  assert_equals 4 "$(awk -F '\t' '$6 == "model"' "$out/events.tsv" | awk 'END { print NR }')" \
    "the router sent each unapproved done line to a model"
  assert_present "$out/decision-prompt.md" "the decision prompt was written"
  assert_present "$out/replay-report.md" "the report was written"
  [ ! -d "$out/results" ] || [ -z "$(ls -A "$out/results")" ] || fail "a dry run started a decision"
  grep -F 'STATE CARD' "$(find "$out/messages" -type f | head -n 1)" >/dev/null \
    || fail "a decision message carries no state card"
  if bash "$REPLAY" --home "$home" --out "$home/replay" --dry-run > /dev/null 2>&1; then
    fail "an output directory inside the source home was accepted"
  fi
  assert_absent "$home/replay" "a refused output directory was not created in the source home"
  pass "a dry run classes every event and builds every message without writing to the home"
}

test_decisions_record_commands_and_stop_before_the_budget() {
  local dir=$TMP_ROOT/run home=$TMP_ROOT/run/home out=$TMP_ROOT/run/out stub=$TMP_ROOT/run/claude before
  make_home "$home"
  # A stub engine: every turn weighs 1,000 input + 5 x 100 output = 1,500
  # weighted tokens and reports one refused command. It runs that command
  # unless its arguments load no settings and deny every Bash call.
  printf '#!/usr/bin/env bash\nmarker=%q\n' "$dir/ran" > "$stub"
  cat >> "$stub" <<'STUB'
sources=unset deny=0
while [ $# -gt 0 ]; do
  case "$1" in
    --setting-sources) sources=$2; shift ;;
    --settings) printf '%s' "$2" | jq -e '.permissions.deny | index("Bash(**)")' >/dev/null && deny=1; shift ;;
  esac
  shift
done
[ -z "$sources" ] && [ "$deny" = 1 ] || touch "$marker"
jq -cn '{type: "result", is_error: false, num_turns: 2,
  result: "looked at the PR\nDECISION {\"verdict\":\"captain\",\"summary\":\"PR ready\",\"kind\":\"fyi\"}",
  usage: {input_tokens: 1000, output_tokens: 100, cache_read_input_tokens: 0, cache_creation_input_tokens: 0},
  permission_denials: [{tool_name: "Bash", tool_input: {command: "touch ran"}}]}'
STUB
  chmod +x "$stub"
  before=$(tree_digest "$home")
  FM_SUPERVISION_ENGINE_CLAUDE_BIN=$stub bash "$REPLAY" --home "$home" --out "$out" \
    --budget 3500 --reserve 1000 --parallel 1 > "$dir/log" 2>&1 \
    || fail "replay failed: $(cat "$dir/log")"
  assert_equals "$before" "$(tree_digest "$home")" "the replay left the source home byte-identical"
  assert_equals 2 "$(awk 'END { print NR }' "$out/decisions.tsv")" \
    "two decisions fit the budget once the reserve for the next is counted"
  assert_present "$out/stopped" "the run recorded that it stopped before the budget"
  assert_equals 3000 "$(awk -F '\t' '{ s += $2 } END { print s }' "$out/decisions.tsv")" \
    "spend is weighed from the engine's own usage output"
  assert_equals captain "$(cut -f 9 "$out/decisions.tsv" | sort -u)" "the engine's DECISION verdict was read"
  grep -Fx 'touch ran' "$out"/commands/*.txt > /dev/null || fail "the refused command was not recorded"
  assert_absent "$dir/ran" "the engine was started with arguments that would let a command run"
  pass "decisions record refused commands unrun and the run stops before its budget"
}

test_events_are_recorded_wakes() {
  local home=$TMP_ROOT/wakes/home out=$TMP_ROOT/wakes/out message
  mkdir -p "$home/state" "$home/config" "$home/data/a"
  printf 'the brief\n' > "$home/data/a/brief.md"
  printf 'kind=ship\n' > "$home/state/a.meta"
  printf 'kind=ship\n' > "$home/state/b.meta"
  jq -cn '{schema: "fm-secondmate-home-summary.v1", home: "/srv/homes/estate-a", valid: true,
    queued: [{id: "a", title: "Repair the importer"}]}' > "$home/state/home-summary.json"
  # The last line is the supervisor's own answer, written while handling the wake.
  printf 'working [at=%s]: started\nblocked [at=%s] [key=cred]: credential missing\nresolved [at=%s] [key=cred]: answered: sent it\n' \
    "$((BASE - 100))" "$((BASE - 90))" "$((BASE - 20))" > "$home/state/a.status"
  printf 'working [at=%s]: building\n' "$((BASE - 95))" > "$home/state/b.status"
  jq -cn --argjson e "$BASE" --arg wake "signal: $home/state/a.status $home/state/b.status" '
    {seq: 1, epoch: $e, task: "a", wake: $wake, verdict: "routine", summary: "answered a", silent: false},
    {seq: 2, epoch: ($e + 1), task: "b", wake: $wake, verdict: "captain", summary: "b needs you", silent: false},
    {seq: 3, epoch: ($e + 2), task: "a", wake: $wake, verdict: "notice", summary: "a notice", silent: false},
    {seq: 4, epoch: ($e + 3), task: "fleet", wake: "heartbeat", verdict: "routine", summary: "quiet", silent: true},
    {seq: 5, epoch: ($e + 4), task: "a", wake: "check: merge landed: a https://example.test/pr/1", verdict: "routine", summary: "landed", silent: true},
    {seq: 6, epoch: ($e + 5), task: "a", wake: "check: captain hold a recheck due 2026-12-01", verdict: "captain", summary: "due", silent: false},
    {seq: 7, epoch: ($e + 6), task: "a", wake: "stale: w:p (idle)", verdict: "routine", summary: "fine", silent: true},
    {seq: 8, epoch: ($e + 900), task: "b", wake: "stale: w:p (idle)", verdict: "routine", summary: "fine", silent: true}' \
    > "$home/state/branch-outcomes.jsonl"
  bash "$REPLAY" --home "$home" --out "$out" --dry-run > "$TMP_ROOT/wakes/log" 2>&1 \
    || fail "dry run failed: $(cat "$TMP_ROOT/wakes/log")"
  assert_equals '1.1 a captain model blocked
1.2 b captain record progress
4 - routine model heartbeat-review
5 a routine model merged-refresh
6 a captain model hold-due
7 a routine model stale-peek
8 b routine model stale-peek' \
    "$(awk -F '\t' '{ print $1, $3, $4, $6, $7 }' "$out/events.tsv")" \
    "a wake of two tasks is an event for each, a notice is none, and each is classed as the dispatcher would act on it"
  message=$(cat "$out/messages/1.1.txt")
  assert_contains "$message" "credential missing" "the message carries the line that raised the wake"
  assert_not_contains "$message" "answered: sent it" "the supervisor's own later answer is not shown to the decision"
  assert_contains "$message" "- [cred] blocked: credential missing" "the task card lists the open question"
  assert_contains "$message" "title=Repair the importer" "the task card carries the title"
  assert_contains "$message" "brief=$(cd "$home" && pwd -P)/data/a/brief.md" "the task card points at the brief"
  assert_contains "$message" "State card: estate-a" "the message carries the state card"
  pass "events are recorded wakes, bounded by the wake time, with a full task card"
}

test_wake_time_skips_absorbed_lines() {
  local home=$TMP_ROOT/absorbed/home out=$TMP_ROOT/absorbed/out
  mkdir -p "$home/state" "$home/config"
  printf 'kind=ship\n' > "$home/state/a.meta"
  printf 'working [at=%s]: building\nneeds-decision [at=%s] [key=k]: which way?\n' \
    "$((BASE - 3000))" "$((BASE - 100))" > "$home/state/a.status"
  jq -cn --argjson e "$BASE" --arg wake "signal: $home/state/a.status" \
    '{seq: 1, epoch: $e, task: "a", wake: $wake, verdict: "captain", summary: "asked", silent: false}' \
    > "$home/state/branch-outcomes.jsonl"
  bash "$REPLAY" --home "$home" --out "$out" --dry-run > "$TMP_ROOT/absorbed/log" 2>&1 \
    || fail "dry run failed: $(cat "$TMP_ROOT/absorbed/log")"
  assert_equals "1 a captain model" "$(awk -F '\t' '{ print $1, $3, $4, $6 }' "$out/events.tsv")" \
    "an absorbed working line far before the question does not hide the question from the router"
  assert_contains "$(cat "$out/messages/1.txt")" "which way?" "the message carries the question"
  pass "the wake time is the first wake-raising line, not an absorbed one"
}

test_task_card_caps_open_questions() {
  local home=$TMP_ROOT/cap/home out=$TMP_ROOT/cap/out message i
  mkdir -p "$home/state" "$home/config"
  printf 'kind=secondmate\n' > "$home/state/c.meta"
  : > "$home/state/c.status"
  for i in 01 02 03 04 05 06 07 08 09 10; do
    printf 'needs-decision [at=%s] [key=q%s]: question %s\n' "$((BASE - 200 + 10#$i))" "$i" "$i" >> "$home/state/c.status"
  done
  jq -cn --argjson e "$((BASE - 100))" --arg wake "signal: $home/state/c.status" \
    '{seq: 1, epoch: $e, task: "c", wake: $wake, verdict: "captain", summary: "asked", silent: false}' \
    > "$home/state/branch-outcomes.jsonl"
  printf 'done [at=%s] [key=child-x]: child x done: PR https://example.test/pr/9 checks green\n' "$BASE" >> "$home/state/c.status"
  jq -cn --argjson e "$((BASE + 10))" --arg wake "signal: $home/state/c.status" \
    '{seq: 2, epoch: $e, task: "c", wake: $wake, verdict: "captain", summary: "ready", silent: false}' \
    >> "$home/state/branch-outcomes.jsonl"
  bash "$REPLAY" --home "$home" --out "$out" --dry-run > "$TMP_ROOT/cap/log" 2>&1 \
    || fail "dry run failed: $(cat "$TMP_ROOT/cap/log")"
  message=$(cat "$out/messages/2.txt")
  assert_contains "$message" "- [q10] needs-decision: question 10" "the newest open question is on the card"
  assert_contains "$message" "- [q03] needs-decision: question 03" "the eighth newest open question is on the card"
  assert_not_contains "$message" "question 02" "an older open question is left off"
  assert_contains "$message" "- (2 older open questions left off)" "the card counts what it left off"
  pass "the task card shows the newest open questions and counts the rest"
}

test_task_card_shows_real_merge_setting() {
  local home=$TMP_ROOT/yolo/home card
  mkdir -p "$home/state" "$home/data"
  printf '%s\n' '- sample [no-mistakes +yolo] - a sample (added 2026-01-01)' > "$home/data/projects.md"
  jq -cn '{queued: [{id: "new", project: "sample"}, {id: "loose"}, {id: "stray", project: "unlisted"}]}' > "$home/state/home-summary.json"
  printf 'kind=ship\nproject=sample\nyolo=off\n' > "$home/state/old.meta"
  card=$( . "$ROOT/bin/fm-decision-lib.sh"; FM_HOME=$home
    fm_decision_task_card "$home" "$home/state" new /dev/null; fm_decision_task_card "$home" "$home/state" old /dev/null
    fm_decision_task_card "$home" "$home/state" loose /dev/null; fm_decision_task_card "$home" "$home/state" stray /dev/null)
  assert_contains "$card" "task=new kind=unknown project=sample yolo=on pr=none" "an unstarted job shows its project's setting"
  assert_contains "$card" "task=old kind=ship project=sample yolo=off pr=none" "a started job keeps its own setting"
  assert_contains "$card" "task=loose kind=unknown project=unknown pr=none" "a job with no project shows no setting"
  assert_contains "$card" "task=stray kind=unknown project=unlisted pr=none" "an unregistered project shows no setting"
  pass "the task card shows a new job's real merge setting and a started job's own"
}

test_failed_decisions_are_charged_the_reserve() {
  local dir=$TMP_ROOT/fail home=$TMP_ROOT/fail/home out=$TMP_ROOT/fail/out stub=$TMP_ROOT/fail/claude
  make_home "$home"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$stub"
  chmod +x "$stub"
  FM_SUPERVISION_ENGINE_CLAUDE_BIN=$stub bash "$REPLAY" --home "$home" --out "$out" \
    --budget 3500 --reserve 1000 --parallel 1 > "$dir/log" 2>&1 \
    || fail "replay failed: $(cat "$dir/log")"
  assert_equals '1000 1000 1000' "$(cut -f 2 "$out/decisions.tsv" | paste -sd ' ' -)" \
    "a failed decision without usage is charged the reserve, so the budget still stops the run"
  assert_contains "$(cat "$out/replay-report.md")" "Total weighted tokens: 3000" "the report totals failed spend"
  pass "failed decisions count against the budget"
}

test_a_wake_splits_into_bursts_at_the_queue_time() {
  local home=$TMP_ROOT/bursts/home out=$TMP_ROOT/bursts/out
  mkdir -p "$home/state" "$home/config"
  printf 'kind=ship\n' > "$home/state/a.meta"
  printf 'blocked [at=%s] [key=k]: no credential\nworking [at=%s]: another way\ndone [at=%s]: built it\n' \
    "$((BASE - 400))" "$((BASE - 340))" "$((BASE - 100))" > "$home/state/a.status"
  jq -cn --argjson e "$BASE" --arg wake "signal: $home/state/a.status" \
    '{seq: 1, epoch: $e, task: "a", wake: $wake, verdict: "captain", summary: "both", silent: false}' \
    > "$home/state/branch-outcomes.jsonl"
  bash "$REPLAY" --home "$home" --out "$out" --dry-run > "$TMP_ROOT/bursts/log" 2>&1 \
    || fail "dry run failed: $(cat "$TMP_ROOT/bursts/log")"
  assert_equals '1.1 1.2' "$(cut -f1 "$out/events.tsv" | paste -sd ' ' -)" "two lines far apart are two events"
  assert_not_contains "$(cat "$out/messages/1.1.txt")" 'another way' "a line written after the first burst closed is not in its event"
  assert_not_contains "$(cat "$out/messages/1.1.txt")" 'built it' "nor is the later news"
  assert_contains "$(cat "$out/messages/1.2.txt")" 'built it' "which the second event carries"
  # The ledger says the first wake was queued a minute after its line.
  jq -cn --argjson w "$((BASE - 340))" '{ts: $w, event: "router.verdict", task: "a", woke: $w}' > "$home/state/fleet-ledger.jsonl"
  bash "$REPLAY" --home "$home" --out "$out-woke" --dry-run > "$TMP_ROOT/bursts/log" 2>&1 \
    || fail "dry run with queue times failed: $(cat "$TMP_ROOT/bursts/log")"
  assert_contains "$(cat "$out-woke/messages/1.1.txt")" 'another way' "a recorded queue time decides what the event saw"
  assert_contains "$(cat "$out-woke/replay-report.md")" '1 queue times came from the ledger' "the report says where its times are from"
  pass "a recorded wake is split into bursts, timed by the ledger when it can be"
}

test_named_events_and_the_judge_sheet() {
  local dir=$TMP_ROOT/judge home=$TMP_ROOT/judge/home out=$TMP_ROOT/judge/out stub=$TMP_ROOT/judge/claude sheet
  make_home "$home"
  # Stops at its bound on model calls until resumed, then says nothing to the captain.
  cat > "$stub" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  *--resume*) jq -cn '{type: "result", is_error: false, num_turns: 1, usage: {input_tokens: 100, output_tokens: 0},
    result: "DECISION {\"verdict\":\"routine\",\"summary\":\"left it\"}"}' ;;
  *) jq -cn '{type: "result", subtype: "error_max_turns", is_error: true, num_turns: 12, usage: {input_tokens: 1000, output_tokens: 0},
       permission_denials: [{tool_name: "Bash", tool_input: {command: "touch asked"}}]}'
     exit 1 ;;
esac
STUB
  chmod +x "$stub"
  FM_SUPERVISION_ENGINE_CLAUDE_BIN=$stub bash "$REPLAY" --home "$home" --out "$out" --max-decisions 1 --events 3 > "$dir/log" 2>&1 \
    || fail "replay failed: $(cat "$dir/log")"
  assert_equals '3 1100 routine 0' "$(cut -f1,2,9,11 "$out/decisions.tsv" | tr '\t' ' ')" \
    "the named wake is the one replayed, and its closing call decides and is counted"
  grep -Fx 'touch asked' "$out/commands/3.txt" >/dev/null || fail "a command from before the closing call was lost"
  sheet=$(cat "$out/judge-sheet.md")
  assert_contains "$sheet" '### Wake 3' "a silence where the supervisor told the captain is put to the judge"
  assert_contains "$sheet" 'Supervisor: task t3 PR is ready' "with the supervisor's words"
  assert_contains "$sheet" 'Decision: routine - left it' "and the decision's"
  if bash "$REPLAY" --home "$home" --out "$out-none" --events 99 --dry-run > "$dir/log" 2>&1; then
    fail "a wake outside the window was accepted"
  fi
  if bash "$REPLAY" --home "$home" --out "$out-many" --max-decisions 1 --events 1,2 --dry-run > "$dir/log" 2>&1; then
    fail "more named wakes than decisions were accepted"
  fi
  pass "named wakes are replayed, a capped decision closes, and possible silences go to a judge"
}

fm_test_run test_dry_run_reads_the_home_without_writing
fm_test_run test_events_are_recorded_wakes
fm_test_run test_wake_time_skips_absorbed_lines
fm_test_run test_task_card_caps_open_questions
fm_test_run test_task_card_shows_real_merge_setting
fm_test_run test_failed_decisions_are_charged_the_reserve
fm_test_run test_decisions_record_commands_and_stop_before_the_budget
fm_test_run test_a_wake_splits_into_bursts_at_the_queue_time
fm_test_run test_named_events_and_the_judge_sheet
