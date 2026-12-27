#!/usr/bin/env bash
# Behavior tests for recording session ends in the Quarterdeck Plan
# (bin/fm-plan-session-lib.sh, wired into bin/fm-teardown.sh and
# bin/fm-spawn.sh):
#   - ordinary clean-up records `work-axi session end <spawn_gen> --home <home> --reason completed`
#     before state/<id>.meta is removed
#   - Plan away (failing, missing, or slow past the timeout) appends one JSON line
#     to state/plan-waiting.jsonl and lets clean-up finish promptly
#   - a home without config/quarterdeck (or legacy config/attention-ledger)
#     cleans up unchanged with no work-axi call and no waiting file
#   - --keep-branch clean-up records reason `stopped` (and queues when Plan is away)
#   - estate clean-up (a secondmate home cleaning up its own job, and retiring a
#     secondmate home with --force and an in-flight child) records session ends
#   - relaunch (bin/fm-spawn.sh <id> --relaunch) ends the earlier launch as `replaced`
#   - repeating the same launch key changes nothing (Plan up or Plan away)
# All tests stub work-axi and never touch the live Plan database.
set -u

# shellcheck source=tests/teardown-helpers.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/teardown-helpers.sh"

SPAWN="$ROOT/bin/fm-spawn.sh"

command -v jq >/dev/null 2>&1 || {
  printf 'ok - skipped (jq is not installed)\n'
  exit 0
}

export QUARTERDECK_HOME="$TMP_ROOT/quarterdeck" WORK_DB_PATH="$TMP_ROOT/work.sqlite"
mkdir -p "$QUARTERDECK_HOME"
: > "$WORK_DB_PATH"

list_in_plan() {  # <name=home>...
  jq -cn '{fleetHomes: $ARGS.positional}' --args -- "$@" > "$QUARTERDECK_HOME/config.json"
}

# Build a stub work-axi in <fakebin> that logs every call, verifies that
# FM_TEST_EXPECT_META_PRESENT (when set) still exists when `session end` runs,
# and supports modes:
#   ok       exits 0 (repeat-safe stateful store when FM_TEST_STATE_FILE is set)
#   fail     exits 1 (Plan unreachable / DB down)
#   slow     sleeps 30s (exceeds timeout bound)
install_work_axi_stub() {  # <fakebin> <log-file> <mode> [<meta-check-file>] [<state-file>]
  local fakebin=$1 log=$2 mode=$3 meta_check=${4:-} state_file=${5:-}
  cat > "$fakebin/work-axi" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$log"
if [ "\${1:-}" = session ] && [ "\${2:-}" = end ]; then
  if [ -n "$meta_check" ]; then
    if [ -e "$meta_check" ]; then
      printf 'meta_present=1\n' >> "$log.meta"
    else
      printf 'meta_present=0\n' >> "$log.meta"
    fi
  fi
  case "$mode" in
    ok)
      if [ -n "$state_file" ]; then
        key=\$3
        if [ -f "$state_file" ] && grep -Fqx -- "\$key" "$state_file" 2>/dev/null; then
          printf '{"changed":false}\n'
          exit 0
        fi
        printf '%s\n' "\$key" >> "$state_file"
        printf '{"changed":true}\n'
      fi
      exit 0
      ;;
    fail)
      printf '{"error":"plan unavailable"}\n' >&2
      exit 1
      ;;
    slow)
      sleep 30
      exit 0
      ;;
  esac
fi
exit 0
SH
  chmod +x "$fakebin/work-axi"
}

enable_quarterdeck_for_case() {  # <case-dir> [<home-label>]
  local case_dir=$1 label=${2:-}
  mkdir -p "$case_dir/home/config" "$case_dir/home/data" "$case_dir/config"
  list_in_plan "${label:-main}=$case_dir/home"
  if [ -n "$label" ]; then
    printf 'home-id=%s\n' "$label" > "$case_dir/config/quarterdeck"
    printf 'home-id=%s\n' "$label" > "$case_dir/home/config/quarterdeck"
  else
    : > "$case_dir/config/quarterdeck"
    : > "$case_dir/home/config/quarterdeck"
  fi
}

