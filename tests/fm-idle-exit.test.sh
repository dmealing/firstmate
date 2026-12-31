#!/usr/bin/env bash
# Tests for bin/fm-idle-exit.sh: which declared waits stop a worker and at what
# threshold, the stop/relaunch cycle on each kind of clearing, a steer through
# bin/fm-send.sh relaunching a stopped worker, idle secondmate stops, the
# secondmate liveness probe leaving a deliberate stop down while a crash stays
# relaunchable, and the per-home settings.
#
# The lifecycle owners (bin/fm-control.sh and bin/fm-crew-state.sh) are faked
# through the script's documented FM_IDLE_EXIT_*_BIN overrides, and the agent
# endpoint through a tmux stub whose foreground command is a file the fake
# control flips between claude (alive) and zsh (stopped), so every case drives
# the real decision procedure and asserts the lifecycle calls it made.
set -u

# shellcheck source=tests/lib.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
fm_git_identity fmtest fmtest@example.invalid

IDLE="$ROOT/bin/fm-idle-exit.sh"
TMP_ROOT=$(fm_test_tmproot fm-idle-exit-tests)
BASE_PATH=${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}

# A home with one ship lane in tmux window fm:fm-lane, an idle Claude busy
# record, instructions on disk, and stubs for tmux and the lifecycle owners.
make_world() {
  local name=$1 world fakebin wt
  world="$TMP_ROOT/$name"
  fakebin="$world/fakebin"
  mkdir -p "$world/state" "$world/config" "$world/data/lane" "$fakebin"
  git init -q -b main "$world/project"
  git -C "$world/project" commit -q --allow-empty -m base
  wt="$world/wt"
  git -C "$world/project" worktree add -q -b fm/lane "$wt" main
  fm_write_meta "$world/state/lane.meta" \
    "window=fm:fm-lane" "endpoint_task_id=lane" "worktree=$wt" \
    "project=$world/project" "kind=ship" "mode=local-only" "harness=claude" \
    "branch=fm/lane"
  printf '# brief\n' > "$world/data/lane/brief.md"
  set_idle "$world" lane
  printf 'claude\n' > "$world/pane.lane"
  cat > "$fakebin/tmux" <<SH
#!/usr/bin/env bash
case "\$1" in
  list-windows)
    for pf in "$world"/pane.*; do
      [ -e "\$pf" ] || continue
      printf 'fm-%s\n' "\${pf##*.}"
    done
    ;;
  capture-pane) cat "$world/screen.lane" 2>/dev/null; exit 0 ;;
  send-keys) printf '%s\\n' "\$*" >> "$world/keys.log"; exit 0 ;;
  display-message)
    target=lane
    prev=
    for a in "\$@"; do
      if [ "\$prev" = -t ]; then
        t=\${a##*:}
        target=\${t#fm-}
      fi
      prev=\$a
    done
    for a in "\$@"; do case "\$a" in *pane_pid*)
      cat "$world/panepid.\$target" 2>/dev/null; exit 0 ;; esac; done
    for a in "\$@"; do case "\$a" in *pane_current_command*)
      cat "$world/pane.\$target" 2>/dev/null; exit 0 ;; esac; done
    exit 0 ;;
  *) exit 1 ;;
esac
SH
  cat > "$fakebin/fm-control.sh" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$world/control.log"
[ ! -e "$world/control.fail" ] || { echo "error: control refused"; exit 1; }
[ ! -e "$world/control.picker" ] || { echo "error: task lane is blocked on a prompt: Claude background-task exit picker. Refusing to type Enter into it."; exit 1; }
if [ "\$2" = relaunch ] && [ -e "$world/control.defer" ]; then
  echo "deferred: relaunch of \$1 waits for a free place in its project's capacity" >&2
  exit 75
fi
pane="$world/pane.\$1"
case "\$2" in
  exit) printf 'zsh\n' > "\$pane" ;;
  relaunch)
    [ "\${3:-}" != --note-file ] || cat "\$4" >> "$world/control.log"
    printf 'claude\n' > "\$pane"
    ;;
esac
SH
  cat > "$fakebin/fm-crew-state.sh" <<SH
#!/usr/bin/env bash
if [ -n "\${1:-}" ] && [ -e "$world/crew-state.\$1" ]; then
  cat "$world/crew-state.\$1"
else
  cat "$world/crew-state" 2>/dev/null || echo 'state: paused · source: status-log · waiting'
fi
SH
  cat > "$fakebin/fm-pr-poll.sh" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$world/pr-poll.log"
cat "$world/pr-poll.out" 2>/dev/null || true
SH
  cat > "$fakebin/fm-park.sh" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$world/park.log"
[ ! -e "$world/park.slow" ] || sleep 3
cat "$world/park-triggers.\$2" 2>/dev/null || true
SH
  chmod +x "$fakebin"/*
  start_agent "$world" lane 'read -r x'
  printf '%s\n' "$world"
}

# A fake agent process: a copy of bash named claude, so the process classifier
# reads it as a harness, running <script> with a stdin that never closes. Its
# pid becomes the pane's root pid for <name> (lane or sm1), replacing any
# earlier fake agent for that pane.
start_agent() {  # <world> <name> <script>
  local w=$1 name=$2 script=$3 pid
  mkdir -p "$w/agentbin"
  [ -x "$w/agentbin/claude" ] || cp "$(command -v bash)" "$w/agentbin/claude"
  [ -p "$w/agentin.$name" ] || mkfifo "$w/agentin.$name"
  if [ -s "$w/panepid.$name" ]; then pkill -P "$(cat "$w/panepid.$name")" 2>/dev/null || true; kill "$(cat "$w/panepid.$name")" 2>/dev/null || true; fi
  "$w/agentbin/claude" -c "$script" <>"$w/agentin.$name" >/dev/null 2>&1 &
  pid=$!
  printf '%s\n' "$pid" > "$w/panepid.$name"
  printf '%s\n' "$pid" >> "$TMP_ROOT/agent.pids"
}

reap_agents() {
  local pid
  while read -r pid; do
    pkill -P "$pid" 2>/dev/null || true
    kill "$pid" 2>/dev/null || true
  done < "$TMP_ROOT/agent.pids" 2>/dev/null
}
trap 'reap_agents; fm_test_cleanup' EXIT

set_idle() {  # <world> <id>
  printf 'gen1\n' > "$1/state/$2.busy-gen"
  printf 'v1 gen=gen1 seq=3 state=idle source=claude-hook event=Stop ts=%s\n' "$(date +%s)" \
    > "$1/state/$2.busy-state"
}

run_idle() {  # <world> <args...>
  local world=$1
  shift
  PATH="$world/fakebin:$BASE_PATH" TMUX='' FM_BACKEND=tmux FM_HOME="$world" \
    FM_IDLE_EXIT_HELPER_GRACE_SECS=1 \
    FM_STATE_OVERRIDE="$world/state" FM_CONFIG_OVERRIDE="$world/config" \
    FM_IDLE_EXIT_CONTROL_BIN="$world/fakebin/fm-control.sh" \
    FM_IDLE_EXIT_CREW_STATE_BIN="$world/fakebin/fm-crew-state.sh" \
    FM_IDLE_EXIT_PR_POLL_BIN="$world/fakebin/fm-pr-poll.sh" \
    FM_IDLE_EXIT_PARK_BIN="$world/fakebin/fm-park.sh" \
    FM_IDLE_EXIT_INLINE=1 "$IDLE" "$@"
}

iso_at() {  # <epoch> -> YYYY-MM-DDTHH:MMZ
  TZ=UTC0 date -d "@$1" +%Y-%m-%dT%H:%MZ 2>/dev/null || TZ=UTC0 date -r "$1" +%Y-%m-%dT%H:%MZ
}

control_log() { cat "$1/control.log" 2>/dev/null || true; }

# --- worker waits and their thresholds -----------------------------------------

test_decision_wait_threshold_both_sides() {
  local w now
  w=$(make_world decision-threshold)
  now=$(date +%s)
  printf 'needs-decision [at=%s]: pick A or B\n' $(( now - 4440 )) > "$w/state/lane.status"
  run_idle "$w" tick
  assert_not_contains "$(control_log "$w")" "lane exit" "a 74-minute decision wait must not stop its worker"
  assert_absent "$w/state/lane.idle-exit" "no record before the threshold"

  printf 'needs-decision [at=%s]: pick A or B\n' $(( now - 4560 )) > "$w/state/lane.status"
  run_idle "$w" tick
  assert_contains "$(control_log "$w")" "lane exit" "a 76-minute decision wait must stop its worker"
  assert_grep 'kind=worker' "$w/state/lane.idle-exit" "the stop must leave a worker record"
  assert_no_grep 'pending=' "$w/state/lane.idle-exit" "a confirmed stop must not stay pending"
  assert_grep 'wait=needs-decision' "$w/state/lane.idle-exit" "the record must name the wait"
  pass "worker: a decision wait stops its worker only past 75 minutes"
}

test_held_wait_threshold() {
  local w now
  w=$(make_world held-threshold)
  now=$(date +%s)
  printf 'captain-held [at=%s]: held for the captain\n' $(( now - 4440 )) > "$w/state/lane.status"
  run_idle "$w" tick
  assert_absent "$w/state/lane.idle-exit" "a 74-minute hold must not stop its worker"
  printf 'captain-held [at=%s]: held for the captain\n' $(( now - 4560 )) > "$w/state/lane.status"
  run_idle "$w" tick
  assert_present "$w/state/lane.idle-exit" "a 76-minute hold must stop its worker"
  pass "worker: a captain hold stops its worker only past 75 minutes"
}

test_dated_pause_threshold_both_sides() {
  local w now
  w=$(make_world pause-threshold)
  now=$(date +%s)
  printf 'paused [at=%s]: waiting on the vendor until %s\n' "$now" "$(iso_at $(( now + 4380 )))" > "$w/state/lane.status"
  run_idle "$w" tick
  assert_absent "$w/state/lane.idle-exit" "a pause ending within 75 minutes must not stop its worker"

  printf 'paused [at=%s]: waiting on the vendor until %s\n' "$now" "$(iso_at $(( now + 4680 )))" > "$w/state/lane.status"
  run_idle "$w" tick
  assert_present "$w/state/lane.idle-exit" "a pause ending more than 75 minutes away must stop its worker at once"
  assert_grep 'until=' "$w/state/lane.idle-exit" "a dated pause records its until time"
  pass "worker: a dated pause stops at once only when it ends more than 75 minutes away"
}

test_non_qualifying_and_guarded_waits_keep_running() {
  local w now
  w=$(make_world guarded)
  now=$(date +%s)
  printf 'paused [at=%s]: waiting on my test run\n' $(( now - 90000 )) > "$w/state/lane.status"
  run_idle "$w" tick
  assert_absent "$w/state/lane.idle-exit" "an undated pause must never stop its worker"

  printf 'blocked [at=%s]: stuck\n' $(( now - 90000 )) > "$w/state/lane.status"
  run_idle "$w" tick
  assert_absent "$w/state/lane.idle-exit" "a blocked worker is waiting on firstmate, not stopped"

  printf 'needs-decision [at=%s]: pick\n' $(( now - 90000 )) > "$w/state/lane.status"
  printf 'state: working · source: run-step · validating\n' > "$w/crew-state"
  run_idle "$w" tick
  assert_absent "$w/state/lane.idle-exit" "a lane whose current state is working must not be stopped"
  rm -f "$w/crew-state"

  printf 'v1 gen=gen1 seq=4 state=busy source=claude-hook event=UserPromptSubmit ts=%s\n' "$(date +%s)" > "$w/state/lane.busy-state"
  run_idle "$w" tick
  assert_absent "$w/state/lane.idle-exit" "a busy agent must not be stopped"
  set_idle "$w" lane

  mkdir -p "$w/state/lane.inbox"
  printf 'x\n' > "$w/state/lane.inbox/001.msg"
  run_idle "$w" tick
  assert_absent "$w/state/lane.idle-exit" "an agent with an unread instruction must not be stopped"
  rm -f "$w/state/lane.inbox/001.msg"

  printf 'workers=off\n' > "$w/config/idle-exit"
  run_idle "$w" tick
  assert_absent "$w/state/lane.idle-exit" "workers=off must stop no worker"
  rm -f "$w/config/idle-exit"

  printf 'worker_wait_secs=100000\n' > "$w/config/idle-exit"
  run_idle "$w" tick
  assert_absent "$w/state/lane.idle-exit" "a configured longer threshold must be honored"
  printf 'worker_wait_secs=60\n' > "$w/config/idle-exit"
  run_idle "$w" tick
  assert_present "$w/state/lane.idle-exit" "a configured shorter threshold must be honored"
  pass "worker: undated, blocked, working, busy, and unread lanes keep running; settings apply"
}

test_malformed_settings_reported_once_and_off() {
  local w now out
  w=$(make_world malformed)
  now=$(date +%s)
  printf 'needs-decision [at=%s]: pick\n' $(( now - 90000 )) > "$w/state/lane.status"
  printf 'worker_wait_secs=soon\n' > "$w/config/idle-exit"
  out=$(run_idle "$w" tick)
  assert_contains "$out" "worker_wait_secs=soon" "a malformed setting must be reported"
  assert_absent "$w/state/lane.idle-exit" "a malformed worker setting must turn worker exits off"
  out=$(run_idle "$w" tick)
  assert_equals "" "$out" "a malformed setting must be reported only once"
  pass "settings: a malformed value turns its behavior off and reports once"
}

# --- the stop/relaunch cycle -------------------------------------------------------

stop_worker_on_decision() {  # <world>
  local now
  now=$(date +%s)
  printf 'needs-decision [at=%s]: pick A or B\n' $(( now - 90000 )) > "$1/state/lane.status"
  run_idle "$1" tick
  assert_present "$1/state/lane.idle-exit" "setup: the worker should have stopped"
  : > "$1/control.log"
}

test_cycle_quiet_tick_keeps_worker_stopped() {
  local w out
  w=$(make_world cycle-quiet)
  stop_worker_on_decision "$w"
  out=$(run_idle "$w" tick)
  assert_equals "" "$out" "a quiet tick prints nothing"
  assert_not_contains "$(control_log "$w")" relaunch "an unchanged wait must not relaunch"
  assert_present "$w/state/lane.idle-exit" "an unchanged wait keeps the record"
  pass "cycle: an unchanged wait keeps the worker stopped"
}

test_cycle_answer_relaunches_with_note() {
  local w
  w=$(make_world cycle-answer)
  stop_worker_on_decision "$w"
  printf 'resolved [at=%s]: answered: A\n' "$(date +%s)" >> "$w/state/lane.status"
  run_idle "$w" tick
  assert_contains "$(control_log "$w")" "lane relaunch --note-file" "an answered decision must relaunch the worker"
  assert_contains "$(control_log "$w")" "declared wait changed or cleared" "the note must name the trigger"
  assert_contains "$(control_log "$w")" "pick A or B" "the note must name the wait"
  assert_absent "$w/state/lane.idle-exit" "a relaunch removes the record"
  assert_present "$w/state/.idle-exit-woke-lane" "a relaunch stamps the lane"
  : > "$w/control.log"
  printf 'needs-decision [at=%s]: next question\n' $(( $(date +%s) - 90000 )) >> "$w/state/lane.status"
  run_idle "$w" tick
  assert_not_contains "$(control_log "$w")" "lane exit" "a just-relaunched worker gets a fresh wait window before it stops again"
  pass "cycle: an answered decision relaunches the worker once, with a note"
}

test_cycle_until_time_relaunches() {
  local w now
  w=$(make_world cycle-until)
  now=$(date +%s)
  printf 'paused [at=%s]: vendor until %s\n' "$now" "$(iso_at $(( now + 9000 )))" > "$w/state/lane.status"
  run_idle "$w" tick
  assert_present "$w/state/lane.idle-exit" "setup: the dated pause should have stopped the worker"
  : > "$w/control.log"
  sed -i.bak "s/^until=.*/until=$(( now - 1 ))/" "$w/state/lane.idle-exit"
  run_idle "$w" tick
  assert_contains "$(control_log "$w")" "declared wait time arrived" "a reached until time must relaunch the worker"
  assert_absent "$w/state/lane.idle-exit" "the relaunch removes the record"
  : > "$w/control.log"
  run_idle "$w" tick
  assert_not_contains "$(control_log "$w")" "lane exit" "a pause declared before the relaunch must not stop the worker again"
  printf '%s\n' $(( now - 100 )) > "$w/state/.idle-exit-woke-lane"
  printf 'paused [at=%s]: vendor again until %s\n' "$now" "$(iso_at $(( now + 9000 )))" >> "$w/state/lane.status"
  run_idle "$w" tick
  assert_contains "$(control_log "$w")" "lane exit" "a pause declared after the relaunch stops the worker again"
  pass "cycle: a dated pause relaunches its worker when its time arrives, and only a new pause stops it again"
}

