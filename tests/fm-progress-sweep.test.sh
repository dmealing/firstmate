#!/usr/bin/env bash
# Behavior tests for the orphaned-work sweep (bin/fm-progress-sweep.sh) and its
# consumer, the watcher heartbeat (bin/fm-watch.sh), which runs the sweep only
# in a home with the opt-in config/progress-sweep presence flag.
#
# The anchor case replays the 31 October stall: an In-flight row whose worker
# had died and a finished row nobody landed, with no blocker, hold, or wait.
# It must raise a wake. A paused, a held, and a blocked row must each stay
# silent.
# The recovery cases cover the same script's --recover pass: a stalled worker is
# relaunched once, recorded and reported when that fails, and a real wait or a
# deliberate stop is left alone.
# All hermetic over temp homes with a real markdown tasks-axi backlog, a fake
# tmux that answers only which panes are alive, and a canned fm-crew-state.sh.
# Subshells below deliberately scope their exports to one watcher or guard run.
# shellcheck disable=SC2030,SC2031
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; exit 0; }
command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }

TMP_ROOT=$(fm_test_tmproot fm-progress-sweep)
fm_git_identity fmtest fmtest@example.invalid
SWEEP="$ROOT/bin/fm-progress-sweep.sh"
WATCH="$ROOT/bin/fm-watch.sh"
OLD=$(( $(date +%s) - 7200 ))

reap() { kill "$1" 2>/dev/null || true; wait "$1" 2>/dev/null || true; }

# A fake tmux that reports FM_FAKE_LIVE_PANES (space-separated %ids) as the
# only live panes, FM_FAKE_WINDOWS (space-separated names) as every session's
# windows, and FM_FAKE_PANE_CMD as each pane's current command; and a canned
# crew-state that answers FM_FAKE_CREW_STATE_<id>.
make_fakebin() {  # <dir>
  local fb="$1/fakebin"
  mkdir -p "$fb"
  cat > "$fb/tmux" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  list-panes)
    [ "${FM_FAKE_INVENTORY_DOWN:-}" != 1 ] || exit 1
    for p in ${FM_FAKE_LIVE_PANES:-}; do printf '%s\n' "$p"; done
    exit 0
    ;;
  kill-window)
    exit 0
    ;;
  list-windows)
    # FM_FAKE_INVENTORY_DOWN=1 is a tmux that cannot answer at all; otherwise
    # the inventory answers, with a placeholder window when none is named.
    [ "${FM_FAKE_INVENTORY_DOWN:-}" != 1 ] || exit 1
    for w in ${FM_FAKE_WINDOWS:-unrelated-window}; do printf '%s\n' "$w"; done
    exit 0
    ;;
  display-message)
    case "${*: -1}" in
      '#{pane_current_command}') [ -n "${FM_FAKE_PANE_CMD:-}" ] && printf '%s\n' "$FM_FAKE_PANE_CMD" && exit 0 ;;
    esac
    ;;
  capture-pane)
    t=''
    shift
    while [ $# -gt 0 ]; do
      case "$1" in
        -t) t=${2:-}; shift 2 ;;
        *) shift ;;
      esac
    done
    key=$(printf '%s' "$t" | tr -c 'A-Za-z0-9' '_')
    var="FM_FAKE_CAPTURE_$key"
    if [ -n "${!var:-}" ]; then
      printf '%s\n' "${!var}"
    else
      printf '%s\n' "${FM_FAKE_PANE_TAIL:-prompt> }"
    fi
    exit 0
    ;;
esac
exit 1
SH
  cat > "$fb/fm-crew-state.sh" <<'SH'
#!/usr/bin/env bash
key=$(printf '%s' "${1:-}" | tr -c 'A-Za-z0-9' '_')
var="FM_FAKE_CREW_STATE_$key"
printf '%s\n' "${!var:-state: unknown · source: none · fake default}"
SH
  chmod +x "$fb/tmux" "$fb/fm-crew-state.sh"
  printf '%s\n' "$fb"
}

make_home() {  # <name> -> home dir
  local home="$TMP_ROOT/$1"
  mkdir -p "$home/state" "$home/data" "$home/config"
  # The heartbeat sweep is opt-in (config/progress-sweep); a home has it unless
  # the case names MAKE_HOME_SWITCH=off.
  [ "${MAKE_HOME_SWITCH:-on}" = off ] || : > "$home/config/progress-sweep"
  make_fakebin "$home" >/dev/null
  printf '%s\n' "$home"
}

axi() {  # <home> <tasks-axi args...>
  local home=$1
  shift
  FM_HOME="$home" FM_DATA_OVERRIDE="$home/data" "$ROOT/bin/fm-tasks-axi.sh" "$@" >/dev/null \
    || fail "tasks-axi $* failed in $home"
}

# An In-flight row with a task record whose endpoint is the tmux pane <pane>,
# and an optional status log; every grace anchor is two hours old.
add_inflight() {  # <home> <id> <pane> <status-line-or-empty> [meta kv...]
  local home=$1 id=$2 pane=$3 line=$4
  shift 4
  axi "$home" add "$id" "Row $id" --kind ship --repo demo
  axi "$home" start "$id"
  fm_write_meta "$home/state/$id.meta" "window=$pane" backend=tmux kind=ship mode=no-mistakes yolo=off "$@"
  [ -z "$line" ] || printf '%s\n' "$line" > "$home/state/$id.status"
  age_anchors "$home" "$id"
}

age_anchors() {  # <home> <id>
  local f
  for f in "$1/state/$2.meta" "$1/state/$2.status"; do
    [ -e "$f" ] && fm_touch_epoch "$OLD" "$f"
  done
  return 0
}

run_sweep() {  # <home> [env...]
  local home=$1
  shift
  env PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_CREW_STATE_BIN="$home/fakebin/fm-crew-state.sh" "$@" "$SWEEP" --all
}

row_of() {  # <output> <id> -> "<class> <reason>"
  printf '%s\n' "$1" | awk -F '\t' -v id="$2" '$2 == id { print $1 " " $3 }'
}

# The 31 October state: a dead worker's row still In flight with no blocker,
# hold, or wait, and finished work whose worker is gone and nobody landed.
seed_oct31() {  # <home>
  add_inflight "$1" witness %91 "working [at=$OLD]: handing back the witness run"
  add_inflight "$1" accessory %92 "done [at=$OLD]: fix landed on the local branch"
}

# A paused, a held, and a blocked row: each has one typed reason.
seed_quiet() {  # <home>
  add_inflight "$1" waiting %93 "paused [at=$OLD]: upstream CI queued for runners"
  add_inflight "$1" held %94 "needs-decision [at=$OLD]: which route"
  axi "$1" hold held --kind captain --reason "route choice is the captain's"
  axi "$1" add gate "Gate the blocked row" --repo demo
  axi "$1" hold gate --kind external --reason "upstream release" --until 2099-01-01
  add_inflight "$1" blocked %95 "blocked [at=$OLD]: needs the gate first"
  axi "$1" block blocked --by gate
}

# --- predicate ----------------------------------------------------------------

test_sweep_flags_oct31_dead_worker_and_unlanded_work() {
  local home out
  home=$(make_home pred-oct31)
  seed_oct31 "$home"
  out=$(run_sweep "$home") || fail "sweep failed on the 31 October state: $out"
  assert_equals "orphan worker-dead" "$(row_of "$out" witness)" "dead worker's In-flight row must be an orphan"
  assert_equals "orphan worker-dead-after-done" "$(row_of "$out" accessory)" "finished, unlanded work with a gone worker must be an orphan"
  pass "sweep: the 31 October dead worker and unlanded finished work are orphans"
}

test_sweep_paused_held_blocked_rows_have_reasons() {
  local home out
  home=$(make_home pred-quiet)
  seed_quiet "$home"
  out=$(run_sweep "$home" FM_FAKE_LIVE_PANES="%93") || fail "sweep failed: $out"
  assert_equals "progressing paused" "$(row_of "$out" waiting)" "a declared paused wait with a live session is a typed reason"
  assert_equals "progressing hold-captain" "$(row_of "$out" held)" "an active captain hold is a typed reason"
  assert_equals "progressing blocked-by" "$(row_of "$out" blocked)" "an open blocked-by edge is a typed reason"
  assert_not_contains "$out" "orphan" "no row in the quiet home may be an orphan"
  out=$(run_sweep "$home") || fail "sweep without live panes failed: $out"
  assert_equals "orphan paused-no-session" "$(row_of "$out" waiting)" "a declared paused wait with no live session is auto-clearable"
  assert_equals "progressing hold-captain" "$(row_of "$out" held)" "an active captain hold stays progressing without a live session"
  assert_equals "progressing blocked-by" "$(row_of "$out" blocked)" "an open blocked-by edge stays progressing"
  pass "sweep: a live paused row, a held row, and a blocked row carry typed reasons while dead paused work is clearable"
}

test_sweep_parked_hold_is_typed_reason_and_not_ready() {
  local home out ready_out
  home=$(make_home pred-parked)
  add_inflight "$home" inflight-paused %96 "working [at=$OLD]: waiting"
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    "$ROOT/bin/fm-captain-hold.sh" pause inflight-paused --reason "paused mid-flight" >/dev/null \
    || fail "pause inflight-paused failed"
  axi "$home" add queued-paused "Paused queued work" --kind ship --repo demo
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    "$ROOT/bin/fm-captain-hold.sh" pause queued-paused --reason "paused in queue" >/dev/null \
    || fail "pause queued-paused failed"
  axi "$home" add queued-dated-paused "Dated paused queued work" --kind ship --repo demo
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    "$ROOT/bin/fm-captain-hold.sh" pause queued-dated-paused --reason "paused until later" --until 2099-01-01 >/dev/null \
    || fail "pause queued-dated-paused failed"
  ready_out=$(FM_HOME="$home" FM_DATA_OVERRIDE="$home/data" "$ROOT/bin/fm-tasks-axi.sh" ready) \
    || fail "ready failed"
  assert_not_contains "$ready_out" "queued-paused" "a paused queued task must not appear in ready"
  assert_not_contains "$ready_out" "queued-dated-paused" "a dated paused queued task must not appear in ready"
  out=$(run_sweep "$home" FM_FAKE_LIVE_PANES="%96") || fail "sweep failed: $out"
  assert_equals "progressing hold-parked" "$(row_of "$out" inflight-paused)" \
    "a paused In-flight row with a live session must carry the typed reason hold-parked"
  assert_equals "" "$(row_of "$out" queued-paused)" "a paused Queued row must not be reported as an orphan"
  assert_equals "" "$(row_of "$out" queued-dated-paused)" "a dated paused Queued row must not be reported as an orphan"
  assert_not_contains "$out" "orphan" "no paused row with a live session may be reported as an orphan"
  out=$(run_sweep "$home") || fail "sweep without live session failed: $out"
  assert_equals "orphan paused-no-session" "$(row_of "$out" inflight-paused)" \
    "a paused In-flight row with no live session must be surfaced for automatic clearing"
  pass "sweep: a live parked hold carries hold-parked, a dead parked hold is clearable, and queued parked rows are not ready"
}

test_sweep_flags_finished_kept_ship_and_skips_active_waits() {
  local home out
  home=$(make_home pred-finished-kept)

  # Finished kept ship (parked with no date gate, done, no PR review / validation / open decision) -> orphan.
  add_inflight "$home" kept-done %40 "done [at=$OLD]: finished unmerged work"
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    "$ROOT/bin/fm-captain-hold.sh" pause kept-done --reason "keeping branch for later" >/dev/null \
    || fail "pause kept-done failed"

  # Finished ship awaiting PR review (armed PR poll) -> progressing hold-parked, NOT finished-kept.
  add_inflight "$home" awaiting-pr %41 "done [at=$OLD]: PR https://github.com/example/demo/pull/9 checks green"
  : > "$home/state/awaiting-pr.pr-poll"
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    "$ROOT/bin/fm-captain-hold.sh" pause awaiting-pr --reason "awaiting PR review" >/dev/null \
    || fail "pause awaiting-pr failed"

  # Finished ship awaiting validation (crew-state working from run-step) -> progressing hold-parked.
  add_inflight "$home" awaiting-val %42 "done [at=$OLD]: ready for validation"
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    "$ROOT/bin/fm-captain-hold.sh" pause awaiting-val --reason "validation running" >/dev/null \
    || fail "pause awaiting-val failed"

  # Finished ship with a planned next step date (--until) and a live session -> progressing hold-parked.
  add_inflight "$home" planned-next %43 "done [at=$OLD]: ready for scheduled follow-up"
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    "$ROOT/bin/fm-captain-hold.sh" pause planned-next --reason "revisit after release" --until 2099-01-01 >/dev/null \
    || fail "pause planned-next failed"

  # Finished ship with an open status decision after done -> progressing hold-parked.
  add_inflight "$home" open-call %44 "done [at=$OLD]: built"
  printf 'needs-decision [at=%s] [key=k1]: ship or keep\n' "$OLD" >> "$home/state/open-call.status"
  age_anchors "$home" open-call
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    "$ROOT/bin/fm-captain-hold.sh" pause open-call --reason "kept while deciding" >/dev/null \
    || fail "pause open-call failed"

  out=$(run_sweep "$home" FM_FAKE_LIVE_PANES="%43" \
    "FM_FAKE_CREW_STATE_kept_done=state: done · source: status-log · finished" \
    "FM_FAKE_CREW_STATE_awaiting_pr=state: done · source: status-log · PR ready" \
    "FM_FAKE_CREW_STATE_awaiting_val=state: working · source: run-step · validating" \
    "FM_FAKE_CREW_STATE_planned_next=state: done · source: status-log · planned" \
    "FM_FAKE_CREW_STATE_open_call=state: parked · source: status-log · open decision") \
    || fail "sweep failed: $out"

  assert_equals "orphan finished-kept" "$(row_of "$out" kept-done)" \
    "a finished kept ship still on the Work page must be surfaced as orphan finished-kept"
  assert_equals "progressing hold-parked" "$(row_of "$out" awaiting-pr)" \
    "a ship awaiting PR review must stay progressing hold-parked"
  assert_equals "progressing hold-parked" "$(row_of "$out" awaiting-val)" \
    "a ship awaiting validation must stay progressing hold-parked"
  assert_equals "progressing hold-parked" "$(row_of "$out" planned-next)" \
    "a ship with a dated planned next step and live session must stay progressing hold-parked"
  assert_equals "progressing hold-parked" "$(row_of "$out" open-call)" \
    "a ship with an open decision must stay progressing hold-parked"

  # Once planned-next loses its session, it also becomes clearable (preserving its --until).
  out=$(run_sweep "$home" \
    "FM_FAKE_CREW_STATE_kept_done=state: done · source: status-log · finished" \
    "FM_FAKE_CREW_STATE_awaiting_pr=state: done · source: status-log · PR ready" \
    "FM_FAKE_CREW_STATE_awaiting_val=state: working · source: run-step · validating" \
    "FM_FAKE_CREW_STATE_planned_next=state: done · source: status-log · planned" \
    "FM_FAKE_CREW_STATE_open_call=state: parked · source: status-log · open decision") \
    || fail "sweep without live planned-next failed: $out"
  assert_equals "orphan finished-kept" "$(row_of "$out" planned-next)" \
    "a dated parked job with no live session must be surfaced for clearing while preserving its date"
  assert_equals "progressing hold-parked" "$(row_of "$out" awaiting-pr)" \
    "a ship awaiting PR review stays protected even with no live session"
  assert_equals "progressing hold-parked" "$(row_of "$out" awaiting-val)" \
    "a ship awaiting validation stays protected even with no live session"
  assert_equals "progressing hold-parked" "$(row_of "$out" open-call)" \
    "a ship with an open decision stays protected even with no live session"

  pass "sweep: finished/paused dead-session ships are clearable while PR review, validation, and open decisions stay protected"
}

test_sweep_grace_and_live_worker_reasons() {
  local home out
  home=$(make_home pred-grace)
  add_inflight "$home" fresh %80 "done [at=$OLD]: finished"
  touch "$home/state/fresh.status"
  add_inflight "$home" answered %81 "needs-decision [at=$OLD]: which"
  mkdir -p "$home/state/answered.inbox/handled"
  : > "$home/state/answered.inbox/handled/1.msg"
  add_inflight "$home" busy %82 "working [at=$OLD]: long build"
  out=$(run_sweep "$home" FM_FAKE_LIVE_PANES="%81 %82" \
    "FM_FAKE_CREW_STATE_busy=state: working · source: pane · busy") || fail "sweep failed: $out"
  assert_equals "progressing grace" "$(row_of "$out" fresh)" "a just-written status event starts the grace window"
  assert_equals "progressing grace" "$(row_of "$out" answered)" "a just-sent firstmate answer starts the grace window"
  assert_equals "progressing working" "$(row_of "$out" busy)" "a worker reported working is a typed reason"
  pass "sweep: the grace window and a working worker are typed reasons"
}

test_sweep_finished_and_unanswered_live_workers() {
  local home out
  home=$(make_home pred-live)
  add_inflight "$home" landable %70 "done [at=$OLD]: ready"
  fm_write_meta "$home/state/landable.meta" window=%70 backend=tmux kind=ship yolo=on
  fm_touch_epoch "$OLD" "$home/state/landable.meta"
  add_inflight "$home" approval %71 "done [at=$OLD]: PR ready"
  add_inflight "$home" asking %72 "needs-decision [at=$OLD]: pick one"
  add_inflight "$home" idle %73 "working [at=$OLD]: reading"
  out=$(run_sweep "$home" FM_FAKE_LIVE_PANES="%70 %71 %72 %73" \
    "FM_FAKE_CREW_STATE_landable=state: done · source: status-log · ready" \
    "FM_FAKE_CREW_STATE_approval=state: done · source: status-log · ready" \
    "FM_FAKE_CREW_STATE_asking=state: blocked · source: status-log · asked" \
    "FM_FAKE_CREW_STATE_idle=state: working · source: status-log · reading") || fail "sweep failed: $out"
  assert_equals "orphan ready-to-land" "$(row_of "$out" landable)" "finished work within merge authority is an orphan"
  assert_equals "orphan finished-needs-landing-call" "$(row_of "$out" approval)" "finished work needing the captain's word is an orphan until held"
  assert_equals "orphan terminal-needs-decision" "$(row_of "$out" asking)" "an unanswered decision past grace is an orphan"
  assert_equals "progressing idle-watched" "$(row_of "$out" idle)" "a live idle worker whose working comes only from the status log is not working"
  pass "sweep: finished and unanswered work with a live worker is orphaned"
}

