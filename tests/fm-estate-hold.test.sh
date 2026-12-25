#!/usr/bin/env bash
# Behavior tests for bin/fm-estate-hold.sh, bin/fm-estate-hold-lib.sh,
# session-start digest reporting, fleet-read hold reporting, and hold
# persistence across /updatefirstmate.
#
# All cases use temporary homes, temporary git repositories, stubbed tmux
# workers, and a fake no-mistakes CLI only; no live home, live worker, real
# validation run, or live terminal session is touched.
set -eu

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

fm_git_identity
TMP_ROOT=$(fm_test_tmproot fm-estate-hold)
mkdir -p "$TMP_ROOT"
TMP_ROOT=$(cd "$TMP_ROOT" && pwd)
trap 'chmod -R u+w "$TMP_ROOT" 2>/dev/null || true; rm -rf "$TMP_ROOT"' EXIT

HOLD="$ROOT/bin/fm-estate-hold.sh"
FLEET_READ="$ROOT/bin/fm-fleet-read.sh"
SESSION_START="$ROOT/bin/fm-session-start.sh"
UPDATE="$ROOT/bin/fm-update.sh"

# Multi-window fake tmux keyed by target window name under $FM_FAKE_TMUX_DIR:
#   cmd.<win>         foreground command ("codex" = alive, "zsh" = dead)
#   never_dies.<win>  if present, exit commands do not stop that worker
#   unreadable.<win>  if present, display-message fails (unreadable endpoint)
#   pane.<win>        optional pane text (defaults to empty composer prompt)
#   log               every tmux call
make_fake_tools() {  # <dir>
  local dir=$1 fb="$1/fakebin"
  mkdir -p "$fb" "$dir/tmux-state" "$dir/nm-state"
  cat > "$fb/tmux" <<'SH'
#!/usr/bin/env bash
set -u
D=$FM_FAKE_TMUX_DIR
printf '%s\n' "$*" >> "$D/log"
[ "${1:-}" != -S ] || shift 2

extract_target() {
  local prev='' arg t=''
  for arg in "$@"; do
    [ "$prev" = -t ] && { t=$arg; break; }
    prev=$arg
  done
  t=${t#=}
  t=${t##*:}
  t=${t#=}
  printf '%s' "$t"
}

case "${1:-}" in
  list-sessions)
    exit 0
    ;;
  list-windows)
    for f in "$D"/cmd.*; do
      [ -f "$f" ] || continue
      printf '%s\n' "${f##*/cmd.}"
    done
    exit 0
    ;;
  display-message)
    win=$(extract_target "$@")
    if [ -e "$D/unreadable.$win" ]; then
      printf 'error: simulated unreadable endpoint\n' >&2
      exit 1
    fi
    case "$*" in
      *"#{cursor_y}"*)
        printf '1\n'
        exit 0
        ;;
      *"#{pane_current_command}"*)
        if [ -f "$D/cmd.$win" ]; then
          cat "$D/cmd.$win"
          printf '\n'
          exit 0
        fi
        exit 1
        ;;
      *"#{pane_pid}"*)
        printf '99999\n'
        exit 0
        ;;
      *"#{socket_path}"*)
        printf '\n'
        exit 0
        ;;
      *)
        printf '%s\n' "${win:-firstmate}"
        exit 0
        ;;
    esac
    ;;
  capture-pane)
    win=$(extract_target "$@")
    if [ -f "$D/pane.$win" ]; then
      cat "$D/pane.$win"
    else
      printf '╭────╮\n│    │\n╰────╯\n'
    fi
    exit 0
    ;;
  send-keys)
    win=$(extract_target "$@")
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
      printf '%s\t%s\n' "$win" "$payload" >> "$D/literal"
      if [ ! -e "$D/never_dies.$win" ] && { [ "$payload" = /exit ] || [ "$payload" = /quit ]; }; then
        printf 'zsh' > "$D/cmd.$win"
      fi
    else
      printf '%s\t%s\n' "$win" "$payload" >> "$D/keys"
    fi
    exit 0
    ;;
  *)
    exit 0
    ;;
esac
SH

  # Fake no-mistakes CLI backed by files under $FM_FAKE_NM_DIR:
  #   branch.<slug>       "<run-id> <reported-branch>" or "ZERO" (runs_on_current_branch: 0)
  #   run_branch.<id>     true branch for <id> (used by axi status --run and overview)
  #   state.<run-id>      "running" | "parked" | "cancelled"
  #   abort_fails.<id>    if present, axi abort fails and state stays active
  #   head.<run-id>       optional run head (default: the worktree HEAD)
  #   owned.<run-id>      if present, branch_sync reports pipeline_owned
  #   unreadable.<slug>   if present, axi status fails with daemon error
  #   use_overview        if present, bare `axi` prints the live runs[] overview table
  #   runs_ledger         if present, `runs` prints this ledger
  #   runs_fails          if present, `runs` fails with exit 1
  #   log                 records every invocation
  cat > "$fb/no-mistakes" <<'SH'
#!/usr/bin/env bash
set -u
D=$FM_FAKE_NM_DIR
branch=$(git symbolic-ref --quiet --short HEAD 2>/dev/null || true)
head_sha=$(git rev-parse HEAD 2>/dev/null || true)
slug=${branch//\//__}
printf '%s\t%s\n' "$branch" "$*" >> "$D/log"

emit_run() {  # <run-id> <run-branch> <state>
  local rid=$1 rbr=$2 st=$3
  printf 'run:\n'
  printf '  id: "%s"\n' "$rid"
  printf '  branch: %s\n' "$rbr"
  printf '  head: %s\n' "$(cat "$D/head.$rid" 2>/dev/null || printf '%s' "${head_sha:-deadbeef}")"
  case "$st" in
    running)
      printf '  status: running\n'
      ;;
    parked)
      printf '  status: awaiting_approval\n'
      printf '  awaiting_agent: parked 1m\n'
      printf 'gate:\n'
      printf '  step: review\n'
      ;;
    cancelled)
      printf '  status: cancelled\n'
      printf '  outcome: cancelled\n'
      ;;
  esac
  [ ! -e "$D/owned.$rid" ] || printf 'branch_sync:\n  state: pipeline_owned\n'
}

