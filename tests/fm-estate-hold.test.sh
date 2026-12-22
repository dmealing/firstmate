#!/usr/bin/env bash
# Behavior tests for bin/fm-estate-hold.sh, bin/fm-estate-hold-lib.sh,
# session-start digest reporting, fleet-read hold reporting, and hold
# persistence across /updatefirstmate.
#
# All cases use temporary homes, temporary git repositories, and stubbed tmux
# workers only; no live home, live worker, or live terminal session is touched.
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
NOW=$(date +%s)

# Multi-window fake tmux keyed by target window name under $FM_FAKE_TMUX_DIR:
#   cmd.<win>         foreground command ("codex" = alive, "zsh" = dead)
#   never_dies.<win>  if present, exit commands do not stop that worker
#   pane.<win>        optional pane text (defaults to empty composer prompt)
#   log               every tmux call
make_fake_tmux() {  # <dir>
  local dir=$1 fb="$1/fakebin"
  mkdir -p "$fb" "$dir/tmux-state"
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
  chmod +x "$fb/tmux"
  printf '%s\n' "$fb"
}

# make_world <name>: create a primary home + one local second mate "alpha" +
# one remote second mate "remotebox" in data/secondmates.md, plus a stubbed
# tmux and a git repo with worktrees inside alpha.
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
  fb=$(make_fake_tmux "$d")
  # Record alpha's own secondmate session in primary/state so we can assert
  # it stays alive and untouched in both finish and stop modes.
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
    FM_FAKE_TMUX_DIR="$d/tmux-state" FM_CONTROL_POLL=0.05 FM_CONTROL_EXIT_WAIT=0.3 \
    FM_CONTROL_SETTLE_WAIT=0.1 PATH="$d/fakebin:$PATH" \
    "$HOLD" "$@"
}

seed_active_validation_db() {  # <world-dir> <branch> <run-id> <status>
  local d=$1 branch=$2 run_id=$3 status=$4
  python3 - "$d/nm/state.sqlite" "$d/alpha/projects/app" "$branch" "$run_id" "$status" "$NOW" <<'PY'
import sqlite3, sys
db_path, wp, branch, run_id, status, now = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5], int(sys.argv[6])
db = sqlite3.connect(db_path)
db.executescript("""
CREATE TABLE repos (id TEXT PRIMARY KEY, working_path TEXT NOT NULL UNIQUE);
CREATE TABLE runs (id TEXT PRIMARY KEY, repo_id TEXT, branch TEXT, head_sha TEXT, base_sha TEXT,
  status TEXT, pr_url TEXT, error TEXT, created_at INTEGER, updated_at INTEGER);
CREATE TABLE step_results (id TEXT PRIMARY KEY, run_id TEXT, step_name TEXT, step_order INTEGER,
  status TEXT, exit_code INTEGER, duration_ms INTEGER, log_path TEXT, findings_json TEXT, error TEXT,
  started_at INTEGER, completed_at INTEGER, skip_reason TEXT);
""")
db.execute("INSERT INTO repos VALUES (?, ?)", ("r1", wp))
db.execute("INSERT INTO runs VALUES (?,?,?,?,?,?,?,?,?,?)",
           (run_id, "r1", branch, "a"*40, "b"*40, status, None, None, now, now))
db.execute("INSERT INTO step_results VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)",
           ("s1", run_id, "review", 1, "running", 0, 10, None, None, None, now, None, None))
db.commit()
PY
}

