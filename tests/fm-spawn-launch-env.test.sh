#!/usr/bin/env bash
# tests/fm-spawn-launch-env.test.sh - bin/fm-spawn.sh --launch-env NAME=VALUE
# gives one worker a variable that no other pane or home receives.
#
# The assertions never read bin/fm-spawn.sh's source. They drive the real spawn
# (and bin/fm-control.sh relaunch) against a fake tmux, then EXECUTE the launch
# command the pane actually received with the harness replaced by a probe that
# prints the environment it was started with.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

CONTROL="$ROOT/bin/fm-control.sh"
TMP_ROOT=$(fm_test_tmproot fm-spawn-launch-env)
SECRET="s3cr3t value with 'quote' and \$dollar"

# make_case <name> <id>
# Sets CASE_DIR HOME_DIR PROJ_DIR WT_DIR FAKEBIN_DIR LAUNCH_LOG PANE_LOG TMUX_LOG.
make_case() {
  CASE_DIR="$TMP_ROOT/$1"
  HOME_DIR="$CASE_DIR/home"
  PROJ_DIR="$CASE_DIR/project"
  WT_DIR="$CASE_DIR/wt"
  LAUNCH_LOG="$CASE_DIR/launch.log"
  PANE_LOG="$CASE_DIR/pane.log"
  TMUX_LOG="$CASE_DIR/tmux.log"
  FAKEBIN_DIR=$(fm_test_make_spawn_fakebin "$CASE_DIR/fake")
  # Record every tmux invocation, so a server- or session-wide environment
  # write would be visible, then hand over to the spawn fake.
  mv "$FAKEBIN_DIR/tmux" "$FAKEBIN_DIR/tmux.fake"
  cat > "$FAKEBIN_DIR/tmux" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> '$TMUX_LOG'
exec '$FAKEBIN_DIR/tmux.fake' "\$@"
SH
  chmod +x "$FAKEBIN_DIR/tmux"
  fm_test_spawn_home "$HOME_DIR" codex
  fm_git_worktree "$PROJ_DIR" "$WT_DIR" "wt-$1"
  fm_test_spawn_brief "$HOME_DIR" "$2"
  : > "$LAUNCH_LOG"
  : > "$PANE_LOG"
  : > "$TMUX_LOG"
}

run_spawn() {
  FM_FAKE_LAUNCH_LOG="$LAUNCH_LOG" FM_FAKE_PANE_LOG="$PANE_LOG" \
    fm_test_run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$@"
}

install_probe() {  # <fakebin> <variable>...
  local v body=
  for v in "${@:2}"; do
    body="${body}printf '%s=%s\\n' $v \"\${$v-unset}\""$'\n'
  done
  printf '#!/bin/sh\n%s' "$body" > "$1/codex"
  chmod +x "$1/codex"
}

# Run the staged launch in a synthetic pane shell that already carries a
# contrary FROM_PANE value, after the pane's own pre-launch exports.
replay_launch() {  # <fakebin> <launch-log> <pane-log>
  local preamble
  preamble=$(grep '^export ' "$3" || true)
  env -i HOME="$TMP_ROOT/pane-home" PATH="$1:$PATH" TERM=xterm \
    TMUX=synthetic-pane FROM_PANE=pane-value \
    /bin/sh -c "$preamble
$(cat "$2")"
}

