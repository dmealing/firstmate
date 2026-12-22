#!/usr/bin/env bash
# Behavior tests for estate hold enforcement in bin/fm-spawn.sh and
# bin/fm-control.sh relaunch:
#   - No hold record behaves identically to today (fresh ship and scout spawn).
#   - While on hold (finish or stop), fresh ship and scout spawns print one
#     `deferred:` line naming the hold and exit 75 with the backlog item left
#     queued and no worktree/endpoint/meta created.
#   - Relaunching an already-running task is allowed in `finish` mode and
#     deferred with exit 75 in `stop` mode (both fm-spawn.sh --relaunch and
#     fm-control.sh relaunch).
#   - After `resume`, a stopped worker can be relaunched and new work spawns.
#   - A corrupt hold record fails closed (exit 1).
#
# Uses temporary homes and stub tmux/treehouse binaries only.
set -eu

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

unset TASKS_AXI_BACKEND || :
fm_git_identity
TMP_ROOT=$(fm_test_tmproot fm-estate-hold-spawn)
mkdir -p "$TMP_ROOT"
TMP_ROOT=$(cd "$TMP_ROOT" && pwd)
trap 'chmod -R u+w "$TMP_ROOT" 2>/dev/null || true; rm -rf "$TMP_ROOT"' EXIT

SPAWN="$ROOT/bin/fm-spawn.sh"
CONTROL="$ROOT/bin/fm-control.sh"
HOLD="$ROOT/bin/fm-estate-hold.sh"
DEFER_EXIT=75
HAVE_TASKS_AXI=0
command -v tasks-axi >/dev/null 2>&1 && HAVE_TASKS_AXI=1

write_brief() {  # <home> <id> [kind]
  local home=$1 id=$2 kind=${3:-ship}
  mkdir -p "$home/data/$id"
  if [ "$kind" = scout ]; then
    cat > "$home/data/$id/brief.md" <<EOF
# Task
## Captain's intent
Investigate $id.

## Firstmate spec
Stub scout $id.
EOF
  else
    cat > "$home/data/$id/brief.md" <<EOF
# Task
## Captain's intent
Implement $id.

## Firstmate spec
Stub ship $id.

# Definition of done
Delivery contract: mode=direct-PR
Ship branch: fm/$id
EOF
  fi
}

add_backlog_item() {  # <home> <id> [kind]
  [ "$HAVE_TASKS_AXI" = 1 ] || return 0
  tasks-axi add "$2" "Task $2" --kind "${3:-ship}" --file "$1/data/backlog.md" >/dev/null
}

backlog_state() {  # <home> <id>
  [ "$HAVE_TASKS_AXI" = 1 ] || { printf 'queued\n'; return 0; }
  tasks-axi show "$2" --file "$1/data/backlog.md" 2>/dev/null \
    | sed -n 's/^[[:space:]]*state:[[:space:]]*//p' | head -1
}

make_spawn_world() {  # <name>
  local d="$TMP_ROOT/$1" fb
  mkdir -p "$d/primary/data" "$d/primary/state" "$d/primary/config"
  mkdir -p "$d/alpha/data" "$d/alpha/state" "$d/alpha/config" "$d/alpha/projects" "$d/tmux-state"
  printf 'alpha\n' > "$d/alpha/.fm-secondmate-home"
  touch "$d/alpha/state/.last-watcher-beat"
  printf 'codex\n' > "$d/alpha/config/crew-harness"
  cat > "$d/primary/data/secondmates.md" <<EOF
# Secondmates

- alpha - Alpha test mate (home: $d/alpha; scope: test; projects: app; added 2026-12-01)
EOF
  if [ "$HAVE_TASKS_AXI" = 1 ]; then
    printf '%s\n' '# Backlog' '' '## In flight' '' '## Queued' '' '## Done' > "$d/alpha/data/backlog.md"
    cat > "$d/alpha/.tasks.toml" <<'EOF'
backend = "markdown"

[markdown]
path = "data/backlog.md"
EOF
  fi
  # Init a bare origin + clone at alpha/projects/app so fm-spawn's git checks pass.
  git init --bare -q -b main "$d/app-origin.git"
  git clone -q "$d/app-origin.git" "$d/alpha/projects/app"
  printf 'init\n' > "$d/alpha/projects/app/README.md"
  git -C "$d/alpha/projects/app" add README.md
  git -C "$d/alpha/projects/app" commit -qm "initial"
  git -C "$d/alpha/projects/app" push -q -u origin main
  cat > "$d/alpha/data/projects.md" <<'EOF'
# Projects

- app [direct-PR] - Test app (added 2026-12-01)
EOF

  fb=$(fm_fakebin "$d")
  : > "$d/calls.log"
  cat > "$fb/tmux" <<'SH'
#!/usr/bin/env bash
set -u
D=$FM_FAKE_TMUX_DIR
printf 'tmux %s\n' "$*" >> "$FM_FAKE_CALL_LOG"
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
  has-session|new-session|list-sessions) exit 0 ;;
  new-window)
    name='' prev=''
    for arg in "$@"; do
      [ "$prev" = -n ] && name=$arg
      prev=$arg
    done
    [ -n "$name" ] && printf 'zsh' > "$D/cmd.$name"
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
    case "$*" in
      *"#{cursor_y}"*)
        printf '1\n'
        exit 0
        ;;
      *"#{pane_current_command}"*)
        [ -f "$D/cmd.$win" ] && { cat "$D/cmd.$win"; printf '\n'; exit 0; }
        exit 1
        ;;
      *"#{pane_current_path}"*)
        [ -f "$D/cwd.$win" ] && { cat "$D/cwd.$win"; printf '\n'; exit 0; }
        printf '%s\n' "${FM_FAKE_DEFAULT_WT:-}"
        exit 0
        ;;
      *"#{pane_tty}"*|*"#{socket_path}"*)
        exit 0
        ;;
      *"#{pane_pid}"*)
        printf '99999\n'
        exit 0
        ;;
      *)
        printf 'firstmate\n'
        exit 0
        ;;
    esac
    ;;
  capture-pane)
    printf '╭────╮\n│    │\n╰────╯\n'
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
      if [ "$payload" = /exit ] || [ "$payload" = /quit ]; then
        printf 'zsh' > "$D/cmd.$win"
      else
        case "$payload" in
          *". '"*"'"*|*'codex'*|*'Firstmate operational input waiting'*)
            printf 'codex' > "$D/cmd.$win"
            ;;
        esac
      fi
    fi
    exit 0
    ;;
  *) exit 0 ;;