# 1. Default finish mode, repeat no-op, status --json, fleet-read, mate stays up
test_finish_hold_repeat_status_and_fleet_read() {
  local d out json set_at1 set_at2 fr
  d=$(make_world finish)
  add_stub_worker "$d" w1 ship codex
  add_stub_worker "$d" w2 scout zsh

  # No record: status reports active, running=1
  json=$(run_hold "$d" status alpha --json)
  assert_equals "fm-estate-hold.status.v1" "$(jq -r '.schema' <<< "$json")" "status schema"
  assert_equals "false" "$(jq -r '.held' <<< "$json")" "not held initially"
  assert_equals "1" "$(jq -r '.running' <<< "$json")" "running count before hold"

  # Default mode is finish; running workers and mate session stay untouched.
  out=$(run_hold "$d" hold alpha --reason "deploy freeze" --actor captain)
  assert_contains "$out" "held: alpha mode=finish actor=captain" "finish hold summary"
  assert_contains "$out" "running=1" "finish hold running count"
  assert_contains "$out" "reason=deploy freeze" "finish hold reason"
  assert_equals "codex" "$(cat "$d/tmux-state/cmd.fm-w1")" "finish leaves running worker alive"
  assert_equals "codex" "$(cat "$d/tmux-state/cmd.fm-alpha")" "finish leaves second mate session alive"
  [ ! -f "$d/tmux-state/literal" ] || fail "finish mode must not send any exit commands"

  # Hold record lives inside alpha's own home.
  [ -f "$d/alpha/state/estate-hold.json" ] || fail "hold record missing in mate home"
  set_at1=$(jq -r '.set_at' "$d/alpha/state/estate-hold.json")

  # Repeating hold in same mode changes nothing and says so.
  sleep 1
  out=$(run_hold "$d" hold alpha --mode finish --actor other)
  assert_contains "$out" "unchanged: alpha is already on hold (mode=finish" "repeat hold says unchanged"
  set_at2=$(jq -r '.set_at' "$d/alpha/state/estate-hold.json")
  assert_equals "$set_at1" "$set_at2" "repeat hold leaves set_at unchanged"
  assert_equals "captain" "$(jq -r '.actor' "$d/alpha/state/estate-hold.json")" "repeat hold leaves actor unchanged"
  assert_equals "deploy freeze" "$(jq -r '.reason' "$d/alpha/state/estate-hold.json")" "repeat hold leaves reason unchanged"

  # status --json (single mate and all mates)
  json=$(run_hold "$d" status alpha --json)
  assert_equals "true" "$(jq -r '.held' <<< "$json")" "status single held"
  assert_equals "finish" "$(jq -r '.mode' <<< "$json")" "status single mode"
  assert_equals "deploy freeze" "$(jq -r '.reason' <<< "$json")" "status single reason"
  assert_equals "1" "$(jq -r '.running' <<< "$json")" "status single running"

  json=$(run_hold "$d" status --json)
  assert_equals "2" "$(jq -r '.mates | length' <<< "$json")" "status all lists local and remote mates"
  assert_equals "finish" "$(jq -r '.mates[] | select(.mate == "alpha") | .mode' <<< "$json")" "status all alpha mode"
  assert_equals "remote" "$(jq -r '.mates[] | select(.mate == "beta") | .reason' <<< "$json")" "status all beta remote"

  # Fleet reading (bin/fm-fleet-read.sh hold) reads directly from mate home
  fr=$(env -u FM_STATE_OVERRIDE -u FM_CONFIG_OVERRIDE -u TMUX \
    FM_HOME="$d/alpha" FM_FAKE_TMUX_DIR="$d/tmux-state" PATH="$d/fakebin:$PATH" \
    "$FLEET_READ" hold)
  assert_equals "fm-fleet-read.hold.v1" "$(jq -r '.schema' <<< "$fr")" "fleet-read hold schema"
  assert_equals "true" "$(jq -r '.available' <<< "$fr")" "fleet-read available"
  assert_equals "true" "$(jq -r '.held' <<< "$fr")" "fleet-read held"
  assert_equals "finish" "$(jq -r '.mode' <<< "$fr")" "fleet-read mode"
  assert_equals "$set_at1" "$(jq -r '.set_at' <<< "$fr")" "fleet-read set_at"
  assert_equals "deploy freeze" "$(jq -r '.reason' <<< "$fr")" "fleet-read reason"
  assert_equals "1" "$(jq -r '.running' <<< "$fr")" "fleet-read running"

  pass "finish mode defaults properly, leaves workers and mate up, repeats no-op, and surfaces in status and fleet-read"
}