test_records_and_applies_pairs() {
  local out status seen
  make_case record le-record-a1
  umask 022
  out=$(run_spawn le-record-a1 "$PROJ_DIR" --mode no-mistakes --yolo off \
    --launch-env CLAUDE_CODE_EXPERIMENTAL_CODE_MODE=1 \
    "--launch-env=TRIAL_SECRET=$SECRET" --launch-env EMPTY_ONE=)
  status=$?
  expect_code 0 "$status" "spawn with --launch-env should succeed: $out"
  grep -qx 'launch_env=CLAUDE_CODE_EXPERIMENTAL_CODE_MODE=1' "$HOME_DIR/state/le-record-a1.meta" \
    || fail "the task record should carry launch_env=CLAUDE_CODE_EXPERIMENTAL_CODE_MODE=1"
  grep -qxF "launch_env=TRIAL_SECRET=$SECRET" "$HOME_DIR/state/le-record-a1.meta" \
    || fail "the task record should carry the second pair byte for byte"
  grep -qx 'launch_env=EMPTY_ONE=' "$HOME_DIR/state/le-record-a1.meta" \
    || fail "the task record should carry the empty-valued pair"
  assert_equals 600 "$(stat -c %a "$HOME_DIR/state/le-record-a1.meta")" "a task record holding launch_env values should be owner-only"
  case "$out" in *s3cr3t*) fail "spawn output must not echo a launch-env value: $out" ;; esac
  install_probe "$FAKEBIN_DIR" CLAUDE_CODE_EXPERIMENTAL_CODE_MODE TRIAL_SECRET EMPTY_ONE
  seen=$(replay_launch "$FAKEBIN_DIR" "$LAUNCH_LOG" "$PANE_LOG") || fail "the emitted launch failed to run"
  assert_equals "CLAUDE_CODE_EXPERIMENTAL_CODE_MODE=1
TRIAL_SECRET=$SECRET
EMPTY_ONE=" "$seen" "the worker should start with every per-task pair, values intact"
  pass "--launch-env pairs are recorded in the task record and reach the worker"
}

test_pane_only_scope() {
  local out status
  make_case scope le-scope-a1
  out=$(run_spawn le-scope-a1 "$PROJ_DIR" --mode no-mistakes --yolo off \
    "--launch-env=TRIAL_SECRET=$SECRET")
  status=$?
  expect_code 0 "$status" "spawn should succeed: $out"
  [ -s "$TMUX_LOG" ] || fail "the tmux recorder saw nothing; the scope check would be vacuous"
  if grep -Eq '(^| )(set-environment|setenv)( |$)' "$TMUX_LOG"; then
    fail "a per-task launch must never write the tmux server or session environment: $(grep -E 'set-environment|setenv' "$TMUX_LOG")"
  fi
  if grep -qF 's3cr3t' "$TMUX_LOG"; then
    fail "the value must reach the pane only through its private launch file, never a tmux argument"
  fi
  [ -s "$LAUNCH_LOG" ] || fail "no staged launch was captured"
  grep -qF 's3cr3t' "$LAUNCH_LOG" || fail "the staged launch should carry the value for this pane"
  pass "a per-task value never touches the shared tmux environment or tmux arguments"
}

test_allowlist_interaction() {
  local out status seen
  make_case allow le-allow-a1
  printf '%s\n' FROM_PANE > "$HOME_DIR/config/launch-env-allowlist"
  out=$(run_spawn le-allow-a1 "$PROJ_DIR" --mode no-mistakes --yolo off \
    --launch-env FROM_PANE=task-value --launch-env NOT_LISTED=explicit)
  status=$?
  expect_code 0 "$status" "spawn under an allowlist should succeed: $out"
  assert_contains "$(cat "$LAUNCH_LOG")" '/usr/bin/env -i' "the allowlist should still clear the environment"
  install_probe "$FAKEBIN_DIR" FROM_PANE NOT_LISTED
  seen=$(replay_launch "$FAKEBIN_DIR" "$LAUNCH_LOG" "$PANE_LOG") || fail "the emitted launch failed to run"
  assert_equals "FROM_PANE=task-value
NOT_LISTED=explicit" "$seen" \
    "a per-task value needs no allowlist entry and wins over the forwarded pane value"

  make_case allow-off le-allow-off-a1
  printf '%s\n' FROM_PANE > "$HOME_DIR/config/launch-env-allowlist"
  out=$(run_spawn le-allow-off-a1 "$PROJ_DIR" --mode no-mistakes --yolo off)
  status=$?
  expect_code 0 "$status" "spawn without --launch-env should succeed: $out"
  install_probe "$FAKEBIN_DIR" FROM_PANE NOT_LISTED
  seen=$(replay_launch "$FAKEBIN_DIR" "$LAUNCH_LOG" "$PANE_LOG") || fail "the emitted launch failed to run"
  assert_equals "FROM_PANE=pane-value
NOT_LISTED=unset" "$seen" "without --launch-env the allowlist forwards exactly as before"
  if grep -q '^launch_env=' "$HOME_DIR/state/le-allow-off-a1.meta"; then
    fail "a spawn without --launch-env must write no launch_env= line"
  fi
  pass "per-task values coexist with config/launch-env-allowlist and win over a forwarded name"
}