test_cycle_failed_relaunch_reports_and_holds() {
  local w out
  w=$(make_world cycle-fail)
  stop_worker_on_decision "$w"
  : > "$w/control.fail"
  printf 'resolved [at=%s]: answered\n' "$(date +%s)" >> "$w/state/lane.status"
  run_idle "$w" tick
  assert_grep 'relaunch_error=' "$w/state/lane.idle-exit" "a failed relaunch is recorded"
  ! compgen -G "$w/state/.idle-exit-note.*" >/dev/null || fail "a failed relaunch left a temporary note behind"
  out=$(run_idle "$w" tick)
  assert_contains "$out" "idle-exit wake lane failed" "a failed relaunch is reported on the next tick"
  : > "$w/control.log"
  out=$(run_idle "$w" tick)
  assert_not_contains "$(control_log "$w")" relaunch "a failed relaunch is not retried automatically"
  rm -f "$w/control.fail"
  run_idle "$w" wake lane --trigger "fixed by hand" >/dev/null
  assert_absent "$w/state/lane.idle-exit" "a manual wake relaunches and clears the record"
  pass "cycle: a failed relaunch is reported once, held, and recoverable by hand"
}

# Project capacity defers a relaunch with exit 75 (bin/fm-project-capacity-lib.sh):
# the record stays as it was, nothing is reported, and a later tick relaunches.
test_cycle_capacity_deferred_relaunch_is_retried() {
  local w out
  w=$(make_world cycle-defer)
  stop_worker_on_decision "$w"
  : > "$w/control.defer"
  printf 'resolved [at=%s]: answered\n' "$(date +%s)" >> "$w/state/lane.status"
  run_idle "$w" tick
  assert_contains "$(control_log "$w")" "lane relaunch --note-file" "setup: the answered decision attempts a relaunch"
  assert_present "$w/state/lane.idle-exit" "a deferred relaunch keeps the record"
  assert_no_grep 'relaunch_error=' "$w/state/lane.idle-exit" "a deferral is not recorded as a failed relaunch"
  assert_absent "$w/state/.idle-exit-woke-lane" "a deferred relaunch does not stamp the lane as woken"
  ! compgen -G "$w/state/.idle-exit-note.*" >/dev/null || fail "the deferred relaunch left a temporary note behind"
  : > "$w/control.log"
  out=$(run_idle "$w" tick)
  assert_equals "" "$out" "a deferred relaunch is not reported"
  assert_contains "$(control_log "$w")" "lane relaunch --note-file" "a later tick retries the deferred relaunch"
  ! compgen -G "$w/state/.idle-exit-note.*" >/dev/null || fail "the retried deferred relaunch left a temporary note behind"
  rm -f "$w/control.defer"
  : > "$w/control.log"
  run_idle "$w" tick
  assert_contains "$(control_log "$w")" "lane relaunch --note-file" "the tick relaunches once capacity frees"
  assert_absent "$w/state/lane.idle-exit" "the relaunch clears the record"
  assert_present "$w/state/.idle-exit-woke-lane" "the relaunch stamps the lane"
  ! compgen -G "$w/state/.idle-exit-note.*" >/dev/null || fail "the final relaunch left a temporary note behind"
  pass "cycle: a relaunch deferred at project capacity is held silently, leaves no temp notes, and is retried by a later tick"
}

test_crew_state_reports_the_stop() {
  local w out
  w=$(make_world crew-state)
  stop_worker_on_decision "$w"
  out=$(PATH="$w/fakebin:$BASE_PATH" FM_HOME="$w" FM_STATE_OVERRIDE="$w/state" FM_CREW_STATE_NO_FORGE=1 \
    "$ROOT/bin/fm-crew-state.sh" lane 2>/dev/null | head -1)
  assert_contains "$out" "state: paused" "a stopped worker reads paused"
  assert_contains "$out" "source: idle-exit" "a stopped worker names the idle-exit record"
  pass "crew state: a stopped worker reads as a deliberate pause, not a dead pane"
}

test_steer_relaunches_stopped_worker() {
  local w out
  w=$(make_world steer)
  stop_worker_on_decision "$w"
  out=$(PATH="$w/fakebin:$BASE_PATH" TMUX='' FM_BACKEND=tmux FM_HOME="$w" \
    FM_STATE_OVERRIDE="$w/state" FM_CONFIG_OVERRIDE="$w/config" \
    FM_IDLE_EXIT_CONTROL_BIN="$w/fakebin/fm-control.sh" \
    FM_IDLE_EXIT_CREW_STATE_BIN="$w/fakebin/fm-crew-state.sh" \
    "$ROOT/bin/fm-send.sh" lane "use option A" 2>&1) || fail "fm-send to a stopped worker must succeed: $out"
  assert_contains "$out" "relaunched it" "fm-send must say it relaunched the stopped worker"
  assert_contains "$(control_log "$w")" "lane relaunch --note-file" "the steer must relaunch the worker"
  assert_contains "$(control_log "$w")" "an instruction arrived in its inbox" "the note must name the steer"
  assert_absent "$w/state/lane.idle-exit" "the relaunch removes the record"
  find "$w/state/lane.inbox" -maxdepth 1 -name '*.msg' | grep -q . \
    || fail "the steer must stay durably recorded for the relaunched worker"
  pass "steer: a steer to a stopped worker relaunches it and keeps the message"
}