assert_waiting_line_json() {  # <file> <line-num> <expected-key> <expected-reason> <label>
  local file=$1 num=$2 key=$3 reason=$4 label=$5 line
  line=$(sed -n "${num}p" "$file")
  [ -n "$line" ] || fail "$label: missing line $num in $file"
  jq -e --arg key "$key" --arg reason "$reason" '
    type == "object"
    and (keys | sort) == ["at", "key", "kind", "reason", "v"]
    and .v == 1
    and .kind == "session-end"
    and .key == $key
    and .reason == $reason
    and (.at | type == "string")
    and (.at | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$"))
  ' <<<"$line" >/dev/null 2>&1 \
    || fail "$label: unexpected waiting line $num: $line"
}

# --- 1. Ordinary clean-up records session end before meta removal -----------

test_ordinary_cleanup_records_session_end() {
  local case_dir rc log key="s1798247520.111.222"
  case_dir=$(make_case ordinary-session-end)
  printf 'manual\n' > "$case_dir/config/backlog-backend"
  enable_quarterdeck_for_case "$case_dir" firstmate
  write_meta "$case_dir" no-mistakes ship
  printf 'spawn_gen=%s\n' "$key" >> "$case_dir/state/task-x1.meta"
  land_shippable_commit "$case_dir"
  log="$case_dir/work-axi.log"
  : > "$log"
  install_work_axi_stub "$case_dir/fakebin" "$log" ok "$case_dir/state/task-x1.meta"

  rc=0
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "ordinary-session-end: teardown should succeed (stderr: $(cat "$case_dir/stderr"))"
  assert_absent "$case_dir/state/task-x1.meta" "ordinary-session-end: meta should be removed"
  assert_absent "$case_dir/state/plan-waiting.jsonl" "ordinary-session-end: waiting file should not be written when Plan succeeds"
  grep -Fxq "session end $key --home firstmate --reason completed" "$log" \
    || fail "ordinary-session-end: expected session end call, got: $(cat "$log")"
  grep -Fxq "meta_present=1" "$log.meta" \
    || fail "ordinary-session-end: state/task-x1.meta was already gone before work-axi session end ran"
  pass "ordinary clean-up calls work-axi session end before removing task meta"
}

# --- 2. Plan away (failure) writes one waiting line and finishes clean-up ---

test_plan_away_writes_waiting_line_and_finishes_cleanup() {
  local case_dir rc log key="s1798247521.222.333" waiting
  case_dir=$(make_case plan-away-fail)
  printf 'manual\n' > "$case_dir/config/backlog-backend"
  enable_quarterdeck_for_case "$case_dir" firstmate
  write_meta "$case_dir" no-mistakes ship
  printf 'spawn_gen=%s\n' "$key" >> "$case_dir/state/task-x1.meta"
  land_shippable_commit "$case_dir"
  log="$case_dir/work-axi.log"
  : > "$log"
  install_work_axi_stub "$case_dir/fakebin" "$log" fail

  rc=0
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "plan-away-fail: teardown should still succeed (stderr: $(cat "$case_dir/stderr"))"
  assert_absent "$case_dir/state/task-x1.meta" "plan-away-fail: meta should be removed"
  waiting="$case_dir/state/plan-waiting.jsonl"
  assert_present "$waiting" "plan-away-fail: waiting file should be created"
  [ "$(wc -l < "$waiting" | tr -d ' ')" = 1 ] \
    || fail "plan-away-fail: expected 1 waiting line, got $(wc -l < "$waiting"): $(cat "$waiting")"
  assert_waiting_line_json "$waiting" 1 "$key" completed "plan-away-fail"
  pass "Plan away writes one valid waiting-file line and finishes clean-up"
}

# --- 3. Missing work-axi writes one waiting line and finishes clean-up ------

test_missing_work_axi_writes_waiting_line() {
  local case_dir rc sans key="s1798247522.333.444" waiting
  case_dir=$(make_case missing-work-axi)
  printf 'manual\n' > "$case_dir/config/backlog-backend"
  enable_quarterdeck_for_case "$case_dir" firstmate
  write_meta "$case_dir" no-mistakes ship
  printf 'spawn_gen=%s\n' "$key" >> "$case_dir/state/task-x1.meta"
  land_shippable_commit "$case_dir"
  rm -f "$case_dir/fakebin/work-axi"
  sans=$(fm_test_base_path_sans "$PATH" work-axi)

  rc=0
  FM_HOME="$case_dir/home" \
  FM_ROOT_OVERRIDE="$ROOT" \
  FM_STATE_OVERRIDE="$case_dir/state" \
  FM_DATA_OVERRIDE="$case_dir/data" \
  FM_CONFIG_OVERRIDE="$case_dir/config" \
  FM_TEST_HARNESS="unknown" \
  FM_SUPERVISION_MODEL="persistent" \
  FM_TEARDOWN_GUARD_DONE=1 \
  FM_GUARD_DONE=1 \
  FM_TEST_SKIP_HOME_SUMMARY=1 \
  PATH="$case_dir/fakebin:$sans" \
    "$TEARDOWN" task-x1 > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "missing-work-axi: teardown should succeed (stderr: $(cat "$case_dir/stderr"))"
  assert_absent "$case_dir/state/task-x1.meta" "missing-work-axi: meta should be removed"
  waiting="$case_dir/state/plan-waiting.jsonl"
  assert_present "$waiting" "missing-work-axi: waiting file should be created"
  [ "$(wc -l < "$waiting" | tr -d ' ')" = 1 ] \
    || fail "missing-work-axi: expected 1 waiting line, got: $(cat "$waiting")"
  assert_waiting_line_json "$waiting" 1 "$key" completed "missing-work-axi"
  pass "missing work-axi writes one waiting-file line and finishes clean-up"
}

# --- 4. Slow work-axi past timeout is cut off and queued --------------------

test_slow_work_axi_times_out_and_queues() {
  local case_dir rc log key="s1798247523.444.555" waiting t0 t1 elapsed
  case_dir=$(make_case slow-work-axi)
  printf 'manual\n' > "$case_dir/config/backlog-backend"
  enable_quarterdeck_for_case "$case_dir" firstmate
  write_meta "$case_dir" no-mistakes ship
  printf 'spawn_gen=%s\n' "$key" >> "$case_dir/state/task-x1.meta"
  land_shippable_commit "$case_dir"
  log="$case_dir/work-axi.log"
  : > "$log"
  install_work_axi_stub "$case_dir/fakebin" "$log" slow

  t0=$(date +%s)
  rc=0
  FM_PLAN_SESSION_END_TIMEOUT=1 \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  t1=$(date +%s)
  elapsed=$((t1 - t0))
  expect_code 0 "$rc" "slow-work-axi: teardown should succeed (stderr: $(cat "$case_dir/stderr"))"
  [ "$elapsed" -lt 10 ] \
    || fail "slow-work-axi: teardown waited ${elapsed}s instead of timing out promptly"
  assert_absent "$case_dir/state/task-x1.meta" "slow-work-axi: meta should be removed"
  waiting="$case_dir/state/plan-waiting.jsonl"
  assert_present "$waiting" "slow-work-axi: waiting file should be created on timeout"
  [ "$(wc -l < "$waiting" | tr -d ' ')" = 1 ] \
    || fail "slow-work-axi: expected 1 waiting line, got: $(cat "$waiting")"
  assert_waiting_line_json "$waiting" 1 "$key" completed "slow-work-axi"
  pass "slow work-axi hits timeout bound, appends one waiting line, and finishes clean-up"
}

# --- 5. Home without Quarterdeck cleans up unchanged ------------------------

test_home_without_quarterdeck_unchanged() {
  local case_dir rc log key="s1798247524.555.666"
  case_dir=$(make_case no-quarterdeck)
  printf 'manual\n' > "$case_dir/config/backlog-backend"
  rm -f "$case_dir/config/quarterdeck" "$case_dir/config/attention-ledger" \
    "$case_dir/home/config/quarterdeck" "$case_dir/home/config/attention-ledger"
  write_meta "$case_dir" no-mistakes ship
  printf 'spawn_gen=%s\n' "$key" >> "$case_dir/state/task-x1.meta"
  land_shippable_commit "$case_dir"
  log="$case_dir/work-axi.log"
  : > "$log"
  install_work_axi_stub "$case_dir/fakebin" "$log" ok

  rc=0
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "no-quarterdeck: teardown should succeed (stderr: $(cat "$case_dir/stderr"))"
  assert_absent "$case_dir/state/task-x1.meta" "no-quarterdeck: meta should be removed"
  assert_absent "$case_dir/state/plan-waiting.jsonl" "no-quarterdeck: waiting file should not be created"
  [ ! -s "$log" ] || fail "no-quarterdeck: work-axi should not be called without Quarterdeck, got: $(cat "$log")"
  pass "a home without Quarterdeck cleans up unchanged with no Plan call or waiting file"
}

# --- 6. --keep-branch path records stopped (and queues when Plan away) ------

test_keep_branch_records_stopped() {
  local case_dir rc log key="s1798247525.666.777"
  case_dir=$(make_case keep-branch-ok)
  printf 'manual\n' > "$case_dir/config/backlog-backend"
  enable_quarterdeck_for_case "$case_dir" pl
  write_meta "$case_dir" no-mistakes ship
  printf 'spawn_gen=%s\n' "$key" >> "$case_dir/state/task-x1.meta"
  # Commit an unmerged change on the task branch and stop the fake agent.
  printf 'unmerged work\n' > "$case_dir/wt/wip.txt"
  git -C "$case_dir/wt" add wip.txt
  git -C "$case_dir/wt" commit -qm "wip for keep-branch"
  log="$case_dir/work-axi.log"
  : > "$log"
  install_work_axi_stub "$case_dir/fakebin" "$log" ok "$case_dir/state/task-x1.meta"

  rc=0
  run_teardown "$case_dir" --keep-branch --reason "paused for review" \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "keep-branch-ok: teardown should succeed (stderr: $(cat "$case_dir/stderr"))"
  assert_absent "$case_dir/state/task-x1.meta" "keep-branch-ok: meta should be removed"
  grep -Fxq "session end $key --home pl --reason stopped" "$log" \
    || fail "keep-branch-ok: expected stopped session end, got: $(cat "$log")"
  grep -Fxq "meta_present=1" "$log.meta" \
    || fail "keep-branch-ok: meta was already removed before work-axi session end ran"
  assert_absent "$case_dir/state/plan-waiting.jsonl" "keep-branch-ok: no waiting line when Plan succeeds"

  # Plan away on --keep-branch: still succeeds and queues reason=stopped.
  local case_away key2="s1798247526.777.888" waiting
  case_away=$(make_case keep-branch-away)
  printf 'manual\n' > "$case_away/config/backlog-backend"
  enable_quarterdeck_for_case "$case_away" pl
  write_meta "$case_away" no-mistakes ship
  printf 'spawn_gen=%s\n' "$key2" >> "$case_away/state/task-x1.meta"
  printf 'unmerged work 2\n' > "$case_away/wt/wip2.txt"
  git -C "$case_away/wt" add wip2.txt
  git -C "$case_away/wt" commit -qm "wip 2 for keep-branch"
  install_work_axi_stub "$case_away/fakebin" "$case_away/work-axi.log" fail

  rc=0
  run_teardown "$case_away" --keep-branch --reason "paused while Plan is down" \
    > "$case_away/stdout" 2> "$case_away/stderr" || rc=$?
  expect_code 0 "$rc" "keep-branch-away: teardown should succeed (stderr: $(cat "$case_away/stderr"))"
  waiting="$case_away/state/plan-waiting.jsonl"
  assert_present "$waiting" "keep-branch-away: waiting file should be created"
  assert_waiting_line_json "$waiting" 1 "$key2" stopped "keep-branch-away"
  pass "--keep-branch records session end as stopped and queues when Plan is away"
}

# --- 7. Estate clean-up (secondmate home job + forced secondmate retirement) -

test_estate_cleanup_records_session_end() {
  # (a) An estate (secondmate home) cleaning up its own worker job is named as
  # the Plan lists it.
  local case_dir rc log key="s1798247527.888.999"
  case_dir=$(make_case estate-own-job)
  printf 'manual\n' > "$case_dir/config/backlog-backend"
  printf 'exampleestate\n' > "$case_dir/home/.fm-secondmate-home"
  enable_quarterdeck_for_case "$case_dir" exampleestate
  write_meta "$case_dir" no-mistakes ship
  printf 'spawn_gen=%s\n' "$key" >> "$case_dir/state/task-x1.meta"
  land_shippable_commit "$case_dir"
  log="$case_dir/work-axi.log"
  : > "$log"
  install_work_axi_stub "$case_dir/fakebin" "$log" ok "$case_dir/state/task-x1.meta"

  rc=0
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "estate-own-job: teardown should succeed (stderr: $(cat "$case_dir/stderr"))"
  grep -Fxq "session end $key --home exampleestate --reason completed" "$log" \
    || fail "estate-own-job: expected estate home name exampleestate, got: $(cat "$log")"

  # (b) Main home forcibly retiring a secondmate estate that has an in-flight
  # worker ends both the child worker session and the secondmate session as stopped.
  local sm_case sm_home child_key="s1798247528.111.222" sm_key="s1798247529.333.444" sm_log
  sm_case=$(make_case estate-retire)
  printf 'manual\n' > "$sm_case/config/backlog-backend"
  enable_quarterdeck_for_case "$sm_case" main
  sm_home="$sm_case/sm-home"
  mkdir -p "$sm_home/state" "$sm_home/data" "$sm_home/config" "$sm_home/projects"
  printf 'exampleestate\n' > "$sm_home/.fm-secondmate-home"
  printf '%s\n' "$sm_case/home" > "$sm_home/.fm-secondmate-parent"
  : > "$sm_home/config/quarterdeck"
  list_in_plan "main=$sm_case/home" "exampleestate=$sm_home"
  cat > "$sm_home/state/child-1.meta" <<META
window=fakeses:fm-child-1
worktree=$sm_case/nonexistent-child-wt
project=$sm_case/project
harness=claude
kind=ship
mode=no-mistakes
yolo=off
spawn_gen=$child_key
META
  cat > "$sm_case/state/exampleestate.meta" <<META
window=fakeses:fm-exampleestate
worktree=$sm_home
home=$sm_home
project=$sm_home
harness=claude
kind=secondmate
mode=secondmate
yolo=off
spawn_gen=$sm_key
META
  sm_log="$sm_case/work-axi.log"
  : > "$sm_log"
  install_work_axi_stub "$sm_case/fakebin" "$sm_log" ok

  rc=0
  FM_HOME="$sm_case/home" \
  FM_ROOT_OVERRIDE="$ROOT" \
  FM_STATE_OVERRIDE="$sm_case/state" \
  FM_DATA_OVERRIDE="$sm_case/data" \
  FM_CONFIG_OVERRIDE="$sm_case/config" \
  FM_TEST_HARNESS="unknown" \
  FM_SUPERVISION_MODEL="persistent" \
  FM_TEARDOWN_GUARD_DONE=1 \
  FM_GUARD_DONE=1 \
  FM_TEST_SKIP_HOME_SUMMARY=1 \
  PATH="$sm_case/fakebin:$PATH" \
    "$TEARDOWN" exampleestate --force > "$sm_case/stdout" 2> "$sm_case/stderr" || rc=$?
  expect_code 0 "$rc" "estate-retire: forced secondmate teardown should succeed (stderr: $(cat "$sm_case/stderr"))"
  assert_absent "$sm_case/state/exampleestate.meta" "estate-retire: secondmate meta should be removed"
  grep -Fxq "session end $child_key --home exampleestate --reason stopped" "$sm_log" \
    || fail "estate-retire: expected child session end, got: $(cat "$sm_log")"
  grep -Fxq "session end $sm_key --home main --reason stopped" "$sm_log" \
    || fail "estate-retire: expected secondmate session end, got: $(cat "$sm_log")"
  pass "estate clean-up ends both estate worker sessions and retired secondmate sessions"
}

# --- 8. Relaunch ends the earlier launch as replaced ------------------------

make_relaunch_fixture() {  # <name> <task-id> <prior-spawn-gen> <mode>
  local name=$1 id=$2 prior_gen=$3 mode=$4 case_dir home fakebin
  case_dir="$TMP_ROOT/$name"
  home="$case_dir/home"
  fakebin=$(fm_fakebin "$case_dir")
  mkdir -p "$home/state" "$home/config" "$home/data/$id" "$home/projects" "$case_dir/user-home" "$case_dir/qd"
  touch "$home/state/.last-watcher-beat"
  printf '%s\n' claude > "$home/config/crew-harness"
  printf 'manual\n' > "$home/config/backlog-backend"
  printf 'home-id=firstmate\n' > "$home/config/quarterdeck"
  printf '{"fleetHomes": ["firstmate=%s"]}\n' "$home" > "$case_dir/qd/config.json"
  : > "$case_dir/work.sqlite"
  cat > "$home/data/$id/brief.md" <<EOF
# Task
## Captain's intent
Exercise relaunch session-end recording for $id.

## Firstmate spec
Verify relaunch ends the prior launch key as replaced.

# Definition of done
Delivery contract: mode=no-mistakes
EOF
  fm_git_init_commit "$case_dir/project"
  fm_git_add_origin "$case_dir/project" "$case_dir/project.origin.git"
  git -C "$case_dir/project" worktree add --quiet -b "fm/$id" "$case_dir/wt"
  cat > "$home/state/$id.meta" <<META
window=firstmate:fm-$id
endpoint_task_id=$id
worktree=$case_dir/wt
project=$case_dir/project
harness=claude
kind=ship
mode=no-mistakes
yolo=off
branch=fm/$id
model=default
effort=default
spawn_gen=$prior_gen
META
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
case "$*" in
  *"#{pane_current_path}"*) printf '%s\n' "${FM_FAKE_PANE_PATH:-}"; exit 0 ;;
  *"#{pane_current_command}"*) printf 'zsh\n'; exit 0 ;;
  *"#{pane_pid}"*) printf '99999\n'; exit 0 ;;
  *"#{window_name}"*) printf 'fm-%s\n' "${FM_FAKE_TASK_ID:-}"; exit 0 ;;