# A worker that exited to its shell without writing a terminal status event
# leaves its pane behind. The pane existing is not the worker being alive: the
# backend's agent-state probe (fm_backend_agent_state) reads a shell in the
# foreground as dead, so the row is an orphan, while the same pane running a
# harness agent stays idle-watched.
test_sweep_worker_exited_to_shell_is_an_orphan() {
  local home out
  home=$(make_home pred-shell)
  add_inflight "$home" exited fm:exited "working [at=$OLD]: reading"
  out=$(run_sweep "$home" FM_FAKE_WINDOWS=exited FM_FAKE_PANE_CMD=zsh \
    "FM_FAKE_CREW_STATE_exited=state: working · source: status-log · reading") || fail "sweep failed: $out"
  assert_equals "orphan worker-dead" "$(row_of "$out" exited)" "a worker that exited to its shell must stay an orphan though its pane exists"
  out=$(run_sweep "$home" FM_FAKE_WINDOWS=exited FM_FAKE_PANE_CMD=claude \
    "FM_FAKE_CREW_STATE_exited=state: working · source: status-log · reading") || fail "sweep failed: $out"
  assert_equals "progressing idle-watched" "$(row_of "$out" exited)" "a live idle agent in the same pane is idle-watched"
  pass "sweep: a worker that exited to its shell is an orphan, not idle-watched"
}

# A failed endpoint read is not a death. When the backend cannot answer at all
# (the tmux server briefly refuses its window inventory), a healthy task past
# its grace window must not become worker-dead and wake the captain's
# firstmate; the same task with the inventory answering and the window absent
# is the real death.
test_sweep_unreadable_endpoint_is_not_a_dead_worker() {
  local home out
  home=$(make_home pred-unreadable)
  add_inflight "$home" flaky fm:flaky "working [at=$OLD]: reading"
  out=$(run_sweep "$home" FM_FAKE_INVENTORY_DOWN=1 \
    "FM_FAKE_CREW_STATE_flaky=state: unknown · source: none · tmux did not answer") || fail "sweep failed: $out"
  assert_equals "progressing endpoint-unreadable" "$(row_of "$out" flaky)" "an endpoint the backend cannot read must be reported unreadable, not worker-dead"
  out=$(run_sweep "$home" \
    "FM_FAKE_CREW_STATE_flaky=state: unknown · source: none · window gone") || fail "sweep failed: $out"
  assert_equals "orphan worker-dead" "$(row_of "$out" flaky)" "an answered inventory that omits the window is a dead worker"
  add_inflight "$home" nowhere fm:nowhere "working [at=$OLD]: reading"
  fm_write_meta "$home/state/nowhere.meta" backend=tmux kind=ship mode=no-mistakes yolo=off
  age_anchors "$home" nowhere
  out=$(run_sweep "$home" FM_FAKE_INVENTORY_DOWN=1) || fail "sweep failed: $out"
  assert_equals "orphan worker-dead" "$(row_of "$out" nowhere)" "a task record that names no endpoint is a dead worker, not an unreadable one"
  pass "sweep: an unreadable endpoint is not reported as a dead worker"
}

# The listing quotes a value that holds a comma ("demo,tools"); the repo must
# come back whole, not cut at the comma, or capacity is looked up for the wrong
# project. The project "demo,tools" declares capacity 1 and one task record
# holds that place, so its dispatchable Queued row waits on capacity; when only
# the unrelated project "demo" is full, the same row is an orphan.
make_capacity_project() {  # <home> <name>
  local dir="$1/projects/$2"
  mkdir -p "$dir"
  git -C "$dir" init -q
  printf '%s\n' "$dir"
}

test_sweep_quoted_comma_values_are_read_whole() {
  local home out comma_dir demo_dir
  home=$(make_home pred-comma)
  comma_dir=$(make_capacity_project "$home" 'demo,tools')
  demo_dir=$(make_capacity_project "$home" demo)
  axi "$home" add comma-unit 'A title, with "quotes", and commas' --repo 'demo,tools'
  out=$(FM_HOME="$home" FM_DATA_OVERRIDE="$home/data" "$ROOT/bin/fm-tasks-axi.sh" ready)
  assert_contains "$out" '"demo,tools"' "the fixture must hold a quoted comma repo"
  printf '%s\n' 'demo,tools 1' 'demo 1' > "$home/config/project-capacity"
  fm_write_meta "$home/state/holder.meta" window=%30 backend=tmux kind=ship "project=$comma_dir"
  out=$(run_sweep "$home") || fail "sweep failed: $out"
  assert_equals "progressing project-capacity-full" "$(row_of "$out" comma-unit)" "a full \"demo,tools\" project must hold its queued row"
  fm_write_meta "$home/state/holder.meta" window=%30 backend=tmux kind=ship "project=$demo_dir"
  out=$(run_sweep "$home") || fail "sweep failed: $out"
  assert_equals "orphan queued-ready" "$(row_of "$out" comma-unit)" "a full \"demo\" project must not hold a \"demo,tools\" row"
  pass "sweep: quoted values holding commas are read whole"
}

# A large backlog must fit the watcher's default 20-second bound. A project's
# capacity read walks every task record and probes its endpoint, so it must not
# be repeated for each Queued row: the probe count, unlike the elapsed time,
# shows that on a machine of any speed. The expected lines are written out from
# the fixture, for a full, a free, and an undeclared project.
test_sweep_large_backlog_is_bounded() {
  local home out rc i project reason dir calls rows=150
  home=$(make_home pred-large)
  for project in full free; do
    dir=$(make_capacity_project "$home" "$project")
    for i in 1 2 3 4 5 6 7 8 9 10; do
      fm_write_meta "$home/state/$project-$i.meta" "window=fm:$project-$i" backend=tmux kind=ship "project=$dir"
    done
  done
  printf '%s\n' 'full 10' 'free 11' > "$home/config/project-capacity"
  add_inflight "$home" flying %60 "working [at=$OLD]: reading"
  axi "$home" add seed-row "Seed row" --kind ship --repo undeclared
  : > "$home/rows"
  : > "$home/expected"
  i=0
  while [ "$i" -lt "$rows" ]; do
    case $((i % 3)) in
      0) project=full; reason='progressing project-capacity-full' ;;
      1) project=free; reason='orphan queued-ready' ;;
      *) project=undeclared; reason='orphan queued-ready' ;;
    esac
    printf -- '- [ ] unit-%s - Queued unit %s (repo: %s) (kind: ship)\n' "$i" "$i" "$project" >> "$home/rows"
    printf '%s\tunit-%s\t%s\n' "${reason%% *}" "$i" "${reason#* }" >> "$home/expected"
    i=$((i + 1))
  done
  awk -v rows="$home/rows" '
    { print }
    /seed-row/ { while ((getline line < rows) > 0) print line }
  ' "$home/data/backlog.md" > "$home/backlog.new"
  mv "$home/backlog.new" "$home/data/backlog.md"
  mv "$home/fakebin/tmux" "$home/fakebin/tmux-answer"
  cat > "$home/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${0%/*}/tmux-calls"
exec "${0%/*}/tmux-answer" "$@"
SH
  chmod +x "$home/fakebin/tmux"
  # shellcheck source=/dev/null
  out=$(. "$ROOT/bin/fm-timeout-lib.sh"
    fm_run_timed 20 env PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
      FM_CREW_STATE_BIN="$home/fakebin/fm-crew-state.sh" FM_FAKE_LIVE_PANES=%60 FM_FAKE_PANE_CMD=claude \
      FM_FAKE_WINDOWS="$(printf 'full-%s free-%s ' 1 1 2 2 3 3 4 4 5 5 6 6 7 7 8 8 9 9 10 10)" \
      "$SWEEP" --all)
  rc=$?
  expect_code 0 "$rc" "a $rows-row backlog must sweep within the default 20-second bound"
  assert_equals "progressing idle-watched" "$(row_of "$out" flying)" "the In-flight row keeps its reason"
  assert_equals "$(cat "$home/expected")" "$(printf '%s\n' "$out" | grep -F "$(printf '\tunit-')")" \
    "every Queued row must carry its own project's verdict"
  calls=$(wc -l < "$home/fakebin/tmux-calls")
  [ "$calls" -ge 20 ] || fail "the capacity read must probe the 20 holders (saw $calls endpoint calls)"
  [ "$calls" -lt "$rows" ] || fail "endpoint probes must not scale with Queued rows (saw $calls for $rows rows)"
  pass "sweep: a large backlog is bounded and keeps every row's reason"
}

# An unanswered keyed question survives a later unrelated resolved or working
# event: the status-log fold still holds it open, so the row is an orphan. A
# worker that bin/fm-crew-state.sh reports stopped (parked at a gate, blocked,
# or failed) behind a non-terminal last event is an orphan too.
test_sweep_unanswered_or_stopped_work_is_an_orphan() {
  local home out id
  home=$(make_home pred-masked)
  add_inflight "$home" masked %40 "needs-decision [at=$OLD] [key=route]: which route"
  printf '%s\n' "resolved [at=$OLD] [key=other]: unrelated question settled" \
    "working [at=$OLD]: carrying on" >> "$home/state/masked.status"
  add_inflight "$home" walled %41 "blocked [at=$OLD] [key=creds]: need the token"
  printf '%s\n' "working [at=$OLD]: reading the docs meanwhile" >> "$home/state/walled.status"
  add_inflight "$home" gated %42 "working [at=$OLD]: validating"
  add_inflight "$home" crashed %43 "working [at=$OLD]: validating"
  add_inflight "$home" answered %44 "needs-decision [at=$OLD] [key=route]: which route"
  printf '%s\n' "resolved [at=$OLD] [key=route]: go left" "working [at=$OLD]: going left" >> "$home/state/answered.status"
  for id in masked walled gated crashed answered; do age_anchors "$home" "$id"; done
  out=$(run_sweep "$home" FM_FAKE_LIVE_PANES="%40 %41 %42 %43 %44" \
    "FM_FAKE_CREW_STATE_gated=state: parked · source: run-step · parked at review" \
    "FM_FAKE_CREW_STATE_crashed=state: failed · source: run-step · run failed") || fail "sweep failed: $out"
  assert_equals "orphan terminal-needs-decision" "$(row_of "$out" masked)" "an open question behind an unrelated resolved and working event is unanswered"
  assert_equals "orphan terminal-blocked" "$(row_of "$out" walled)" "an open blocker behind a later working event is unanswered"
  assert_equals "orphan stopped-parked" "$(row_of "$out" gated)" "a worker parked at a gate is stopped"
  assert_equals "orphan stopped-failed" "$(row_of "$out" crashed)" "a worker whose run failed is stopped"
  assert_equals "progressing idle-watched" "$(row_of "$out" answered)" "a question resolved by its own key no longer holds the row"
  pass "sweep: unanswered keyed questions and stopped workers are orphans"
}

test_sweep_queued_and_out_of_scope_rows() {
  local home out
  home=$(make_home pred-queued)
  axi "$home" add next-unit "Next unit" --repo demo
  axi "$home" add later-unit "Later" --repo demo
  axi "$home" hold later-unit --kind future --reason "after the release"
  axi "$home" add mate-row "A secondmate" --kind secondmate --repo demo
  axi "$home" start mate-row
  axi "$home" add missing "No record" --kind ship --repo demo
  axi "$home" start missing
  out=$(run_sweep "$home") || fail "sweep failed: $out"
  assert_equals "orphan queued-ready" "$(row_of "$out" next-unit)" "a dispatchable Queued row with free capacity is an orphan"
  assert_equals "" "$(row_of "$out" later-unit)" "a held Queued row is not dispatchable and is not reported"
  assert_equals "" "$(row_of "$out" mate-row)" "secondmate rows are out of scope"
  assert_equals "orphan no-task-record" "$(row_of "$out" missing)" "an In-flight row with no task record is an orphan"
  out=$(run_sweep "$TMP_ROOT/no-such-home") || fail "sweep must succeed silently for a home with no data"
  assert_equals "" "$out" "a home with no data directory has no rows"
  pass "sweep: Queued orphans, held and secondmate rows, and a missing task record"
}

# A Plan that lists <home> as Main, and a stand-in work-axi: ids starting with
# "idea" are refused until <home>/approved-<id> exists, everything else may
# start. FM_FAKE_PLAN_DOWN=1 fails every call. Each call is logged.
seed_plan() {  # <home>
  mkdir -p "$1/qd"
  printf '{"fleetHomes": ["Main=%s"]}\n' "$1" > "$1/qd/config.json"
  : > "$1/work.sqlite"
  cat > "$1/fakebin/work-axi" <<'SH'
#!/usr/bin/env bash
home=$(cd "$(dirname "$0")/.." && pwd)
printf '%s %s\n' "$1" "$2" >> "$home/plan-calls"
[ "${FM_FAKE_PLAN_DOWN:-}" != 1 ] || { echo "error: database is locked"; exit 1; }
case "$1" in
  may-start)
    case "$2" in
      unknown-*) printf '{"known":false,"may_start":false,"reason":""}\n'; exit 0 ;;
      foreign-later) printf '{"known":true,"may_start":false,"reason":"it is Later, below the line in the Plan, so it starts nothing"}\n'; exit 0 ;;
    esac
    may=true
    case "$2" in idea*) [ -e "$home/approved-$2" ] || may=false ;; esac
    printf '{"known":true,"may_start":%s,"reason":"fake"}\n' "$may"
    ;;
  show)
    case "$2" in
      idea*) [ -e "$home/approved-$2" ] || exit 1 ;;
      foreign-held) printf '{"item":{"key":"foreign-held"},"home":{"name":"Other"},"holds":[{"kind":"parked","reason":"paused in other estate","released_at":null}],"holdsAbove":[]}\n'; exit 0 ;;
      foreign-ok) printf '{"item":{"key":"foreign-ok"},"home":{"name":"Other"},"holds":[],"holdsAbove":[]}\n'; exit 0 ;;
    esac
    printf '{"home":{"name":"Main"}}\n'
    ;;
  list)
    [ "${FM_FAKE_PLAN_LIST_DOWN:-}" != 1 ] || { echo "error: database is locked"; exit 1; }
    if [ -e "$home/plan-list.json" ]; then cat "$home/plan-list.json"; else printf '{"count":0,"items":[]}\n'; fi
    ;;
  throttled)
    [ -e "$home/plan-throttled.json" ] || { echo "error: unknown command"; exit 2; }
    cat "$home/plan-throttled.json"
    ;;
  wave) printf '{"ideas":[{"key":"idea-unit","home":"Main"}]}\n' ;;
esac
SH
  chmod +x "$1/fakebin/work-axi"
}

run_plan_sweep() {  # <home> [env...]
  local home=$1
  shift
  run_sweep "$home" QUARTERDECK_HOME="$home/qd" WORK_DB_PATH="$home/work.sqlite" "$@"
}

test_sweep_queued_idea_waits_for_approval() {
  local home out
  home=$(make_home pred-approval)
  seed_plan "$home"
  axi "$home" add unknown-item "Item the Plan does not hold" --kind ship --repo demo
  axi "$home" add idea-unit "Waiting idea" --kind ship --repo demo
  axi "$home" add next-unit "Approved work" --kind ship --repo demo
  axi "$home" add foreign-later "Other estate job below the line" --kind ship --repo demo
  axi "$home" add foreign-held "Other estate held job" --kind ship --repo demo
  axi "$home" add foreign-ok "Other estate allowed job" --kind ship --repo demo

  out=$(run_plan_sweep "$home")
  assert_equals "orphan queued-ready" "$(row_of "$out" unknown-item)" "an item the Plan does not hold is judged as before"
  assert_equals "progressing waiting-approval" "$(row_of "$out" idea-unit)" "an unapproved idea waits for approval"
  assert_equals "orphan queued-ready" "$(row_of "$out" next-unit)" "approved work nobody started is stalled"
  assert_equals "progressing waiting-approval" "$(row_of "$out" foreign-later)" "another estate's item refused by the Plan waits instead of waking as an orphan"
  assert_equals "progressing waiting-approval" "$(row_of "$out" foreign-held)" "another estate's held item waits instead of waking as an orphan"
  assert_equals "orphan queued-ready" "$(row_of "$out" foreign-ok)" "another estate's allowed, unheld item is judged dispatchable"
  assert_absent "$home/state/plan-start-checks.jsonl" "the sweep must not record start checks"

  out=$(run_plan_sweep "$home" FM_FAKE_PLAN_LIST_DOWN=1)
  assert_equals "progressing waiting-approval" "$(row_of "$out" idea-unit)" "a failing list alone does not skip the approval check"

  : > "$home/approved-idea-unit"
  out=$(run_plan_sweep "$home")
  assert_equals "orphan queued-ready" "$(row_of "$out" idea-unit)" "an approved idea is judged like any queued task"
  pass "sweep: queued ideas and another estate's refused or held items wait until the Plan allows them"
}

write_hold() {  # <home> <mode> <stopped-json>
  printf '{"schema":"fm-estate-hold.v1","mode":"%s","actor":"captain","set_at":"2026-12-22T18:00:00Z","set_at_epoch":1797962400,"reason":null,"stopped_workers":%s,"stopped_validations":[]}\n' \
    "$2" "$3" > "$1/state/estate-hold.json"
}

# A teardown stand-in that only logs which task --clear asked it to retire.
fake_teardown() {  # <home>
  cat > "$1/fakebin/fm-teardown.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$1" >> "$FM_HOME/teardowns"
SH
  chmod +x "$1/fakebin/fm-teardown.sh"
  : > "$1/teardowns"
}

clear_with_fake_teardown() {  # <home>
  run_clear_sweep "$1" FM_PROGRESS_TEARDOWN_BIN="$1/fakebin/fm-teardown.sh"
}