test_steer_to_stopped_worker_distinguishes_deferral_from_failure() {
  local w out
  w=$(make_world steer-defer)
  stop_worker_on_decision "$w"
  : > "$w/control.defer"
  out=$(PATH="$w/fakebin:$BASE_PATH" TMUX='' FM_BACKEND=tmux FM_HOME="$w" \
    FM_STATE_OVERRIDE="$w/state" FM_CONFIG_OVERRIDE="$w/config" \
    FM_IDLE_EXIT_CONTROL_BIN="$w/fakebin/fm-control.sh" \
    FM_IDLE_EXIT_CREW_STATE_BIN="$w/fakebin/fm-crew-state.sh" \
    "$ROOT/bin/fm-send.sh" lane "use option A" 2>&1) || fail "fm-send with deferred relaunch must succeed: $out"
  assert_contains "$out" "its relaunch did not happen (" "a deferred steer must say the relaunch did not happen"
  assert_not_contains "$out" "its relaunch failed" "a capacity deferral must not say the relaunch failed"
  assert_contains "$out" "the watcher retries the relaunch" "a capacity deferral must promise a watcher retry"
  assert_present "$w/state/lane.idle-exit" "a deferred steer keeps the idle-exit record"
  assert_no_grep 'relaunch_error=' "$w/state/lane.idle-exit" "a deferred steer does not record relaunch_error"
  find "$w/state/lane.inbox" -maxdepth 1 -name '*.msg' | grep -q . \
    || fail "the steer must stay durably recorded after a deferred relaunch"

  w=$(make_world steer-fail)
  stop_worker_on_decision "$w"
  : > "$w/control.fail"
  out=$(PATH="$w/fakebin:$BASE_PATH" TMUX='' FM_BACKEND=tmux FM_HOME="$w" \
    FM_STATE_OVERRIDE="$w/state" FM_CONFIG_OVERRIDE="$w/config" \
    FM_IDLE_EXIT_CONTROL_BIN="$w/fakebin/fm-control.sh" \
    FM_IDLE_EXIT_CREW_STATE_BIN="$w/fakebin/fm-crew-state.sh" \
    "$ROOT/bin/fm-send.sh" lane "use option B" 2>&1) || fail "fm-send with failed relaunch must succeed: $out"
  assert_contains "$out" "its relaunch did not happen (" "a failed steer must say the relaunch did not happen"
  assert_not_contains "$out" "the watcher retries the relaunch" "a failed relaunch must not promise a watcher retry"
  assert_present "$w/state/lane.idle-exit" "a failed steer keeps the idle-exit record"
  assert_grep 'relaunch_error=' "$w/state/lane.idle-exit" "a failed steer records relaunch_error"
  find "$w/state/lane.inbox" -maxdepth 1 -name '*.msg' | grep -q . \
    || fail "the steer must stay durably recorded after a failed relaunch"
  pass "steer: fm-send reports relaunch non-occurrence for both outcomes and promises a watcher retry only for exit 75"
}

# fm-send retains the supervision lease-command lock (bin/fm-lease-lib.sh)
# whenever its guard engages, and the relaunch it triggers runs bin/fm-control.sh,
# whose own guard waits on that same lock. The control stand-in here takes the
# real guard before acting, exactly as fm-control does, under a finite action
# bound, so a send that still held the lock across the relaunch would time the
# relaunch out and record relaunch_error instead of relaunching the worker.
test_steer_with_engaged_lease_guard_relaunches_without_deadlock() {
  local w out
  w=$(make_world steer-lease)
  stop_worker_on_decision "$w"
  cat > "$w/fakebin/fm-control-leased.sh" <<SH
#!/usr/bin/env bash
STATE="$w/state"
. "$ROOT/bin/fm-lease-lib.sh"
fm_lease_guard "\$1" "lifecycle control (test stand-in)"
trap fm_lease_guard_release EXIT
"$w/fakebin/fm-control.sh" "\$@"
SH
  chmod +x "$w/fakebin/fm-control-leased.sh"
  out=$(PATH="$w/fakebin:$BASE_PATH" TMUX='' FM_BACKEND=tmux FM_HOME="$w" \
    FM_STATE_OVERRIDE="$w/state" FM_CONFIG_OVERRIDE="$w/config" \
    FM_SUPERVISION_ACTOR=main FM_IDLE_EXIT_ACTION_SECS=30 \
    FM_IDLE_EXIT_CONTROL_BIN="$w/fakebin/fm-control-leased.sh" \
    FM_IDLE_EXIT_CREW_STATE_BIN="$w/fakebin/fm-crew-state.sh" \
    "$ROOT/bin/fm-send.sh" lane "use option A" 2>&1) || fail "fm-send to a stopped worker under an engaged lease guard must succeed: $out"
  assert_contains "$out" "relaunched it" "the relaunch must not wait on the lease lock the send holds: $out"
  assert_contains "$(control_log "$w")" "lane relaunch --note-file" "the steer must relaunch the worker"
  assert_absent "$w/state/lane.idle-exit" "the relaunch removes the record"
  assert_absent "$w/state/.fm-lease-command.lock" "the send must leave the lease-command lock released"
  find "$w/state/lane.inbox" -maxdepth 1 -name '*.msg' | grep -q . \
    || fail "the steer must stay durably recorded for the relaunched worker"
  pass "steer: a send whose lease guard engaged relaunches a stopped worker without deadlocking on its own lock"
}

# --- secondmates --------------------------------------------------------------------

add_named_secondmate() {  # <world> <id>
  local w=$1 id=$2 home="$1/${2}home"
  mkdir -p "$home/state" "$home/config"
  printf '%s\n' "$id" > "$home/.fm-secondmate-home"
  fm_write_meta "$w/state/$id.meta" \
    "window=fm:fm-$id" "endpoint_task_id=$id" "worktree=$home" "home=$home" \
    "kind=secondmate" "harness=claude"
  set_idle "$w" "$id"
  printf 'claude\n' > "$w/pane.$id"
  start_agent "$w" "$id" 'read -r x'
  printf 'done [at=1]: ready\n' > "$w/state/$id.status"
  fm_touch_epoch 1700000000 "$w/state/$id.status"
}

add_secondmate() {  # <world>
  add_named_secondmate "$1" sm1
}

test_secondmate_idle_threshold_both_sides() {
  local w now
  w=$(make_world sm-threshold)
  add_secondmate "$w"
  now=$(date +%s)
  run_idle "$w" tick
  assert_present "$w/state/.idle-exit-since-sm1" "the first idle observation is stamped"
  assert_absent "$w/state/sm1.idle-exit" "a just-idle mate must not stop"
  printf '%s\n' $(( now - 4440 )) > "$w/state/.idle-exit-since-sm1"
  run_idle "$w" tick
  assert_absent "$w/state/sm1.idle-exit" "a mate idle 74 minutes must not stop"
  printf '%s\n' $(( now - 4560 )) > "$w/state/.idle-exit-since-sm1"
  run_idle "$w" tick
  assert_contains "$(control_log "$w")" "sm1 exit" "a mate idle 76 minutes must stop"
  assert_grep 'kind=secondmate' "$w/state/sm1.idle-exit" "the stop leaves a secondmate record"
  pass "secondmate: an idle mate stops only past 75 minutes"
}

test_secondmate_with_work_keeps_running() {
  local w now
  w=$(make_world sm-work)
  add_secondmate "$w"
  now=$(date +%s)
  printf '%s\n' $(( now - 90000 )) > "$w/state/.idle-exit-since-sm1"
  printf 'kind=ship\n' > "$w/sm1home/state/child.meta"
  run_idle "$w" tick
  assert_absent "$w/state/sm1.idle-exit" "a mate with a child task must not stop"
  assert_absent "$w/state/.idle-exit-since-sm1" "work clears the idle stamp"
  rm -f "$w/sm1home/state/child.meta"
  printf '%s\n' $(( now - 90000 )) > "$w/state/.idle-exit-since-sm1"
  fm_touch_epoch "$now" "$w/state/sm1.status"
  run_idle "$w" tick
  assert_absent "$w/state/sm1.idle-exit" "a mate that reported recently must not stop"
  printf 'secondmates=off\n' > "$w/config/idle-exit"
  fm_touch_epoch 1700000000 "$w/state/sm1.status"
  run_idle "$w" tick
  assert_absent "$w/state/sm1.idle-exit" "secondmates=off must stop no secondmate"
  pass "secondmate: child work, a recent report, and the off switch keep a mate running"
}

stop_secondmate() {  # <world>
  find "$1/sm1home/state" -name '*.status' -exec touch -t 200001010000 {} + 2>/dev/null || true
  printf '%s\n' $(( $(date +%s) - 90000 )) > "$1/state/.idle-exit-since-sm1"
  run_idle "$1" tick
  assert_present "$1/state/sm1.idle-exit" "setup: the mate should have stopped"
  : > "$1/control.log"
}

probe_sm1() {  # <world> -> FM_SM_LIVE_STATUS
  PATH="$1/fakebin:$BASE_PATH" TMUX='' FM_HOME="$1" STATE="$1/state" FM_ROOT="$ROOT" bash -c '
    . "$0/bin/fm-secondmate-liveness-lib.sh"
    fm_secondmate_liveness_probe "$STATE/sm1.meta" sm1 poll
    printf "%s\n" "$FM_SM_LIVE_STATUS"' "$ROOT"
}

test_liveness_leaves_deliberate_stop_down_and_relaunches_crash() {
  local w
  w=$(make_world sm-liveness)
  add_secondmate "$w"
  stop_secondmate "$w"
  assert_equals idle-exited "$(probe_sm1 "$w")" "the liveness probe must leave a deliberately stopped mate down"
  rm -f "$w/state/sm1.idle-exit"
  assert_equals relaunchable "$(probe_sm1 "$w")" "a dead mate with no record (a crash) must stay relaunchable"
  pass "liveness: a deliberate idle stop survives the probe while a crash still relaunches"
}