case "${1:-}:${2:-}" in
  axi:)
    if [ -e "$D/use_overview" ]; then
      rows=()
      for f in "$D"/state.*; do
        [ -f "$f" ] || continue
        rid=${f##*/state.}
        st=$(cat "$f")
        case "$st" in
          running|parked) ov_st=running ;;
          cancelled) ov_st=cancelled ;;
          *) ov_st=$st ;;
        esac
        rbr=$(cat "$D/run_branch.$rid" 2>/dev/null || printf 'unknown')
        rhd=$(cat "$D/head.$rid" 2>/dev/null || printf '%s' "${head_sha:-1234567}")
        rows+=("  $rid,$rbr,$ov_st,${rhd:0:12},\"\"")
      done
      printf 'count: %d of %d total\n' "${#rows[@]}" "${#rows[@]}"
      printf 'runs[%d]{id,branch,status,head,pr}:\n' "${#rows[@]}"
      for row in "${rows[@]}"; do
        printf '%s\n' "$row"
      done
    fi
    exit 0
    ;;
  runs:*)
    if [ -e "$D/runs_fails" ]; then
      printf 'error: simulated ledger failure\n' >&2
      exit 1
    fi
    [ ! -f "$D/runs_ledger" ] || cat "$D/runs_ledger"
    exit 0
    ;;
  axi:abort)
    run_id=''
    [ "${3:-}" = --run ] && run_id=${4:-}
    [ -n "$run_id" ] || { printf 'error: missing --run\n' >&2; exit 2; }
    if [ -e "$D/abort_fails.$run_id" ]; then
      printf 'error: simulated abort failure for %s\n' "$run_id" >&2
      exit 1
    fi
    printf 'cancelled' > "$D/state.$run_id"
    printf 'aborted: true\nrun: "%s"\nrun_status: cancelled\n' "$run_id"
    exit 0
    ;;
  axi:status)
    if [ "${3:-}" = --run ]; then
      run_id=${4:-}
      if [ ! -f "$D/state.$run_id" ]; then
        printf 'error: "run \\"%s\\" not found"\n' "$run_id" >&2
        exit 1
      fi
      st=$(cat "$D/state.$run_id")
      rbr=$(cat "$D/run_branch.$run_id" 2>/dev/null || printf '%s' "${branch:-unknown}")
      emit_run "$run_id" "$rbr" "$st"
      exit 0
    fi
    if [ -n "$slug" ] && [ -e "$D/unreadable.$slug" ]; then
      printf 'error: daemon unreachable\n' >&2
      exit 1
    fi
    if [ -n "$slug" ] && [ -f "$D/branch.$slug" ]; then
      read -r rid rbr < "$D/branch.$slug"
      if [ "$rid" = ZERO ]; then
        printf 'runs_on_current_branch: 0\n'
        exit 0
      fi
      st=$(cat "$D/state.$rid")
      emit_run "$rid" "$rbr" "$st"
      exit 0
    fi
    printf 'error: repo not initialized (run '\''no-mistakes init'\'' first)\n' >&2
    exit 1
    ;;
  *)
    exit 0
    ;;
esac
SH
  chmod +x "$fb/tmux" "$fb/no-mistakes"
  printf '%s\n' "$fb"
}