esac
case "${1:-}" in
  display-message) printf 'firstmate\n'; exit 0 ;;
  list-windows) printf 'fm-%s\n' "${FM_FAKE_TASK_ID:-}"; exit 0 ;;
  list-panes) printf '0\t%%1\tzsh\t99999\n'; exit 0 ;;
  send-keys|capture-pane|select-window|rename-window|set-option|set-window-option) exit 0 ;;
esac
exit 0
SH
  chmod +x "$fakebin/tmux"
  fm_fake_exit0 "$fakebin" treehouse gh gh-axi no-mistakes
  install_work_axi_stub "$fakebin" "$case_dir/work-axi.log" "$mode"
  : > "$case_dir/work-axi.log"
  printf '%s\n' "$case_dir"
}

test_relaunch_ends_earlier_launch_as_replaced() {
  local id=rel-1 prior_gen="s1798247000.10.20" case_dir rc new_gen
  case_dir=$(make_relaunch_fixture relaunch-ok "$id" "$prior_gen" ok)
  rc=0
  FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$case_dir/home" HOME="$case_dir/user-home" \
    FM_SPAWN_NO_GUARD=1 FM_FAKE_PANE_PATH="$case_dir/wt" FM_FAKE_TASK_ID="$id" \
    TMUX="fake,1,0" CLAUDE_CONFIG_DIR='' \
    QUARTERDECK_HOME="$case_dir/qd" WORK_DB_PATH="$case_dir/work.sqlite" \
    PATH="$case_dir/fakebin:$PATH" \
    "$SPAWN" "$id" --relaunch --harness claude > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "relaunch-ok: fm-spawn --relaunch should succeed (stderr: $(cat "$case_dir/stderr"))"
  grep -Fxq "session end $prior_gen --home firstmate --reason replaced" "$case_dir/work-axi.log" \
    || fail "relaunch-ok: expected replaced session end for $prior_gen, got: $(cat "$case_dir/work-axi.log")"
  new_gen=$(sed -n 's/^spawn_gen=//p' "$case_dir/home/state/$id.meta" | tail -1)
  [ -n "$new_gen" ] && [ "$new_gen" != "$prior_gen" ] \
    || fail "relaunch-ok: expected a new spawn_gen different from $prior_gen, got: $new_gen"
  assert_absent "$case_dir/home/state/plan-waiting.jsonl" "relaunch-ok: no waiting file when Plan succeeds"

  # Plan away during relaunch: relaunch still succeeds and queues reason=replaced.
  local id2=rel-2 prior_gen2="s1798247001.30.40" case_away waiting
  case_away=$(make_relaunch_fixture relaunch-away "$id2" "$prior_gen2" fail)
  rc=0
  FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$case_away/home" HOME="$case_away/user-home" \
    FM_SPAWN_NO_GUARD=1 FM_FAKE_PANE_PATH="$case_away/wt" FM_FAKE_TASK_ID="$id2" \
    TMUX="fake,1,0" CLAUDE_CONFIG_DIR='' \
    QUARTERDECK_HOME="$case_away/qd" WORK_DB_PATH="$case_away/work.sqlite" \
    PATH="$case_away/fakebin:$PATH" \
    "$SPAWN" "$id2" --relaunch --harness claude > "$case_away/stdout" 2> "$case_away/stderr" || rc=$?
  expect_code 0 "$rc" "relaunch-away: fm-spawn --relaunch should succeed when Plan is down (stderr: $(cat "$case_away/stderr"))"
  waiting="$case_away/home/state/plan-waiting.jsonl"
  assert_present "$waiting" "relaunch-away: waiting file should be created"
  [ "$(wc -l < "$waiting" | tr -d ' ')" = 1 ] \
    || fail "relaunch-away: expected 1 waiting line, got: $(cat "$waiting")"
  assert_waiting_line_json "$waiting" 1 "$prior_gen2" replaced "relaunch-away"
  pass "relaunch ends the earlier launch as replaced (and queues when Plan is away)"
}