test_secondmate_routed_message_relaunches() {
  local w
  w=$(make_world sm-wake)
  add_secondmate "$w"
  stop_secondmate "$w"
  run_idle "$w" tick
  assert_not_contains "$(control_log "$w")" relaunch "a quiet tick keeps the mate stopped"
  mkdir -p "$w/state/sm1.inbox"
  printf 'x\n' > "$w/state/sm1.inbox/001.msg"
  run_idle "$w" tick
  assert_contains "$(control_log "$w")" "sm1 relaunch" "a routed message must relaunch the mate"
  assert_not_contains "$(control_log "$w")" "--note" "a secondmate relaunch keeps its charter untouched"
  assert_absent "$w/state/sm1.idle-exit" "the relaunch removes the record"
  pass "secondmate: a routed message relaunches a stopped mate"
}

# A second mate's home still hears page answers: each tick keeps its listener
# running, whether its session is open or closed, without starting a session. It
# says once when it cannot for a closed one.
test_secondmate_keeps_its_answer_listener() {
  local w out
  w=$(make_world sm-listen)
  add_secondmate "$w"
  cat > "$w/fakebin/listen" <<SH
#!/usr/bin/env bash
printf '%s %s\n' "\$FM_HOME" "\$*" >> "$w/listen.log"
[ ! -e "$w/listen.fail" ] || { echo "no page command" >&2; exit 1; }
SH
  chmod +x "$w/fakebin/listen"
  export FM_IDLE_EXIT_LISTEN_BIN="$w/fakebin/listen"
  run_idle "$w" tick
  assert_absent "$w/listen.log" "an open home without the page has no listener to keep"
  : > "$w/sm1home/config/quarterdeck"
  run_idle "$w" tick
  assert_equals "$w/sm1home listen --start" "$(cat "$w/listen.log")" "the tick keeps the open home listening as that home"
  : > "$w/listen.fail"
  assert_equals '' "$(run_idle "$w" tick)" "an open home's failure is left to the next tick"
  assert_absent "$w/state/sm1.idle-exit" "an open home that cannot listen is not recorded as stopped"
  printf 'remote_host=elsewhere\n' >> "$w/state/sm1.meta"
  rm -f -- "$w/listen.log" "$w/listen.fail"
  run_idle "$w" tick
  assert_absent "$w/listen.log" "a remote home's listener is not this computer's to start"
  sed '/^remote_host=/d' "$w/state/sm1.meta" > "$w/sm1.meta.local"
  mv "$w/sm1.meta.local" "$w/state/sm1.meta"
  rm -f -- "$w/sm1home/config/quarterdeck"
  stop_secondmate "$w"
  run_idle "$w" tick
  assert_absent "$w/listen.log" "a home without the page has no listener to keep"
  : > "$w/sm1home/config/quarterdeck"
  run_idle "$w" tick
  assert_equals "$w/sm1home listen --start" "$(cat "$w/listen.log")" "the tick keeps the closed home listening as that home"
  : > "$w/listen.fail"
  out=$(run_idle "$w" tick)
  assert_contains "$out" "no page command" "a listener that cannot run is reported"
  assert_equals '' "$(run_idle "$w" tick)" "and only once"
  rm -f -- "$w/listen.fail"
  run_idle "$w" tick
  assert_no_grep listen_error "$w/state/sm1.idle-exit" "a listener that runs again clears the failure"
  assert_not_contains "$(control_log "$w")" relaunch "keeping the listener must not start the session"
  unset FM_IDLE_EXIT_LISTEN_BIN
  pass "secondmate: an open or stopped mate keeps hearing page answers without starting its session"
}

# Answer listeners that hang while starting must not hold the watcher's sweep:
# the homes a spent budget did not reach, open or closed, come first next time.
test_answer_listener_starts_are_budgeted_and_resume() {
  local w id
  w=$(make_world sm-listen-budget)
  for id in sm1 sm2 sm3; do
    add_named_secondmate "$w" "$id"
    : > "$w/${id}home/config/quarterdeck"
  done
  cat > "$w/fakebin/listen" <<SH
#!/usr/bin/env bash
printf '%s\n' "\${FM_HOME##*/}" >> "$w/listen.log"
sleep 3
SH
  chmod +x "$w/fakebin/listen"
  printf 'secondmates=off\n' > "$w/config/idle-exit"
  printf 'kind=secondmate\nexited_at=%s\n' "$(date +%s)" > "$w/state/sm2.idle-exit"
  printf 'zsh\n' > "$w/pane.sm2"
  for id in sm1 sm2 sm3; do
    : > "$w/listen.log"
    FM_IDLE_EXIT_LISTEN_BIN="$w/fakebin/listen" FM_IDLE_EXIT_TICK_SECS=2 run_idle "$w" tick
    assert_equals "${id}home" "$(cat "$w/listen.log")" "one tick starts what its budget allows, then the next continues"
  done
  assert_present "$w/state/sm2.idle-exit" "the closed home stays closed"
  pass "secondmate: answer listener starts share the tick budget and resume where it ran out"
}

test_secondmate_failed_relaunch_hands_back_to_liveness() {
  local w out
  w=$(make_world sm-wake-fail)
  add_secondmate "$w"
  stop_secondmate "$w"
  : > "$w/control.fail"
  printf 'row\n' > "$w/sm1home/state/.wake-queue"
  run_idle "$w" tick
  assert_absent "$w/state/sm1.idle-exit" "a failed mate relaunch drops the record"
  assert_equals relaunchable "$(probe_sm1 "$w")" "the liveness guarantee then relaunches the mate"
  out=$(run_idle "$w" tick)
  assert_contains "$out" "idle-exit wake sm1 failed" "the failure is reported"
  pass "secondmate: a failed relaunch hands the mate back to the liveness guarantee"
}

# --- what is running under the agent -------------------------------------------

long_wait() {  # <world>
  printf 'captain-held [at=%s]: held for the captain\n' $(( $(date +%s) - 4560 )) > "$1/state/lane.status"
}

test_worker_with_background_child_is_not_stopped() {
  local w
  w=$(make_world busy-child)
  long_wait "$w"
  # A test run the agent started after its session began: a sleep under its shell.
  start_agent "$w" lane 'sleep 2; sleep 600 & read -r x'
  sleep 3
  run_idle "$w" tick
  assert_not_contains "$(control_log "$w")" "lane exit" "a worker with a background child must not be stopped"
  assert_absent "$w/state/lane.idle-exit" "no record while the agent has a job running"
  run_idle "$w" exit lane && fail "a direct stop must refuse a worker with a background child"
  assert_not_contains "$(control_log "$w")" "lane exit" "a refused direct stop must not reach the lifecycle owner"
  assert_contains "$(run_idle "$w" running lane)" "sleep" "running must name the background job"
  pass "worker: a background child under the agent keeps a long wait from stopping it"
}

test_worker_without_child_is_stopped() {
  local w
  w=$(make_world no-child)
  long_wait "$w"
  assert_equals "" "$(run_idle "$w" running lane)" "running must be empty for an agent with no child"
  run_idle "$w" tick
  assert_contains "$(control_log "$w")" "lane exit" "the same worker with no child is stopped"
  assert_present "$w/state/lane.idle-exit" "the stop leaves its record"
  pass "worker: a long wait with nothing under the agent still stops it"
}

test_session_helper_under_the_agent_does_not_count() {
  local w
  w=$(make_world helper-child)
  long_wait "$w"
  # Started with the session, like an MCP server: inside the grace window.
  start_agent "$w" lane 'sleep 600 & read -r x'
  sleep 3
  run_idle "$w" tick
  assert_contains "$(control_log "$w")" "lane exit" "a helper started with the session must not keep the worker running"
  pass "worker: a long-lived helper started with the session does not count as work"
}

test_unreadable_or_unclassified_tree_is_not_stopped() {
  local w stranger rc=0
  w=$(make_world unreadable-tree)
  long_wait "$w"
  rm -f "$w/panepid.lane"
  run_idle "$w" running lane >/dev/null || rc=$?
  assert_equals 2 "$rc" "running must exit 2 for an unreadable process tree"
  run_idle "$w" tick
  assert_not_contains "$(control_log "$w")" "lane exit" "an unreadable process tree must not stop the worker"
  assert_absent "$w/state/lane.idle-exit" "no record for an unreadable tree"
  sleep 600 &
  stranger=$!
  printf '%s\n' "$stranger" > "$w/panepid.lane"
  run_idle "$w" tick
  kill "$stranger" 2>/dev/null || true
  assert_not_contains "$(control_log "$w")" "lane exit" "a tree with no recognizable agent must not stop the worker"
  assert_absent "$w/state/lane.idle-exit" "no record for an unclassifiable tree"
  pass "worker: a process tree that cannot be read or classified reads as busy"
}

test_exit_picker_is_dismissed_and_leaves_no_record() {
  local w rc=0
  w=$(make_world picker)
  long_wait "$w"
  : > "$w/control.picker"
  printf 'Background work is running\n  ❯ 1. Exit and stop tasks\n    2. Cancel\nEnter to confirm · Esc to cancel\n' > "$w/screen.lane"
  run_idle "$w" exit lane >/dev/null 2>&1 || rc=$?
  assert_equals 3 "$rc" "a picker answer is a lane that no longer qualified"
  assert_absent "$w/state/lane.idle-exit" "no idle-exit record after the picker"
  assert_contains "$(cat "$w/keys.log" 2>/dev/null)" "Escape" "the picker is dismissed with Escape"
  assert_not_contains "$(cat "$w/keys.log" 2>/dev/null)" "Enter" "Enter is never pressed into the picker"
  run_idle "$w" tick
  assert_absent "$w/state/lane.idle-exit" "the worker keeps running"
  assert_not_contains "$(ls "$w/state")" ".idle-exit-report" "a busy picker is not a failure to report"
  pass "worker: the background-work exit picker is dismissed without choosing exit"
}

test_running_leaves_out_a_parked_agy_turn_end_wait() {
  local w hook sm_home
  w=$(make_world sm-agy-parked)
  add_secondmate "$w"
  printf 'echo "$$" > "%s"\nsleep 600\n' "$w/hook.pid" > "$w/fm-turnend-guard-agy.sh"
  start_agent "$w" sm1 "sleep 2; bash '$w/fm-turnend-guard-agy.sh' & read -r x"
  sleep 3
  hook=$(cat "$w/hook.pid")
  sed -i.bak '/^harness=/d' "$w/state/sm1.meta" && echo harness=agy >> "$w/state/sm1.meta"
  assert_contains "$(run_idle "$w" running sm1)" sleep "an unclaimed process is the mate's own work"
  sm_home=$(sed -n 's/^home=//p' "$w/state/sm1.meta")
  printf '%s:1:1\n' "$hook" > "$sm_home/state/.agy-park-owner"
  assert_equals "" "$(run_idle "$w" running sm1)" "the hook a parked mate waits in is not its work"
  pass "running: the turn-end hook an agy mate waits in is left out"
}