test_sweep_estate_hold_is_a_reason() {
  local home out
  home=$(make_home pred-estate-hold)
  fake_teardown "$home"
  add_inflight "$home" ended %61 "paused [at=$OLD]: waiting for another change"
  add_inflight "$home" crashed %62 "working [at=$OLD]: building"
  add_inflight "$home" finished %63 "done [at=$OLD]: fix on the local branch"
  fm_write_meta "$home/state/rowless.meta" window=%64 backend=tmux kind=scout
  age_anchors "$home" rowless
  axi "$home" add next-unit "Next unit" --repo demo

  write_hold "$home" stop '[]'
  out=$(clear_with_fake_teardown "$home") || fail "sweep failed: $out"
  assert_equals "progressing estate-hold" "$(row_of "$out" ended)" "a paused worker under a stop hold is not cleared"
  assert_equals "progressing estate-hold" "$(row_of "$out" crashed)" "a worker already down under a stop hold is not stalled"
  assert_equals "progressing estate-hold" "$(row_of "$out" rowless)" "a record with no backlog row is held too"
  assert_equals "orphan worker-dead-after-done" "$(row_of "$out" finished)" "finished work is still reported"
  assert_equals "" "$(cat "$home/teardowns")" "a stop hold keeps every held record"
  assert_equals "progressing estate-hold" "$(row_of "$out" next-unit)" "queued work waits while the home is on hold"

  write_hold "$home" finish '[]'
  out=$(run_sweep "$home")
  assert_equals "orphan worker-dead" "$(row_of "$out" crashed)" "a finish hold reports a dead worker as before"
  assert_equals "orphan paused-no-session" "$(row_of "$out" ended)" "a finish hold clears paused work as before"
  assert_equals "progressing estate-hold" "$(row_of "$out" next-unit)" "a finish hold also starts no queued work"

  printf 'not json\n' > "$home/state/estate-hold.json"
  out=$(run_sweep "$home")
  assert_equals "orphan worker-dead" "$(row_of "$out" crashed)" "an unreadable hold record holds no worker"
  assert_equals "orphan queued-ready" "$(row_of "$out" next-unit)" "an unreadable hold record is reported, not masked"
  pass "sweep: a stop hold covers unfinished local work and queued work"
}

test_clear_keeps_the_worker_a_stop_hold_ended() {
  local home out
  home=$(make_home pred-hold-parked)
  fake_teardown "$home"
  add_inflight "$home" by-hold %65 "paused [at=$OLD]: waiting for another change"
  add_inflight "$home" by-hand %66 "paused [at=$OLD]: waiting for another change"
  printf 'parked_at=1 outcome=stopped hold=estate\n' > "$home/state/by-hold.control-parked"
  printf 'parked_at=1 outcome=stopped\n' > "$home/state/by-hand.control-parked"
  add_inflight "$home" unproven %67 "paused [at=$OLD]: waiting for another change"
  printf 'parked_at=1 outcome=unconfirmed hold=estate\n' > "$home/state/unproven.control-parked"

  out=$(clear_with_fake_teardown "$home") || fail "sweep failed: $out"
  assert_equals "by-hand" "$(cat "$home/teardowns")" "after resume only the hand-exited worker is cleared, not a confirmed or unconfirmed hold stop"

  : > "$home/teardowns"
  write_hold "$home" finish '[]'
  out=$(clear_with_fake_teardown "$home") || fail "sweep failed: $out"
  assert_equals "by-hand" "$(cat "$home/teardowns")" "a finish hold keeps the worker the stop hold ended"
  pass "clear: a worker the stop hold ended keeps its record; a hand-exited one is cleared"
}

test_sweep_without_a_readable_plan_is_unchanged() {
  local home out
  home=$(make_home pred-noplan)
  seed_plan "$home"
  axi "$home" add idea-one "Waiting idea" --kind ship --repo demo
  axi "$home" add idea-two "Another idea" --kind ship --repo demo

  # No Quarterdeck config lists this home.
  out=$(run_plan_sweep "$home" QUARTERDECK_HOME="$home/absent")
  assert_equals "orphan queued-ready" "$(row_of "$out" idea-one)" "without Quarterdeck the row is stalled as before"
  assert_absent "$home/plan-calls" "a home outside the Plan asks nothing"

  out=$(run_plan_sweep "$home" FM_FAKE_PLAN_DOWN=1)
  assert_equals "orphan queued-ready" "$(row_of "$out" idea-one)" "an unreadable Plan leaves the row stalled as before"
  assert_equals "orphan queued-ready" "$(row_of "$out" idea-two)" "every row is judged as before"
  assert_equals 1 "$(grep -c '^may-start ' "$home/plan-calls")" "a failing Plan is asked to start only once per sweep"
  assert_absent "$home/state/plan-start-checks.jsonl" "the sweep must not record skipped checks"
  pass "sweep: without a readable Plan queued rows are judged as before"
}

test_sweep_asks_the_plan_once_for_many_rows() {
  local home out i
  home=$(make_home pred-many)
  seed_plan "$home"
  for i in $(seq 1 30); do axi "$home" add "wait-$i" "Waiting $i" --kind ship --repo demo; done
  axi "$home" add stuck-one "Stuck" --kind ship --repo demo
  jq -cn '{items: ([range(1; 31) | {key: "wait-\(.)", ready: 0, waiting_on: null, plan_group: "later"}]
    + [{key: "stuck-one", ready: 1, waiting_on: null, plan_group: "next"}])}' > "$home/plan-list.json"
  out=$(run_plan_sweep "$home") || fail "sweep failed: $out"
  assert_equals "orphan queued-ready" "$(row_of "$out" stuck-one)" "the stuck row is reported"
  assert_equals "progressing waiting-approval" "$(row_of "$out" wait-17)" "a row below the Later line waits"
  assert_equals 0 "$(grep -cE '^(may-start|show) ' "$home/plan-calls")" "no row is asked about one by one"
  [ "$(grep -c '^list ' "$home/plan-calls")" -le 2 ] || fail "the Plan is listed more than once by the sweep and once by ready"
  pass "sweep: one Plan list answers 30 waiting rows and still reports the stuck one"
}

test_sweep_leaves_work_that_waits_only_for_the_pace() {
  local home out id
  home=$(make_home pred-pace)
  seed_plan "$home"
  for id in paced-one paced-two begun-one stuck-one; do axi "$home" add "$id" "Job $id" --kind ship --repo demo; done
  jq -cn '{items: [("paced-one", "paced-two", "begun-one", "stuck-one") | {key: ., ready: 1, waiting_on: null, plan_group: "next"}]}' > "$home/plan-list.json"
  out=$(run_plan_sweep "$home") || fail "sweep failed: $out"
  assert_equals "orphan queued-ready" "$(row_of "$out" paced-one)" "a Plan without the Throttled list is judged as before"

  : > "$home/plan-calls"
  jq -cn '{items: [{key: "paced-one", limit: "pace_hold", waitsFor: []}, {key: "paced-two", limit: "pace_hold", waitsFor: []},
    {key: "begun-one", limit: "pace_hold", waitsFor: ["session"]}]}' > "$home/plan-throttled.json"
  out=$(run_plan_sweep "$home") || fail "sweep failed: $out"
  assert_equals "progressing usage-limit" "$(row_of "$out" paced-one)" "work that waits only for the pace is not reported"
  assert_equals "progressing usage-limit" "$(row_of "$out" paced-two)" "every such row is covered"
  assert_equals "orphan queued-ready" "$(row_of "$out" begun-one)" "work that waits for more than the pace is still reported"
  assert_equals "orphan queued-ready" "$(row_of "$out" stuck-one)" "work nothing holds back is still reported"
  assert_equals 1 "$(grep -c '^throttled ' "$home/plan-calls")" "the pace is read once per sweep"
  pass "sweep: planned work that waits only for the pace is not reported"
}

# tasks-axi `ready` also prints delivery-ready public-followup obligations as a
# second table, ready_public_followups, which tasks-axi documents as never
# dispatchable. This wraps the real tasks-axi to add one such row in that
# documented shape, so only the sweep's reading of it is under test.
test_sweep_ignores_ready_public_followups() {
  local home out
  home=$(make_home pred-followups)
  mkdir -p "$home/bin"
  cp -R "$ROOT/bin/." "$home/bin/"
  mv "$home/bin/fm-tasks-axi.sh" "$home/bin/fm-tasks-axi-real.sh"
  cat > "$home/bin/fm-tasks-axi.sh" <<'SH'
#!/usr/bin/env bash
"${0%/*}/fm-tasks-axi-real.sh" "$@" || exit
if [ "${1:-}" = ready ]; then
  printf 'ready_public_followups[1]{id,state,kind,repo,title,delivery_state}:\n'
  printf '  pf-owed,queued,public-followup,demo,Reply owed on the thread,ready\n'
fi
SH
  chmod +x "$home/bin/fm-tasks-axi.sh"
  axi "$home" add next-unit "Next unit" --repo demo
  out=$(env PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_CREW_STATE_BIN="$home/fakebin/fm-crew-state.sh" "$home/bin/fm-progress-sweep.sh" --all) \
    || fail "sweep failed: $out"
  assert_equals "orphan queued-ready" "$(row_of "$out" next-unit)" "the dispatchable ready row is still an orphan"
  assert_equals "" "$(row_of "$out" pf-owed)" "a never-dispatchable public-followup obligation is not a Queued row"
  pass "sweep: ready public-followup obligations are not read as dispatchable rows"
}

# tasks-axi's TOON output quotes a value that reads as a number, boolean, or
# null, so the ids 2048 and true arrive as "2048" and "true". The row's real id
# names its task record and its wake key.
test_sweep_unquotes_numeric_and_boolean_ids() {
  local home out
  home=$(make_home pred-quoted)
  add_inflight "$home" 2048 %60 "working [at=$OLD]: long build"
  axi "$home" add true "A boolean-looking id" --repo demo
  out=$(run_sweep "$home" FM_FAKE_LIVE_PANES="%60" \
    "FM_FAKE_CREW_STATE_2048=state: working · source: pane · busy") || fail "sweep failed: $out"
  assert_equals "progressing working" "$(row_of "$out" 2048)" "a numeric id must find its own task record and working worker"
  assert_equals "orphan queued-ready" "$(row_of "$out" true)" "a boolean-looking Queued id must be reported by its real id"
  assert_not_contains "$out" '"' "no emitted id may keep its TOON quotes"
  pass "sweep: TOON-quoted numeric and boolean ids are read as their real ids"
}

seed_full_lanes() {  # <home> <lane-capacity-content>
  local i
  printf '%s\n' "$2" > "$1/config/lane-capacity"
  for i in 1 2 3; do
    add_inflight "$1" "lane$i" "%5$i" "working [at=$OLD]: running"
  done
  axi "$1" add next-unit "Next unit" --repo demo
}

full_lane_env() {
  printf '%s\n' "FM_FAKE_LIVE_PANES=%51 %52 %53" \
    "FM_FAKE_CREW_STATE_lane1=state: working · source: pane · busy" \
    "FM_FAKE_CREW_STATE_lane2=state: working · source: pane · busy" \
    "FM_FAKE_CREW_STATE_lane3=state: working · source: pane · busy"
}

test_sweep_full_lane_capacity_is_a_reason() {
  local home out line envs=()
  home=$(make_home pred-lanes-full)
  seed_full_lanes "$home" 3
  while IFS= read -r line; do envs+=("$line"); done < <(full_lane_env)
  out=$(run_sweep "$home" "${envs[@]}") || fail "sweep failed: $out"
  assert_equals "progressing lane-capacity-full" "$(row_of "$out" next-unit)" "a ready row with every configured lane running is held by lane capacity"
  assert_not_contains "$out" "orphan" "no row in a home at its lane cap may be an orphan"
  (
    export PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
      FM_CREW_STATE_BIN="$home/fakebin/fm-crew-state.sh"
    export "${envs[@]}"
    # shellcheck source=/dev/null
    . "$WATCH"
    progress_orphans_enqueue
    [ "$?" -eq 1 ] || { printf 'heartbeat found an orphan: %s\n' "$PROGRESS_ORPHAN_REASON"; exit 1; }
  ) || fail "the heartbeat must stay silent for a home at its lane cap"
  if [ -f "$home/state/.wake-queue" ]; then
    assert_no_grep "progress-orphan" "$home/state/.wake-queue" "no progress-orphan wake may be queued at the lane cap"
  fi
  pass "sweep: a ready row held by a full lane cap is progressing and wakes nobody"
}

test_sweep_undeterminable_lane_capacity_still_orphans() {
  local home out line envs=()
  home=$(make_home pred-lanes-bad)
  seed_full_lanes "$home" "three lanes"
  while IFS= read -r line; do envs+=("$line"); done < <(full_lane_env)
  out=$(run_sweep "$home" "${envs[@]}") || fail "sweep failed: $out"
  assert_equals "orphan queued-ready" "$(row_of "$out" next-unit)" "an unreadable lane cap must never make an idle ready row look held"
  pass "sweep: an undeterminable lane capacity still reports the ready row as an orphan"
}

# --- watcher heartbeat --------------------------------------------------------