# 2. Changing finish -> stop, uncommitted changes kept, active validation reported and NOT aborted, resume lists stopped workers
test_finish_to_stop_keeps_changes_reports_validation_and_resume() {
  local d out rc val_status fr
  d=$(make_world stop-flow)
  add_stub_worker "$d" w1 ship codex
  add_stub_worker "$d" w2 scout codex
  add_stub_worker "$d" w3 ship zsh

  # Add uncommitted tracked edit and untracked file to w1's worktree.
  printf 'dirty-edit\n' >> "$d/wt-w1/committed.txt"
  printf 'untracked-note\n' > "$d/wt-w1/scratch.txt"

  # Seed an active validation run for w1.
  seed_active_validation_db "$d" "fm/w1" "run-active-1" "running"

  # Start in finish mode, then upgrade to stop mode (reason preserved when omitted).
  run_hold "$d" hold alpha --mode finish --reason "cooling down" --actor captain >/dev/null
  out=$(run_hold "$d" hold alpha --mode stop --actor captain)
  assert_contains "$out" "validation-active: w1 run=run-active-1 status=running (left running; not aborted)" "active validation reported"
  assert_contains "$out" "stopped: w1" "w1 stopped"
  assert_contains "$out" "stopped: w2" "w2 stopped"
  assert_contains "$out" "mode=stop (changed from finish)" "mode transition reported"
  assert_contains "$out" "stopped=2 failed=0 running=0" "stop counts"
  assert_contains "$out" "reason=cooling down" "reason preserved across finish->stop"

  # Both running workers exited, mate's own session stayed up.
  assert_equals "zsh" "$(cat "$d/tmux-state/cmd.fm-w1")" "w1 agent stopped"
  assert_equals "zsh" "$(cat "$d/tmux-state/cmd.fm-w2")" "w2 agent stopped"
  assert_equals "codex" "$(cat "$d/tmux-state/cmd.fm-alpha")" "second mate session stayed up in stop mode"

  # Commits, uncommitted changes, untracked files, and task records all stay intact.
  assert_contains "$(cat "$d/wt-w1/committed.txt")" "dirty-edit" "uncommitted edit preserved"
  assert_equals "untracked-note" "$(cat "$d/wt-w1/scratch.txt")" "untracked file preserved"
  [ -f "$d/alpha/state/w1.meta" ] || fail "w1 task record removed"
  [ -f "$d/alpha/state/w2.meta" ] || fail "w2 task record removed"
  [ -f "$d/alpha/state/w3.meta" ] || fail "w3 task record removed"

  # Validation run in DB was NOT aborted.
  val_status=$(python3 - "$d/nm/state.sqlite" <<'PY'
import sqlite3, sys
db = sqlite3.connect(sys.argv[1])
print(db.execute("SELECT status FROM runs WHERE id = 'run-active-1'").fetchone()[0])
PY
)
  assert_equals "running" "$val_status" "active validation run was not aborted"

  # Repeating stop mode changes nothing and says so.
  out=$(run_hold "$d" hold alpha --mode stop --actor captain)
  assert_contains "$out" "unchanged: alpha is already on hold (mode=stop" "repeat stop says unchanged"

  # Resume removes the hold and lists stopped workers (w1, w2), not w3 (already stopped), and does not relaunch.
  out=$(run_hold "$d" resume alpha --actor captain)
  assert_contains "$out" "resumed: alpha actor=captain" "resume confirmed"
  assert_contains "$out" "stopped-workers: w1, w2" "resume lists workers ended by stop"
  [ ! -e "$d/alpha/state/estate-hold.json" ] || fail "hold record still exists after resume"
  assert_equals "zsh" "$(cat "$d/tmux-state/cmd.fm-w1")" "resume does not auto-relaunch w1"
  assert_equals "zsh" "$(cat "$d/tmux-state/cmd.fm-w2")" "resume does not auto-relaunch w2"

  # Repeating resume changes nothing and says so.
  out=$(run_hold "$d" resume alpha --actor captain)
  assert_contains "$out" "unchanged: alpha is not on hold" "repeat resume says unchanged"

  # Fleet-read now shows held=false.
  fr=$(env -u FM_STATE_OVERRIDE -u FM_CONFIG_OVERRIDE -u TMUX \
    FM_HOME="$d/alpha" FM_FAKE_TMUX_DIR="$d/tmux-state" PATH="$d/fakebin:$PATH" \
    "$FLEET_READ" hold)
  assert_equals "false" "$(jq -r '.held' <<< "$fr")" "fleet-read after resume shows not held"
  assert_equals "0" "$(jq -r '.running' <<< "$fr")" "fleet-read running=0 after stop"

  pass "finish->stop preserves changes and records, leaves validation active, keeps mate up, and resume lists stopped workers"
}