test_secondmate_with_background_child_is_not_stopped() {
  local w now
  w=$(make_world sm-busy-child)
  add_secondmate "$w"
  now=$(date +%s)
  start_agent "$w" sm1 'sleep 2; sleep 600 & read -r x'
  sleep 3
  printf '%s\n' $(( now - 4560 )) > "$w/state/.idle-exit-since-sm1"
  run_idle "$w" tick
  assert_absent "$w/state/sm1.idle-exit" "a mate with a background job under its agent must not stop"
  start_agent "$w" sm1 'read -r x'
  printf '%s\n' $(( now - 4560 )) > "$w/state/.idle-exit-since-sm1"
  run_idle "$w" tick
  assert_present "$w/state/sm1.idle-exit" "the same mate with nothing under it stops"
  pass "secondmate: its own background job under the agent keeps it running"
}

test_review_park_refuses_idle_exit_in_preflight_and_under_meta_lock() {
  local w now out rc meta_lock pid
  w=$(make_world review-park-preflight)
  now=$(date +%s)
  printf 'paused [at=%s]: waiting until %s\n' "$now" "$(iso_at $(( now + 9000 )))" > "$w/state/lane.status"
  printf 'pr=https://github.com/example/repo/pull/7\nhead=abc\nparked_at=%s\nslot_leased=no\npending=1\n' "$now" \
    > "$w/state/lane.review-park"
  out=$(run_idle "$w" tick 2>&1)
  assert_equals "" "$out" "a tick must not report a lane already claimed by review-park"
  assert_not_contains "$(control_log "$w")" "lane exit" "a tick must not stop a lane with a review-park record"
  assert_absent "$w/state/lane.idle-exit" "a tick must not write an idle-exit record beside a review-park record"
  rc=0; out=$(run_idle "$w" exit lane 2>&1) || rc=$?
  assert_equals 3 "$rc" "worker preflight must refuse a review-parked lane with exit 3"
  assert_contains "$out" "review-park" "the refusal must name review-park"
  assert_absent "$w/state/lane.idle-exit" "a refused direct exit must leave no idle-exit record"
  assert_present "$w/state/lane.review-park" "the review-park record must stay untouched"

  # Interleaving: worker_preflight passes before review-park writes its record,
  # then review-park claims the task meta lock and writes state/lane.review-park
  # before cmd_exit enters the same critical section.
  w=$(make_world review-park-interleave)
  now=$(date +%s)
  printf 'paused [at=%s]: waiting until %s\n' "$now" "$(iso_at $(( now + 9000 )))" > "$w/state/lane.status"
  cat > "$w/fakebin/fm-crew-state.sh" <<SH
#!/usr/bin/env bash
: > "$w/preflight.done"
echo 'state: paused · source: status-log · waiting'
SH
  chmod +x "$w/fakebin/fm-crew-state.sh"
  (
    # shellcheck source=/dev/null
    . "$ROOT/bin/fm-wake-lib.sh"
    meta_lock=$(fm_meta_lock_path "$w/state/lane.meta")
    fm_lock_acquire_wait "$meta_lock" || exit 99
    run_idle "$w" exit lane >"$w/exit.out" 2>&1 &
    pid=$!
    for _ in $(seq 1 200); do
      [ -e "$w/preflight.done" ] && break
      sleep 0.05
    done
    [ -e "$w/preflight.done" ] || { fm_lock_release "$meta_lock" || true; kill "$pid" 2>/dev/null || true; exit 98; }
    printf 'pr=https://github.com/example/repo/pull/7\nhead=abc\nparked_at=%s\nslot_leased=no\npending=1\n' "$now" \
      > "$w/state/lane.review-park"
    fm_lock_release "$meta_lock"
    rc=0; wait "$pid" || rc=$?
    printf '%s\n' "$rc" > "$w/exit.rc"
  ) || fail "review-park-interleave: lock orchestration failed"
  rc=$(cat "$w/exit.rc")
  out=$(cat "$w/exit.out")
  assert_equals 3 "$rc" "cmd_exit must refuse a concurrent review-park record under the meta lock with exit 3: $out"
  assert_contains "$out" "review-park" "the meta-lock refusal must name review-park"
  assert_not_contains "$(control_log "$w")" "lane exit" "a refused concurrent exit must not stop the agent"
  assert_absent "$w/state/lane.idle-exit" "a refused concurrent exit must not write an idle-exit record"
  assert_present "$w/state/lane.review-park" "the concurrent review-park record must survive"
  pass "worker: review-park refuses idle-exit in preflight and under the task meta lock"
}

# --- secondmate watcher identity, parked children, exemption, and wakes ------

write_watcher_lock() {  # <sm-home> <pid> [watcher-path] [fm-home-override] [id-override]
  local home=$1 pid=$2 wpath=${3:-$1/bin/fm-watch.sh} lhome=${4:-$1} ident=${5:-}
  if [ -z "$ident" ]; then
    ident=$(bash -c '. "$1/bin/fm-wake-lib.sh"; fm_pid_identity "$2"' _ "$ROOT" "$pid")
  fi
  mkdir -p "$home/state/.watch.lock"
  printf '%s\n' "$pid" > "$home/state/.watch.lock/pid"
  printf '%s\n' "$lhome" > "$home/state/.watch.lock/fm-home"
  printf '%s\n' "$wpath" > "$home/state/.watch.lock/watcher-path"
  printf '%s\n' "$ident" > "$home/state/.watch.lock/pid-identity"
}

wait_for_pid_file() {  # <file>
  local i
  for i in $(seq 1 80); do
    [ -s "$1" ] && return 0
    sleep 0.1
  done
  return 1
}

test_secondmate_own_watcher_and_supervision_helpers_sleep_by_identity() {
  local w now wpid hpid spid
  w=$(make_world sm-watcher-identity)
  add_secondmate "$w"
  now=$(date +%s)

  # Start a mate agent that spawns an intermediate wrapper -> watcher -> sleep
  # AFTER the helper grace window (1s). Without a verified .watch.lock, even a
  # process named fm-watch.sh must NOT be exempted.
  mkdir -p "$w/fakewatch"
  cp "$(command -v bash)" "$w/fakewatch/fm-watch.sh"
  start_agent "$w" sm1 "sleep 2; bash -c '\"$w/fakewatch/fm-watch.sh\" -c \"echo \\\$\\\$ > $w/watcher.pid; sleep 600\" & wait' & read -r x"
  wait_for_pid_file "$w/watcher.pid" || fail "watcher stand-in did not start"
  wpid=$(cat "$w/watcher.pid")
  sleep 1
  printf '%s\n' $(( now - 4560 )) > "$w/state/.idle-exit-since-sm1"
  run_idle "$w" tick
  assert_absent "$w/state/sm1.idle-exit" "an unverified process named fm-watch.sh must not be exempted by name"

  # A .watch.lock pointing to a different home or wrong identity must also fail closed.
  write_watcher_lock "$w/sm1home" "$wpid" "" "$w/otherhome"
  printf '%s\n' $(( now - 4560 )) > "$w/state/.idle-exit-since-sm1"
  run_idle "$w" tick
  assert_absent "$w/state/sm1.idle-exit" "a .watch.lock naming another home must not exempt the process"

  write_watcher_lock "$w/sm1home" "$wpid" "" "$w/sm1home" "wrong-identity"
  printf '%s\n' $(( now - 4560 )) > "$w/state/.idle-exit-since-sm1"
  run_idle "$w" tick
  assert_absent "$w/state/sm1.idle-exit" "a .watch.lock with a mismatched pid-identity must not exempt the process"

  # Now record the exact OS identity in sm1home/state/.watch.lock: the watcher,
  # its child sleep loop, and its exact ancestor wrapper must not count as busy.
  write_watcher_lock "$w/sm1home" "$wpid"
  printf '%s\n' $(( now - 4560 )) > "$w/state/.idle-exit-since-sm1"
  run_idle "$w" tick
  assert_present "$w/state/sm1.idle-exit" "a mate with only its identity-verified watcher and sleep loop must sleep"
  assert_contains "$(control_log "$w")" "sm1 exit" "the mate exit must reach fm-control"

  # Re-arm the mate with BOTH a verified watcher AND an unrelated sibling job
  # under the same intermediate shell: only the ancestor itself is exempted,
  # never its unrelated sibling child.
  rm -f "$w/state/sm1.idle-exit" "$w/watcher.pid" "$w/sibling.pid"
  rm -rf "$w/sm1home/state/.watch.lock"
  printf 'claude\n' > "$w/pane.sm1"
  : > "$w/control.log"
  start_agent "$w" sm1 "sleep 2; bash -c 'sleep 600 & echo \$! > $w/sibling.pid; \"$w/fakewatch/fm-watch.sh\" -c \"echo \\\$\\\$ > $w/watcher.pid; sleep 600\" & wait' & read -r x"
  wait_for_pid_file "$w/watcher.pid" || fail "watcher with sibling did not start"
  wait_for_pid_file "$w/sibling.pid" || fail "sibling job did not start"
  wpid=$(cat "$w/watcher.pid")
  spid=$(cat "$w/sibling.pid")
  [ "$(ps -o ppid= -p "$spid" 2>/dev/null | tr -d ' ')" != "$wpid" ] || fail "setup: sibling must not be a child of watcher"
  write_watcher_lock "$w/sm1home" "$wpid"
  sleep 1
  printf '%s\n' $(( now - 4560 )) > "$w/state/.idle-exit-since-sm1"
  run_idle "$w" tick
  assert_absent "$w/state/sm1.idle-exit" "a sibling background job alongside the watcher must keep the mate awake"

  # A verified supervision host running an active engine turn must keep the mate
  # awake; once the engine turn ends, the parked supervision host lets it sleep.
  rm -f "$w/watcher.pid" "$w/host.pid" "$w/engine.pid"
  rm -rf "$w/sm1home/state/.watch.lock"
  start_agent "$w" sm1 "sleep 2; bash -c 'echo \$\$ > $w/host.pid; sleep 600 & echo \$! > $w/engine.pid; wait' & read -r x"
  wait_for_pid_file "$w/engine.pid" || fail "supervision host stand-in did not start"
  hpid=$(cat "$w/host.pid")
  spid=$(cat "$w/engine.pid")
  local hident eident
  hident=$(bash -c '. "$1/bin/fm-wake-lib.sh"; fm_pid_identity "$2" | tr "\t\n" "  " | sed "s/ *$//"' _ "$ROOT" "$hpid")
  eident=$(bash -c '. "$1/bin/fm-wake-lib.sh"; fm_pid_identity "$2" | tr "\t\n" "  " | sed "s/ *$//"' _ "$ROOT" "$spid")
  printf 'host\t%s\t%s\n' "$hpid" "$hident" > "$w/sm1home/state/.supervision-host"
  printf '%s\t%s\n' "$spid" "$eident" > "$w/sm1home/state/.supervision-host.engine-pid"
  sleep 1
  printf '%s\n' $(( now - 4560 )) > "$w/state/.idle-exit-since-sm1"
  run_idle "$w" tick
  assert_absent "$w/state/sm1.idle-exit" "a mate whose supervision host is running an engine turn must not sleep"
  rm -f "$w/sm1home/state/.supervision-host.engine-pid"
  printf '%s\n' $(( now - 4560 )) > "$w/state/.idle-exit-since-sm1"
  run_idle "$w" tick
  assert_present "$w/state/sm1.idle-exit" "once the supervision-host engine turn finishes, the parked host lets the mate sleep"
  pass "secondmate: identity-verified watcher and supervision helpers sleep; unverified processes, sibling jobs, and active host turns stay awake"
}