# The 31 October events had already been surfaced and handled: every status
# line was seen by the per-poll scan and classified by the heartbeat backstop.
# Record that through the watcher's own bookkeeping so only the sweep can wake.
settle_status_history() {  # <home>
  local home=$1 f
  for f in "$home/state"/*.status; do
    [ -e "$f" ] && prime_status_seen "$home/state" "$f"
  done
  (
    export FM_HOME="$home" FM_STATE_OVERRIDE="$home/state"
    # shellcheck source=/dev/null
    . "$WATCH"
    heartbeat_scan_finds_actionable || :
    mark_all_captain_relevant_surfaced
  ) >/dev/null 2>&1 || fail "could not record the status history as surfaced"
}

# Stall recovery is off (FM_STALL_SECS=0): the watcher's first cycle also starts
# that pass, and a dead worker it has already recorded is left to it by the
# heartbeat sweep, so its detached run would race the orphan assertions.
# FM_STALL_INLINE=1 forces the losing order, so turning recovery back on here
# fails every run instead of some.
start_heartbeat_watcher() {  # <home> <out>
  local home=$1
  settle_status_history "$home"
  printf '3\n' > "$home/state/.heartbeat-streak"
  touch "$home/state/.last-heartbeat"
  fm_touch_epoch "$(( $(date +%s) - 30 ))" "$home/state/.last-heartbeat"
  fm_test_track_watcher_state "$home/state"
  PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_CREW_STATE_BIN="$home/fakebin/fm-crew-state.sh" FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=1 FM_SECONDMATE_LIVENESS_SECS=99999999 \
    FM_STALL_SECS=0 FM_STALL_INLINE=1 \
    "$WATCH" > "$2" 2>/dev/null &
}

test_heartbeat_wakes_on_oct31_orphan() {
  local home out pid i
  home=$(make_home hb-oct31)
  seed_oct31 "$home"
  out="$home/watch.out"
  start_heartbeat_watcher "$home" "$out"
  pid=$!
  i=0
  while [ "$i" -lt 300 ] && kill -0 "$pid" 2>/dev/null; do sleep 0.1; i=$((i + 1)); done
  kill -0 "$pid" 2>/dev/null && { reap "$pid"; fail "heartbeat absorbed the 31 October orphans instead of waking"; }
  wait "$pid" 2>/dev/null || true
  grep -Eq '^check: progress-orphan (witness|accessory) worker-dead(-after-done)? \(\+1 more\)$' "$out" \
    || fail "the wake reason must name an orphan, why, and how many more: $(cat "$out")"
  awk -F '\t' '$3 == "check" && $4 == "progress-orphan:witness" && $5 == "check: progress-orphan witness worker-dead" { f = 1 } END { exit !f }' \
    "$home/state/.wake-queue" || fail "the dead worker's orphan was not queued as a check wake"
  awk -F '\t' '$3 == "check" && $4 == "progress-orphan:accessory" { f = 1 } END { exit !f }' \
    "$home/state/.wake-queue" || fail "the unlanded finished work was not queued as a check wake"
  assert_equals 0 "$(cat "$home/state/.heartbeat-streak")" "an orphan must reset the heartbeat backoff streak"
  pass "heartbeat: the 31 October orphans wake firstmate and reset the backoff"
}

test_heartbeat_requeue_skips_unacknowledged_orphan() {
  local home reason
  home=$(make_home hb-requeue)
  add_inflight "$home" witness %91 "working [at=$OLD]: handing back"
  printf '%s\t1\tcheck\tprogress-orphan:witness\tcheck: progress-orphan witness worker-dead\n' "$(date +%s)" \
    > "$home/state/.wake-queue"
  printf '1\n' > "$home/state/.wake-queue.seq"
  reason=$(
    export PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
      FM_CREW_STATE_BIN="$home/fakebin/fm-crew-state.sh"
    # shellcheck source=/dev/null
    . "$WATCH"
    progress_orphans_enqueue || exit $?
    printf '%s\n' "$PROGRESS_ORPHAN_REASON"
  ) || fail "the heartbeat sweep must still report a still-orphaned item"
  assert_equals "check: progress-orphan witness worker-dead" "$reason" "the heartbeat must still wake for the still-orphaned item"
  assert_equals 1 "$(awk -F '\t' '$4 == "progress-orphan:witness"' "$home/state/.wake-queue" | wc -l | tr -d ' ')" \
    "an orphan still queued and unacknowledged must not be queued twice"
  pass "heartbeat: a still-orphaned item re-fires without duplicating its queued wake"
}

test_heartbeat_absorbs_paused_held_blocked_rows() {
  local home out pid i
  home=$(make_home hb-quiet)
  seed_quiet "$home"
  out="$home/watch.out"
  FM_FAKE_LIVE_PANES="%93" start_heartbeat_watcher "$home" "$out"
  pid=$!
  i=0
  while [ "$i" -lt 300 ]; do
    kill -0 "$pid" 2>/dev/null || break
    [ "$(cat "$home/state/.heartbeat-streak" 2>/dev/null || echo 0)" -ge 4 ] && break
    sleep 0.1
    i=$((i + 1))
  done
  kill -0 "$pid" 2>/dev/null || fail "watcher woke for rows that each have a typed reason: $(cat "$out")"
  reap "$pid"
  [ "$(cat "$home/state/.heartbeat-streak")" -ge 4 ] || fail "the quiet heartbeat was not absorbed"
  [ ! -s "$out" ] || fail "a quiet heartbeat printed a wake reason: $(cat "$out")"
  if [ -f "$home/state/.wake-queue" ]; then
    assert_no_grep "progress-orphan" "$home/state/.wake-queue" "no orphan may be queued for paused, held, or blocked rows"
  fi
  pass "heartbeat: paused, held, and blocked rows stay silent"
}

# A sweep read that hangs must not hold the heartbeat: it is cut off at
# FM_PROGRESS_SWEEP_TIMEOUT_SECS and queued as the sweep-failed check wake.
test_heartbeat_bounds_a_hung_sweep() {
  local home start elapsed reason
  home=$(make_home hb-hung-sweep)
  cp -R "$ROOT/bin" "$home/bin"
  printf '#!/usr/bin/env bash\nsleep 30\n' > "$home/bin/fm-progress-sweep.sh"
  chmod +x "$home/bin/fm-progress-sweep.sh"
  start=$(date +%s)
  reason=$(
    export FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_PROGRESS_SWEEP_TIMEOUT_SECS=2
    # shellcheck source=/dev/null
    . "$home/bin/fm-watch.sh"
    progress_orphans_enqueue || exit $?
    printf '%s\n' "$PROGRESS_ORPHAN_REASON"
  ) || fail "a hung sweep must still wake the heartbeat"
  elapsed=$(( $(date +%s) - start ))
  [ "$elapsed" -lt 15 ] || fail "a hung sweep held the heartbeat for ${elapsed}s past its 2s bound"
  assert_equals "check: progress-sweep failed: timed out after 2s" "$reason" "the wake must say the sweep timed out"
  awk -F '\t' '$3 == "check" && $4 == "progress-sweep-error" { f = 1 } END { exit !f }' \
    "$home/state/.wake-queue" || fail "the timed-out sweep was not queued as a progress-sweep-error check wake"
  pass "heartbeat: a hung sweep is cut off at its bound and queued as a sweep failure"
}

# Without config/progress-sweep the heartbeat never runs the sweep: the same 31
# October orphans raise no wake and queue no progress row, exactly as before.
test_heartbeat_sweep_is_off_without_the_switch() {
  local home out pid i
  home=$(MAKE_HOME_SWITCH=off make_home hb-switch-off)
  seed_oct31 "$home"
  out="$home/watch.out"
  start_heartbeat_watcher "$home" "$out"
  pid=$!
  i=0
  while [ "$i" -lt 300 ]; do
    kill -0 "$pid" 2>/dev/null || break
    [ "$(cat "$home/state/.heartbeat-streak" 2>/dev/null || echo 0)" -ge 4 ] && break
    sleep 0.1
    i=$((i + 1))
  done
  reap "$pid"
  [ "$(cat "$home/state/.heartbeat-streak")" -ge 4 ] || fail "the heartbeat did not run and absorb with the switch off: $(cat "$out")"
  if grep -q 'progress-orphan\|progress-sweep' "$out" 2>/dev/null \
    || awk -F '\t' '$4 ~ /^progress-/ { f = 1 } END { exit !f }' "$home/state/.wake-queue" 2>/dev/null; then
    fail "the heartbeat swept for orphans without the switch: $(cat "$out" "$home/state/.wake-queue" 2>/dev/null)"
  fi
  pass "without config/progress-sweep the heartbeat raises no progress-orphan wake"
}

# --- auto-clear (--clear and heartbeat) ---------------------------------------

REAL_GIT_SWEEP=$(command -v git)

setup_clear_home() {  # <name> -> home
  local home proj origin
  home=$(make_home "$1")
  origin="$home/origin.git"
  proj="$home/projects/demo"
  mkdir -p "$home/projects" "$home/wts"
  git init -q --bare "$origin"
  git clone -q "$origin" "$proj"
  git -C "$proj" checkout -q -b main
  printf 'init\n' > "$proj/README.md"
  git -C "$proj" add README.md
  git -C "$proj" -c user.email=t@t -c user.name=t commit -q -m "initial"
  git -C "$proj" push -q -u origin main
  git -C "$origin" symbolic-ref HEAD refs/heads/main
  cat > "$home/fakebin/treehouse" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = return ]; then
  wt="\${@: -1}"
  "$REAL_GIT_SWEEP" -C "\$wt" checkout --detach -q main
  "$REAL_GIT_SWEEP" -C "\$wt" reset --hard -q main
  printf 'returned %s\n' "\$wt" >> "$home/treehouse.log"
fi
exit 0
SH
  chmod +x "$home/fakebin/treehouse"
  printf '%s\n' "$home"
}

add_clear_task() {  # <home> <id> <kind> <mode> <branch|DETACHED> <status-line> [skip-backlog:0|1]
  local home=$1 id=$2 kind=$3 mode=$4 branch=$5 status_line=$6 skip_bl=${7:-0}
  local proj="$home/projects/demo" wt="$home/wts/$id"
  if [ "$branch" = DETACHED ]; then
    git -C "$proj" worktree add -q --detach "$wt" main
  else
    git -C "$proj" worktree add -q -b "$branch" "$wt" main
  fi
  if [ "$skip_bl" != 1 ]; then
    axi "$home" add "$id" "Task $id" --kind "$kind" --repo demo
    axi "$home" start "$id"
  fi
  fm_write_meta "$home/state/$id.meta" \
    "spawn_gen=sweep-test-$id" \
    "window=firstmate:fm-$id" \
    "endpoint_task_id=$id" \
    "backend=tmux" \
    "worktree=$wt" \
    "project=$proj" \
    "kind=$kind" \
    "mode=$mode" \
    "yolo=off"
  [ "$branch" = DETACHED ] || printf 'branch=%s\n' "$branch" >> "$home/state/$id.meta"
  [ -z "$status_line" ] || printf '%s\n' "$status_line" > "$home/state/$id.status"
  printf 'harness=claude\n' >> "$home/state/$id.meta"
  set_busy "$home" "$id" idle
  age_anchors "$home" "$id"
}

set_busy() {  # <home> <id> <busy|idle>
  printf 'gen1\n' > "$1/state/$2.busy-gen"
  printf 'v1 gen=gen1 seq=3 state=%s source=claude-hook event=Test ts=%s\n' "$3" "$(date +%s)" \
    > "$1/state/$2.busy-state"
}

commit_in_wt() {  # <wt> <file> <content> <msg>
  printf '%s\n' "$3" > "$1/$2"
  git -C "$1" add "$2"
  git -C "$1" -c user.email=t@t -c user.name=t commit -q -m "$4"
}

run_clear_sweep() {  # <home> [env...]
  local home=$1
  shift
  env PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    FM_CREW_STATE_BIN="$home/fakebin/fm-crew-state.sh" "$@" "$SWEEP" --clear --all
}

test_clear_paused_jobs_and_respects_exclusions() {
  local home out show sha1 sha2 sha3
  home=$(setup_clear_home clear-paused)

  # 1. Parked ship with --until and no live session -> auto-cleared, preserving reason and date.
  add_clear_task "$home" parked-dated ship local-only fm/parked-dated "working [at=$OLD]: paused"
  commit_in_wt "$home/wts/parked-dated" f1.txt v1 "dated work"
  sha1=$(git -C "$home/wts/parked-dated" rev-parse HEAD)
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    "$ROOT/bin/fm-captain-hold.sh" pause parked-dated --reason "waiting on vendor release" --until 2099-01-01 >/dev/null

  # 2. Declared paused: ship with no live session -> auto-cleared with its reason.
  add_clear_task "$home" declared-pause ship local-only fm/declared-pause "paused [at=$OLD]: waiting for test env"
  commit_in_wt "$home/wts/declared-pause" f2.txt v2 "declared pause work"
  sha2=$(git -C "$home/wts/declared-pause" rev-parse HEAD)

  # 3. Confirmed idle-exit ship with no live session -> auto-cleared.
  add_clear_task "$home" idle-exited ship local-only fm/idle-exited "working [at=$OLD]: resting"
  commit_in_wt "$home/wts/idle-exited" f3.txt v3 "idle exit work"
  sha3=$(git -C "$home/wts/idle-exited" rev-parse HEAD)
  printf 'wait=paused: quiet after turn\n' > "$home/state/idle-exited.idle-exit"

  # Exclusions that MUST stay untouched:
  # A. Paused on its own validation ([wait=job]).
  add_clear_task "$home" val-wait ship no-mistakes fm/val-wait "paused [wait=job] [at=$OLD]: running validation"
  # B. Open PR about to land (armed pr-poll).
  add_clear_task "$home" open-pr ship no-mistakes fm/open-pr "done [at=$OLD]: PR ready"
  : > "$home/state/open-pr.pr-poll"
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    "$ROOT/bin/fm-captain-hold.sh" pause open-pr --reason "awaiting PR review" >/dev/null
  # C. Open captain question.
  add_clear_task "$home" cap-hold ship local-only fm/cap-hold "needs-decision [at=$OLD]: pick A or B"
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    "$ROOT/bin/fm-captain-hold.sh" hold cap-hold --reason "pick A or B" >/dev/null
  # D. Paused ship with a LIVE session.
  add_clear_task "$home" live-paused ship local-only fm/live-paused "paused [at=$OLD]: live session waiting"

  out=$(run_clear_sweep "$home" FM_FAKE_WINDOWS="fm-live-paused" FM_FAKE_PANE_CMD="claude") || fail "clear sweep failed: $out"

  assert_equals "cleared paused-no-session" "$(row_of "$out" parked-dated)" "dated parked ship with dead session must auto-clear"
  assert_equals "cleared paused-no-session" "$(row_of "$out" declared-pause)" "declared paused ship with dead session must auto-clear"
  assert_equals "cleared paused-no-session" "$(row_of "$out" idle-exited)" "confirmed idle-exit ship with dead session must auto-clear"

  assert_absent "$home/state/parked-dated.meta" "parked-dated meta must be removed"
  assert_absent "$home/state/declared-pause.meta" "declared-pause meta must be removed"
  assert_absent "$home/state/idle-exited.meta" "idle-exited meta must be removed"
  assert_equals "$sha1" "$(git -C "$home/projects/demo" rev-parse refs/heads/fm/parked-dated)" "parked-dated branch lost"
  assert_equals "$sha2" "$(git -C "$home/projects/demo" rev-parse refs/heads/fm/declared-pause)" "declared-pause branch lost"
  assert_equals "$sha3" "$(git -C "$home/projects/demo" rev-parse refs/heads/fm/idle-exited)" "idle-exited branch lost"
  assert_present "$home/data/parked-dated/status.log" "parked-dated status log must be archived"
  assert_present "$home/data/parked-dated/resume.md" "parked-dated resume notes must be written"
  assert_grep "branch: fm/parked-dated" "$home/data/parked-dated/resume.md" "resume.md missing branch"
  assert_grep "hold_until: 2099-01-01" "$home/data/parked-dated/resume.md" "resume.md missing hold_until"

  show=$(FM_HOME="$home" FM_DATA_OVERRIDE="$home/data" "$ROOT/bin/fm-tasks-axi.sh" show parked-dated --full)
  assert_contains "$show" "state: queued" "parked-dated must return to Queued"
  assert_contains "$show" "hold_kind: parked" "parked-dated must stay parked"
  assert_contains "$show" "hold_until: 2099-01-01" "parked-dated must keep its hold_until date"
  assert_contains "$show" "waiting on vendor release" "parked-dated must keep its existing reason"

  show=$(FM_HOME="$home" FM_DATA_OVERRIDE="$home/data" "$ROOT/bin/fm-tasks-axi.sh" show declared-pause --full)
  assert_contains "$show" "state: queued" "declared-pause must return to Queued"
  assert_contains "$show" "held: no" "the pause of a closed worker must end"
  assert_grep "reason: waiting for test env" "$home/data/declared-pause/resume.md" "the resume notes must keep the declared pause reason"

  # Exclusions remain untouched.
  assert_present "$home/state/val-wait.meta" "validation wait must not be cleared"
  assert_present "$home/state/open-pr.meta" "open PR must not be cleared"
  assert_present "$home/state/cap-hold.meta" "open captain hold must not be cleared"
  assert_present "$home/state/live-paused.meta" "live paused session must not be cleared"
  assert_not_contains "$out" "refused" "excluded jobs must not emit refusal wakes"

  pass "clear: puts away dead-session paused jobs with reasons and dates while keeping validation, open PR, captain hold, and live sessions"
}

test_clear_scout_before_report_and_detached_commits() {
  local home out show ship_sha scout_sha
  home=$(setup_clear_home clear-scout-detached)

  # Gap 2: paused scout before report exists, clean copy, no commits of its own.
  add_clear_task "$home" scout-clean scout local-only DETACHED "paused [at=$OLD]: awaiting access"
  mkdir -p "$home/data/scout-clean"
  printf 'original brief\n' > "$home/data/scout-clean/brief.md"
  printf 'working notes\n' > "$home/data/scout-clean/notes.txt"

  # Gap 3a: paused ship with commits on detached HEAD.
  add_clear_task "$home" ship-detached ship local-only DETACHED "paused [at=$OLD]: detached ship pause"
  commit_in_wt "$home/wts/ship-detached" detached-ship.txt s1 "detached ship commit"
  ship_sha=$(git -C "$home/wts/ship-detached" rev-parse HEAD)

  # Gap 3b: paused scout before report exists with commits on detached HEAD.
  add_clear_task "$home" scout-detached scout local-only DETACHED "paused [at=$OLD]: detached scout pause"
  commit_in_wt "$home/wts/scout-detached" detached-scout.txt s2 "detached scout commit"
  scout_sha=$(git -C "$home/wts/scout-detached" rev-parse HEAD)

  out=$(run_clear_sweep "$home") || fail "clear sweep for scout/detached failed: $out"

  assert_equals "cleared paused-no-session" "$(row_of "$out" scout-clean)" "clean paused scout before report must auto-clear"
  assert_equals "cleared paused-no-session" "$(row_of "$out" ship-detached)" "detached ship with commits must auto-clear"
  assert_equals "cleared paused-no-session" "$(row_of "$out" scout-detached)" "detached scout with commits must auto-clear"

  assert_absent "$home/state/scout-clean.meta" "scout-clean meta must be removed"
  assert_present "$home/data/scout-clean/brief.md" "scout-clean brief.md must stay"
  assert_present "$home/data/scout-clean/notes.txt" "scout-clean notes.txt must stay"
  assert_present "$home/data/scout-clean/status.log" "scout-clean status log must be archived"
  assert_present "$home/data/scout-clean/resume.md" "scout-clean resume notes must be written"
  show=$(FM_HOME="$home" FM_DATA_OVERRIDE="$home/data" "$ROOT/bin/fm-tasks-axi.sh" show scout-clean --full)
  assert_contains "$show" "state: queued" "scout-clean must return to Queued"
  assert_contains "$show" "held: no" "the pause of a closed scout must end"
  assert_grep "reason: awaiting access" "$home/data/scout-clean/resume.md" "the resume notes must keep the pause reason"

  assert_equals "$ship_sha" "$(git -C "$home/projects/demo" rev-parse refs/heads/fm/ship-detached)" \
    "detached ship commits must be saved onto fm/ship-detached"
  assert_equals "true" "$(git -C "$home/projects/demo" config --bool --get branch.fm/ship-detached.firstmate-keep)" \
    "saved ship branch must be marked firstmate-keep"
  assert_equals "$scout_sha" "$(git -C "$home/projects/demo" rev-parse refs/heads/fm/scout-detached)" \
    "detached scout commits must be saved onto fm/scout-detached"
  assert_equals "true" "$(git -C "$home/projects/demo" config --bool --get branch.fm/scout-detached.firstmate-keep)" \
    "saved scout branch must be marked firstmate-keep"

  pass "clear: retires clean paused scouts before report and saves detached-HEAD commits on named kept branches"
}

test_clear_ends_only_the_closed_workers_own_pause() {
  local home out show id
  home=$(setup_clear_home clear-own-pause)
  add_clear_task "$home" own-dated ship local-only fm/own-dated "paused [at=$OLD] until 2099-01-01T10:00Z: vendor window"
  add_clear_task "$home" own-past ship local-only fm/own-past "paused [at=$OLD] until 2001-01-01T10:00Z: old window"

  # Rows whose worker closed earlier: <id> <hold reason> <worker's last line>.
  left() {
    axi "$home" add "$1" "Task $1" --kind ship --repo demo
    axi "$home" hold "$1" --kind parked --reason "$2" ${4:+--until "$4"}
    mkdir -p "$home/data/$1"
    printf 'working [at=1]: start\n%s\n' "$3" > "$home/data/$1/status.log"
  }
  left old-own "waiting for a slot" "paused [at=$OLD]: waiting for a slot"
  left old-ref "waiting for a slot ref=/x/state/old-ref.status" "paused [at=$OLD]: waiting for a slot ref=/x/state/old-ref.status"
  left lead-set "the captain wants this later" "paused [at=$OLD]: waiting for a slot"
  left lead-ref "kept for later ref=/x/state/lead-ref.status" "paused [at=$OLD]: waiting for a slot"
  left finished "branch ready" "done [at=$OLD]: branch ready"
  left dated "waiting for a slot" "paused [at=$OLD]: waiting for a slot" 2099-02-03
  # A reused id: only the newest archived log counts.
  left reused "first wait" "paused [at=$OLD]: first wait"
  printf 'paused [at=%s]: second wait\n' "$OLD" > "$home/data/reused/status.2.log"

  out=$(run_clear_sweep "$home") || fail "clear sweep failed: $out"
  row() { FM_HOME="$home" FM_DATA_OVERRIDE="$home/data" "$ROOT/bin/fm-tasks-axi.sh" show "$1" --full; }
  for id in old-own old-ref own-past; do
    assert_contains "$(row "$id")" "held: no" "$id: the closed worker's own pause must end"
  done
  for id in lead-set lead-ref finished dated reused own-dated; do
    assert_contains "$(row "$id")" "hold_kind: parked" "$id: this hold must stay"
  done
  assert_contains "$(row dated)" "hold_until: 2099-02-03" "a dated wait must keep its date"
  assert_contains "$(row own-dated)" "hold_until: 2099-01-02" "a worker's dated wait must keep a date"
  assert_contains "$(row lead-ref)" "kept for later" "the reason of a kept hold was lost"
  assert_not_contains "$(row lead-ref)" "ref=" "a kept hold still shows a file path"

  # Again: nothing changes.
  cp "$home/data/backlog.md" "$home/before"
  out=$(run_clear_sweep "$home") || fail "second clear sweep failed"
  for id in old-own old-ref own-past; do
    assert_equals "orphan queued-ready" "$(row_of "$out" "$id")" "$id: the freed job must be offered as startable"
  done
  cmp -s "$home/before" "$home/data/backlog.md" || fail "a second sweep changed the backlog"
  pass "clear: a closed worker's own pause ends; a lead's hold, a kept branch's reason, and a dated wait stay"
}

test_clear_tells_the_plan_about_jobs_parked_before() {
  local home
  home=$(setup_clear_home clear-plan-parked)
  seed_plan "$home"
  cat > "$home/fakebin/work-axi" <<'SH'
#!/usr/bin/env bash
home=$(cd "$(dirname "$0")/.." && pwd)
case "$1" in
  home) printf '{"homes":[]}\n' ;;
  may-start) printf '{"known":true,"may_start":true,"reason":""}\n' ;;
  list) jq -n --arg s "$(cat "$home/stage")" '{items:[{key:"old-park",stage:$s}]}' ;;
  show) jq -n --arg s "$(cat "$home/stage")" '{item:{key:"old-park",level:"task",stage:$s,stage_since:"2026-01-01T00:00:00Z",closed_as:null},home:{name:"Main"},criteria:[],pullRequests:[],holds:[],holdsAbove:[]}' ;;
  stage) [ ! -e "$home/stage-fails" ] || exit 1; printf '%s\n' "$3" > "$home/stage" ;;
esac
SH
  printf 'building\n' > "$home/stage"
  axi "$home" add old-park "Parked before" --kind scout --repo demo
  axi "$home" hold old-park --kind parked --reason "kept for later"
  mkdir -p "$home/data/old-park"
  printf -- '- parked_at: 2026-06-01T00:00:00Z\n- reason: kept for later\n- last_status: paused: x\n' > "$home/data/old-park/resume.md"
  sweep_plan() { run_clear_sweep "$home" QUARTERDECK_HOME="$home/qd" WORK_DB_PATH="$home/work.sqlite" >/dev/null || fail "clear sweep failed"; }
  : > "$home/stage-fails"
  sweep_plan
  assert_equals building "$(cat "$home/stage")" "the stand-in Plan did not refuse"
  rm "$home/stage-fails"
  sweep_plan
  assert_equals planned "$(cat "$home/stage")" "a job parked earlier must go back to planned"
  printf 'building\n' > "$home/stage"
  sweep_plan
  assert_equals building "$(cat "$home/stage")" "a settled job must not be moved again"
  pass "clear: a job parked while the Plan was away, or before it was told, goes back to planned once"
}

test_clear_record_without_backlog_item_creates_parked_row() {
  local home out show sha
  home=$(setup_clear_home clear-no-backlog)
  # Ensure backlog.md exists (empty home with a valid backlog file, no row for orphan-rec).
  axi "$home" add other-row "Other item" --kind ship --repo demo
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    "$ROOT/bin/fm-captain-hold.sh" pause other-row --reason "unrelated" >/dev/null

  add_clear_task "$home" orphan-rec ship local-only fm/orphan-rec "paused [at=$OLD]: parked with no card" 1
  commit_in_wt "$home/wts/orphan-rec" orphan.txt v1 "orphan commit"
  sha=$(git -C "$home/wts/orphan-rec" rev-parse HEAD)

  out=$(run_clear_sweep "$home") || fail "clear sweep for missing-backlog record failed: $out"
  assert_equals "cleared paused-no-session" "$(row_of "$out" orphan-rec)" "record without backlog row must auto-clear"
  assert_absent "$home/state/orphan-rec.meta" "orphan-rec meta must be removed"
  assert_equals "$sha" "$(git -C "$home/projects/demo" rev-parse refs/heads/fm/orphan-rec)" "orphan-rec branch must be kept"
  assert_present "$home/data/orphan-rec/resume.md" "orphan-rec resume.md must be written"

  show=$(FM_HOME="$home" FM_DATA_OVERRIDE="$home/data" "$ROOT/bin/fm-tasks-axi.sh" show orphan-rec --full) \
    || fail "backlog item was not created for orphan-rec"
  assert_contains "$show" "state: queued" "created backlog item must be Queued"
  assert_contains "$show" "hold_kind: parked" "created backlog item must be parked"
  assert_contains "$show" "parked with no card" "created backlog item must keep pause reason"
  assert_contains "$show" "Retained branch: fm/orphan-rec" "created backlog item must record kept branch"
  assert_contains "$show" "Resume notes:" "created backlog item must record resume notes path"

  pass "clear: a dead-session record with no backlog item creates a parked backlog row instead of refusing"
}

test_clear_retries_refused_merged_job_once_proof_holds() {
  local home out show head_sha
  home=$(setup_clear_home clear-merged-retry)
  add_clear_task "$home" merged-job ship no-mistakes fm/merged-job "done [at=$OLD]: PR https://github.com/example/repo/pull/7 checks green"
  commit_in_wt "$home/wts/merged-job" shipped.txt v1 "merged feature"
  head_sha=$(git -C "$home/wts/merged-job" rev-parse HEAD)
  # Merge the feature onto origin/main so ordinary teardown's merged proof holds once clean.
  git -C "$home/projects/demo" merge -q --ff-only "$head_sha"
  git -C "$home/projects/demo" push -q origin main
  printf 'pr=https://github.com/example/repo/pull/7\n' >> "$home/state/merged-job.meta"
  age_anchors "$home" merged-job
  printf '%s\n%s\n%s\n%s\n%s\n' \
    fm-pr-poll-merge-notified-v1 github github.com example/repo 7 \
    > "$home/state/merged-job.pr-poll-merge-notified"
  chmod 0600 "$home/state/merged-job.pr-poll-merge-notified"
  cat > "$home/fakebin/gh-axi" <<'SH'
#!/usr/bin/env bash
case "${1:-} ${2:-}" in
  "pr list") printf '%s\n' "count: 1 (showing first 1)" "pull_requests[1]{number,state}:" "  7,merged"; exit 0 ;;
  "pr view") printf '%s\n' "pull_request:" "  number: 7" "  state: merged" '  merged: "2026-12-21T00:00:00Z"'; exit 0 ;;
esac
exit 0
SH
  cat > "$home/fakebin/gh" <<SH
#!/usr/bin/env bash
case "\${1:-} \${2:-}" in
  "pr view")
    case " \$* " in
      *"state,headRefOid,url"*) printf '%s\t%s\t%s\n' 'MERGED' '$head_sha' 'https://github.com/example/repo/pull/7'; exit 0 ;;
      *"headRefOid"*) printf '%s\n' '$head_sha'; exit 0 ;;
    esac
    ;;
esac
exit 1
SH
  chmod +x "$home/fakebin/gh-axi" "$home/fakebin/gh"

  # Initially dirty: first cleanup refuses and reports once; file is untouched.
  printf 'untracked\n' > "$home/wts/merged-job/scratch.txt"
  out=$(run_clear_sweep "$home") || fail "clear sweep on dirty merged job failed: $out"
  assert_contains "$(row_of "$out" merged-job)" "refused " "dirty merged job must emit refused once"
  assert_present "$home/wts/merged-job/scratch.txt" "refusal must not discard untracked file"
  assert_present "$home/state/merged-job.meta" "refusal must preserve meta"

  # Repeat sweep while still dirty stays silent (already reported once).
  out=$(run_clear_sweep "$home") || fail "second clear sweep failed: $out"
  assert_equals "" "$(row_of "$out" merged-job)" "unchanged refusal must not report a second time"

  # Once the scratch file is removed and the merged proof holds, retry clears it automatically.
  rm -f "$home/wts/merged-job/scratch.txt"
  out=$(run_clear_sweep "$home") || fail "retry clear sweep failed: $out"
  assert_equals "cleared merged-retry-cleanup" "$(row_of "$out" merged-job)" "merged job must auto-clear once proof holds"
  assert_absent "$home/state/merged-job.meta" "merged retry must remove meta"
  assert_absent "$home/state/.auto-clear-refused-merged-job" "merged retry must remove refusal marker"
  show=$(FM_HOME="$home" FM_DATA_OVERRIDE="$home/data" "$ROOT/bin/fm-tasks-axi.sh" show merged-job --full)
  assert_contains "$show" "state: done" "merged retry must mark backlog row Done"

  pass "clear: a merged job whose first cleanup refused retries automatically once the merged proof holds"
}

seed_merged_ship() {  # <home> <id> <pr-num> <merge-epoch> [skip-backlog:0|1]
  local home=$1 id=$2 num=$3 merge_ts=$4 skip_bl=${5:-0} head_sha url
  url="https://github.com/example/repo/pull/$num"
  add_clear_task "$home" "$id" ship no-mistakes "fm/$id" "done [at=$OLD]: PR $url checks green" "$skip_bl"
  commit_in_wt "$home/wts/$id" "ship-$id.txt" "v1-$id" "merged feature $id"
  head_sha=$(git -C "$home/wts/$id" rev-parse HEAD)
  git -C "$home/projects/demo" merge -q --ff-only "$head_sha"
  git -C "$home/projects/demo" push -q origin main
  printf 'pr=%s\n' "$url" >> "$home/state/$id.meta"
  age_anchors "$home" "$id"
  printf '%s\n%s\n%s\n%s\n%s\n' \
    fm-pr-poll-merge-notified-v1 github github.com example/repo "$num" \
    > "$home/state/$id.pr-poll-merge-notified"
  chmod 0600 "$home/state/$id.pr-poll-merge-notified"
  fm_touch_epoch "$merge_ts" "$home/state/$id.pr-poll-merge-notified"
  printf '%s\t%s\t%s\n' "$num" "$head_sha" "$url" >> "$home/merged-prs.tsv"
  cat > "$home/fakebin/gh-axi" <<SH
#!/usr/bin/env bash
case "\${1:-} \${2:-}" in
  "pr list")
    printf 'count: 1 (showing first 1)\npull_requests[1]{number,state}:\n  %s,merged\n' "\$(awk -F '\t' 'NR == 1 { print \$1 }' "$home/merged-prs.tsv")"
    exit 0
    ;;
  "pr view")
    num=\${3:-}
    num=\${num##*/}
    printf 'pull_request:\n  number: %s\n  state: merged\n  merged: "2026-12-21T00:00:00Z"\n' "\$num"
    exit 0
    ;;