esac
SH
  cat > "$fb/treehouse" <<'SH'
#!/usr/bin/env bash
set -eu
printf 'treehouse %s\n' "$*" >> "$FM_FAKE_CALL_LOG"
case "${1:-}" in
  get)
    wt="$FM_FAKE_WT_BASE/slot-$(date +%s)-$$"
    git -C "$FM_FAKE_PROJ" worktree add -q --detach "$wt" HEAD
    printf '%s\n' "$wt"
    ;;
  *) exit 0 ;;
esac
SH
  cat > "$fb/codex" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$fb/tmux" "$fb/treehouse" "$fb/codex"
  mkdir -p "$d/slots"
  printf '%s\n' "$d"
}

run_spawn() {  # <world-dir> <args...>
  local d=$1
  shift
  env -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_PROJECTS_OVERRIDE -u TMUX \
    FM_HOME="$d/alpha" FM_ROOT_OVERRIDE="$ROOT" FM_BACKEND=tmux \
    FM_FAKE_TMUX_DIR="$d/tmux-state" FM_FAKE_CALL_LOG="$d/calls.log" \
    FM_FAKE_WT_BASE="$d/slots" FM_FAKE_PROJ="$d/alpha/projects/app" \
    FM_SPAWN_NO_GUARD=1 PATH="$d/fakebin:$PATH" \
    "$SPAWN" "$@"
}

run_control() {  # <world-dir> <args...>
  local d=$1
  shift
  env -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_PROJECTS_OVERRIDE -u TMUX \
    FM_HOME="$d/alpha" FM_ROOT_OVERRIDE="$ROOT" FM_BACKEND=tmux \
    FM_FAKE_TMUX_DIR="$d/tmux-state" FM_FAKE_CALL_LOG="$d/calls.log" \
    FM_CONTROL_POLL=0.05 FM_CONTROL_EXIT_WAIT=0.5 FM_CONTROL_LAUNCH_WAIT=1 \
    FM_CONTROL_SETTLE_WAIT=0.1 FM_SPAWN_NO_GUARD=1 PATH="$d/fakebin:$PATH" \
    "$CONTROL" "$@"
}

run_hold() {  # <world-dir> <args...>
  local d=$1
  shift
  env -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_PROJECTS_OVERRIDE -u TMUX \
    FM_HOME="$d/primary" FM_ROOT_OVERRIDE="$ROOT" \
    FM_FAKE_TMUX_DIR="$d/tmux-state" FM_FAKE_CALL_LOG="$d/calls.log" \
    FM_CONTROL_POLL=0.05 FM_CONTROL_EXIT_WAIT=0.5 FM_CONTROL_SETTLE_WAIT=0.1 \
    PATH="$d/fakebin:$PATH" \
    "$HOLD" "$@"
}