add_sm_child_git_lane() {  # <world> <sm-home> <cid> <branch>
  local w=$1 home=$2 cid=$3 branch=$4 wt="$2/wt-$3"
  git -C "$w/project" worktree add -q -b "$branch" "$wt" main
  printf '%s\n' "$cid" > "$wt/$cid.txt"
  git -C "$wt" add "$cid.txt"
  git -C "$wt" commit -q -m "work for $cid"
  printf '%s\n' "$wt"
}

arm_pr_poll_files() {  # <state-dir> <cid> <pr-url> <owner> <repo> <num>
  local s=$1 cid=$2 url=$3 owner=$4 repo=$5 num=$6
  bash -c '
    set -eu
    . "$1/bin/fm-pr-lib.sh"
    fm_pr_poll_prepare "$2" "$3" github "$4" github.com "$5/$6" "$7" "$1/bin/fm-pr-poll.sh"
    fm_pr_poll_publish_prepared
  ' _ "$ROOT" "$s" "$cid" "$url" "$owner" "$repo" "$num"
}

test_secondmate_with_parked_children_sleeps_and_preserves_them() {
  local w now home wt1 wt2 head1 head2 pr_url
  w=$(make_world sm-parked-children)
  add_secondmate "$w"
  home="$w/sm1home"
  now=$(date +%s)
  pr_url="https://github.com/example/repo/pull/42"

  # 1. Green unmerged PR (finished-parked, live idle child agent + armed PR poll)
  wt1=$(add_sm_child_git_lane "$w" "$home" child1 fm/child1)
  head1=$(git -C "$wt1" rev-parse HEAD)
  fm_write_meta "$home/state/child1.meta" \
    "window=fm:fm-child1" "endpoint_task_id=child1" "worktree=$wt1" \
    "project=$w/project" "kind=ship" "mode=no-mistakes" "harness=claude" \
    "branch=fm/child1" "pr=$pr_url"
  printf 'done [at=%s]: PR %s checks green\n' $(( now - 600 )) "$pr_url" > "$home/state/child1.status"
  set_idle "$home" child1
  printf 'claude\n' > "$w/pane.child1"
  start_agent "$w" child1 'read -r x'
  printf 'state: done · source: status-log · PR %s checks green\n' "$pr_url" > "$w/crew-state.child1"
  arm_pr_poll_files "$home/state" child1 "$pr_url" example repo 42

  # 2. Set-aside branch (captain-held, exited agent)
  wt2=$(add_sm_child_git_lane "$w" "$home" child2 fm/child2)
  head2=$(git -C "$wt2" rev-parse HEAD)
  fm_write_meta "$home/state/child2.meta" \
    "window=fm:fm-child2" "endpoint_task_id=child2" "worktree=$wt2" \
    "project=$w/project" "kind=ship" "mode=local-only" "harness=claude" \
    "branch=fm/child2"
  printf 'captain-held [at=%s]: set aside until next release\n' $(( now - 600 )) > "$home/state/child2.status"
  printf 'zsh\n' > "$w/pane.child2"
  printf 'state: paused · source: status-log · held\n' > "$w/crew-state.child2"

  # 3. Confirmed review-park child
  fm_write_meta "$home/state/child3.meta" \
    "window=fm:fm-child3" "endpoint_task_id=child3" "worktree=$wt1" \
    "project=$w/project" "kind=ship" "mode=no-mistakes" "harness=claude" \
    "branch=fm/child1" "pr=$pr_url"
  printf 'pr=%s\nhead=%s\nparked_at=%s\nslot_leased=no\n' "$pr_url" "$head1" $(( now - 600 )) \
    > "$home/state/child3.review-park"

  # 4. Confirmed idle-exit child with future until
  fm_write_meta "$home/state/child4.meta" \
    "window=fm:fm-child4" "endpoint_task_id=child4" "worktree=$wt2" \
    "project=$w/project" "kind=ship" "mode=local-only" "harness=claude" \
    "branch=fm/child2"
  printf 'paused [at=%s]: waiting until %s\n' "$now" "$(iso_at $(( now + 9000 )))" > "$home/state/child4.status"
  printf 'kind=worker\nexited_at=%s\nwait=paused [at=%s]: waiting until %s\nuntil=%s\n' \
    "$now" "$now" "$(iso_at $(( now + 9000 )))" $(( now + 9000 )) > "$home/state/child4.idle-exit"

  printf '%s\n' $(( now - 4560 )) > "$w/state/.idle-exit-since-sm1"
  run_idle "$w" tick
  assert_present "$w/state/sm1.idle-exit" "a mate with only parked child lanes must sleep"
  assert_contains "$(control_log "$w")" "sm1 exit" "the mate exit must run"
  assert_not_contains "$(control_log "$w")" "child" "sleeping the mate must never touch any child agent"

  # Every parked child's records, worktrees, branches, and commits must be untouched.
  assert_present "$home/state/child1.meta" "child1 meta must remain"
  assert_present "$home/state/child1.status" "child1 status must remain"
  assert_present "$home/state/child1.check.sh" "child1 PR poll must remain"
  assert_present "$home/state/child2.meta" "child2 meta must remain"
  assert_present "$home/state/child2.status" "child2 status must remain"
  assert_present "$home/state/child3.review-park" "child3 review-park record must remain"
  assert_present "$home/state/child4.idle-exit" "child4 idle-exit record must remain"
  assert_equals "$head1" "$(git -C "$wt1" rev-parse HEAD)" "child1 branch commit must be untouched"
  assert_equals "$head2" "$(git -C "$wt2" rev-parse HEAD)" "child2 branch commit must be untouched"
  assert_equals "fm/child1" "$(git -C "$wt1" rev-parse --abbrev-ref HEAD)" "child1 branch must be untouched"
  assert_equals "fm/child2" "$(git -C "$wt2" rev-parse --abbrev-ref HEAD)" "child2 branch must be untouched"
  pass "secondmate: a mate with parked child lanes sleeps and preserves every lane, branch, and record"
}

test_secondmate_with_live_busy_child_does_not_sleep() {
  local w now home wt
  w=$(make_world sm-busy-child-lane)
  add_secondmate "$w"
  home="$w/sm1home"
  now=$(date +%s)
  wt=$(add_sm_child_git_lane "$w" "$home" c1 fm/c1)
  fm_write_meta "$home/state/c1.meta" \
    "window=fm:fm-c1" "endpoint_task_id=c1" "worktree=$wt" \
    "project=$w/project" "kind=ship" "mode=local-only" "harness=claude" \
    "branch=fm/c1"
  printf 'claude\n' > "$w/pane.c1"
  start_agent "$w" c1 'read -r x'

  # 1. working: status
  printf 'working [at=%s]: implementing fix\n' "$now" > "$home/state/c1.status"
  set_idle "$home" c1
  printf '%s\n' $(( now - 4560 )) > "$w/state/.idle-exit-since-sm1"
  run_idle "$w" tick
  assert_absent "$w/state/sm1.idle-exit" "a working child must keep the mate awake"

  # 2. paused [wait=job]: status
  printf 'paused [wait=job] [at=%s]: waiting on validation\n' "$now" > "$home/state/c1.status"
  printf '%s\n' $(( now - 4560 )) > "$w/state/.idle-exit-since-sm1"
  run_idle "$w" tick
  assert_absent "$w/state/sm1.idle-exit" "a child in a job wait must keep the mate awake"

  # 3. done: status, but agent busy-state reads busy
  printf 'done [at=%s]: PR https://github.com/example/repo/pull/9 checks green\n' "$now" > "$home/state/c1.status"
  printf 'v1 gen=gen1 seq=4 state=busy source=claude-hook event=UserPromptSubmit ts=%s\n' "$now" > "$home/state/c1.busy-state"
  printf '%s\n' $(( now - 4560 )) > "$w/state/.idle-exit-since-sm1"
  run_idle "$w" tick
  assert_absent "$w/state/sm1.idle-exit" "a child whose agent is busy must keep the mate awake"
  set_idle "$home" c1

  # 4. done: status, idle hook, but crew-state reads working (active pipeline run)
  printf 'state: working · source: run-step · validating\n' > "$w/crew-state.c1"
  printf '%s\n' $(( now - 4560 )) > "$w/state/.idle-exit-since-sm1"
  run_idle "$w" tick
  assert_absent "$w/state/sm1.idle-exit" "a child with an active run-step must keep the mate awake"
  printf 'state: done · source: status-log · ready\n' > "$w/crew-state.c1"

  # 5. done: status, idle hook, but child has a background job under its agent
  start_agent "$w" c1 'sleep 2; sleep 600 & read -r x'
  sleep 3
  printf '%s\n' $(( now - 4560 )) > "$w/state/.idle-exit-since-sm1"
  run_idle "$w" tick
  assert_absent "$w/state/sm1.idle-exit" "a live child with a running background job must keep the mate awake"
  start_agent "$w" c1 'read -r x'

  # 6. done: status, idle child, but unread message in child inbox
  mkdir -p "$home/state/c1.inbox"
  printf 'fix lint\n' > "$home/state/c1.inbox/001.msg"
  printf '%s\n' $(( now - 4560 )) > "$w/state/.idle-exit-since-sm1"
  run_idle "$w" tick
  assert_absent "$w/state/sm1.idle-exit" "a child with an unread inbox message must keep the mate awake"
  rm -f "$home/state/c1.inbox/001.msg"

  # 7. Once none of those busy conditions hold, the mate sleeps.
  printf '%s\n' $(( now - 4560 )) > "$w/state/.idle-exit-since-sm1"
  run_idle "$w" tick
  assert_present "$w/state/sm1.idle-exit" "once the child is cleanly parked and idle, the mate sleeps"
  pass "secondmate: any live busy child lane keeps the mate awake"
}