esac
exit 0
SH
  cat > "$home/fakebin/gh" <<SH
#!/usr/bin/env bash
case "\${1:-} \${2:-}" in
  "pr view")
    target=\${3:-}
    num=\${target##*/}
    row=\$(awk -F '\t' -v n="\$num" '\$1 == n { print \$2 "\t" \$3; exit }' "$home/merged-prs.tsv")
    [ -n "\$row" ] || exit 1
    sha=\${row%%\$'\t'*}
    pr_url=\${row#*\$'\t'}
    case " \$* " in
      *"state,headRefOid,url"*) printf 'MERGED\t%s\t%s\n' "\$sha" "\$pr_url"; exit 0 ;;
      *"headRefOid"*) printf '%s\n' "\$sha"; exit 0 ;;
    esac
    ;;
esac
exit 1
SH
  chmod +x "$home/fakebin/gh-axi" "$home/fakebin/gh"
}

test_clear_spares_post_merge_working_and_waiting() {
  local home now merge_ts status_ts out id
  home=$(setup_clear_home clear-post-merge-active)
  now=$(date +%s)
  merge_ts=$((now - 90))
  status_ts=$((now - 30))

  # Replay: merge recorded; worker writes "working: stage 1 of deploy", then
  # "working: stage 2: deploying"; sweep runs with --clear under two minutes later.
  seed_merged_ship "$home" deploy-live 11 "$merge_ts"
  printf 'working: stage 1 of deploy\nworking: stage 2: deploying\n' >> "$home/state/deploy-live.status"
  fm_touch_epoch "$status_ts" "$home/state/deploy-live.status"

  # Same sequence on a local task record with no In-flight backlog row (second loop).
  seed_merged_ship "$home" deploy-no-row 12 "$merge_ts" 1
  printf 'working: stage 1 of deploy\nworking: stage 2: deploying\n' >> "$home/state/deploy-no-row.status"
  fm_touch_epoch "$status_ts" "$home/state/deploy-no-row.status"

  # Waiting states written after the merge: paused, blocked, needs-decision.
  seed_merged_ship "$home" post-paused 13 "$merge_ts"
  printf 'paused: waiting for deploy window\n' >> "$home/state/post-paused.status"
  fm_touch_epoch "$status_ts" "$home/state/post-paused.status"

  seed_merged_ship "$home" post-blocked 14 "$merge_ts"
  printf 'blocked: deploy credentials expired\n' >> "$home/state/post-blocked.status"
  fm_touch_epoch "$status_ts" "$home/state/post-blocked.status"

  seed_merged_ship "$home" post-decision 15 "$merge_ts"
  printf 'needs-decision: roll back or retry deploy?\n' >> "$home/state/post-decision.status"
  fm_touch_epoch "$status_ts" "$home/state/post-decision.status"

  out=$(run_clear_sweep "$home" \
    FM_FAKE_WINDOWS="fm-deploy-live fm-deploy-no-row fm-post-paused fm-post-blocked fm-post-decision" \
    FM_FAKE_PANE_CMD="claude") || fail "clear sweep on post-merge working/waiting failed: $out"

  for id in deploy-live deploy-no-row post-paused post-blocked post-decision; do
    assert_present "$home/state/$id.meta" "$id must be left alone while working or waiting after merge"
    assert_not_contains "$(row_of "$out" "$id")" "cleared " "$id must not be cleared while working or waiting after merge"
  done

  # Even after the grace window has elapsed, live post-merge working/waiting
  # workers must still never be cleaned up.
  out=$(run_clear_sweep "$home" FM_PROGRESS_GRACE_SECS=0 \
    FM_FAKE_WINDOWS="fm-deploy-live fm-deploy-no-row fm-post-paused fm-post-blocked fm-post-decision" \
    FM_FAKE_PANE_CMD="claude") || fail "post-grace clear sweep failed: $out"

  for id in deploy-live deploy-no-row post-paused post-blocked post-decision; do
    assert_present "$home/state/$id.meta" "$id must still be left alone past grace while working or waiting"
    assert_not_contains "$(row_of "$out" "$id")" "cleared " "$id must not be cleared past grace"
  done

  pass "clear: spares workers whose newest status after merge is working, paused, blocked, or needs-decision"
}

test_clear_post_merge_done_ended_dead_mid_work_and_notice() {
  local home now merge_ts status_ts out reason rc=0
  home=$(setup_clear_home clear-post-merge-lifecycle)
  now=$(date +%s)
  merge_ts=$((now - 90))
  status_ts=$((now - 30))

  # 1. Done after the merge (live session) -> cleaned up with one cleared line.
  seed_merged_ship "$home" post-done 21 "$merge_ts"
  printf 'working: stage 1 of deploy\ndone: deploy finished\n' >> "$home/state/post-done.status"
  fm_touch_epoch "$status_ts" "$home/state/post-done.status"

  # 2. Session ended with nothing outstanding (pre-merge done, dead session) -> cleaned up.
  seed_merged_ship "$home" ended-clean 22 "$merge_ts"

  # 3. Session died in the middle of post-merge work (In-flight and non-In-flight) -> reported, not cleaned up.
  seed_merged_ship "$home" dead-mid 23 "$merge_ts"
  printf 'working: stage 1 of deploy\nworking: stage 2: deploying\n' >> "$home/state/dead-mid.status"
  fm_touch_epoch "$status_ts" "$home/state/dead-mid.status"

  seed_merged_ship "$home" dead-mid-no-row 24 "$merge_ts" 1
  printf 'working: stage 1 of deploy\nworking: stage 2: deploying\n' >> "$home/state/dead-mid-no-row.status"
  fm_touch_epoch "$status_ts" "$home/state/dead-mid-no-row.status"

  # 4. Live worker with pre-merge done on first sight under grace -> left alone until grace elapses.
  seed_merged_ship "$home" fresh-live 25 "$merge_ts"

  # Run WITHOUT --all so we also verify cleared rows are printed by default.
  out=$(env PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    FM_CREW_STATE_BIN="$home/fakebin/fm-crew-state.sh" \
    FM_FAKE_WINDOWS="fm-post-done fm-fresh-live" FM_FAKE_PANE_CMD="claude" \
    "$SWEEP" --clear) || fail "clear sweep failed: $out"

  assert_equals "cleared merged-done" "$(row_of "$out" post-done)" "done after merge must clear and emit a cleared line"
  assert_absent "$home/state/post-done.meta" "post-done meta must be removed"
  assert_equals "cleared merged-session-ended" "$(row_of "$out" ended-clean)" "ended session with nothing outstanding must clear"
  assert_absent "$home/state/ended-clean.meta" "ended-clean meta must be removed"

  assert_equals "orphan worker-dead-post-merge" "$(row_of "$out" dead-mid)" "session dead mid-work must be reported as an orphan"
  assert_present "$home/state/dead-mid.meta" "session dead mid-work must not be cleaned up"
  assert_equals "orphan worker-dead-post-merge" "$(row_of "$out" dead-mid-no-row)" "non-In-flight session dead mid-work must be reported"
  assert_present "$home/state/dead-mid-no-row.meta" "non-In-flight session dead mid-work must not be cleaned up"

  assert_equals "" "$(row_of "$out" fresh-live)" "freshly merged live worker under grace must stay quiet on first sight"
  assert_present "$home/state/fresh-live.meta" "freshly merged live worker under grace must not be cleared on first sight"

  # 5. Watcher queues one line naming the worker and why for every sweep removal,
  #    and reports dead-mid-work to the home's mate without cleaning it up.
  seed_merged_ship "$home" notice-job 26 "$merge_ts"
  printf 'working: stage 1 of deploy\ndone: deploy finished\n' >> "$home/state/notice-job.status"
  fm_touch_epoch "$status_ts" "$home/state/notice-job.status"

  reason=$(
    export PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
      FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
      FM_CREW_STATE_BIN="$home/fakebin/fm-crew-state.sh" \
      FM_FAKE_WINDOWS="fm-notice-job fm-fresh-live" FM_FAKE_PANE_CMD="claude"
    # shellcheck source=/dev/null
    . "$WATCH"
    progress_orphans_enqueue || exit $?
    printf '%s\n' "$PROGRESS_ORPHAN_REASON"
  ) || fail "watcher sweep should report removal and dead-mid-work: $reason"

  assert_absent "$home/state/notice-job.meta" "watcher sweep must clean up post-merge done worker"
  assert_present "$home/state/dead-mid.meta" "watcher sweep must not clean up dead-mid-work worker"
  assert_grep '	check	auto-cleared:notice-job	check: auto-cleared notice-job: merged-done' \
    "$home/state/.wake-queue" "watcher must queue one line naming the cleared worker and why"
  assert_grep '	check	progress-orphan:dead-mid	check: progress-orphan dead-mid worker-dead-post-merge' \
    "$home/state/.wake-queue" "watcher must report dead-mid-work worker to the home's mate"

  # Re-running after clearing notice-job does not re-queue auto-cleared:notice-job.
  rc=0
  (
    export PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
      FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
      FM_CREW_STATE_BIN="$home/fakebin/fm-crew-state.sh" \
      FM_FAKE_WINDOWS="fm-fresh-live" FM_FAKE_PANE_CMD="claude"
    # shellcheck source=/dev/null
    . "$WATCH"
    progress_orphans_enqueue
  ) || rc=$?
  assert_equals 1 "$(awk -F '\t' '$4 == "auto-cleared:notice-job"' "$home/state/.wake-queue" | wc -l | tr -d ' ')" \
    "auto-cleared notice must be queued exactly once"

  pass "clear: cleans post-merge done and ended sessions with one-line notice and reports sessions dead mid-work"
}