# 3. One worker failing to stop: reported by name, hold still stands, exit non-zero
test_stop_partial_failure_keeps_hold_and_exits_nonzero() {
  local d out rc=0 json
  d=$(make_world partial-fail)
  add_stub_worker "$d" good1 ship codex 0
  add_stub_worker "$d" stubborn1 ship codex 1

  out=$(run_hold "$d" hold alpha --mode stop --actor captain 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "expected non-zero exit when a worker fails to stop"
  assert_contains "$out" "stopped: good1" "good worker still stopped"
  assert_contains "$out" "stop-failed: stubborn1:" "failing worker reported by name"
  assert_contains "$out" "stopped=1 failed=1 running=1" "summary reports partial stop"

  # Hold record STILL stands in stop mode with good1 recorded as stopped.
  [ -f "$d/alpha/state/estate-hold.json" ] || fail "hold record must still stand after stop failure"
  json=$(run_hold "$d" status alpha --json)
  assert_equals "true" "$(jq -r '.held' <<< "$json")" "hold stands after partial stop failure"
  assert_equals "stop" "$(jq -r '.mode' <<< "$json")" "mode stays stop"
  assert_equals '["good1"]' "$(jq -c '.stopped_workers' <<< "$json")" "stopped worker recorded"
  assert_equals '["stubborn1"]' "$(jq -c '.running_workers' <<< "$json")" "stubborn worker still counted as running"

  local set_at
  set_at=$(jq -r '.set_at' "$d/alpha/state/estate-hold.json")
  rm "$d/tmux-state/never_dies.fm-stubborn1"
  sleep 1
  out=$(run_hold "$d" hold alpha --mode stop --actor other)
  assert_contains "$out" "stopped: stubborn1" "repeat stop retries the worker still running"
  assert_equals '["good1","stubborn1"]' "$(jq -c '.stopped_workers' "$d/alpha/state/estate-hold.json")" "retry records both stopped workers"
  assert_equals "$set_at captain" "$(jq -r '.set_at + " " + .actor' "$d/alpha/state/estate-hold.json")" "retry keeps the original hold"
  out=$(run_hold "$d" hold alpha --mode stop --actor captain)
  assert_contains "$out" "unchanged: alpha is already on hold (mode=stop" "nothing left running says unchanged"

  pass "one worker failing to stop is reported by name, hold stands, and a repeated stop retries it"
}

# Hold one task's spawn lock the way an in-flight fm-spawn.sh does, then launch.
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

test_stop_reports_unreadable_validation_as_unknown() {
  local d out
  d=$(make_world val-unknown)
  add_stub_worker "$d" w1 ship codex
  printf 'not a database\n' > "$d/nm/state.sqlite"
  out=$(run_hold "$d" hold alpha --mode stop --actor captain)
  assert_contains "$out" "validation-unknown: w1" "unreadable validation state is reported as unknown"
  assert_contains "$out" "stopped: w1" "worker still stopped"

  pass "stop hold reports an unreadable validation state as unknown"
}

# 4. Remote mate refused clearly on hold, resume, single-mate status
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

# 5. Session start surfaces hold (and prints nothing extra when absent)
test_session_start_surfaces_hold() {
  local d out
  d=$(make_world session-start)
  add_stub_worker "$d" w1 ship codex

  # Without hold record: no ESTATE HOLD section (behaves as today).
  out=$(env -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE -u TMUX \
    FM_HOME="$d/alpha" FM_ROOT_OVERRIDE="$ROOT" FM_BOOTSTRAP_DETECT_ONLY=1 \
    FM_FAKE_TMUX_DIR="$d/tmux-state" PATH="$d/fakebin:$PATH" \
    "$SESSION_START" 2>&1)
  assert_not_contains "$out" "ESTATE HOLD" "session start omits ESTATE HOLD when not held"

  # With hold record: ESTATE HOLD section shows mode, actor, time, reason, running count.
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

# 6. Hold survives /updatefirstmate fast-forward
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
  git -C "$primary" add AGENTS.md README.md .gitignore
  mkdir -p "$primary/bin"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$primary/bin/tool.sh"
  chmod +x "$primary/bin/tool.sh"
  git -C "$primary" add bin/tool.sh
  git -C "$primary" commit -qm "initial"
  git -C "$primary" push -q -u origin main
  git -C "$primary" remote set-head origin main >/dev/null 2>&1 || true

  # Seed mate as a detached worktree of primary (matching real treehouse secondmate homes).
  git -C "$primary" worktree add -q --detach "$mate" main
  mkdir -p "$mate/state" "$mate/data" "$mate/config"
  printf 'alpha\n' > "$mate/.fm-secondmate-home"
  cat > "$primary/data/secondmates.md" <<EOF
# Secondmates

- alpha - Alpha mate (home: $mate; scope: test; projects: none; added 2026-12-01)
EOF

  # Put alpha on hold before the update.
  env -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE -u TMUX \
    FM_HOME="$primary" FM_ROOT_OVERRIDE="$ROOT" \
    "$HOLD" hold alpha --mode finish --reason "survives update" --actor captain >/dev/null
  before=$(cat "$mate/state/estate-hold.json")

  # Push a new commit to origin from a scratch clone so fm-update.sh fast-forwards both.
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

# 7. Corrupt hold record fails closed in status and fleet-read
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
  test_finish_hold_repeat_status_and_fleet_read \
  test_finish_to_stop_keeps_changes_reports_validation_and_resume \
  test_stop_partial_failure_keeps_hold_and_exits_nonzero \
  test_stop_waits_for_inflight_spawn \
  test_stop_reports_unreadable_validation_as_unknown \
  test_remote_mate_refused \
  test_session_start_surfaces_hold \
  test_hold_survives_updatefirstmate \
  test_corrupt_record_fails_closed