test_secondmate_exempt_never_sleeps_and_wakes_if_sleeping() {
  local w now rc out
  w=$(make_world sm-exempt)
  add_named_secondmate "$w" sm1
  add_named_secondmate "$w" sm2
  now=$(date +%s)

  printf 'secondmate_exempt=sm1\n' > "$w/config/idle-exit"
  printf '%s\n' $(( now - 4560 )) > "$w/state/.idle-exit-since-sm1"
  printf '%s\n' $(( now - 4560 )) > "$w/state/.idle-exit-since-sm2"
  run_idle "$w" tick
  assert_absent "$w/state/sm1.idle-exit" "an exempt mate must never sleep on tick"
  assert_absent "$w/state/.idle-exit-since-sm1" "an exempt mate keeps no idle stamp"
  assert_present "$w/state/sm2.idle-exit" "a non-exempt mate still sleeps normally"

  # Direct exit must also refuse an exempt mate with exit 3.
  rc=0; out=$(run_idle "$w" exit sm1 2>&1) || rc=$?
  assert_equals 3 "$rc" "direct exit must refuse an exempt mate with exit 3: $out"
  assert_contains "$out" "exempt" "the refusal must name the exemption"
  assert_absent "$w/state/sm1.idle-exit" "a refused direct exit must leave no record"

  # Adding an already-sleeping mate (sm2) to secondmate_exempt wakes it on the next tick.
  : > "$w/control.log"
  printf 'secondmate_exempt=sm1\nsecondmate_exempt=sm2\n' > "$w/config/idle-exit"
  run_idle "$w" tick
  assert_contains "$(control_log "$w")" "sm2 relaunch" "exempting a sleeping mate must wake it on tick"
  assert_absent "$w/state/sm2.idle-exit" "waking an exempted mate removes its stop record"

  # Every listed mate stays exempt.
  printf '%s\n' $(( now - 4560 )) > "$w/state/.idle-exit-since-sm2"
  run_idle "$w" tick
  assert_absent "$w/state/sm2.idle-exit" "repeated secondmate_exempt lines must exempt every listed mate"

  # Malformed secondmate_exempt fails safe: turns secondmate exits off and reports once.
  printf 'secondmate_exempt=bad/id\n' > "$w/config/idle-exit"
  printf '%s\n' $(( now - 4560 )) > "$w/state/.idle-exit-since-sm2"
  out=$(run_idle "$w" tick)
  assert_contains "$out" "secondmate_exempt=bad/id" "malformed secondmate_exempt must be reported"
  assert_absent "$w/state/sm2.idle-exit" "malformed secondmate_exempt must stop no secondmate"
  out=$(run_idle "$w" tick)
  assert_equals "" "$out" "malformed secondmate_exempt must report only once"

  printf 'secondmate_exempt=sm?\n' > "$w/config/idle-exit"
  : > "$w/sm9"
  out=$(cd "$w" && run_idle "$w" tick)
  assert_contains "$out" "secondmate_exempt=sm? is not one task id" "a glob must be rejected, not expanded to file names"
  pass "secondmate: secondmate_exempt keeps named mates always on, wakes sleeping ones, and fails safe when malformed"
}

test_secondmate_routed_work_via_fm_send_wakes_without_liveness_deadlock() {
  local w now home wt head1 out
  w=$(make_world sm-send-wake)
  add_secondmate "$w"
  home="$w/sm1home"
  now=$(date +%s)

  # Park a child lane in sm1home before sleeping sm1.
  wt=$(add_sm_child_git_lane "$w" "$home" p1 fm/p1)
  head1=$(git -C "$wt" rev-parse HEAD)
  fm_write_meta "$home/state/p1.meta" \
    "window=fm:fm-p1" "endpoint_task_id=p1" "worktree=$wt" \
    "project=$w/project" "kind=ship" "mode=local-only" "harness=claude" \
    "branch=fm/p1"
  printf 'captain-held [at=%s]: waiting on captain\n' $(( now - 600 )) > "$home/state/p1.status"
  printf 'zsh\n' > "$w/pane.p1"
  stop_secondmate "$w"

  # Stand-in fm-control that takes state/.secondmate-liveness-<id>.lock on
  # relaunch, matching real bin/fm-control.sh's transaction lock.
  cat > "$w/fakebin/fm-control-liveness-locked.sh" <<SH
#!/usr/bin/env bash
. "$ROOT/bin/fm-wake-lib.sh"
if [ "\$2" = relaunch ]; then
  lock="$w/state/.secondmate-liveness-\$1.lock"
  fm_lock_try_acquire "\$lock" || { echo "error: a secondmate liveness check is in progress for \$1; nothing was changed - retry the relaunch" >&2; exit 1; }
  trap 'fm_lock_release "\$lock" || true' EXIT
fi
"$w/fakebin/fm-control.sh" "\$@"
SH
  chmod +x "$w/fakebin/fm-control-liveness-locked.sh"

  out=$(PATH="$w/fakebin:$BASE_PATH" TMUX='' FM_BACKEND=tmux FM_HOME="$w" \
    FM_STATE_OVERRIDE="$w/state" FM_CONFIG_OVERRIDE="$w/config" \
    FM_IDLE_EXIT_CONTROL_BIN="$w/fakebin/fm-control-liveness-locked.sh" \
    FM_IDLE_EXIT_CREW_STATE_BIN="$w/fakebin/fm-crew-state.sh" \
    "$ROOT/bin/fm-send.sh" sm1 "triage the new bug report" 2>&1) \
    || fail "fm-send to a sleeping secondmate must succeed: $out"
  assert_contains "$out" "relaunched it" "fm-send must report relaunching the sleeping secondmate"
  assert_contains "$(control_log "$w")" "sm1 relaunch" "routed work must relaunch the sleeping secondmate"
  assert_absent "$w/state/sm1.idle-exit" "the wake must clear the idle-exit record"
  assert_present "$w/state/.idle-exit-woke-sm1" "the wake must stamp .idle-exit-woke-sm1"
  find "$w/state/sm1.inbox" -maxdepth 1 -name '*.msg' | grep -q . \
    || fail "the routed message must stay durably recorded in sm1.inbox"
  assert_equals "$head1" "$(git -C "$wt" rev-parse HEAD)" "parked child branch must stay intact across sleep and wake"
  assert_present "$home/state/p1.meta" "parked child record must stay intact across sleep and wake"
  pass "secondmate: routed work via fm-send wakes a sleeping mate without deadlocking on the liveness lock"
}

test_secondmate_parked_child_wait_clearing_wakes_sleeping_mate() {
  local w now home wt pr_url head1
  w=$(make_world sm-parked-wake)
  add_secondmate "$w"
  home="$w/sm1home"
  now=$(date +%s)
  pr_url="https://github.com/example/repo/pull/77"

  # 1. Captain-held parked child: quiet tick stays asleep; resolved: wakes mate.
  wt=$(add_sm_child_git_lane "$w" "$home" c1 fm/c1)
  head1=$(git -C "$wt" rev-parse HEAD)
  fm_write_meta "$home/state/c1.meta" \
    "window=fm:fm-c1" "endpoint_task_id=c1" "worktree=$wt" \
    "project=$w/project" "kind=ship" "mode=local-only" "harness=claude" \
    "branch=fm/c1"
  printf 'captain-held [at=%s]: held for decision\n' $(( now - 600 )) > "$home/state/c1.status"
  printf 'zsh\n' > "$w/pane.c1"
  stop_secondmate "$w"

  run_idle "$w" tick
  assert_not_contains "$(control_log "$w")" relaunch "a quiet tick with a still-parked child keeps the mate asleep"
  assert_present "$w/state/sm1.idle-exit" "the stop record stays while the child remains parked"

  printf 'resolved [at=%s]: captain approved\n' "$now" >> "$home/state/c1.status"
  run_idle "$w" tick
  assert_contains "$(control_log "$w")" "sm1 relaunch" "resolving a parked child wait must wake the sleeping mate"
  assert_absent "$w/state/sm1.idle-exit" "the wake removes the stop record"

  # 2. Dated pause parked child: arriving until time wakes the sleeping mate.
  printf 'paused [at=%s]: waiting until %s\n' "$now" "$(iso_at $(( now + 9000 )))" > "$home/state/c1.status"
  rm -f "$w/state/.idle-exit-woke-sm1"
  stop_secondmate "$w"
  printf 'paused [at=%s]: waiting until %s\n' $(( now - 120 )) "$(iso_at $(( now - 60 )))" > "$home/state/c1.status"
  run_idle "$w" tick
  assert_contains "$(control_log "$w")" "sm1 relaunch" "an elapsed child dated pause must wake the sleeping mate"
  assert_absent "$w/state/sm1.idle-exit" "the wake removes the stop record"

  # 3. Parked PR awaiting merge: armed PR poll returning merged wakes the sleeping mate.
  printf 'pr=%s\n' "$pr_url" >> "$home/state/c1.meta"
  printf 'done [at=%s]: PR %s checks green\n' $(( now - 600 )) "$pr_url" > "$home/state/c1.status"
  arm_pr_poll_files "$home/state" c1 "$pr_url" example repo 77 || fail "setup: arm_pr_poll_files failed"
  rm -f "$w/state/.idle-exit-woke-sm1" "$w/pr-poll.out"
  stop_secondmate "$w"
  run_idle "$w" tick
  assert_not_contains "$(control_log "$w")" relaunch "an unmerged PR keeps the mate asleep"
  printf 'merged\n' > "$w/pr-poll.out"
  run_idle "$w" tick
  assert_contains "$(control_log "$w")" "sm1 relaunch" "a merged parked PR must wake the sleeping mate"
  assert_absent "$w/state/sm1.idle-exit" "the wake removes the stop record"
  assert_present "$home/state/c1.check.sh" "the read-only poll wake must not mutate the secondmate home"

  # 4. Confirmed review-park child: the park's own trigger read wakes the mate.
  rm -f "$w/pr-poll.out" "$home/state/c1.check.sh" "$home/state/c1.pr-poll" "$home/state/c1.pr-poll-registration"
  printf 'pr=%s\nhead=%s\nparked_at=%s\nslot_leased=no\n' "$pr_url" "$head1" $(( now - 600 )) \
    > "$home/state/c1.review-park"
  rm -f "$w/state/.idle-exit-woke-sm1"
  stop_secondmate "$w"
  run_idle "$w" tick
  assert_not_contains "$(control_log "$w")" relaunch "a parked PR with no trigger keeps the mate asleep"
  printf 'trigger: new comments from carol\n' > "$w/park-triggers.c1"
  run_idle "$w" tick
  assert_contains "$(control_log "$w")" "sm1 relaunch" "a park trigger on a review-parked child must wake the sleeping mate"
  assert_absent "$w/state/sm1.idle-exit" "the wake removes the stop record"

  # 5. A child that reports again, still parked, wakes the mate.
  rm -f "$w/park-triggers.c1" "$w/state/.idle-exit-woke-sm1"
  stop_secondmate "$w"
  printf 'captain-held [at=%s]: a new question\n' "$now" >> "$home/state/c1.status"
  run_idle "$w" tick
  assert_contains "$(control_log "$w")" "sm1 relaunch" "a new child report must wake the sleeping mate"

  pass "secondmate: a sleeping mate wakes when a parked child's wait clears (resolved, until, merged PR, park trigger, or new report)"
}