test_clear_spares_busy_live_and_reports_dead_before_marker() {
  local home now out id
  home=$(setup_clear_home clear-busy-dead)
  now=$(date +%s)

  seed_merged_ship "$home" busy-deploy 41 "$((now - 7000))"
  set_busy "$home" busy-deploy busy
  seed_merged_ship "$home" idle-done 43 "$((now - 7000))"

  seed_merged_ship "$home" dead-working 44 "$((now - 60))"
  printf 'working [at=%s]: deploying\n' "$((now - 600))" >> "$home/state/dead-working.status"
  fm_touch_epoch "$((now - 600))" "$home/state/dead-working.status"

  seed_merged_ship "$home" dead-paused 45 "$((now - 60))"
  printf 'paused [wait=job] [at=%s]: deploying\n' "$((now - 600))" >> "$home/state/dead-paused.status"
  fm_touch_epoch "$((now - 600))" "$home/state/dead-paused.status"

  out=$(run_clear_sweep "$home" FM_FAKE_WINDOWS="fm-busy-deploy fm-idle-done" \
    FM_FAKE_PANE_CMD="claude") || fail "clear sweep failed: $out"

  assert_equals "progressing post-merge-busy" "$(row_of "$out" busy-deploy)" "a busy worker with an old done line must stay progressing"
  assert_present "$home/state/busy-deploy.meta" "a busy worker with an old done line must be left alone"
  assert_equals "cleared merged-cleanup" "$(row_of "$out" idle-done)" "a done and idle worker must be cleaned up"
  for id in dead-working dead-paused; do
    assert_equals "orphan worker-dead-post-merge" "$(row_of "$out" "$id")" "$id died before the merge marker and must be reported"
    assert_present "$home/state/$id.meta" "$id must not be cleaned up"
  done

  pass "clear: spares busy live workers and reports ones that died before the merge was recorded"
}

# A merged job whose worker is still left alone is never offered for landing,
# and a saved cleanup request alone neither skips grace nor counts as a retry.
test_clear_merged_live_worker_is_never_offered_for_landing() {
  local home now merge_ts out id
  home=$(setup_clear_home clear-merged-fall-through)
  now=$(date +%s)
  merge_ts=$((now - 7000))

  seed_merged_ship "$home" unread-job 71 "$merge_ts"
  mkdir -p "$home/state/unread-job.inbox"
  printf 'one more thing\n' > "$home/state/unread-job.inbox/1.msg"

  seed_merged_ship "$home" asked-job 72 "$merge_ts"
  printf 'needs-decision [key=ship] [at=%s]: ship it?\n' "$OLD" >> "$home/state/asked-job.status"
  fm_touch_epoch "$OLD" "$home/state/asked-job.status"

  seed_merged_ship "$home" queued-job 73 "$((now - 60))"
  printf 'pr=https://github.com/example/repo/pull/73\n' > "$home/state/queued-job.review-park-land"

  out=$(run_clear_sweep "$home" FM_FAKE_WINDOWS="fm-unread-job fm-asked-job fm-queued-job" FM_FAKE_PANE_CMD="claude" \
    FM_FAKE_CREW_STATE_unread_job="state: done · source: status-log · PR ready" \
    FM_FAKE_CREW_STATE_asked_job="state: done · source: status-log · PR ready") || fail "clear sweep failed: $out"

  assert_equals "progressing post-merge-pending-inbox" "$(row_of "$out" unread-job)" "an unread instruction must not be offered for landing"
  assert_equals "progressing post-merge-open-decision" "$(row_of "$out" asked-job)" "an open question must not be offered for landing"
  assert_equals "progressing grace" "$(row_of "$out" queued-job)" "a saved cleanup request must not skip grace"
  for id in unread-job asked-job queued-job; do
    assert_present "$home/state/$id.meta" "$id must not be cleaned up"
  done
  pass "clear: a left-alone merged worker is never offered for landing and a cleanup request keeps grace"
}

set_task_harness() {  # <home> <id> <harness>
  local meta="$1/state/$2.meta"
  grep -v '^harness=' "$meta" > "$meta.tmp" && mv -f -- "$meta.tmp" "$meta"
  printf 'harness=%s\n' "$3" >> "$meta"
  fm_touch_epoch "$OLD" "$meta"
}

test_clear_merged_removal_table_harnesses_and_stops() {
  local home now merge_ts after_ts before_ts out park_out park_rc
  home=$(setup_clear_home clear-removal-table)
  now=$(date +%s)
  merge_ts=$((now - 7000))
  after_ts=$((now - 30))
  before_ts=$((now - 8000))

  # 1. Live Codex, done after merge, no busy record -> removed as merged-done.
  seed_merged_ship "$home" codex-done 61 "$merge_ts"
  set_task_harness "$home" codex-done codex
  rm -f -- "$home/state/codex-done.busy-state" "$home/state/codex-done.busy-gen"
  printf 'done [at=%s]: deploy finished\n' "$after_ts" >> "$home/state/codex-done.status"
  fm_touch_epoch "$after_ts" "$home/state/codex-done.status"

  # 2a. Live agy, pre-merge done, tail without busy marker, past grace -> removed as merged-cleanup.
  seed_merged_ship "$home" agy-idle 62 "$merge_ts"
  set_task_harness "$home" agy-idle agy
  rm -f -- "$home/state/agy-idle.busy-state" "$home/state/agy-idle.busy-gen"

  # 2b. Live agy, pre-merge done, tail with `esc to cancel` -> left alone.
  seed_merged_ship "$home" agy-busy 63 "$merge_ts"
  set_task_harness "$home" agy-busy agy
  rm -f -- "$home/state/agy-busy.busy-state" "$home/state/agy-busy.busy-gen"

  # 3a. Live pi with idle pi-ext -> removed.
  seed_merged_ship "$home" pi-idle 64 "$merge_ts"
  set_task_harness "$home" pi-idle pi
  printf 'gen1\n' > "$home/state/pi-idle.busy-gen"
  printf 'v1 gen=gen1 seq=3 state=idle source=pi-ext event=agent_settled ts=%s\n' "$now" \
    > "$home/state/pi-idle.busy-state"
  printf 'done [at=%s]: deploy finished\n' "$after_ts" >> "$home/state/pi-idle.status"
  fm_touch_epoch "$after_ts" "$home/state/pi-idle.status"

  # 3b. Live pi with busy pi-ext -> left alone.
  seed_merged_ship "$home" pi-busy 65 "$merge_ts"
  set_task_harness "$home" pi-busy pi
  printf 'gen1\n' > "$home/state/pi-busy.busy-gen"
  printf 'v1 gen=gen1 seq=3 state=busy source=pi-ext event=agent_start ts=%s\n' "$now" \
    > "$home/state/pi-busy.busy-state"
  printf 'done [at=%s]: deploy finished\n' "$after_ts" >> "$home/state/pi-busy.status"
  fm_touch_epoch "$after_ts" "$home/state/pi-busy.status"

  # 4. Live Claude, record generation mismatch (unknown), done after merge -> removed.
  seed_merged_ship "$home" claude-gen 66 "$merge_ts"
  printf 'gen2\n' > "$home/state/claude-gen.busy-gen"
  printf 'v1 gen=gen1 seq=3 state=busy source=claude-hook event=Test ts=%s\n' "$now" \
    > "$home/state/claude-gen.busy-state"
  printf 'done [at=%s]: deploy finished\n' "$after_ts" >> "$home/state/claude-gen.status"
  fm_touch_epoch "$after_ts" "$home/state/claude-gen.status"

  # 5a & 5b. Gone, .idle-exit present, newest paused [until=...], before and after marker -> left alone.
  seed_merged_ship "$home" asleep-before 67 "$merge_ts"
  printf 'paused [until=2099-01-01] [at=%s]: deploy window\n' "$before_ts" >> "$home/state/asleep-before.status"
  fm_touch_epoch "$before_ts" "$home/state/asleep-before.status"
  printf 'wait=paused: deploy window\n' > "$home/state/asleep-before.idle-exit"

  seed_merged_ship "$home" asleep-after 68 "$merge_ts"
  printf 'paused [until=2099-01-01] [at=%s]: deploy window\n' "$after_ts" >> "$home/state/asleep-after.status"
  fm_touch_epoch "$after_ts" "$home/state/asleep-after.status"
  printf 'wait=paused: deploy window\n' > "$home/state/asleep-after.idle-exit"

  # 6. Gone, .idle-exit present, open needs-decision -> left alone, not reported.
  seed_merged_ship "$home" asleep-dec 69 "$merge_ts"
  printf 'needs-decision [at=%s]: pick rollout target\n' "$before_ts" >> "$home/state/asleep-dec.status"
  fm_touch_epoch "$before_ts" "$home/state/asleep-dec.status"
  printf 'wait=needs-decision: open question\n' > "$home/state/asleep-dec.idle-exit"

  # 7. Gone, no record, newest resolved or captain-held before marker -> reported, not removed.
  seed_merged_ship "$home" dead-resolved 70 "$merge_ts"
  printf 'resolved [at=%s]: ready to deploy\n' "$before_ts" >> "$home/state/dead-resolved.status"
  fm_touch_epoch "$before_ts" "$home/state/dead-resolved.status"

  seed_merged_ship "$home" dead-cap-held 71 "$merge_ts"
  printf 'captain-held [at=%s]: awaiting answer\n' "$before_ts" >> "$home/state/dead-cap-held.status"
  fm_touch_epoch "$before_ts" "$home/state/dead-cap-held.status"

  # 8a. Gone, review park, pre-merge paused -> still removed.
  seed_merged_ship "$home" park-clean 72 "$merge_ts"
  printf 'paused [at=%s]: parked for review\n' "$before_ts" >> "$home/state/park-clean.status"
  fm_touch_epoch "$before_ts" "$home/state/park-clean.status"
  printf 'pr=https://github.com/example/repo/pull/72\n' > "$home/state/park-clean.review-park"

  # 8b. Gone, review park, open question -> left alone.
  seed_merged_ship "$home" park-dec 73 "$merge_ts"
  printf 'needs-decision [at=%s]: pick rollout target\n' "$before_ts" >> "$home/state/park-dec.status"
  fm_touch_epoch "$before_ts" "$home/state/park-dec.status"
  printf 'pr=https://github.com/example/repo/pull/73\n' > "$home/state/park-dec.review-park"

  out=$(run_clear_sweep "$home" \
    FM_FAKE_WINDOWS="fm-codex-done fm-agy-idle fm-agy-busy fm-pi-idle fm-pi-busy fm-claude-gen" \
    FM_FAKE_PANE_CMD="claude" \
    FM_FAKE_CAPTURE_firstmate_fm_agy_busy="running deploy step\nesc to cancel") \
    || fail "removal-table sweep failed: $out"

  assert_equals "cleared merged-done" "$(row_of "$out" codex-done)" "live Codex done after merge must clear as merged-done"
  assert_absent "$home/state/codex-done.meta" "codex-done meta must be removed"

  assert_equals "cleared merged-cleanup" "$(row_of "$out" agy-idle)" "live agy past grace with no busy marker must clear as merged-cleanup"
  assert_absent "$home/state/agy-idle.meta" "agy-idle meta must be removed"
  assert_equals "progressing post-merge-busy" "$(row_of "$out" agy-busy)" "live agy showing esc to cancel must stay alone"
  assert_present "$home/state/agy-busy.meta" "agy-busy meta must stay"

  assert_equals "cleared merged-done" "$(row_of "$out" pi-idle)" "live pi with idle pi-ext must clear"
  assert_absent "$home/state/pi-idle.meta" "pi-idle meta must be removed"
  assert_equals "progressing post-merge-busy" "$(row_of "$out" pi-busy)" "live pi with busy pi-ext must stay alone"
  assert_present "$home/state/pi-busy.meta" "pi-busy meta must stay"

  assert_equals "cleared merged-done" "$(row_of "$out" claude-gen)" "live Claude with gen-mismatch done after merge must clear"
  assert_absent "$home/state/claude-gen.meta" "claude-gen meta must be removed"

  assert_equals "progressing post-merge-waiting-idle-exit" "$(row_of "$out" asleep-before)" "idle-exit paused before marker must stay progressing"
  assert_present "$home/state/asleep-before.meta" "asleep-before meta must stay"
  assert_equals "progressing post-merge-waiting-idle-exit" "$(row_of "$out" asleep-after)" "idle-exit paused after marker must stay progressing"
  assert_present "$home/state/asleep-after.meta" "asleep-after meta must stay"

  assert_equals "progressing post-merge-open-decision" "$(row_of "$out" asleep-dec)" "idle-exit with open needs-decision must stay alone"
  assert_present "$home/state/asleep-dec.meta" "asleep-dec meta must stay"

  assert_equals "orphan worker-dead-post-merge" "$(row_of "$out" dead-resolved)" "gone resolved before marker must be reported"
  assert_present "$home/state/dead-resolved.meta" "dead-resolved meta must stay"
  assert_equals "orphan worker-dead-post-merge" "$(row_of "$out" dead-cap-held)" "gone captain-held before marker must be reported"
  assert_present "$home/state/dead-cap-held.meta" "dead-cap-held meta must stay"

  assert_equals "cleared merged-session-ended" "$(row_of "$out" park-clean)" "review-parked pre-merge paused must still be removed"
  assert_absent "$home/state/park-clean.meta" "park-clean meta must be removed"
  assert_equals "progressing post-merge-open-decision" "$(row_of "$out" park-dec)" "review-parked with open question must stay alone"
  assert_present "$home/state/park-dec.meta" "park-dec meta must stay"

  # 9. fm-park.sh land on case 1 cleans up; on case 5 prints cleanup-deferred, not cleanup-refused.
  seed_merged_ship "$home" land-codex 74 "$merge_ts"
  set_task_harness "$home" land-codex codex
  rm -f -- "$home/state/land-codex.busy-state" "$home/state/land-codex.busy-gen"
  printf 'done [at=%s]: deploy finished\n' "$after_ts" >> "$home/state/land-codex.status"
  fm_touch_epoch "$after_ts" "$home/state/land-codex.status"

  park_out=$(env PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    FM_FAKE_WINDOWS="fm-land-codex" FM_FAKE_PANE_CMD="claude" \
    "$ROOT/bin/fm-park.sh" land land-codex 2>&1) || fail "fm-park.sh land on live Codex done failed: $park_out"
  assert_contains "$park_out" "cleaned up land-codex:" "fm-park.sh land must clean up live Codex done after merge"
  assert_absent "$home/state/land-codex.meta" "fm-park.sh land must remove land-codex meta"

  park_rc=0
  park_out=$(env PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    FM_FAKE_WINDOWS="" FM_FAKE_PANE_CMD="claude" \
    "$ROOT/bin/fm-park.sh" land asleep-before 2>&1) || park_rc=$?
  [ "$park_rc" -ne 0 ] || fail "fm-park.sh land on asleep-before must defer rather than succeed: $park_out"
  assert_contains "$park_out" "cleanup-deferred asleep-before:" "fm-park.sh land on idle-exit paused must print cleanup-deferred"
  assert_not_contains "$park_out" "cleanup-refused" "fm-park.sh land on idle-exit paused must not print cleanup-refused"
  assert_present "$home/state/asleep-before.meta" "fm-park.sh land must leave asleep-before meta intact"

  pass "clear: removal table handles codex, agy, pi, claude gen-mismatch, idle-exit, dead unresolved, review-park, and fm-park land"
}

test_heartbeat_reports_removals_of_a_cut_off_sweep() {
  local home now reason
  home=$(setup_clear_home hb-cut-off)
  now=$(date +%s)
  seed_merged_ship "$home" a-first 51 "$((now - 7000))"
  seed_merged_ship "$home" b-hung 52 "$((now - 7000))"
  cat > "$home/fakebin/teardown-stub" <<SH
#!/usr/bin/env bash
rm -f -- "$home/state/\$1.meta"
[ "\$1" != b-hung ] || sleep 60
SH
  chmod +x "$home/fakebin/teardown-stub"

  reason=$(
    export PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
      FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
      FM_CREW_STATE_BIN="$home/fakebin/fm-crew-state.sh" \
      FM_PROGRESS_TEARDOWN_BIN="$home/fakebin/teardown-stub" FM_PROGRESS_SWEEP_TIMEOUT_SECS=15 \
      FM_FAKE_WINDOWS="fm-a-first fm-b-hung" FM_FAKE_PANE_CMD="claude"
    # shellcheck source=/dev/null
    . "$WATCH"
    progress_orphans_enqueue || exit $?
    printf '%s\n' "$PROGRESS_ORPHAN_REASON"
    progress_orphans_enqueue || true
  ) || fail "cut-off sweep should still wake: $reason"

  assert_contains "$reason" "progress-sweep failed: timed out after 15s" "the cut-off must be reported"
  assert_grep '	check	auto-cleared:a-first	check: auto-cleared a-first: merged-cleanup' \
    "$home/state/.wake-queue" "a removal printed before the cut must be queued"
  assert_grep '	check	auto-cleared:b-hung	check: auto-cleared b-hung: merged-cleanup' \
    "$home/state/.wake-queue" "a removal cut off mid-teardown must be reported by the next sweep"

  pass "heartbeat: reports every removal of a cut-off sweep"
}

test_merge_watch_spares_working_worker() {
  local home state url head_sha out pid i
  home=$(setup_clear_home merge-watch-working)
  state="$home/state"
  : > "$home/config/auto-land"
  url=https://github.com/example/repo/pull/31
  add_clear_task "$home" watch-busy ship no-mistakes fm/watch-busy "working: stage 1 of deploy"
  commit_in_wt "$home/wts/watch-busy" feature.txt v1 "feature commit"
  head_sha=$(git -C "$home/wts/watch-busy" rev-parse HEAD)
  git -C "$home/projects/demo" merge -q --ff-only "$head_sha"
  git -C "$home/projects/demo" push -q origin main
  printf 'pr=%s\n' "$url" >> "$state/watch-busy.meta"

  # Fake gh reporting MERGED and a teardown stub that records any attempt.
  cat > "$home/fakebin/gh" <<'SH'
#!/usr/bin/env bash
case "${1:-} ${2:-}" in
  "api user")
    printf 'example\n'
    exit 0
    ;;
  "pr view")
    case " $* " in
      *"--jq"*) printf 'MERGED\n'; exit 0 ;;
    esac
    printf '{"state":"MERGED"}\n'
    exit 0
    ;;
esac
printf '{"state":"MERGED"}\n'
SH
  cat > "$home/fakebin/teardown-stub" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$home/teardown.log"