seed_fake_nm_run() {  # <world-dir> <worktree-branch> <run-id> <state> [reported-branch]
  local d=$1 branch=$2 rid=$3 st=$4 rbr=${5:-$2}
  local slug=${branch//\//__}
  printf '%s %s\n' "$rid" "$rbr" > "$d/nm-state/branch.$slug"
  printf '%s' "$rbr" > "$d/nm-state/run_branch.$rid"
  printf '%s' "$st" > "$d/nm-state/state.$rid"
}

# make_world <name>: create a primary home + one local second mate "alpha" +
# one remote second mate "beta" in data/secondmates.md, plus stubbed tmux &
# no-mistakes and a git repo inside alpha.
make_world() {  # <name>
  local d="$TMP_ROOT/$1" fb
  mkdir -p "$d/primary/data" "$d/primary/state" "$d/primary/config"
  mkdir -p "$d/alpha/data" "$d/alpha/state" "$d/alpha/config" "$d/alpha/projects" "$d/nm"
  printf 'alpha\n' > "$d/alpha/.fm-secondmate-home"
  cat > "$d/primary/data/secondmates.md" <<EOF
# Secondmates

- alpha - Alpha local second mate (home: $d/alpha; scope: local test estate; projects: app; added 2026-12-01)
- beta - Beta remote second mate (host: remote-host; root: /srv/firstmate; home: /srv/beta; scope: remote estate; projects: app; added 2026-12-01)
EOF
  fb=$(make_fake_tools "$d")
  fm_write_meta "$d/primary/state/alpha.meta" \
    "window=firstmate:fm-alpha" \
    "endpoint_task_id=alpha" \
    "kind=secondmate" \
    "harness=codex" \
    "home=$d/alpha" \
    "worktree=$d/alpha"
  printf 'codex' > "$d/tmux-state/cmd.fm-alpha"

  fm_git_init_commit "$d/alpha/projects/app"
  printf '%s\n' "$d"
}

add_stub_worker() {  # <world-dir> <task-id> <kind> <cmd-state> [never-dies]
  local d=$1 id=$2 kind=$3 cmd_state=$4 never_dies=${5:-0}
  local wt="$d/wt-$id"
  git -C "$d/alpha/projects/app" worktree add -q -b "fm/$id" "$wt"
  printf 'committed-%s\n' "$id" > "$wt/committed.txt"
  git -C "$wt" add committed.txt && git -C "$wt" commit -qm "work for $id"
  mkdir -p "$d/alpha/data/$id"
  cat > "$d/alpha/data/$id/brief.md" <<EOF
# Task
## Captain's intent
Work on $id.

## Firstmate spec
Stub worker $id.
EOF
  fm_write_meta "$d/alpha/state/$id.meta" \
    "window=firstmate:fm-$id" \
    "endpoint_task_id=$id" \
    "kind=$kind" \
    "harness=codex" \
    "project=$d/alpha/projects/app" \
    "worktree=$wt" \
    "branch=fm/$id" \
    "mode=no-mistakes"
  printf '%s' "$cmd_state" > "$d/tmux-state/cmd.fm-$id"
  [ "$never_dies" = 1 ] && : > "$d/tmux-state/never_dies.fm-$id" || true
}

run_hold() {  # <world-dir> <args...>
  local d=$1
  shift
  env -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_PROJECTS_OVERRIDE -u TMUX \
    FM_HOME="$d/primary" FM_ROOT_OVERRIDE="$ROOT" NM_HOME="$d/nm" \
    FM_FAKE_TMUX_DIR="$d/tmux-state" FM_FAKE_NM_DIR="$d/nm-state" \
    FM_CONTROL_POLL=0.05 FM_CONTROL_EXIT_WAIT=0.3 FM_CONTROL_SETTLE_WAIT=0.1 \
    PATH="$d/fakebin:$PATH" \
    "$HOLD" "$@"
}

# 1. Default finish mode leaves workers, validations, and mate alone; repeat no-op; status & fleet-read
test_finish_hold_leaves_workers_and_validations_alone() {
  local d out json set_at1 set_at2 fr
  d=$(make_world finish)
  add_stub_worker "$d" w1 ship codex
  add_stub_worker "$d" w2 scout zsh
  seed_fake_nm_run "$d" "fm/w1" "run-finish-1" running

  json=$(run_hold "$d" status alpha --json)
  assert_equals "fm-estate-hold.status.v1" "$(jq -r '.schema' <<< "$json")" "status schema"
  assert_equals "false" "$(jq -r '.held' <<< "$json")" "not held initially"
  assert_equals "1" "$(jq -r '.running' <<< "$json")" "running count before hold"

  out=$(run_hold "$d" hold alpha --reason "deploy freeze" --actor captain)
  assert_contains "$out" "held: alpha mode=finish actor=captain" "finish hold summary"
  assert_contains "$out" "running=1" "finish hold running count"
  assert_contains "$out" "reason=deploy freeze" "finish hold reason"
  assert_equals "codex" "$(cat "$d/tmux-state/cmd.fm-w1")" "finish leaves running worker alive"
  assert_equals "codex" "$(cat "$d/tmux-state/cmd.fm-alpha")" "finish leaves second mate session alive"
  assert_equals "running" "$(cat "$d/nm-state/state.run-finish-1")" "finish leaves validation run active"
  [ ! -f "$d/tmux-state/literal" ] || fail "finish mode must not send any exit commands"
  [ ! -f "$d/nm-state/log" ] || fail "finish mode must not touch no-mistakes"

  [ -f "$d/alpha/state/estate-hold.json" ] || fail "hold record missing in mate home"
  set_at1=$(jq -r '.set_at' "$d/alpha/state/estate-hold.json")

  sleep 1
  out=$(run_hold "$d" hold alpha --mode finish --actor other)
  assert_contains "$out" "unchanged: alpha is already on hold (mode=finish" "repeat hold says unchanged"
  set_at2=$(jq -r '.set_at' "$d/alpha/state/estate-hold.json")
  assert_equals "$set_at1" "$set_at2" "repeat hold leaves set_at unchanged"
  assert_equals "captain" "$(jq -r '.actor' "$d/alpha/state/estate-hold.json")" "repeat hold leaves actor unchanged"
  assert_equals "deploy freeze" "$(jq -r '.reason' "$d/alpha/state/estate-hold.json")" "repeat hold leaves reason unchanged"

  json=$(run_hold "$d" status --json)
  assert_equals "2" "$(jq -r '.mates | length' <<< "$json")" "status all lists local and remote mates"
  assert_equals "finish" "$(jq -r '.mates[] | select(.mate == "alpha") | .mode' <<< "$json")" "status all alpha mode"
  assert_equals "remote" "$(jq -r '.mates[] | select(.mate == "beta") | .reason' <<< "$json")" "status all beta remote"

  fr=$(env -u FM_STATE_OVERRIDE -u FM_CONFIG_OVERRIDE -u TMUX \
    FM_HOME="$d/alpha" FM_FAKE_TMUX_DIR="$d/tmux-state" PATH="$d/fakebin:$PATH" \
    "$FLEET_READ" hold)
  assert_equals "fm-fleet-read.hold.v1" "$(jq -r '.schema' <<< "$fr")" "fleet-read hold schema"
  assert_equals "true" "$(jq -r '.held' <<< "$fr")" "fleet-read held"
  assert_equals "finish" "$(jq -r '.mode' <<< "$fr")" "fleet-read mode"
  assert_equals "$set_at1" "$(jq -r '.set_at' <<< "$fr")" "fleet-read set_at"
  assert_equals "deploy freeze" "$(jq -r '.reason' <<< "$fr")" "fleet-read reason"
  assert_equals "1" "$(jq -r '.running' <<< "$fr")" "fleet-read running"

  pass "finish mode leaves workers, validations, and mate alone, repeats no-op, and surfaces in status and fleet-read"
}

# 2. finish -> stop: exits workers first, aborts own running + parked runs, never touches sibling branch's run, keeps uncommitted changes, resume lists stopped workers + validations + recover note
test_stop_aborts_own_running_and_parked_runs_not_sibling_and_resume_lists() {
  local d out fr
  d=$(make_world stop-flow)
  add_stub_worker "$d" w1 ship codex
  add_stub_worker "$d" w2 ship codex
  add_stub_worker "$d" w3 scout codex
  add_stub_worker "$d" w4 ship zsh

  # Uncommitted tracked edit + untracked file in w1's worktree must survive.
  printf 'dirty-edit\n' >> "$d/wt-w1/committed.txt"
  printf 'untracked-note\n' > "$d/wt-w1/scratch.txt"

  # w1 has an executing run on fm/w1; w2 has a parked run on fm/w2;
  # w4's axi status returns a SIBLING branch's active run (fm/other-mate-task)
  # which must NEVER be aborted.
  seed_fake_nm_run "$d" "fm/w1" "run-exec-1" running "fm/w1"
  seed_fake_nm_run "$d" "fm/w2" "run-parked-2" parked "fm/w2"
  seed_fake_nm_run "$d" "fm/w4" "run-sibling-9" running "fm/other-mate-task"

  run_hold "$d" hold alpha --mode finish --reason "cooling down" --actor captain >/dev/null
  out=$(run_hold "$d" hold alpha --mode stop --actor captain)
  assert_contains "$out" "stopped: w1" "w1 stopped"
  assert_contains "$out" "validation-stopped: w1 run=run-exec-1" "w1 active run aborted"
  assert_contains "$out" "stopped: w2" "w2 stopped"
  assert_contains "$out" "validation-stopped: w2 run=run-parked-2" "w2 parked run aborted"
  assert_contains "$out" "stopped: w3" "w3 scout stopped"
  assert_contains "$out" "mode=stop (changed from finish)" "mode transition reported"
  assert_contains "$out" "stopped=3 validations=2 failed=0 running=0" "stop summary counts"
  assert_contains "$out" "reason=cooling down" "reason preserved across finish->stop"

  # Own runs aborted; sibling branch's run untouched!
  assert_equals "cancelled" "$(cat "$d/nm-state/state.run-exec-1")" "w1 executing run cancelled"
  assert_equals "cancelled" "$(cat "$d/nm-state/state.run-parked-2")" "w2 parked run cancelled"
  assert_equals "running" "$(cat "$d/nm-state/state.run-sibling-9")" "sibling branch run was NOT touched"
  assert_not_contains "$(cat "$d/nm-state/log")" "axi abort --run run-sibling-9" "sibling run never passed to abort"

  # Workers stopped; second mate stayed up; uncommitted changes & records stayed.
  assert_equals "zsh" "$(cat "$d/tmux-state/cmd.fm-w1")" "w1 agent stopped"
  assert_equals "zsh" "$(cat "$d/tmux-state/cmd.fm-w2")" "w2 agent stopped"
  assert_equals "codex" "$(cat "$d/tmux-state/cmd.fm-alpha")" "second mate session stayed up in stop mode"
  assert_contains "$(cat "$d/wt-w1/committed.txt")" "dirty-edit" "uncommitted edit preserved"
  assert_equals "untracked-note" "$(cat "$d/wt-w1/scratch.txt")" "untracked file preserved"
  [ -f "$d/alpha/state/w1.meta" ] || fail "w1 task record removed"
  assert_contains "$(cat "$d/alpha/state/w1.control-parked")" "hold=estate" "a worker the hold ended is marked"
  assert_not_contains "$(cat "$d/alpha/state/w4.control-parked")" "hold=estate" "a worker already down is not marked"

  # Second stop after full success prints unchanged and exits 0.
  out=$(run_hold "$d" hold alpha --mode stop --actor captain)
  assert_contains "$out" "unchanged: alpha is already on hold (mode=stop" "second stop after full success says unchanged"
  assert_contains "$(cat "$d/alpha/state/w1.control-parked")" "hold=estate" "a repeated stop keeps the mark"

  # Resume removes hold, lists stopped workers and validations, and prints sync --recover note.
  out=$(run_hold "$d" resume alpha --actor captain)
  assert_contains "$out" "resumed: alpha actor=captain" "resume confirmed"
  assert_contains "$out" "stopped-workers: w1, w2, w3" "resume lists stopped workers"
  assert_contains "$out" "stopped-validations: w1 (run-exec-1), w2 (run-parked-2)" "resume lists aborted validations"
  assert_contains "$out" "no-mistakes axi sync --recover" "resume notes axi sync --recover"
  [ ! -e "$d/alpha/state/estate-hold.json" ] || fail "hold record still exists after resume"
  assert_equals "zsh" "$(cat "$d/tmux-state/cmd.fm-w1")" "resume does not auto-relaunch w1"

  # Repeat resume says unchanged.
  out=$(run_hold "$d" resume alpha --actor captain)
  assert_contains "$out" "unchanged: alpha is not on hold" "repeat resume says unchanged"

  fr=$(env -u FM_STATE_OVERRIDE -u FM_CONFIG_OVERRIDE -u TMUX \
    FM_HOME="$d/alpha" FM_FAKE_TMUX_DIR="$d/tmux-state" PATH="$d/fakebin:$PATH" \
    "$FLEET_READ" hold)
  assert_equals "false" "$(jq -r '.held' <<< "$fr")" "fleet-read after resume shows not held"

  pass "stop exits workers and aborts own running/parked runs without touching sibling runs, keeps changes, and resume lists them with recovery note"
}

# 3. Abort failure exits 1, keeps hold, and repeat retries abort; unreadable run state exits 1
test_validation_abort_failure_and_unreadable_state_retry() {
  local d out rc=0
  d=$(make_world val-retry)
  add_stub_worker "$d" w1 ship codex
  add_stub_worker "$d" w2 ship zsh
  seed_fake_nm_run "$d" "fm/w1" "run-stuck-1" running "fm/w1"
  : > "$d/nm-state/abort_fails.run-stuck-1"
  : > "$d/nm-state/unreadable.fm__w2"

  # First stop: w1 agent exits, w1 abort fails, w2 validation unreadable -> exits 1, hold stands.
  out=$(run_hold "$d" hold alpha --mode stop --actor captain 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "expected exit 1 on validation abort failure and unreadable state"
  assert_contains "$out" "stopped: w1" "w1 worker still exited before abort attempt"
  assert_contains "$out" "stop-failed: w1 run=run-stuck-1:" "failed abort names worker and run id"
  assert_contains "$out" "stop-failed: w2:" "unreadable validation names worker"
  [ -f "$d/alpha/state/estate-hold.json" ] || fail "hold must still stand after abort failure"
  assert_equals "running" "$(cat "$d/nm-state/state.run-stuck-1")" "failed abort left run active"

  # Clear both faults and repeat stop: retries abort on w1 (already-stopped worker!) and succeeds.
  rm -f "$d/nm-state/abort_fails.run-stuck-1" "$d/nm-state/unreadable.fm__w2"
  out=$(run_hold "$d" hold alpha --mode stop --actor other)
  assert_contains "$out" "validation-stopped: w1 run=run-stuck-1" "repeat stop retried and aborted w1 run"
  assert_equals "cancelled" "$(cat "$d/nm-state/state.run-stuck-1")" "w1 run cancelled on retry"

  # Next repeat after everything settled says unchanged.
  out=$(run_hold "$d" hold alpha --mode stop --actor other)
  assert_contains "$out" "unchanged: alpha is already on hold (mode=stop" "repeat after full stop says unchanged"

  pass "validation abort failure and unreadable state exit 1 naming worker/run, keep hold, and retry cleanly on repeat"
}

# Work the hold touched without a confirmed worker stop still carries the mark
# that --clear honors after resume; a worker exited by hand never does.
test_stop_marks_unconfirmed_exits_and_aborted_validations() {
  local d out rc=0 park
  d=$(make_world unconfirmed-marks)
  park="$d/alpha/state"
  add_stub_worker "$d" slow ship codex 1
  add_stub_worker "$d" typing ship codex
  add_stub_worker "$d" down ship zsh
  add_stub_worker "$d" lateabort ship zsh
  add_stub_worker "$d" byhand ship zsh
  printf '╭────╮\n│ draft text │\n╰────╯\n' > "$d/tmux-state/pane.fm-typing"
  seed_fake_nm_run "$d" "fm/down" "run-down" parked
  seed_fake_nm_run "$d" "fm/lateabort" "run-late" running
  : > "$d/nm-state/abort_fails.run-late"

  out=$(run_hold "$d" hold alpha --mode stop --actor captain 2>&1) || rc=$?
  expect_code 1 "$rc" "an unconfirmed exit fails the stop"
  assert_contains "$out" "exit=unconfirmed" "the slow worker's exit is unconfirmed"
  assert_contains "$out" "stop-failed: typing:" "the exit of a worker holding pending text is refused"
  assert_contains "$out" "validation-stopped: down run=run-down" "the down worker's validation is aborted"
  assert_contains "$(cat "$park/slow.control-parked" 2>/dev/null)" "outcome=unconfirmed hold=estate" "an unconfirmed exit is marked"
  [ ! -e "$park/typing.control-parked" ] || fail "an exit refused before anything was sent must not be marked"

  # The slow worker stops late and the late abort lands, so the repeat finds
  # nothing left to stop.
  printf 'zsh' > "$d/tmux-state/cmd.fm-slow"
  printf 'zsh' > "$d/tmux-state/cmd.fm-typing"
  printf 'cancelled' > "$d/nm-state/state.run-late"
  out=$(run_hold "$d" hold alpha --mode stop --actor captain)
  assert_contains "$out" "unchanged: alpha is already on hold (mode=stop" "the repeated stop finds nothing to stop"
  run_hold "$d" resume alpha --actor captain >/dev/null
  assert_contains "$(cat "$park/slow.control-parked")" "outcome=already-stopped hold=estate" "a late stop keeps the mark after resume"
  assert_contains "$(cat "$park/down.control-parked")" "outcome=already-stopped hold=estate" "a down worker whose validation was aborted is marked"
  assert_contains "$(cat "$park/lateabort.control-parked")" "hold=estate" "a validation whose abort landed late is marked"
  assert_not_contains "$(cat "$park/byhand.control-parked")" "hold=estate" "a worker already down with no validation is not marked"
  assert_not_contains "$(cat "$park/typing.control-parked")" "hold=estate" "a worker stopped by hand after a refused exit is not marked"
  pass "stop marks unconfirmed exits and aborted validations, and no worker exited by hand"
}

# A parked run whose head this copy cannot verify is aborted when the pipeline
# owns the branch and reported by run id otherwise; never skipped.
test_stop_never_skips_an_active_run_on_the_worker_branch() {
  local d out rc=0
  d=$(make_world unfetched-head)
  add_stub_worker "$d" owned1 ship zsh
  add_stub_worker "$d" foreign1 ship zsh
  add_stub_worker "$d" behind1 ship zsh
  add_stub_worker "$d" kept1 ship zsh
  add_stub_worker "$d" moved1 ship zsh
  add_stub_worker "$d" nobranch1 ship zsh
  seed_fake_nm_run "$d" "fm/owned1" "run-owned" parked
  printf '1111111111111111111111111111111111111111' > "$d/nm-state/head.run-owned"
  : > "$d/nm-state/owned.run-owned"
  seed_fake_nm_run "$d" "fm/foreign1" "run-unfetched" parked
  printf '2222222222222222222222222222222222222222' > "$d/nm-state/head.run-unfetched"
  seed_fake_nm_run "$d" "fm/behind1" "run-behind" parked
  git -C "$d/wt-behind1" rev-parse HEAD~1 > "$d/nm-state/head.run-behind"
  git -C "$d/wt-kept1" checkout -q -b kept/earlier
  seed_fake_nm_run "$d" "kept/earlier" "run-kept" running
  git -C "$d/wt-moved1" checkout -q -b elsewhere
  seed_fake_nm_run "$d" "elsewhere" "run-moved" running "fm/moved1"
  grep -v '^branch=' "$d/alpha/state/nobranch1.meta" > "$d/nobranch1.meta"
  mv "$d/nobranch1.meta" "$d/alpha/state/nobranch1.meta"
  seed_fake_nm_run "$d" "fm/nobranch1" "run-nobranch" running

  out=$(run_hold "$d" hold alpha --mode stop --actor captain 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "expected exit 1 while runs cannot be attributed"
  assert_contains "$out" "validation-stopped: owned1 run=run-owned" "pipeline-owned parked run aborted"
  assert_contains "$out" "validation-stopped: kept1 run=run-kept" "run on checked-out kept branch aborted"
  assert_contains "$out" "validation-stopped: nobranch1 run=run-nobranch" "record without branch= still checked"
  assert_contains "$out" "stop-failed: foreign1: active validation run run-unfetched" "unfetched head reported"
  assert_contains "$out" "stop-failed: behind1: active validation run run-behind" "head behind worktree reported"
  assert_contains "$out" "stop-failed: moved1: active validation run run-moved" "task-branch run reported"
  assert_equals "parked" "$(cat "$d/nm-state/state.run-unfetched")" "unattributed run not aborted"

  pass "stop aborts or reports every active run on a worker's branch"
}

test_stop_reports_missing_validation_cli_for_no_mistakes_tasks() {
  local d out rc=0 tool dir
  d=$(make_world no-cli)
  add_stub_worker "$d" nm1 ship zsh
  add_stub_worker "$d" pr1 ship zsh
  sed 's/^mode=.*/mode=direct-PR/' "$d/alpha/state/pr1.meta" > "$d/pr1.meta"
  mv "$d/pr1.meta" "$d/alpha/state/pr1.meta"
  rm "$d/fakebin/no-mistakes"
  mkdir "$d/sysbin"
  local IFS=:
  for dir in $PATH; do
    for tool in "$dir"/*; do
      [ -x "$tool" ] && [ "${tool##*/}" != no-mistakes ] && [ ! -e "$d/sysbin/${tool##*/}" ] || continue
      ln -s "$tool" "$d/sysbin/${tool##*/}"
    done
  done
  unset IFS

  out=$(PATH="$d/sysbin" run_hold "$d" hold alpha --mode stop --actor captain 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "expected exit 1 when validation state cannot be read"
  assert_contains "$out" "stop-failed: nm1: could not read validation state" "no-mistakes task reported"
  assert_not_contains "$out" "stop-failed: pr1:" "direct-PR task needs no validation CLI"

  pass "stop reports a missing validation CLI only for no-mistakes tasks"
}

# Cross-branch axi status answer, runs_on_current_branch: 0, kept branch, and
# runs-ledger fallback all find the worker's own run via inventory without
# touching another branch's run.
test_stop_consults_inventory_for_foreign_zero_and_kept_branches() {
  local d out rc=0 head_led
  d=$(make_world inventory-fallback)
  : > "$d/nm-state/use_overview"
  add_stub_worker "$d" foreign_ans ship zsh
  add_stub_worker "$d" zero_ans ship zsh
  add_stub_worker "$d" kept_zero ship zsh
  add_stub_worker "$d" moved_zero ship zsh
  add_stub_worker "$d" clean_foreign ship zsh

  # Sibling run on an unrelated branch must stay untouched.
  printf 'fm/other-branch' > "$d/nm-state/run_branch.run-other"
  printf 'running' > "$d/nm-state/state.run-other"
  printf 'abcdef1234567890' > "$d/nm-state/head.run-other"

  # 1. axi status answers with foreign fm/other-branch, while fm/foreign_ans has a parked run in overview.
  printf 'run-other fm/other-branch\n' > "$d/nm-state/branch.fm__foreign_ans"
  printf 'fm/foreign_ans' > "$d/nm-state/run_branch.run-hidden"
  printf 'parked' > "$d/nm-state/state.run-hidden"
  git -C "$d/wt-foreign_ans" rev-parse HEAD > "$d/nm-state/head.run-hidden"

  # 2. axi status answers runs_on_current_branch: 0, while fm/zero_ans has a running run in overview.
  printf 'ZERO -\n' > "$d/nm-state/branch.fm__zero_ans"
  printf 'fm/zero_ans' > "$d/nm-state/run_branch.run-zero"
  printf 'running' > "$d/nm-state/state.run-zero"
  git -C "$d/wt-zero_ans" rev-parse HEAD > "$d/nm-state/head.run-zero"

  # 3. Kept branch checked out; axi status answers runs_on_current_branch: 0; overview has run on kept branch.
  git -C "$d/wt-kept_zero" checkout -q -b kept/reused
  printf 'ZERO -\n' > "$d/nm-state/branch.kept__reused"
  printf 'kept/reused' > "$d/nm-state/run_branch.run-kept-inv"
  printf 'parked' > "$d/nm-state/state.run-kept-inv"
  git -C "$d/wt-kept_zero" rev-parse HEAD > "$d/nm-state/head.run-kept-inv"

  # 4. Task branch has active run while another branch is checked out and axi status answers runs_on_current_branch: 0.
  git -C "$d/wt-moved_zero" checkout -q -b elsewhere2
  printf 'ZERO -\n' > "$d/nm-state/branch.elsewhere2"
  printf 'fm/moved_zero' > "$d/nm-state/run_branch.run-moved-inv"
  printf 'running' > "$d/nm-state/state.run-moved-inv"
  git -C "$d/wt-moved_zero" rev-parse HEAD > "$d/nm-state/head.run-moved-inv"

  # 5. Clean worker whose axi status returns foreign fm/other-branch and has no own run in overview.
  printf 'run-other fm/other-branch\n' > "$d/nm-state/branch.fm__clean_foreign"

  out=$(run_hold "$d" hold alpha --mode stop --actor captain 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "expected exit 1 because moved_zero task-branch run is unattributable"
  assert_contains "$out" "validation-stopped: foreign_ans run=run-hidden" "foreign-branch status still aborts own run from overview"
  assert_contains "$out" "validation-stopped: zero_ans run=run-zero" "runs_on_current_branch: 0 still aborts own run from overview"
  assert_contains "$out" "validation-stopped: kept_zero run=run-kept-inv" "kept branch run aborted via overview"
  assert_contains "$out" "stop-failed: moved_zero: active validation run run-moved-inv on branch fm/moved_zero" "task-branch run found via overview and reported unattributable"
  assert_not_contains "$out" "clean_foreign" "clean worker with only foreign-branch answer succeeds quietly"
  assert_equals "cancelled" "$(cat "$d/nm-state/state.run-hidden")" "run-hidden cancelled"
  assert_equals "cancelled" "$(cat "$d/nm-state/state.run-zero")" "run-zero cancelled"
  assert_equals "cancelled" "$(cat "$d/nm-state/state.run-kept-inv")" "run-kept-inv cancelled"
  assert_equals "running" "$(cat "$d/nm-state/state.run-moved-inv")" "unattributable task-branch run not aborted"
  assert_equals "running" "$(cat "$d/nm-state/state.run-other")" "unrelated branch run never touched"

  # 6. Ledger fallback when axi overview is unavailable: active run in runs ledger fails closed, never skips.
  d=$(make_world ledger-fallback)
  add_stub_worker "$d" led1 ship zsh
  printf 'ZERO -\n' > "$d/nm-state/branch.fm__led1"
  head_led=$(git -C "$d/wt-led1" rev-parse --short HEAD)
  printf 'running fm/led1 %s 2026-12-22 12:00\n' "$head_led" > "$d/nm-state/runs_ledger"
  rc=0
  out=$(run_hold "$d" hold alpha --mode stop --actor captain 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "expected exit 1 when active run exists only in runs ledger"
  assert_contains "$out" "stop-failed: led1: active validation run (running) on branch fm/led1 found in runs ledger" "ledger-only active run reported"

  # Failed runs ledger read also fails closed.
  : > "$d/nm-state/runs_fails"
  rc=0
  out=$(run_hold "$d" hold alpha --mode stop --actor captain 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "expected exit 1 when runs ledger read fails"
  assert_contains "$out" "stop-failed: led1: could not read validation run ledger" "failed runs ledger read reported"

  pass "stop consults run inventory and ledger fallback for foreign, zero, and kept-branch answers"
}

# When fm-control exit fails, stop still aborts that worker's own validation
# run, names its run id, still reports the worker by name, and exits non-zero.
test_stop_aborts_validation_even_when_worker_exit_fails() {
  local d out rc=0 json
  d=$(make_world exit-fail-abort)
  add_stub_worker "$d" stubborn1 ship codex 1
  seed_fake_nm_run "$d" "fm/stubborn1" "run-stubborn-1" running

  out=$(run_hold "$d" hold alpha --mode stop --actor captain 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "expected non-zero exit when worker exit fails"
  assert_contains "$out" "stop-failed: stubborn1:" "worker exit failure reported by name"
  assert_contains "$out" "validation-stopped: stubborn1 run=run-stubborn-1" "validation still aborted and named by run id"
  assert_equals "cancelled" "$(cat "$d/nm-state/state.run-stubborn-1")" "validation run cancelled despite exit failure"
  assert_equals "codex" "$(cat "$d/tmux-state/cmd.fm-stubborn1")" "stubborn worker still alive as simulated"
  assert_contains "$(cat "$d/tmux-state/literal")" "fm-stubborn1" "exit was still attempted first"
  assert_contains "$(cat "$d/alpha/state/stubborn1.control-parked")" "outcome=unconfirmed hold=estate" "a survivor whose validation was aborted is marked"

  json=$(run_hold "$d" status alpha --json)
  assert_equals '[{"run_id":"run-stubborn-1","task":"stubborn1"}]' \
    "$(jq -cS '.stopped_validations' <<< "$json")" "aborted run persisted in hold record"

  pass "stop aborts worker validation run even when worker exit fails and still exits non-zero"
}

# 4. Partial worker exit failure + unreadable endpoint on repeat (review-5)
test_stop_partial_failure_and_unreadable_endpoint_on_repeat() {
  local d out rc=0 json set_at
  d=$(make_world partial-fail)
  add_stub_worker "$d" good1 ship codex 0
  add_stub_worker "$d" stubborn1 ship codex 1
  add_stub_worker "$d" blind1 ship codex 0
  : > "$d/tmux-state/unreadable.fm-blind1"

  out=$(run_hold "$d" hold alpha --mode stop --actor captain 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "expected non-zero exit when workers fail to stop"
  assert_contains "$out" "stopped: good1" "good worker still stopped"
  assert_contains "$out" "stop-failed: stubborn1:" "stubborn worker reported by name"
  assert_contains "$out" "stop-failed: blind1:" "unreadable endpoint worker reported by name"

  [ -f "$d/alpha/state/estate-hold.json" ] || fail "hold record must still stand after stop failure"
  json=$(run_hold "$d" status alpha --json)
  assert_equals "true" "$(jq -r '.held' <<< "$json")" "hold stands after partial stop failure"
  assert_equals '["good1"]' "$(jq -c '.stopped_workers' <<< "$json")" "stopped worker recorded immediately"

  set_at=$(jq -r '.set_at' "$d/alpha/state/estate-hold.json")
  # Allow stubborn1 to exit, but KEEP blind1 unreadable: repeat must STILL fail by name (never print unchanged!).
  rm "$d/tmux-state/never_dies.fm-stubborn1"
  rc=0
  out=$(run_hold "$d" hold alpha --mode stop --actor other 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "repeat stop must exit non-zero while blind1 endpoint is unreadable"
  assert_contains "$out" "stopped: stubborn1" "repeat stopped stubborn1"
  assert_contains "$out" "stop-failed: blind1:" "repeat still fails blind1 by name"
  assert_not_contains "$out" "unchanged:" "repeat with unreadable endpoint must never print unchanged"
  assert_equals '["good1","stubborn1"]' "$(jq -c '.stopped_workers' "$d/alpha/state/estate-hold.json")" "both stopped workers persisted"
  assert_equals "$set_at captain" "$(jq -r '.set_at + " " + .actor' "$d/alpha/state/estate-hold.json")" "retry keeps original hold metadata"

  # Restore blind1 readability: repeat now stops blind1 cleanly, and the next repeat says unchanged.
  rm "$d/tmux-state/unreadable.fm-blind1"
  out=$(run_hold "$d" hold alpha --mode stop --actor other)
  assert_contains "$out" "stopped: blind1" "blind1 stopped once readable"
  out=$(run_hold "$d" hold alpha --mode stop --actor captain)
  assert_contains "$out" "unchanged: alpha is already on hold (mode=stop" "nothing left failing says unchanged"

  pass "partial exit failure and unreadable endpoint on repeat fail by name, keep hold, and converge on retry"
}

# 5. Stop waits for in-flight spawns
start_inflight_spawn() {  # <world-dir> <task-id> <seconds>
  local d=$1 id=$2 seconds=$3
  add_stub_worker "$d" "$id" ship zsh
  mv "$d/alpha/state/$id.meta" "$d/pending-$id.meta"
  FM_STATE_OVERRIDE="$d/alpha/state" bash -c '
    . "$1/bin/fm-wake-lib.sh"
    fm_lock_try_acquire "$2/alpha/state/.spawn-$3.lock" || exit 1
    : > "$2/locked-$3"
    sleep "$4"
    mv "$2/pending-$3.meta" "$2/alpha/state/$3.meta"
    printf codex > "$2/tmux-state/cmd.fm-$3"
    fm_lock_release "$2/alpha/state/.spawn-$3.lock"
  ' _ "$ROOT" "$d" "$id" "$seconds" &
  while [ ! -e "$d/locked-$id" ]; do sleep 0.05; done
}

test_stop_waits_for_inflight_spawn() {
  local d out rc=0
  d=$(make_world inflight)
  start_inflight_spawn "$d" late1 2
  out=$(run_hold "$d" hold alpha --mode stop --actor captain)
  wait
  assert_contains "$out" "stopped: late1" "spawn in flight at hold time is stopped"
  assert_equals "zsh" "$(cat "$d/tmux-state/cmd.fm-late1")" "late worker agent stopped"

  d=$(make_world inflight-timeout)
  start_inflight_spawn "$d" slow1 4
  out=$(FM_ESTATE_HOLD_SPAWN_WAIT=1 run_hold "$d" hold alpha --mode stop --actor captain 2>&1) || rc=$?
  wait
  [ "$rc" -ne 0 ] || fail "expected non-zero exit when a spawn outlasts the wait"
  assert_contains "$out" "stop-failed: slow1: spawn still in flight" "in-flight spawn reported by name"

  pass "stop hold waits for in-flight spawns and reports one that outlasts the wait"
}

# 6. Remote mate refused clearly on hold, resume, single-mate status
test_remote_mate_refused() {
  local d out rc=0
  d=$(make_world remote-refuse)

  out=$(run_hold "$d" hold beta --actor captain 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "expected refusal for remote mate on hold"
  assert_contains "$out" "remote host 'remote-host'" "remote hold refusal names host"

  rc=0
  out=$(run_hold "$d" resume beta --actor captain 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "expected refusal for remote mate on resume"
  assert_contains "$out" "remote host 'remote-host'" "remote resume refusal names host"

  rc=0
  out=$(run_hold "$d" status beta --json 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "expected refusal for remote mate on single status"
  assert_contains "$out" "remote host 'remote-host'" "remote status refusal names host"

  pass "remote second mate is refused with a clear message"
}

# 7. Session start surfaces hold (and omits it when absent)
test_session_start_surfaces_hold() {
  local d out
  d=$(make_world session-start)
  add_stub_worker "$d" w1 ship codex

  out=$(env -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE -u TMUX \
    FM_HOME="$d/alpha" FM_ROOT_OVERRIDE="$ROOT" FM_BOOTSTRAP_DETECT_ONLY=1 \
    FM_FAKE_TMUX_DIR="$d/tmux-state" PATH="$d/fakebin:$PATH" \
    "$SESSION_START" 2>&1)
  assert_not_contains "$out" "ESTATE HOLD" "session start omits ESTATE HOLD when not held"

  run_hold "$d" hold alpha --mode finish --reason "overnight pause" --actor captain >/dev/null
  out=$(env -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE -u TMUX \
    FM_HOME="$d/alpha" FM_ROOT_OVERRIDE="$ROOT" FM_BOOTSTRAP_DETECT_ONLY=1 \
    FM_FAKE_TMUX_DIR="$d/tmux-state" PATH="$d/fakebin:$PATH" \
    "$SESSION_START" 2>&1)
  assert_contains "$out" "ESTATE HOLD" "session start shows ESTATE HOLD section"
  assert_contains "$out" "active - mode=finish, set by captain at" "session start shows mode, actor, time"
  assert_contains "$out" "running=1" "session start shows running count"
  assert_contains "$out" "reason: overnight pause" "session start shows reason"

  pass "session start omits estate hold when absent and surfaces mode, actor, time, reason, and running count when present"
}

# 8. Hold survives /updatefirstmate fast-forward
test_hold_survives_updatefirstmate() {
  local d="$TMP_ROOT/update-survives" origin primary mate before after
  origin="$d/origin.git"
  primary="$d/primary"
  mate="$d/mate"
  mkdir -p "$d"
  git init --bare -q -b main "$origin"
  git clone -q "$origin" "$primary"
  mkdir -p "$primary/bin" "$primary/data" "$primary/state" "$primary/config"
  printf '# Firstmate\n' > "$primary/AGENTS.md"
  printf 'v1\n' > "$primary/README.md"
  printf 'state/\ndata/\nconfig/\nprojects/\n.fm-secondmate-home\n' > "$primary/.gitignore"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$primary/bin/tool.sh"
  chmod +x "$primary/bin/tool.sh"
  git -C "$primary" add AGENTS.md README.md .gitignore bin/tool.sh
  git -C "$primary" commit -qm "initial"
  git -C "$primary" push -q -u origin main
  git -C "$primary" remote set-head origin main >/dev/null 2>&1 || true

  git -C "$primary" worktree add -q --detach "$mate" main
  mkdir -p "$mate/state" "$mate/data" "$mate/config"
  printf 'alpha\n' > "$mate/.fm-secondmate-home"
  cat > "$primary/data/secondmates.md" <<EOF
# Secondmates

- alpha - Alpha mate (home: $mate; scope: test; projects: none; added 2026-12-01)
EOF

  env -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE -u TMUX \
    FM_HOME="$primary" FM_ROOT_OVERRIDE="$ROOT" \
    "$HOLD" hold alpha --mode finish --reason "survives update" --actor captain >/dev/null
  before=$(cat "$mate/state/estate-hold.json")

  git clone -q "$origin" "$d/pusher"
  printf 'v2\n' > "$d/pusher/README.md"
  git -C "$d/pusher" add README.md && git -C "$d/pusher" commit -qm "update v2"
  git -C "$d/pusher" push -q origin main

  env -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE -u TMUX \
    FM_HOME="$primary" FM_ROOT_OVERRIDE="$primary" \
    "$UPDATE" >/dev/null

  assert_equals "v2" "$(cat "$mate/README.md")" "update fast-forwarded secondmate checkout"
  [ -f "$mate/state/estate-hold.json" ] || fail "hold record lost during /updatefirstmate"
  after=$(cat "$mate/state/estate-hold.json")
  assert_equals "$before" "$after" "hold record survived /updatefirstmate byte-identical"

  pass "estate hold record survives /updatefirstmate unchanged"
}

# 9. Corrupt hold record fails closed in status and fleet-read
test_corrupt_record_fails_closed() {
  local d fr rc=0 out
  d=$(make_world corrupt)
  printf '{broken json' > "$d/alpha/state/estate-hold.json"

  fr=$(env -u FM_STATE_OVERRIDE -u FM_CONFIG_OVERRIDE -u TMUX \
    FM_HOME="$d/alpha" FM_FAKE_TMUX_DIR="$d/tmux-state" PATH="$d/fakebin:$PATH" \
    "$FLEET_READ" hold)
  assert_equals "false" "$(jq -r '.available' <<< "$fr")" "fleet-read reports unavailable on corrupt record"
  assert_equals "hold-unreadable" "$(jq -r '.reason' <<< "$fr")" "fleet-read reason is hold-unreadable"

  out=$(run_hold "$d" status alpha --json 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "status single mate must exit non-zero on corrupt record"
  assert_equals "hold-unreadable" "$(jq -r '.reason' <<< "$out")" "status reports hold-unreadable"

  pass "corrupt hold record fails closed in fleet-read and status"
}

fm_test_run \
  test_finish_hold_leaves_workers_and_validations_alone \
  test_stop_aborts_own_running_and_parked_runs_not_sibling_and_resume_lists \
  test_validation_abort_failure_and_unreadable_state_retry \
  test_stop_marks_unconfirmed_exits_and_aborted_validations \
  test_stop_never_skips_an_active_run_on_the_worker_branch \
  test_stop_reports_missing_validation_cli_for_no_mistakes_tasks \
  test_stop_consults_inventory_for_foreign_zero_and_kept_branches \
  test_stop_aborts_validation_even_when_worker_exit_fails \
  test_stop_partial_failure_and_unreadable_endpoint_on_repeat \
  test_stop_waits_for_inflight_spawn \
  test_remote_mate_refused \
  test_session_start_surfaces_hold \
  test_hold_survives_updatefirstmate \
  test_corrupt_record_fails_closed