test_refuses_malformed_pairs() {
  local bad out status
  make_case refuse le-refuse-a1
  for bad in 'NOEQUALS' '1BAD=x' 'BAD-NAME=x' '=x' 'FM_HOME=/elsewhere' 'DUP=1|DUP=2' "MULTI=line1
line2"; do
    if [ "$bad" = 'DUP=1|DUP=2' ]; then
      out=$(run_spawn le-refuse-a1 "$PROJ_DIR" --mode no-mistakes --yolo off \
        --launch-env DUP=1 --launch-env DUP=2)
    else
      out=$(run_spawn le-refuse-a1 "$PROJ_DIR" --mode no-mistakes --yolo off --launch-env "$bad")
    fi
    status=$?
    [ "$status" -ne 0 ] || fail "--launch-env '$bad' should be refused"
    assert_contains "$out" "--launch-env" "the refusal of '$bad' should name the flag"
    [ ! -e "$HOME_DIR/state/le-refuse-a1.meta" ] || fail "a refused --launch-env must not publish a task record"
    [ ! -s "$LAUNCH_LOG" ] || fail "a refused --launch-env must not launch anything"
  done
  if run_spawn le-refuse-a1 "$PROJ_DIR" --mode no-mistakes --yolo off --launch-env >/dev/null; then
    fail "--launch-env with no value should be refused"
  fi
  if out=$(run_spawn le-refuse-a1 "$PROJ_DIR" --mode no-mistakes --yolo off "--launch-env=TOKEN line2=x"); then
    fail "a name with a space should be refused"
  fi
  case "$out" in *line2=x*) fail "a refusal must not echo the pair's value: $out" ;; esac
  if out=$(fm_test_run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" le-refuse-a1 "$CASE_DIR/sm" --secondmate --launch-env A=1); then
    fail "--launch-env on a secondmate should be refused"
  fi
  assert_contains "$out" "secondmate" "the secondmate refusal should say why"
  if out=$(fm_test_run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" le-refuse-a1 --relaunch --launch-env A=1); then
    fail "--launch-env on --relaunch should be refused"
  fi
  assert_contains "$out" "recorded launch environment" "the relaunch refusal should point at the record"
  pass "malformed, reserved, duplicate, secondmate, and relaunch --launch-env uses are refused"
}

# bin/fm-control.sh relaunch rebuilds the launch through fm-spawn --relaunch
# with no --launch-env, so the replacement must take the pairs from the record.
# The stub models just enough pane lifecycle for that transaction.
make_relaunch_stub() {  # <case-dir>
  local fb="$1/fakebin"
  mkdir -p "$fb"
  cat > "$fb/tmux" <<'SH'
#!/usr/bin/env bash
set -u
D=$FM_FAKE_DIR
printf '%s\n' "$*" >> "$D/tmux.log"
case "${1:-}" in
  send-keys)
    shift
    literal=0
    while [ $# -gt 0 ]; do
      case "$1" in
        -t) shift 2 ;;
        -l) literal=1; shift ;;
        *) break ;;
      esac
    done
    payload=${1:-}
    if [ "$literal" = 1 ]; then
      case "$payload" in
        ". '"*"'")
          staged=${payload#". '"}
          staged=${staged%"'"}
          [ ! -f "$staged" ] || { payload=$(cat "$staged"); printf '%s\n' "$payload" > "$D/launch"; }
          ;;
      esac
      case "$payload" in
        /exit|/quit) printf 'zsh' > "$D/command" ;;
        *'encode launch-brief'*) printf 'codex' > "$D/command" ;;
      esac
    else
      printf '%s\n' "$payload" >> "$D/keys"
    fi
    exit 0 ;;
  display-message)
    for a in "$@"; do
      case "$a" in
        *cursor_y*) printf '1\n'; exit 0 ;;
        *pane_current_command*) cat "$D/command"; printf '\n'; exit 0 ;;
        *pane_current_path*) cat "$D/cwd"; printf '\n'; exit 0 ;;
      esac
    done
    printf 'fakepane\n'; exit 0 ;;
  capture-pane) printf '╭────╮\n│    │\n╰────╯\n'; exit 0 ;;
  list-windows) [ -f "$D/windows" ] && cat "$D/windows"; exit 0 ;;