SH
  chmod +x "$home/fakebin/gh" "$home/fakebin/teardown-stub"

  # Arm a real merge poll through bin/fm-pr-check.sh, retire the unrelated
  # contributions observer that sorts before watch-busy.check.sh, and settle
  # existing status history so the watcher advances straight to watch-busy.
  FM_HOME="$home" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$home/config" \
    PATH="$home/fakebin:$PATH" "$ROOT/bin/fm-pr-check.sh" watch-busy "$url" >/dev/null 2>&1 \
    || fail "could not arm merge poll for watch-busy"
  rm -f "$state/contributions.check.sh" "$state/contributions.check-trust"
  settle_status_history "$home"
  fm_test_track_watcher_state "$state"

  # Run one watcher cycle while watch-busy is live and working.
  out="$home/watch.out"
  FM_HOME="$home" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" FM_CREW_STATE_BIN="$home/fakebin/fm-crew-state.sh" \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=1 FM_HEARTBEAT=999999 \
    FM_SECONDMATE_LIVENESS_SECS=99999999 \
    FM_PARK_TEARDOWN_BIN="$home/fakebin/teardown-stub" \
    FM_FAKE_WINDOWS="fm-watch-busy" FM_FAKE_PANE_CMD="claude" \
    PATH="$home/fakebin:$PATH" "$WATCH" > "$out" 2>"$home/watch.err" &
  pid=$!
  i=0
  while [ "$i" -lt 300 ] && kill -0 "$pid" 2>/dev/null; do sleep 0.1; i=$((i + 1)); done
  if kill -0 "$pid" 2>/dev/null; then
    reap "$pid"
    fail "merge watch did not complete within 30s: $(cat "$home/watch.err")"
  fi
  wait "$pid" 2>/dev/null || true

  assert_present "$state/watch-busy.pr-poll-merge-notified" "merge watch must still record the merge outcome"
  assert_absent "$state/watch-busy.check.sh" "merge watch must retire the merged poll"
  sleep 0.5
  assert_absent "$home/teardown.log" "merge watch must not start teardown while worker is still working"
  assert_present "$state/watch-busy.meta" "merge watch must leave the live working worker intact"

  # Once the worker writes done after the merge, fm-park.sh tick cleans it up.
  printf 'done: deploy finished\n' >> "$state/watch-busy.status"
  FM_HOME="$home" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$home/config" \
    FM_PARK_TEARDOWN_BIN="$home/fakebin/teardown-stub" \
    FM_FAKE_WINDOWS="fm-watch-busy" FM_FAKE_PANE_CMD="claude" \
    PATH="$home/fakebin:$PATH" "$ROOT/bin/fm-park.sh" tick >/dev/null 2>&1 || true
  for _ in $(seq 1 100); do [ -e "$home/teardown.log" ] && break; sleep 0.1; done
  assert_present "$home/teardown.log" "once post-merge work says done, tick must run teardown"

  pass "merge watch: spares a live working worker on merge and cleans it up once it says done"
}

test_clear_dirty_refusal_reports_once_and_failed_session_read_does_nothing() {
  local home out reason rc=0
  home=$(setup_clear_home clear-refuse-and-unreadable)

  add_clear_task "$home" dirty-job ship local-only fm/dirty-job "paused [at=$OLD]: paused with wip"
  commit_in_wt "$home/wts/dirty-job" tracked.txt base "base commit"
  printf 'edited\n' > "$home/wts/dirty-job/tracked.txt"
  printf 'untracked\n' > "$home/wts/dirty-job/extra.txt"

  add_clear_task "$home" clean-job ship local-only fm/clean-job "paused [at=$OLD]: clean paused"
  commit_in_wt "$home/wts/clean-job" ok.txt v1 "clean commit"
  # A lead's own hold stays, so the cleared job is not offered as startable work.
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    "$ROOT/bin/fm-captain-hold.sh" pause clean-job --reason "kept by the lead" --until 2099-01-01 >/dev/null

  # Failed read of live sessions -> do NOTHING (neither clear clean-job nor refuse dirty-job).
  out=$(run_clear_sweep "$home" FM_FAKE_INVENTORY_DOWN=1) || fail "sweep with unreadable inventory failed: $out"
  assert_equals "progressing endpoint-unreadable" "$(row_of "$out" dirty-job)" "failed session read must leave dirty-job untouched"
  assert_equals "progressing endpoint-unreadable" "$(row_of "$out" clean-job)" "failed session read must leave clean-job untouched"
  assert_present "$home/state/clean-job.meta" "failed session read must not clear clean-job"
  assert_present "$home/state/dirty-job.meta" "failed session read must not clear dirty-job"
  assert_absent "$home/state/.auto-clear-refused-dirty-job" "failed session read must not write refusal marker"

  # With live sessions readable, watcher's progress_orphans_enqueue clears clean-job
  # (queueing one auto-cleared notice) and queues dirty-job's refusal ONCE without
  # modifying its files.
  reason=$(
    export PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
      FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
      FM_CREW_STATE_BIN="$home/fakebin/fm-crew-state.sh"
    # shellcheck source=/dev/null
    . "$WATCH"
    progress_orphans_enqueue || exit $?
    printf '%s\n' "$PROGRESS_ORPHAN_REASON"
  ) || fail "watcher sweep should report clean-job removal and dirty-job refusal"
  assert_grep '	check	auto-cleared:clean-job	check: auto-cleared clean-job: paused-no-session' \
    "$home/state/.wake-queue" "watcher must queue one-line notice for clean-job removal"
  assert_grep '	check	auto-clear-refused:dirty-job	check: auto-clear-refused dirty-job:' \
    "$home/state/.wake-queue" "watcher must surface dirty refusal once"
  assert_absent "$home/state/clean-job.meta" "watcher sweep must clear clean-job"
  assert_present "$home/state/dirty-job.meta" "dirty refusal must keep meta"
  assert_equals "edited" "$(cat "$home/wts/dirty-job/tracked.txt")" "dirty refusal must never discard tracked edit"
  assert_present "$home/wts/dirty-job/extra.txt" "dirty refusal must never discard untracked file"
  assert_present "$home/state/.auto-clear-refused-dirty-job" "watcher must record refusal marker after queueing"
  assert_equals 1 "$(awk -F '\t' '$4 == "auto-clear-refused:dirty-job"' "$home/state/.wake-queue" | wc -l | tr -d ' ')" \
    "dirty refusal must be queued exactly once"

  # Second watcher sweep while unchanged -> returns 1 (silent, no new wake).
  rc=0
  (
    export PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
      FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
      FM_CREW_STATE_BIN="$home/fakebin/fm-crew-state.sh"
    # shellcheck source=/dev/null
    . "$WATCH"
    progress_orphans_enqueue
  ) || rc=$?
  expect_code 1 "$rc" "repeat sweep on unchanged dirty refusal must stay silent"
  assert_equals 1 "$(awk -F '\t' '$4 == "auto-clear-refused:dirty-job"' "$home/state/.wake-queue" | wc -l | tr -d ' ')" \
    "repeat sweep must not queue a second refusal wake"

  # Once cleaned, next sweep clears dirty-job and queues one auto-cleared notice.
  git -C "$home/wts/dirty-job" checkout -- tracked.txt
  rm -f "$home/wts/dirty-job/extra.txt"
  reason=$(
    export PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
      FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
      FM_CREW_STATE_BIN="$home/fakebin/fm-crew-state.sh"
    # shellcheck source=/dev/null
    . "$WATCH"
    progress_orphans_enqueue || exit $?
    printf '%s\n' "$PROGRESS_ORPHAN_REASON"
  ) || fail "cleaning dirty-job must report its auto-clear notice"
  assert_equals "check: auto-cleared dirty-job: paused-no-session" "$reason" \
    "cleaning dirty-job must emit one line naming the worker and why"
  assert_absent "$home/state/dirty-job.meta" "cleaned job must now be cleared"
  assert_absent "$home/state/.auto-clear-refused-dirty-job" "refusal marker must clear on success"

  pass "clear: dirty work refuses once without discarding and failed live-session reads do nothing"
}

test_heartbeat_clears_paused_jobs_and_notifies_mate() {
  local home out pid i sha show
  home=$(setup_clear_home hb-auto-clear)
  add_clear_task "$home" quiet-paused ship local-only fm/quiet-paused "paused [at=$OLD]: parked for later"
  commit_in_wt "$home/wts/quiet-paused" work.txt v1 "saved work"
  sha=$(git -C "$home/wts/quiet-paused" rev-parse HEAD)

  out="$home/watch.out"
  start_heartbeat_watcher "$home" "$out"
  pid=$!
  i=0
  while [ "$i" -lt 300 ]; do
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.1
    i=$((i + 1))
  done
  if kill -0 "$pid" 2>/dev/null; then
    reap "$pid"
    fail "heartbeat did not wake with the auto-cleared notice"
  fi
  wait "$pid" 2>/dev/null || true

  assert_absent "$home/state/quiet-paused.meta" "heartbeat must clear dead-session paused job automatically"
  assert_equals "$sha" "$(git -C "$home/projects/demo" rev-parse refs/heads/fm/quiet-paused)" \
    "heartbeat auto-clear must keep the branch"
  assert_present "$home/data/quiet-paused/status.log" "heartbeat auto-clear must archive status log"
  assert_present "$home/data/quiet-paused/resume.md" "heartbeat auto-clear must write resume notes"
  show=$(FM_HOME="$home" FM_DATA_OVERRIDE="$home/data" "$ROOT/bin/fm-tasks-axi.sh" show quiet-paused --full)
  assert_contains "$show" "state: queued" "heartbeat auto-clear must return item to Queued"
  assert_contains "$show" "held: no" "heartbeat auto-clear must end the closed worker's own pause"
  assert_grep "reason: parked for later" "$home/data/quiet-paused/resume.md" "heartbeat auto-clear must keep pause reason"
  assert_equals "check: auto-cleared quiet-paused: paused-no-session" "$(cat "$out")" \
    "heartbeat auto-clear must wake the mate with one line naming the worker and why"
  assert_grep '	check	auto-cleared:quiet-paused	check: auto-cleared quiet-paused: paused-no-session' \
    "$home/state/.wake-queue" "heartbeat auto-clear must queue the one-line notice"
  pass "heartbeat: clears dead-session paused work automatically and gives the mate a one-line notice"
}

# --- stall recovery -----------------------------------------------------------

# A home with no config/progress-sweep: recovery needs no switch. Its worker
# <id> was last active two hours ago; fake relaunch and process-tree readers
# answer FM_FAKE_RELAUNCH_RC and FM_FAKE_RUNNING_FILE.
make_stall_home() {  # <name>
  local home
  home=$(MAKE_HOME_SWITCH=off make_home "$1")
  cat > "$home/fakebin/fm-control.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_HOME/relaunches"
[ -s "${4:-}" ] || exit 9
[ -z "${FM_FAKE_RELAUNCH_RUN:-}" ] || eval "$FM_FAKE_RELAUNCH_RUN"
exit "${FM_FAKE_RELAUNCH_RC:-0}"
SH
  cat > "$home/fakebin/fm-idle-exit.sh" <<'SH'
#!/usr/bin/env bash
[ "$1" = running ] || exit 2
[ "${FM_FAKE_RUNNING_FILE:-}" != unreadable ] || exit 2
[ -z "${FM_FAKE_RUNNING_FILE:-}" ] || cat "$FM_FAKE_RUNNING_FILE"
SH
  cat > "$home/fakebin/gh" <<'SH'
#!/usr/bin/env bash
[ "${FM_FAKE_CHECKS_RUNNING:-0}" != down ] || exit 1
printf '%s\n' "${FM_FAKE_CHECKS_RUNNING:-0}"
SH
  chmod +x "$home/fakebin/fm-control.sh" "$home/fakebin/fm-idle-exit.sh" "$home/fakebin/gh"
  mkdir -p "$home/user/.claude/projects"
  printf '%s\n' "$home"
}

# A live Claude worker in pane <pane> whose worktree, transcript, and records
# are all two hours old.
add_quiet_worker() {  # <home> <id> <pane> <status-line> [meta kv...]
  local home=$1 id=$2 pane=$3 line=$4 wt slug
  shift 4
  wt="$home/wts/$id"
  slug=$(printf '%s' "$wt" | LC_ALL=C tr -c 'A-Za-z0-9' '-')
  mkdir -p "$wt" "$home/user/.claude/projects/$slug"
  printf 'x\n' > "$wt/file"
  printf '{}\n' > "$home/user/.claude/projects/$slug/s.jsonl"
  fm_touch_epoch "$OLD" "$wt/file"
  fm_touch_epoch "$OLD" "$home/user/.claude/projects/$slug/s.jsonl"
  add_inflight "$home" "$id" "$pane" "$line" harness=claude "worktree=$wt" "$@"
}

recover() {  # <home> [env...]
  local home=$1
  shift
  env -u CLAUDE_CONFIG_DIR PATH="$home/fakebin:$PATH" HOME="$home/user" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_CREW_STATE_BIN="$home/fakebin/fm-crew-state.sh" \
    FM_STALL_CONTROL_BIN="$home/fakebin/fm-control.sh" \
    FM_STALL_IDLE_EXIT_BIN="$home/fakebin/fm-idle-exit.sh" "$@" "$SWEEP" --recover \
    || fail "recovery pass failed"
}

recover_twice() { recover "$@"; recover "$@"; }

stall_field() {  # <home> <id> <key>
  sed -n "s/^$3=//p" "$1/state/$2.stall" 2>/dev/null
}

relaunch_count() { [ -f "$1/relaunches" ] || { echo 0; return; }; grep -c . "$1/relaunches"; }

# Age the records a relaunch left behind, as if the time had passed.
age_restart() {  # <home> <id>
  age_anchors "$1" "$2"
  fm_touch_epoch "$(( $(date +%s) - 5400 ))" "$1/state/$2.stall"
}

test_recover_restarts_a_gone_session_once_then_records_stalled() {
  local home out
  home=$(make_stall_home stall-gone)
  add_quiet_worker "$home" gone %91 "working [at=$OLD]: building"
  recover "$home"
  assert_equals watching "$(stall_field "$home" gone phase)" "one sighting must not restart"
  assert_equals 0 "$(relaunch_count "$home")" "one sighting must not restart"
  recover "$home"
  assert_equals 1 "$(relaunch_count "$home")" "a second sighting must restart once"
  assert_contains "$(cat "$home/relaunches")" "gone relaunch --note-file" "the restart must use the control relaunch with a note"
  assert_equals restarted "$(stall_field "$home" gone phase)" "a successful restart must be recorded"
  assert_equals session-gone "$(stall_field "$home" gone reason)" "the reason must be recorded"
  age_restart "$home" gone
  recover_twice "$home"
  assert_equals 1 "$(relaunch_count "$home")" "a second stall must not restart again"
  assert_equals stalled "$(stall_field "$home" gone phase)" "a second stall must be recorded"
  assert_equals no-progress-after-restart "$(stall_field "$home" gone outcome)" "the outcome must be recorded"
  assert_equals "$OLD" "$(stall_field "$home" gone since)" "since must keep the original stall time"
  [ -n "$(stall_field "$home" gone restarted_at)" ] || fail "the restart time must be recorded"

  out=$(recover_tick "$home")
  assert_contains "$out" "check: stalled gone: session-gone" "a new stall must notify"
  assert_grep "stalled:gone" "$home/state/.wake-queue" "a new stall must queue a wake"
  out=$(recover_tick "$home")
  assert_equals "" "$out" "a stall must notify only once"
  printf 'working [at=%s]: moving\n' "$(date +%s)" >> "$home/state/gone.status"
  fm_touch_epoch "$(( $(date +%s) + 2 ))" "$home/state/gone.status"
  recover "$home"
  assert_absent "$home/state/gone.stall" "new progress must clear the record"
  pass "recover: a gone session is restarted once, then recorded stalled with one notice, and cleared by progress"
}

# The tick, with its detached pass run in the foreground.
recover_tick() {  # <home>
  local home=$1
  env PATH="$home/fakebin:$PATH" HOME="$home/user" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_CREW_STATE_BIN="$home/fakebin/fm-crew-state.sh" FM_STALL_INLINE=1 \
    FM_STALL_CONTROL_BIN="$home/fakebin/fm-control.sh" \
    FM_STALL_IDLE_EXIT_BIN="$home/fakebin/fm-idle-exit.sh" "$SWEEP" --recover-tick
}

test_recover_restarts_a_silent_live_worker() {
  local home
  home=$(make_stall_home stall-silent)
  add_quiet_worker "$home" hung %91 "working [at=$OLD]: calling the network"
  recover_twice "$home" FM_FAKE_LIVE_PANES=%91
  assert_equals 1 "$(relaunch_count "$home")" "a silent live worker must be restarted"
  assert_equals no-progress "$(stall_field "$home" hung reason)" "the reason must be recorded"

  home=$(make_stall_home stall-ended-wait)
  add_quiet_worker "$home" lostjob %91 "paused [wait=job] [at=$OLD]: tests running"
  recover_twice "$home" FM_FAKE_LIVE_PANES=%91
  assert_equals wait-ended "$(stall_field "$home" lostjob reason)" "a job wait with nothing running must be a stall"
  assert_equals 1 "$(relaunch_count "$home")" "a job wait with nothing running must be restarted"
  pass "recover: a silent live worker and a job wait whose job is gone are restarted"
}

# Each case is a live or dead worker that must never be restarted or recorded.
assert_left_alone() {  # <home> <id> <why> [env...]
  local home=$1 id=$2 why=$3
  shift 3
  recover_twice "$home" "$@"
  assert_equals 0 "$(relaunch_count "$home")" "$why must not be restarted"
  assert_absent "$home/state/$id.stall" "$why must not be recorded"
}