seed_running_task() {  # <world-dir> <task-id> [cmd-state]
  local d=$1 id=$2 cmd=${3:-codex}
  local wt="$d/wt-$id"
  git -C "$d/alpha/projects/app" worktree add -q -b "fm/$id" "$wt"
  write_brief "$d/alpha" "$id" ship
  add_backlog_item "$d/alpha" "$id" ship
  if [ "$HAVE_TASKS_AXI" = 1 ]; then
    tasks-axi start "$id" --file "$d/alpha/data/backlog.md" >/dev/null
  fi
  fm_write_meta "$d/alpha/state/$id.meta" \
    "window=firstmate:fm-$id" \
    "endpoint_task_id=$id" \
    "kind=ship" \
    "harness=codex" \
    "project=$d/alpha/projects/app" \
    "worktree=$wt" \
    "branch=fm/$id" \
    "mode=direct-PR" \
    "yolo=off"
  printf '%s' "$cmd" > "$d/tmux-state/cmd.fm-$id"
  printf '%s' "$wt" > "$d/tmux-state/cwd.fm-$id"
}

# 1. No hold record behaves identically to today (fresh ship and scout spawn)
test_no_record_spawns_normally() {
  local d wt_ship wt_scout
  d=$(make_spawn_world no-hold)
  write_brief "$d/alpha" ship1 ship
  add_backlog_item "$d/alpha" ship1
  write_brief "$d/alpha" scout1 scout
  add_backlog_item "$d/alpha" scout1

  # Pre-create a worktree path that tmux reports as pane cwd for fake treehouse.
  wt_ship="$d/slots/pre-ship1"
  git -C "$d/alpha/projects/app" worktree add -q --detach "$wt_ship" HEAD
  printf '%s' "$wt_ship" > "$d/tmux-state/cwd.fm-ship1"
  FM_FAKE_DEFAULT_WT="$wt_ship" run_spawn "$d" ship1 projects/app --mode direct-PR --yolo off --branch-prefix fm/ --harness codex >/dev/null
  [ -f "$d/alpha/state/ship1.meta" ] || fail "ship1 did not spawn without hold record"

  wt_scout="$d/slots/pre-scout1"
  git -C "$d/alpha/projects/app" worktree add -q --detach "$wt_scout" HEAD
  printf '%s' "$wt_scout" > "$d/tmux-state/cwd.fm-scout1"
  FM_FAKE_DEFAULT_WT="$wt_scout" run_spawn "$d" scout1 projects/app --scout --harness codex >/dev/null
  [ -f "$d/alpha/state/scout1.meta" ] || fail "scout1 did not spawn without hold record"

  pass "without a hold record, fresh ship and scout spawns work as before"
}

# 2. New ship and scout work deferred with exit 75 in finish and stop modes
test_new_work_deferred_in_finish_and_stop() {
  local d out rc=0
  d=$(make_spawn_world defer-new)
  write_brief "$d/alpha" new-ship ship
  add_backlog_item "$d/alpha" new-ship
  write_brief "$d/alpha" new-scout scout
  add_backlog_item "$d/alpha" new-scout

  # Hold in finish mode.
  run_hold "$d" hold alpha --mode finish --reason "queue freeze" --actor captain >/dev/null
  : > "$d/calls.log"

  out=$(run_spawn "$d" new-ship projects/app --mode direct-PR --yolo off --branch-prefix fm/ --harness codex 2>&1) || rc=$?
  assert_equals "$DEFER_EXIT" "$rc" "fresh ship in finish mode exits 75"
  assert_contains "$out" "deferred: estate hold is active (mode=finish" "fresh ship prints deferred line naming hold"
  assert_contains "$out" "queue freeze" "deferred line includes reason"
  [ ! -e "$d/alpha/state/new-ship.meta" ] || fail "deferred ship must not write meta"
  assert_equals "queued" "$(backlog_state "$d/alpha" new-ship)" "deferred ship stays queued"
  [ ! -s "$d/calls.log" ] || fail "deferred ship must not call tmux or treehouse"

  rc=0
  out=$(run_spawn "$d" new-scout projects/app --scout --harness codex 2>&1) || rc=$?
  assert_equals "$DEFER_EXIT" "$rc" "fresh scout in finish mode exits 75"
  assert_contains "$out" "deferred: estate hold is active (mode=finish" "fresh scout prints deferred line naming hold"
  [ ! -e "$d/alpha/state/new-scout.meta" ] || fail "deferred scout must not write meta"
  assert_equals "queued" "$(backlog_state "$d/alpha" new-scout)" "deferred scout stays queued"

  # Switch to stop mode: fresh work still deferred with exit 75.
  run_hold "$d" hold alpha --mode stop --actor captain >/dev/null
  rc=0
  out=$(run_spawn "$d" new-ship projects/app --mode direct-PR --yolo off --branch-prefix fm/ --harness codex 2>&1) || rc=$?
  assert_equals "$DEFER_EXIT" "$rc" "fresh ship in stop mode exits 75"
  assert_contains "$out" "deferred: estate hold is active (mode=stop" "fresh ship in stop mode names stop hold"
  assert_equals "queued" "$(backlog_state "$d/alpha" new-ship)" "deferred ship still queued in stop mode"

  pass "new ship and scout work is deferred with exit 75 and left queued in both finish and stop modes"
}

