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
      '{seq: $s, epoch: $e, task: $t, wake: ("signal: " + $t + ".status"), verdict: "captain", summary: ("task " + $t + " PR is ready"), silent: false}' \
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
  pass "a dry run classes every event and builds every message without writing to the home"
}

test_decisions_record_commands_and_stop_before_the_budget() {
  local dir=$TMP_ROOT/run home=$TMP_ROOT/run/home out=$TMP_ROOT/run/out stub=$TMP_ROOT/run/claude before
  make_home "$home"
  # A stub engine: every turn weighs 1,000 input + 5 x 100 output = 1,500
  # weighted tokens and reports one refused command, which it never runs.
  cat > "$stub" <<'STUB'
#!/usr/bin/env bash
jq -cn '{type: "result", is_error: false, num_turns: 2,
  result: "looked at the PR\nDECISION {\"verdict\":\"captain\",\"summary\":\"PR ready\"}",
  usage: {input_tokens: 1000, output_tokens: 100, cache_read_input_tokens: 0, cache_creation_input_tokens: 0},
  permission_denials: [{tool_name: "Bash", tool_input: {command: "touch should-never-exist"}}]}'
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
  grep -Fx 'touch should-never-exist' "$out"/commands/*.txt > /dev/null || fail "the refused command was not recorded"
  [ ! -e "$home/should-never-exist" ] && [ ! -e "$out/should-never-exist" ] || fail "a recorded command was run"
  pass "decisions record refused commands unrun and the run stops before its budget"
}

fm_test_run test_dry_run_reads_the_home_without_writing
fm_test_run test_decisions_record_commands_and_stop_before_the_budget