# --- 9. Repeat changes nothing (Plan up and Plan away) ----------------------

call_session_end() {  # <fakebin> <home> <state> <config> <key> <reason>
  local fakebin=$1
  shift
  PATH="$fakebin:$PATH" bash -c '
    set -eu
    lib=$1
    shift
    # shellcheck disable=SC1090
    . "$lib"
    fm_plan_session_end "$@"
  ' _ "$ROOT/bin/fm-plan-session-lib.sh" "$@"
}

test_repeat_changes_nothing() {
  local case_dir home state config fakebin log store waiting before after
  case_dir="$TMP_ROOT/repeat-noop"
  home="$case_dir/home"
  state="$home/state"
  config="$home/config"
  fakebin=$(fm_fakebin "$case_dir")
  mkdir -p "$state" "$config"
  printf 'home-id=firstmate\n' > "$config/quarterdeck"
  mkdir -p "$home/data"
  list_in_plan "firstmate=$home"

  # (a) Plan up: repeat-safe stub leaves stored ended state identical.
  log="$case_dir/ok.log"
  store="$case_dir/ok.store"
  : > "$log"
  install_work_axi_stub "$fakebin" "$log" ok "" "$store"
  call_session_end "$fakebin" "$home" "$state" "$config" "s1798247600.1.1" completed
  before=$(cat "$store")
  call_session_end "$fakebin" "$home" "$state" "$config" "s1798247600.1.1" completed
  after=$(cat "$store")
  [ "$before" = "$after" ] || fail "repeat-ok: second call mutated stored session end"
  assert_absent "$state/plan-waiting.jsonl" "repeat-ok: no waiting file written when Plan succeeds"

  # (b) Plan away: repeating the same launch key leaves plan-waiting.jsonl
  # byte-identical, while preserving other event kinds and adding distinct keys.
  waiting="$state/plan-waiting.jsonl"
  printf '{"v":1,"kind":"question","key":"q-1","at":"2026-12-26T00:00:00Z"}\n' > "$waiting"
  install_work_axi_stub "$fakebin" "$case_dir/fail.log" fail
  call_session_end "$fakebin" "$home" "$state" "$config" "s1798247601.2.2" completed
  before=$(cat "$waiting")
  call_session_end "$fakebin" "$home" "$state" "$config" "s1798247601.2.2" completed
  after=$(cat "$waiting")
  [ "$before" = "$after" ] \
    || fail "repeat-away: second call changed plan-waiting.jsonl ($before vs $after)"
  [ "$(wc -l < "$waiting" | tr -d ' ')" = 2 ] \
    || fail "repeat-away: expected 2 lines (question + 1 session-end), got: $(cat "$waiting")"
  assert_waiting_line_json "$waiting" 2 "s1798247601.2.2" completed "repeat-away"

  # A distinct launch key appends a new line.
  call_session_end "$fakebin" "$home" "$state" "$config" "s1798247602.3.3" replaced
  [ "$(wc -l < "$waiting" | tr -d ' ')" = 3 ] \
    || fail "repeat-away-distinct: expected 3 lines, got: $(cat "$waiting")"
  assert_waiting_line_json "$waiting" 3 "s1798247602.3.3" replaced "repeat-away-distinct"
  [ "$(jq -r '.kind + ":" + .key + ":" + .outcome' "$state/plan-waiting.log.jsonl" | tr '\n' ' ')" \
    = 'session-end:s1798247601.2.2:waiting session-end:s1798247602.3.3:waiting ' ] \
    || fail "repeat-away: each waiting session end is not logged once: $(cat "$state/plan-waiting.log.jsonl")"
  pass "a repeat changes nothing when Plan is up or away"
}

test_ordinary_cleanup_records_session_end
test_plan_away_writes_waiting_line_and_finishes_cleanup
test_missing_work_axi_writes_waiting_line
test_slow_work_axi_times_out_and_queues
test_home_without_quarterdeck_unchanged
test_keep_branch_records_stopped
test_estate_cleanup_records_session_end
test_relaunch_ends_earlier_launch_as_replaced
test_repeat_changes_nothing