# 3. Relaunch allowed in finish mode and deferred in stop mode, then allowed after resume
test_relaunch_allowed_in_finish_deferred_in_stop_and_allowed_after_resume() {
  local d out rc=0 brief_before brief_after
  d=$(make_spawn_world relaunch-modes)
  seed_running_task "$d" w1 codex

  # Hold in finish mode: relaunch of already-running task is ALLOWED.
  run_hold "$d" hold alpha --mode finish --actor captain >/dev/null
  rc=0
  out=$(run_control "$d" w1 relaunch --note "continue finishing" 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "fm-control relaunch in finish mode failed (rc=$rc): $out"
  assert_contains "$out" "relaunched w1" "fm-control relaunch allowed in finish mode"
  assert_equals "codex" "$(cat "$d/tmux-state/cmd.fm-w1")" "w1 running after finish-mode relaunch"

  # Switch to stop mode: w1 is stopped by hold --mode stop.
  run_hold "$d" hold alpha --mode stop --actor captain >/dev/null
  assert_equals "zsh" "$(cat "$d/tmux-state/cmd.fm-w1")" "w1 stopped by stop mode"

  # Both fm-control relaunch and direct fm-spawn --relaunch are DEFERRED with exit 75 in stop mode.
  brief_before=$(cat "$d/alpha/data/w1/brief.md")
  rc=0
  out=$(run_control "$d" w1 relaunch --note "try while stopped" 2>&1) || rc=$?
  assert_equals "$DEFER_EXIT" "$rc" "fm-control relaunch exits 75 in stop mode"
  assert_contains "$out" "deferred:" "fm-control relaunch prints deferred line in stop mode"
  assert_contains "$out" "estate hold is active (mode=stop" "fm-control relaunch names stop hold"
  brief_after=$(cat "$d/alpha/data/w1/brief.md")
  assert_equals "$brief_before" "$brief_after" "deferred relaunch leaves brief untouched"
  assert_equals "zsh" "$(cat "$d/tmux-state/cmd.fm-w1")" "w1 stays stopped after deferred relaunch"

  rc=0
  out=$(run_spawn "$d" w1 --relaunch --harness codex 2>&1) || rc=$?
  assert_equals "$DEFER_EXIT" "$rc" "direct fm-spawn --relaunch exits 75 in stop mode"
  assert_contains "$out" "deferred: estate hold is active (mode=stop" "direct fm-spawn --relaunch names stop hold"

  # Resume the mate: stopped worker can now be relaunched!
  out=$(run_hold "$d" resume alpha --actor captain)
  assert_contains "$out" "stopped-workers: w1" "resume lists w1"
  rc=0
  out=$(run_control "$d" w1 relaunch --note "resumed after hold" 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "fm-control relaunch after resume failed (rc=$rc): $out"
  assert_contains "$out" "relaunched w1" "w1 relaunches cleanly after resume"
  assert_equals "codex" "$(cat "$d/tmux-state/cmd.fm-w1")" "w1 running again after resume+relaunch"

  pass "relaunch is allowed in finish mode, deferred with exit 75 in stop mode, and succeeds after resume"
}

# 4. Corrupt hold record fails closed in fm-spawn.sh and fm-control.sh relaunch
test_corrupt_hold_refuses_spawn_and_relaunch() {
  local d out rc=0
  d=$(make_spawn_world corrupt-spawn)
  seed_running_task "$d" w1 codex
  write_brief "$d/alpha" fresh1 ship
  add_backlog_item "$d/alpha" fresh1

  printf 'not json\n' > "$d/alpha/state/estate-hold.json"

  out=$(run_spawn "$d" fresh1 projects/app --mode direct-PR --yolo off --branch-prefix fm/ --harness codex 2>&1) || rc=$?
  assert_equals "1" "$rc" "corrupt hold refuses spawn with exit 1"
  assert_contains "$out" "estate hold record is unreadable or malformed" "corrupt hold spawn error"

  rc=0
  out=$(run_control "$d" w1 relaunch --note "attempt on corrupt hold" 2>&1) || rc=$?
  assert_equals "1" "$rc" "corrupt hold refuses relaunch with exit 1"
  assert_contains "$out" "estate hold record is unreadable or malformed" "corrupt hold relaunch error"

  pass "corrupt hold record fails closed in both spawn and relaunch"
}

fm_test_run \
  test_no_record_spawns_normally \
  test_new_work_deferred_in_finish_and_stop \
  test_relaunch_allowed_in_finish_deferred_in_stop_and_allowed_after_resume \
  test_corrupt_hold_refuses_spawn_and_relaunch