test_secondmate_stays_awake_for_waits_it_could_not_observe() {
  local w now home wt
  w=$(make_world sm-unobservable)
  add_secondmate "$w"
  home="$w/sm1home"
  now=$(date +%s)
  wt=$(add_sm_child_git_lane "$w" "$home" c1 fm/c1)
  fm_write_meta "$home/state/c1.meta" \
    "window=fm:fm-c1" "endpoint_task_id=c1" "worktree=$wt" \
    "project=$w/project" "kind=ship" "mode=local-only" "harness=claude" \
    "branch=fm/c1"
  printf 'zsh\n' > "$w/pane.c1"

  printf 'paused [at=%s]: waiting on an upstream release\n' "$now" > "$home/state/c1.status"
  printf '%s\n' $(( now - 4560 )) > "$w/state/.idle-exit-since-sm1"
  run_idle "$w" tick
  assert_absent "$w/state/sm1.idle-exit" "an undated child pause must keep the mate awake"

  printf 'captain-held [at=%s]: held\n' "$now" > "$home/state/c1.status"
  printf '#!/bin/sh\nexit 0\n' > "$home/state/upstream.check.sh"
  printf '%s\n' $(( now - 4560 )) > "$w/state/.idle-exit-since-sm1"
  run_idle "$w" tick
  assert_absent "$w/state/sm1.idle-exit" "a custom check must keep the mate awake"

  rm -f "$home/state/upstream.check.sh"
  stop_secondmate "$w"
  pass "secondmate: a wait with no signal for a sleeping mate keeps it awake"
}

test_sleeping_lane_reads_are_budgeted_and_resume() {
  local w now home cid wt
  w=$(make_world sm-budget)
  add_secondmate "$w"
  home="$w/sm1home"
  now=$(date +%s)
  for cid in c1 c2; do
    wt=$(add_sm_child_git_lane "$w" "$home" "$cid" "fm/$cid")
    fm_write_meta "$home/state/$cid.meta" \
      "window=fm:fm-$cid" "endpoint_task_id=$cid" "worktree=$wt" \
      "project=$w/project" "kind=ship" "mode=local-only" "harness=claude" \
      "branch=fm/$cid"
    printf 'pr=https://github.com/example/repo/pull/7\nhead=abc\nparked_at=%s\nslot_leased=no\n' "$now" \
      > "$home/state/$cid.review-park"
    printf 'zsh\n' > "$w/pane.$cid"
  done
  stop_secondmate "$w"
  : > "$w/park.slow"
  FM_IDLE_EXIT_TICK_SECS=2 run_idle "$w" tick
  assert_equals "triggers c1" "$(cat "$w/park.log")" "a spent budget must defer the remaining lanes"
  : > "$w/park.log"
  FM_IDLE_EXIT_TICK_SECS=2 run_idle "$w" tick
  assert_equals "triggers c2" "$(cat "$w/park.log")" "the next tick must start at the deferred lane"
  pass "secondmate: per-lane reads share a tick budget and resume where it ran out"
}

test_awake_mate_child_reads_are_budgeted_without_starving() {
  local w now mate cid
  w=$(make_world sm-awake-budget)
  add_named_secondmate "$w" sm1
  add_named_secondmate "$w" sm2
  now=$(date +%s)
  for cid in sm1/c1 sm2/c2 sm2/c3; do
    mate=${cid%/*}
    cid=${cid#*/}
    fm_write_meta "$w/${mate}home/state/$cid.meta" \
      "window=fm:fm-$cid" "endpoint_task_id=$cid" "kind=ship" "harness=claude"
    printf 'captain-held [at=%s]: held\n' "$now" > "$w/${mate}home/state/$cid.status"
    printf 'zsh\n' > "$w/pane.$cid"
  done
  cat > "$w/fakebin/fm-crew-state.sh" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$1" >> "$w/crew.log"
case "\$1" in c1|c2) sleep 3 ;; esac
echo 'state: paused · source: status-log · held'
SH

  FM_IDLE_EXIT_TICK_SECS=5 run_idle "$w" tick
  assert_present "$w/state/.idle-exit-since-sm1" "a fully read mate is observed idle"
  assert_absent "$w/state/.idle-exit-since-sm2" "a mate cut short by the budget is not observed idle"
  assert_no_grep 'c3' "$w/crew.log" "a spent budget must stop the child reads"
  FM_IDLE_EXIT_TICK_SECS=5 run_idle "$w" tick
  assert_present "$w/state/.idle-exit-since-sm2" "a cut-short mate gets a full budget on the next tick"

  printf 'row\n' > "$w/sm1home/state/.wake-queue"
  : > "$w/crew.log"
  FM_IDLE_EXIT_TICK_SECS=5 run_idle "$w" tick
  assert_no_grep 'c1' "$w/crew.log" "a busy mate's child lanes are not read"
  assert_absent "$w/state/.idle-exit-since-sm1" "a busy mate keeps no idle stamp"
  pass "secondmate: awake mates' child reads share the tick budget without starving a mate"
}

test_secondmate_real_fm_pr_check_and_standing_observers_sleep() {
  local w now home wt head1 pr_url obs
  w=$(make_world sm-real-pr-check)
  add_secondmate "$w"
  home="$w/sm1home"
  now=$(date +%s)
  pr_url="https://github.com/example/repo/pull/88"
  wt=$(add_sm_child_git_lane "$w" "$home" c1 fm/c1)
  head1=$(git -C "$wt" rev-parse HEAD)
  fm_write_meta "$home/state/c1.meta" \
    "window=fm:fm-c1" "endpoint_task_id=c1" "worktree=$wt" \
    "project=$w/project" "kind=ship" "mode=no-mistakes" "harness=claude" \
    "branch=fm/c1"
  printf 'done [at=%s]: PR %s checks green\n' $(( now - 600 )) "$pr_url" > "$home/state/c1.status"
  set_idle "$home" c1
  printf 'claude\n' > "$w/pane.c1"
  start_agent "$w" c1 'read -r x'
  printf 'state: done · source: status-log · PR %s checks green\n' "$pr_url" > "$w/crew-state.c1"

  # Fake gh for real bin/fm-pr-check.sh (non-draft, same-owner, matching head).
  cat > "$w/fakebin/gh" <<SH
#!/usr/bin/env bash
case "\$*" in
  *"--json isDraft"*) printf '{"isDraft":false}\n' ;;
  *"--json headRefOid"*) printf '%s\n' "$head1" ;;
  *"api user"*) printf 'example\n' ;;
  *) exit 0 ;;
esac
SH
  chmod +x "$w/fakebin/gh"

  # Arm through the real bin/fm-pr-check.sh path, which also arms state/contributions.check.sh.
  mkdir -p "$home/data"
  PATH="$w/fakebin:$BASE_PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
    "$ROOT/bin/fm-pr-check.sh" c1 "$pr_url" >/dev/null 2>&1 \
    || fail "real bin/fm-pr-check.sh must succeed"
  assert_present "$home/state/c1.check.sh" "real fm-pr-check.sh must arm c1.check.sh"
  assert_present "$home/state/contributions.check.sh" "real fm-pr-check.sh must arm contributions.check.sh"

  # Also place every other standing home observer shim in the allowlist.
  for obs in pr-health.check.sh pr-follow.check.sh startup-growth.check.sh mail.check.sh x-watch.check.sh; do
    printf '#!/bin/sh\nexit 0\n' > "$home/state/$obs"
  done

  printf '%s\n' $(( now - 4560 )) > "$w/state/.idle-exit-since-sm1"
  run_idle "$w" tick
  assert_present "$w/state/sm1.idle-exit" "a mate armed through real fm-pr-check.sh with standing observers must sleep"
  assert_contains "$(control_log "$w")" "sm1 exit" "the mate exit must run"

  # Quiet tick keeps the mate asleep even with standing observers present.
  : > "$w/control.log"
  run_idle "$w" tick
  assert_not_contains "$(control_log "$w")" relaunch "standing observers must not spuriously wake a sleeping mate"

  # Adding a truly custom per-task check still wakes a sleeping mate and blocks sleep.
  printf '#!/bin/sh\nexit 0\n' > "$home/state/custom-wait.check.sh"
  run_idle "$w" tick
  assert_contains "$(control_log "$w")" "sm1 relaunch" "a truly custom check must wake a sleeping mate"
  assert_absent "$w/state/sm1.idle-exit" "the wake removes the stop record"
  printf '%s\n' $(( now - 4560 )) > "$w/state/.idle-exit-since-sm1"
  rm -f "$w/state/.idle-exit-woke-sm1"
  run_idle "$w" tick
  assert_absent "$w/state/sm1.idle-exit" "a truly custom check must keep the mate awake"
  pass "secondmate: real fm-pr-check.sh and standing home observers allow sleep while truly custom checks still keep it awake"
}

test_decision_wait_threshold_both_sides
test_held_wait_threshold
test_dated_pause_threshold_both_sides
test_non_qualifying_and_guarded_waits_keep_running
test_malformed_settings_reported_once_and_off
test_cycle_quiet_tick_keeps_worker_stopped
test_cycle_answer_relaunches_with_note
test_cycle_until_time_relaunches
test_cycle_failed_relaunch_reports_and_holds
test_cycle_capacity_deferred_relaunch_is_retried
test_crew_state_reports_the_stop
test_steer_relaunches_stopped_worker
test_steer_to_stopped_worker_distinguishes_deferral_from_failure
test_steer_with_engaged_lease_guard_relaunches_without_deadlock
test_secondmate_idle_threshold_both_sides
test_secondmate_with_work_keeps_running
test_liveness_leaves_deliberate_stop_down_and_relaunches_crash
test_secondmate_routed_message_relaunches
test_secondmate_keeps_its_answer_listener
test_answer_listener_starts_are_budgeted_and_resume
test_secondmate_failed_relaunch_hands_back_to_liveness
test_worker_with_background_child_is_not_stopped
test_worker_without_child_is_stopped
test_session_helper_under_the_agent_does_not_count
test_unreadable_or_unclassified_tree_is_not_stopped
test_exit_picker_is_dismissed_and_leaves_no_record
test_running_leaves_out_a_parked_agy_turn_end_wait
test_secondmate_with_background_child_is_not_stopped
test_review_park_refuses_idle_exit_in_preflight_and_under_meta_lock
test_secondmate_own_watcher_and_supervision_helpers_sleep_by_identity
test_secondmate_with_parked_children_sleeps_and_preserves_them
test_secondmate_with_live_busy_child_does_not_sleep
test_secondmate_exempt_never_sleeps_and_wakes_if_sleeping
test_secondmate_routed_work_via_fm_send_wakes_without_liveness_deadlock
test_secondmate_parked_child_wait_clearing_wakes_sleeping_mate
test_secondmate_stays_awake_for_waits_it_could_not_observe
test_sleeping_lane_reads_are_budgeted_and_resume
test_awake_mate_child_reads_are_budgeted_without_starving
test_secondmate_real_fm_pr_check_and_standing_observers_sleep