esac
exit 0
SH
  chmod +x "$fb/tmux"
  printf '#!/bin/sh\nexit 0\n' > "$fb/sleep"
  chmod +x "$fb/sleep"
}

test_relaunch_reuses_recorded_pairs() {
  local id=le-relaunch-a1 dir home proj wt out status seen preamble
  dir="$TMP_ROOT/relaunch"
  home="$dir/home"
  proj="$dir/proj"
  wt="$dir/wt"
  mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects" "$dir/fake" "$dir/user-home"
  touch "$home/state/.last-watcher-beat"
  make_relaunch_stub "$dir"
  fm_git_worktree "$proj" "$wt" wt-relaunch
  fm_test_spawn_brief "$home" "$id"
  : > "$dir/fake/keys"
  printf 'codex' > "$dir/fake/command"
  printf '%s\n' "fm-$id" > "$dir/fake/windows"
  printf '%s' "$wt" > "$dir/fake/cwd"
  {
    echo "window=fmses:fm-$id"
    echo "endpoint_task_id=$id"
    echo "worktree=$wt"
    echo "project=$proj"
    echo "harness=codex"
    echo "kind=ship"
    echo "mode=no-mistakes"
    echo "yolo=off"
    echo "tasktmp=$dir/tasktmp"
    echo "launch_env=CLAUDE_CODE_EXPERIMENTAL_CODE_MODE=1"
    echo "launch_env=TRIAL_SECRET=$SECRET"
    echo "model=default"
    echo "effort=default"
  } > "$home/state/$id.meta"

  out=$(env PATH="$dir/fakebin:$PATH" FM_HOME="$home" FM_FAKE_DIR="$dir/fake" \
    HOME="$dir/user-home" CLAUDE_CONFIG_DIR='' FM_SPAWN_NO_GUARD=1 \
    FM_CONTROL_POLL=0.01 FM_CONTROL_EXIT_WAIT=0.05 FM_CONTROL_LAUNCH_WAIT=0.05 \
    "$CONTROL" "$id" relaunch --note 'replacement continues the same task' 2>&1)
  status=$?
  expect_code 0 "$status" "relaunch should succeed: $out"
  case "$out" in *s3cr3t*) fail "relaunch output must not echo a launch-env value" ;; esac
  assert_equals 600 "$(stat -c %a "$home/state/$id.meta")" "a relaunched task record holding launch_env values should be owner-only"
  [ "$(grep -c '^launch_env=' "$home/state/$id.meta")" = 2 ] \
    || fail "the relaunched task record should keep exactly its two launch_env pairs: $(grep '^launch_env=' "$home/state/$id.meta")"
  grep -qxF "launch_env=TRIAL_SECRET=$SECRET" "$home/state/$id.meta" \
    || fail "the relaunched task record should keep the pair byte for byte"
  if grep -Eq '(^| )(set-environment|setenv)( |$)' "$dir/fake/tmux.log" || grep -qF s3cr3t "$dir/fake/tmux.log"; then
    fail "a relaunch must not put the value into the tmux environment or tmux arguments"
  fi
  install_probe "$dir/fakebin" CLAUDE_CODE_EXPERIMENTAL_CODE_MODE TRIAL_SECRET
  preamble=$(grep '^export ' "$dir/fake/keys" || true)
  seen=$(env -i HOME="$dir/user-home" PATH="$dir/fakebin:$PATH" TERM=xterm TMUX=synthetic-pane \
    /bin/sh -c "$preamble
$(cat "$dir/fake/launch")") || fail "the replacement launch failed to run"
  assert_equals "CLAUDE_CODE_EXPERIMENTAL_CODE_MODE=1
TRIAL_SECRET=$SECRET" "$seen" "the relaunched worker should start with the recorded pairs"
  pass "fm-control relaunch reapplies the recorded per-task launch environment"
}

test_records_and_applies_pairs
test_pane_only_scope
test_allowlist_interaction
test_refuses_malformed_pairs
test_relaunch_reuses_recorded_pairs