test_recover_leaves_real_waits_and_stops_alone() {
  local home slug sleeper
  home=$(make_stall_home stall-waits)
  add_quiet_worker "$home" w %91 "working [at=$OLD]: thinking"
  slug=$(printf '%s' "$home/wts/w" | LC_ALL=C tr -c 'A-Za-z0-9' '-')
  touch "$home/user/.claude/projects/$slug/s.jsonl"
  assert_left_alone "$home" w "a long turn that still writes its transcript" FM_FAKE_LIVE_PANES=%91
  fm_touch_epoch "$OLD" "$home/user/.claude/projects/$slug/s.jsonl"
  touch "$home/wts/w/file"
  assert_left_alone "$home" w "a worker writing files" FM_FAKE_LIVE_PANES=%91
  fm_touch_epoch "$OLD" "$home/wts/w/file"
  assert_left_alone "$home" w "a worker with an active validation run" FM_FAKE_LIVE_PANES=%91 \
    "FM_FAKE_CREW_STATE_w=state: working · source: run-step · tests"
  assert_left_alone "$home" w "an unreadable session" FM_FAKE_INVENTORY_DOWN=1
  assert_left_alone "$home" w "recovery turned off" FM_STALL_SECS=0

  # A queue client: a real process whose script is named local-queue.
  printf 'sleep 60\n:\n' > "$home/local-queue"
  bash "$home/local-queue" & sleeper=$!
  printf '%s bash\n' "$sleeper" > "$home/running"
  assert_left_alone "$home" w "a worker queued for a test slot" FM_FAKE_LIVE_PANES=%91 "FM_STALL_WAIT_COMMANDS=no-mistakes local-queue" "FM_FAKE_RUNNING_FILE=$home/running"
  mv "$home/local-queue" "$home/other-job"
  printf 'paused [wait=job] [at=%s]: tests running\n' "$OLD" >> "$home/state/w.status"
  age_anchors "$home" w
  assert_left_alone "$home" w "a job wait whose process is alive" FM_FAKE_LIVE_PANES=%91 "FM_FAKE_RUNNING_FILE=$home/running"
  pkill -P "$sleeper" 2>/dev/null || true
  reap "$sleeper"

  printf 'paused [at=%s]: upstream release, until 2099-01-01T00:00Z\n' "$OLD" >> "$home/state/w.status"
  age_anchors "$home" w
  assert_left_alone "$home" w "a dated pause"
  printf 'needs-decision [key=route] [at=%s]: which route\n' "$OLD" >> "$home/state/w.status"
  age_anchors "$home" w
  assert_left_alone "$home" w "an open question"
  printf 'resolved [key=route] [at=%s]: ok\nworking [at=%s]: on it\n' "$OLD" "$OLD" >> "$home/state/w.status"
  age_anchors "$home" w
  : > "$home/state/w.control-parked"
  assert_left_alone "$home" w "a deliberately stopped worker"
  rm -f "$home/state/w.control-parked"
  axi "$home" hold w --kind external --reason "upstream" --until 2099-01-01
  assert_left_alone "$home" w "a held item"
  pass "recover: real waits, active work, deliberate stops, and holds are never restarted"
}

test_recover_restarts_a_worker_that_survived_a_stop_hold() {
  local home
  home=$(make_stall_home stall-survivor)
  add_quiet_worker "$home" w %91 "working [at=$OLD]: building"
  printf 'parked_at=1 outcome=unconfirmed hold=estate\n' > "$home/state/w.control-parked"
  recover_twice "$home"
  assert_equals 1 "$(relaunch_count "$home")" "a worker whose stop was never confirmed must be restarted"
  pass "recover: an unconfirmed stop does not keep a stalled worker from recovery"
}

test_recover_reads_github_checks() {
  local home
  home=$(make_stall_home stall-checks)
  add_quiet_worker "$home" pr %91 "working [at=$OLD]: watching the PR" pr=https://github.com/example/demo/pull/7
  assert_left_alone "$home" pr "a worker whose PR check is running" FM_FAKE_LIVE_PANES=%91 FM_FAKE_CHECKS_RUNNING=1
  assert_left_alone "$home" pr "a worker whose PR cannot be read" FM_FAKE_LIVE_PANES=%91 FM_FAKE_CHECKS_RUNNING=down
  recover_twice "$home" FM_FAKE_LIVE_PANES=%91 FM_FAKE_CHECKS_RUNNING=0
  assert_equals 1 "$(relaunch_count "$home")" "a silent worker with settled checks must be restarted"
  pass "recover: a running GitHub check is a wait, and settled checks are not"
}

test_recover_limits_failures_and_unprovable_silence() {
  local home
  home=$(make_stall_home stall-limit)
  add_quiet_worker "$home" lim %91 "working [at=$OLD]: building"
  recover_twice "$home" FM_FAKE_RELAUNCH_RC=75
  assert_equals deferred "$(stall_field "$home" lim phase)" "a restart refused by a limit is not a failed restart"
  recover "$home" FM_FAKE_RELAUNCH_RC=1
  assert_equals 2 "$(relaunch_count "$home")" "a deferred restart must be tried again"
  assert_equals stalled "$(stall_field "$home" lim phase)" "a failed restart must be recorded"
  assert_equals restart-failed "$(stall_field "$home" lim outcome)" "a failed restart must say so"
  recover_twice "$home"
  assert_equals 2 "$(relaunch_count "$home")" "a failed restart must not be repeated"

  home=$(make_stall_home stall-unprovable)
  add_quiet_worker "$home" tree %91 "working [at=$OLD]: building"
  recover_twice "$home" FM_FAKE_LIVE_PANES=%91 FM_FAKE_RUNNING_FILE=unreadable
  assert_equals 0 "$(relaunch_count "$home")" "an unreadable process tree must not be restarted"
  assert_equals restart-unsafe "$(stall_field "$home" tree outcome)" "an unreadable process tree must be flagged"

  home=$(make_stall_home stall-midturn)
  add_quiet_worker "$home" turn %91 "working [at=$OLD]: building" harness=codex
  recover_twice "$home" FM_FAKE_LIVE_PANES=%91
  assert_equals 0 "$(relaunch_count "$home")" "a turn that leaves no record must not be restarted"
  assert_equals restart-unsafe "$(stall_field "$home" turn outcome)" "a turn that leaves no record must be flagged"
  pass "recover: limits defer, failures and unprovable silence are flagged without repeated restarts"
}

test_recover_leaves_a_stop_hold_alone() {
  local home out
  home=$(make_stall_home stall-hold)
  add_quiet_worker "$home" gone %91 "working [at=$OLD]: building"
  add_quiet_worker "$home" hung %92 "working [at=$OLD]: calling the network"
  write_hold "$home" stop '[]'
  assert_left_alone "$home" gone "a dead worker under a stop hold" FM_FAKE_LIVE_PANES=%92
  assert_left_alone "$home" hung "a live worker under a stop hold" FM_FAKE_LIVE_PANES=%92
  printf 'phase=stalled\nreason=session-gone\nsince=%s\noutcome=restart-failed\n' "$OLD" > "$home/state/gone.stall"
  out=$(recover_tick "$home")
  assert_equals "" "$out" "a held worker must not be announced as stalled"

  write_hold "$home" finish '[]'
  recover_twice "$home" FM_FAKE_LIVE_PANES=%92
  assert_equals 2 "$(relaunch_count "$home")" "a finish hold restarts stalled workers as before"
  pass "recover: a stop hold covers every unfinished worker; a finish hold changes nothing"
}

test_recover_does_not_restart_a_gone_session_behind_an_undated_pause() {
  local home out
  home=$(make_stall_home stall-gone-wait)
  add_quiet_worker "$home" gone %91 "paused [at=$OLD]: waiting for the upstream release"
  recover_twice "$home"
  assert_equals 0 "$(relaunch_count "$home")" "a declared wait must not be restarted"
  assert_equals stalled "$(stall_field "$home" gone phase)" "the gone session must be recorded"
  assert_equals session-gone "$(stall_field "$home" gone reason)" "the reason must be recorded"
  assert_equals not-restarted-declared-wait "$(stall_field "$home" gone outcome)" "the outcome must name the wait"
  out=$(recover_tick "$home")
  assert_contains "$out" "check: stalled gone: session-gone" "the record must notify"
  out=$(recover_tick "$home")
  assert_equals "" "$out" "the record must notify only once"

  home=$(make_stall_home stall-gone-passed)
  add_quiet_worker "$home" late %91 "paused [at=$OLD]: upstream release, until 2000-01-01T00:00Z"
  recover_twice "$home"
  assert_equals 1 "$(relaunch_count "$home")" "a passed pause date no longer waits"

  home=$(make_stall_home stall-gone-switch)
  add_quiet_worker "$home" swept %91 "paused [at=$OLD]: waiting for the upstream release"
  : > "$home/config/progress-sweep"
  assert_left_alone "$home" swept "a paused dead session that --clear owns"
  pass "recover: a gone session behind an undated pause is recorded once, never restarted"
}

# --- compaction working room ----------------------------------------------------

# A transcript of compactions, each argument <preTokens>:<context after it>.
# Every compaction is followed by a side-chain call and an empty call, which
# must not count, before the first main-thread call.
write_compactions() {  # <file> <trigger> <pre>:<after>...
  local file=$1 trigger=$2 pair
  shift 2
  for pair in "$@"; do
    printf '{"type":"system","subtype":"compact_boundary","compactMetadata":{"trigger":"%s","preTokens":%s}}\n' "$trigger" "${pair%%:*}"
    printf '{"isSidechain":true,"message":{"usage":{"input_tokens":5}}}\n'
    printf '{"isSidechain":false,"message":{"usage":{"input_tokens":0}}}\n'
    printf '{"type":"user","toolUseResult":{"usage":{"input_tokens":5}}}\n'
    printf '{"isSidechain":false,"message":{"usage":{"input_tokens":1,"cache_read_input_tokens":%s,"cache_creation_input_tokens":0}}}\n' "$((${pair##*:} - 1))"
    printf '{"isSidechain":false,"message":{"usage":{"input_tokens":160000}}}\n'
  done >> "$file"
}

compact_rooms() {  # <home> [env...]
  local home=$1
  shift
  env -u CLAUDE_CONFIG_DIR HOME="$home/user" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    "$@" "$ROOT/bin/fm-compact-room.sh"
}

transcript_dir() {  # <home> <id>
  printf '%s/user/.claude/projects/%s\n' "$1" "$(printf '%s' "$1/wts/$2" | LC_ALL=C tr -c 'A-Za-z0-9' '-')"
}

test_compact_room_measures_the_last_three_compactions() {
  local home out dir sid=11111111-2222-3333-4444-555555555555
  home=$(make_stall_home compact-measure)
  add_quiet_worker "$home" tight %91 "working: building"
  add_quiet_worker "$home" onebig %92 "working: building"
  add_quiet_worker "$home" few %93 "working: building"
  add_quiet_worker "$home" manual %94 "working: building"
  add_quiet_worker "$home" mate %95 "working: idle" kind=secondmate "home=$home/wts/mate"
  # A pinned task's transcripts live only in the store its record names.
  add_quiet_worker "$home" pinned %96 "working: building" "account=$home/store"
  dir="$home/store/projects/$(basename "$(transcript_dir "$home" pinned)")"
  mkdir -p "$dir"
  write_compactions "$dir/p.jsonl" auto 167000:140000 167000:140000 167000:140000 167000:140000
  fm_touch_epoch "$OLD" "$(transcript_dir "$home" pinned)/s.jsonl"
  # Old rooms were ample; the last three are 40000, 30000, and 35000.
  write_compactions "$(transcript_dir "$home" tight)/s.jsonl" auto \
    167000:50000 167000:127000 167000:137000 167000:132000 167000:130000
  # One large read leaves one small room among three.
  write_compactions "$(transcript_dir "$home" onebig)/s.jsonl" auto \
    167000:60000 167000:150000 167000:60000 167000:60000
  write_compactions "$(transcript_dir "$home" few)/s.jsonl" auto 167000:140000 167000:140000 167000:140000
  write_compactions "$(transcript_dir "$home" manual)/s.jsonl" manual \
    100000:90000 100000:90000 100000:90000 100000:90000
  # The session a secondmate home's lock records wins over a newer transcript.
  dir=$(transcript_dir "$home" mate)
  mkdir -p "$home/wts/mate/state"
  printf '%s\n' "$sid" > "$home/wts/mate/state/.lock-session"
  write_compactions "$dir/$sid.jsonl" auto 167000:140000 167000:140000 167000:140000 167000:140000
  write_compactions "$dir/newer.jsonl" auto 267000:140000 267000:140000 267000:140000 267000:140000
  fm_touch_epoch "$OLD" "$dir/$sid.jsonl"

  out=$(compact_rooms "$home") || fail "measuring failed: $out"
  assert_equals "low	mate	$sid	27000
low	pinned	p	27000
low	tight	s	35000
ok	onebig	s	107000" "$(printf '%s\n' "$out" | LC_ALL=C sort)" \
    "only sessions with three measurable rooms get a verdict, on their median room"

  # A tail that starts inside a line still measures; one too short to hold four
  # compactions gives no verdict.
  out=$(compact_rooms "$home" FM_COMPACT_ROOM_TAIL_BYTES=2300)
  assert_contains "$out" "low	tight	s	35000" "a cut first line must not stop the measurement"
  out=$(compact_rooms "$home" FM_COMPACT_ROOM_TAIL_BYTES=1000)
  assert_equals "" "$out" "only the tail of a transcript may be read"
  pass "compact room: the median of the last three rooms decides, from the current session's tail"
}

compact_room_tick() {  # <home>
  (
    unset CLAUDE_CONFIG_DIR
    export HOME="$1/user" FM_HOME="$1" FM_STATE_OVERRIDE="$1/state"
    # shellcheck source=/dev/null
    . "$WATCH"
    compact_room_enqueue
    printf '%s' "$COMPACT_ROOM_REASON"
  )
}

test_compact_room_reports_once_per_session_until_it_recovers() {
  local home out dir
  home=$(make_stall_home compact-report)
  add_quiet_worker "$home" tight %91 "working: building"
  dir=$(transcript_dir "$home" tight)
  write_compactions "$dir/s.jsonl" auto 167000:140000 167000:140000 167000:140000 167000:140000
  out=$(compact_room_tick "$home")
  assert_contains "$out" "check: compact-room tight: Claude session s " "the report must name the task and session"
  assert_contains "$out" "about 27000 tokens" "the report must name the room"
  assert_grep "compact-room:tight" "$home/state/.wake-queue" "the report must be queued"
  assert_equals "" "$(compact_room_tick "$home")" "an unchanged session must be reported once"

  write_compactions "$dir/s.jsonl" auto 267000:140000 267000:140000 267000:140000
  assert_equals "" "$(compact_room_tick "$home")" "a recovered session is not reported"
  assert_absent "$home/state/.compact-room-tight" "recovery must clear the record"
  write_compactions "$dir/s.jsonl" auto 167000:140000 167000:140000 167000:140000
  assert_contains "$(compact_room_tick "$home")" "Claude session s " "a session that shrinks again is reported again"

  fm_touch_epoch "$OLD" "$dir/s.jsonl"
  write_compactions "$dir/next.jsonl" auto 167000:140000 167000:140000 167000:140000 167000:140000
  assert_contains "$(compact_room_tick "$home")" "Claude session next " "a new session is reported on its own"
  pass "compact room: the watcher reports a session once until it recovers"
}

test_compact_room_rings_from_the_check_sweep() {
  local home out pid i
  home=$(make_stall_home compact-watch)
  add_quiet_worker "$home" tight %91 "working: building"
  write_compactions "$(transcript_dir "$home" tight)/s.jsonl" auto \
    167000:140000 167000:140000 167000:140000 167000:140000
  settle_status_history "$home"
  out="$home/watch.out"
  fm_test_track_watcher_state "$home/state"
  env -u CLAUDE_CONFIG_DIR PATH="$home/fakebin:$PATH" HOME="$home/user" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_CREW_STATE_BIN="$home/fakebin/fm-crew-state.sh" \
    FM_FAKE_LIVE_PANES=%91 FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=1 FM_HEARTBEAT=999999 \
    FM_SECONDMATE_LIVENESS_SECS=99999999 FM_STALL_SECS=0 "$WATCH" > "$out" 2>/dev/null &
  pid=$!
  i=0
  while [ "$i" -lt 300 ] && kill -0 "$pid" 2>/dev/null; do sleep 0.1; i=$((i + 1)); done
  kill -0 "$pid" 2>/dev/null && { reap "$pid"; fail "the check sweep did not report the tight session"; }
  wait "$pid" 2>/dev/null || true
  assert_contains "$(cat "$out")" "check: compact-room tight:" "the check sweep must ring for a tight session"
  pass "compact room: the watcher's check sweep rings for a tight session"
}

fm_test_run \
  test_compact_room_measures_the_last_three_compactions \
  test_compact_room_reports_once_per_session_until_it_recovers \
  test_compact_room_rings_from_the_check_sweep \
  test_sweep_flags_oct31_dead_worker_and_unlanded_work \
  test_sweep_paused_held_blocked_rows_have_reasons \
  test_sweep_parked_hold_is_typed_reason_and_not_ready \
  test_sweep_flags_finished_kept_ship_and_skips_active_waits \
  test_sweep_grace_and_live_worker_reasons \
  test_sweep_finished_and_unanswered_live_workers \
  test_sweep_worker_exited_to_shell_is_an_orphan \
  test_sweep_unanswered_or_stopped_work_is_an_orphan \
  test_sweep_unreadable_endpoint_is_not_a_dead_worker \
  test_sweep_quoted_comma_values_are_read_whole \
  test_sweep_large_backlog_is_bounded \
  test_sweep_queued_and_out_of_scope_rows \
  test_sweep_queued_idea_waits_for_approval \
  test_sweep_estate_hold_is_a_reason \
  test_clear_keeps_the_worker_a_stop_hold_ended \
  test_sweep_without_a_readable_plan_is_unchanged \
  test_sweep_asks_the_plan_once_for_many_rows \
  test_sweep_ignores_ready_public_followups \
  test_sweep_unquotes_numeric_and_boolean_ids \
  test_sweep_full_lane_capacity_is_a_reason \
  test_sweep_undeterminable_lane_capacity_still_orphans \
  test_heartbeat_wakes_on_oct31_orphan \
  test_heartbeat_requeue_skips_unacknowledged_orphan \
  test_heartbeat_absorbs_paused_held_blocked_rows \
  test_heartbeat_bounds_a_hung_sweep \
  test_heartbeat_sweep_is_off_without_the_switch \
  test_clear_paused_jobs_and_respects_exclusions \
  test_clear_scout_before_report_and_detached_commits \
  test_clear_ends_only_the_closed_workers_own_pause \
  test_clear_tells_the_plan_about_jobs_parked_before \
  test_clear_record_without_backlog_item_creates_parked_row \
  test_clear_retries_refused_merged_job_once_proof_holds \
  test_clear_spares_post_merge_working_and_waiting \
  test_clear_post_merge_done_ended_dead_mid_work_and_notice \
  test_clear_spares_busy_live_and_reports_dead_before_marker \
  test_clear_merged_live_worker_is_never_offered_for_landing \
  test_clear_merged_removal_table_harnesses_and_stops \
  test_heartbeat_reports_removals_of_a_cut_off_sweep \
  test_merge_watch_spares_working_worker \
  test_clear_dirty_refusal_reports_once_and_failed_session_read_does_nothing \
  test_heartbeat_clears_paused_jobs_and_notifies_mate \
  test_recover_restarts_a_gone_session_once_then_records_stalled \
  test_recover_restarts_a_silent_live_worker \
  test_recover_leaves_real_waits_and_stops_alone \
  test_recover_restarts_a_worker_that_survived_a_stop_hold \
  test_recover_reads_github_checks \
  test_recover_limits_failures_and_unprovable_silence \
  test_recover_leaves_a_stop_hold_alone \
  test_recover_does_not_restart_a_gone_session_behind_an_undated_pause
