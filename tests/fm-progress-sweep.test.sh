#!/usr/bin/env bash
# Behavior tests for the orphaned-work sweep (bin/fm-progress-sweep.sh) and its
# consumer, the watcher heartbeat (bin/fm-watch.sh), which runs the sweep only
# in a home with the opt-in config/progress-sweep presence flag.
#
# The anchor case replays the 31 October stall: an In-flight row whose worker
# had died and a finished row nobody landed, with no blocker, hold, or wait.
# It must raise a wake. A paused, a held, and a blocked row must each stay
# silent.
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
    for p in ${FM_FAKE_LIVE_PANES:-}; do printf '%s\n' "$p"; done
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
  axi "$1" hold gate --kind external --reason "upstream release"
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
  out=$(run_sweep "$home") || fail "sweep failed: $out"
  assert_equals "progressing paused" "$(row_of "$out" waiting)" "a declared paused wait is a typed reason"
  assert_equals "progressing hold-captain" "$(row_of "$out" held)" "an active captain hold is a typed reason"
  assert_equals "progressing blocked-by" "$(row_of "$out" blocked)" "an open blocked-by edge is a typed reason"
  assert_not_contains "$out" "orphan" "no row in the quiet home may be an orphan"
  pass "sweep: a paused, a held, and a blocked row each carry a typed reason"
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
  out=$(run_sweep "$home") || fail "sweep failed: $out"
  assert_equals "progressing hold-parked" "$(row_of "$out" inflight-paused)" \
    "a paused In-flight row must carry the typed reason hold-parked"
  assert_equals "" "$(row_of "$out" queued-paused)" "a paused Queued row must not be reported as an orphan"
  assert_equals "" "$(row_of "$out" queued-dated-paused)" "a dated paused Queued row must not be reported as an orphan"
  assert_not_contains "$out" "orphan" "no paused row may be reported as an orphan"
  pass "sweep: a parked hold carries the typed reason hold-parked and is not dispatched as ready work"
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

  # Finished ship with a planned next step date (--until) -> progressing hold-parked.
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

  out=$(run_sweep "$home" \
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
    "a ship with a dated planned next step must stay progressing hold-parked"
  assert_equals "progressing hold-parked" "$(row_of "$out" open-call)" \
    "a ship with an open decision must stay progressing hold-parked"

  pass "sweep: finished kept ships are flagged for retirement while PR review, validation, planned next steps, and open decisions stay progressing"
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
  start_heartbeat_watcher "$home" "$out"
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

fm_test_run \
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
  test_sweep_ignores_ready_public_followups \
  test_sweep_unquotes_numeric_and_boolean_ids \
  test_sweep_full_lane_capacity_is_a_reason \
  test_sweep_undeterminable_lane_capacity_still_orphans \
  test_heartbeat_wakes_on_oct31_orphan \
  test_heartbeat_requeue_skips_unacknowledged_orphan \
  test_heartbeat_absorbs_paused_held_blocked_rows \
  test_heartbeat_bounds_a_hung_sweep \
  test_heartbeat_sweep_is_off_without_the_switch
