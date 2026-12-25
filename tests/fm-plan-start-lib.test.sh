#!/usr/bin/env bash
# Behavior tests for the Plan approval check in the shared start path
# (bin/fm-plan-start-lib.sh, called by bin/fm-spawn.sh before any endpoint,
# worktree, or record exists):
#   allowed    the Plan's may_start:true starts the task exactly as before.
#   refused    may_start:false refuses with the reason, leaves the item
#              queued, publishes no record, and records the refusal.
#   skipped    every answer the check cannot give - an item the Plan does not
#              hold, a home the Plan does not list, an item another home
#              holds, a work-axi build without may-start, an absent work-axi,
#              a failed call - starts the task as before and records the skip.
# Only an item this home holds in the Plan is honoured: the home's registered
# label and the item's owning home are compared through the Plan's records.
# The Plan itself is faked with a stand-in work-axi: the real store command is
# being built beside this check, and the check's contract is the JSON answer.
set -u

# shellcheck source=tests/lib.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

SPAWN="$ROOT/bin/fm-spawn.sh"
TMP_ROOT=$(fm_test_tmproot fm-plan-start)
# The fixture helpers call tasks-axi directly, and tasks-axi reads a
# .tasks.toml from its working directory. Run from the scratch root so an
# operator override in the checkout cannot redirect those calls.
cd "$TMP_ROOT" || exit 1

command -v tasks-axi >/dev/null 2>&1 || {
  printf 'ok - skipped (tasks-axi is not installed; the backlog fixture needs it)\n'
  exit 0
}
command -v jq >/dev/null 2>&1 || {
  printf 'ok - skipped (jq is not installed; the Plan check needs it)\n'
  exit 0
}

# --- fixture ----------------------------------------------------------------

# A home with a real markdown backlog, a real project clone with an origin, a
# pooled worktree, and stubs for every tool the spawn path shells out to.
# Same shape as tests/fm-backlog-atomicity.test.sh's make_home.
make_home() {  # <name> <task-id>; prints the case directory
  local name=$1 id=$2 case_dir home fakebin
  case_dir="$TMP_ROOT/$name"
  home="$case_dir/home"
  fakebin=$(fm_fakebin "$case_dir")
  mkdir -p "$home/state" "$home/config" "$home/data" "$home/projects"
  touch "$home/state/.last-watcher-beat"
  printf '%s\n' claude > "$home/config/crew-harness"
  # The Plan's own records: a Quarterdeck config listing this home under its
  # registered label, an existing store file, and the item's owning home. The
  # label and the owning home must agree for an answer to be honoured.
  mkdir -p "$case_dir/qd"
  printf '{"fleetHomes": ["Main=%s/home"]}\n' "$case_dir" > "$case_dir/qd/config.json"
  : > "$case_dir/work-store.sqlite"
  printf '%s\n' '{"home":{"name":"Main"}}' > "$case_dir/item.json"
  printf '%s\n' '# Backlog' '' '## In flight' '' '## Queued' '' '## Done' \
    > "$home/data/backlog.md"
  cat > "$home/.tasks.toml" <<'EOF'
backend = "markdown"

[markdown]
path = "data/backlog.md"
EOF
  mkdir -p "$home/data/$id"
  cat > "$home/data/$id/brief.md" <<EOF
# Task
## Captain's intent
Exercise the Plan approval check for $id.

## Firstmate spec
Verify the start-path check.

# Definition of done
Delivery contract: mode=no-mistakes
EOF

  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
window_file="$(dirname "$0")/.spawn-window"
case "$*" in
  *"#{pane_current_path}"*) printf '%s\n' "${FM_FAKE_PANE_PATH:-}"; exit 0 ;;
  # A shell foreground command: the endpoint reads agent-free, which is what
  # lets a relaunch case adopt it.
  *"#{pane_current_command}"*) printf 'zsh\n'; exit 0 ;;
esac
case "${1:-}" in
  display-message) printf 'firstmate\n'; exit 0 ;;
  list-windows) [ ! -s "$window_file" ] || cat "$window_file"; exit 0 ;;
  new-window)
    name=
    previous=
    for arg in "$@"; do
      [ "$previous" = -n ] && name=$arg
      previous=$arg
    done
    grep -Fqx -- "$name" "$window_file" 2>/dev/null || printf '%s\n' "$name" >> "$window_file"
    exit 0 ;;
  kill-window)
    target=
    previous=
    for arg in "$@"; do
      [ "$previous" = -t ] && target=$arg
      previous=$arg
    done
    target=${target##*:}
    target=${target#=}
    grep -Fvx -- "$target" "$window_file" 2>/dev/null > "$window_file.tmp" || true
    mv "$window_file.tmp" "$window_file"
    exit 0 ;;
esac
exit 0
SH
  chmod +x "$fakebin/tmux"
  fm_fake_exit0 "$fakebin" treehouse gh gh-axi no-mistakes

  fm_git_init_commit "$case_dir/project"
  fm_git_add_origin "$case_dir/project" "$case_dir/project.origin.git"
  git -C "$case_dir/project" worktree add --quiet -b pooled "$case_dir/wt"

  printf '%s\n' "$case_dir"
}

home_of() { printf '%s/home\n' "$1"; }
backlog_of() { printf '%s/home/data/backlog.md\n' "$1"; }
record_of() { printf '%s/home/state/plan-start-checks.jsonl\n' "$1"; }

add_item() {  # <case-dir> <id>
  tasks-axi add "$2" "item for $2" --kind ship --file "$(backlog_of "$1")" >/dev/null
}

start_item() {  # <case-dir> <id>
  tasks-axi start "$2" --file "$(backlog_of "$1")" >/dev/null
}

row_state() {  # <case-dir> <id>
  tasks-axi show "$2" --file "$(backlog_of "$1")" 2>/dev/null |
    sed -n 's/^  state: *//p' | head -1
}

# A stand-in work-axi that answers `may-start <id> --json` with the given JSON
# file and exit status, `show <id> --json` with the case's item record, and
# `wave list --all --json` with its waiting ideas, exactly as the store's
# contract promises, keeps what an `import` could read, and fails any other call.
make_work_axi_stub() {  # <case-dir> <task-id> <answer-file> [<exit>]
  local case_dir=$1 id=$2 answer=$3 rc=${4:-0}
  cat > "$case_dir/fakebin/work-axi" <<SH
#!/usr/bin/env bash
case "\$*" in
  "may-start $id --json") cat "$answer"; exit $rc ;;
  "show $id --json") cat "$case_dir/item.json" 2>/dev/null || exit 1 ;;
  "wave list --all --json") cat "$case_dir/wave.json" 2>/dev/null || exit 1 ;;
  "import "*) ls "$case_dir/home/state" > "$case_dir/seen.state"; cp "$case_dir/home/data/backlog.md" "$case_dir/seen.backlog" ;;
  *) echo "unexpected work-axi call: \$*" >&2; exit 64 ;;
esac
SH
  chmod +x "$case_dir/fakebin/work-axi"
}

run_spawn() {  # <case-dir> <args...>
  local case_dir=$1
  shift
  # A claude spawn pre-registers workspace trust in the launching user's own
  # store, so it runs against a throwaway HOME.
  mkdir -p "$case_dir/user-home"
  FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$(home_of "$case_dir")" HOME="$case_dir/user-home" \
    FM_SPAWN_NO_GUARD=1 FM_FAKE_PANE_PATH="$case_dir/wt" TMUX="fake,1,0" \
    CLAUDE_CONFIG_DIR='' \
    QUARTERDECK_HOME="$case_dir/qd" WORK_DB_PATH="$case_dir/work-store.sqlite" \
    PATH="$case_dir/fakebin:$PATH" \
    "$SPAWN" "$@" 2>&1
}

run_ship_spawn() {  # <case-dir> <id>
  local case_dir=$1 id=$2
  run_spawn "$case_dir" "$id" "$case_dir/project" --mode no-mistakes --yolo off
}

# The same spawn on a curated PATH with work-axi hidden, as when the Plan tool
# is not installed. Every other tool the path resolves stays reachable.
run_ship_spawn_sans_workaxi() {  # <case-dir> <id>
  local case_dir=$1 id=$2 sans
  sans=$(fm_test_base_path_sans "$PATH" work-axi)
  mkdir -p "$case_dir/user-home"
  FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$(home_of "$case_dir")" HOME="$case_dir/user-home" \
    FM_SPAWN_NO_GUARD=1 FM_FAKE_PANE_PATH="$case_dir/wt" TMUX="fake,1,0" \
    CLAUDE_CONFIG_DIR='' \
    QUARTERDECK_HOME="$case_dir/qd" WORK_DB_PATH="$case_dir/work-store.sqlite" \
    PATH="$case_dir/fakebin:$sans" \
    "$SPAWN" "$id" "$case_dir/project" --mode no-mistakes --yolo off 2>&1
}

# The single verdict line this suite recorded for <id>, or nothing.
record_line() {  # <case-dir> <id>
  local log
  log=$(record_of "$1")
  [ -f "$log" ] || return 0
  jq -c --arg task "$2" 'select(.task == $task)' "$log" | head -1
}

record_verdict() { jq -r '.verdict // empty' <<< "$(record_line "$1" "$2")"; }
record_reason() { jq -r '.reason // empty' <<< "$(record_line "$1" "$2")"; }

# --- cases ------------------------------------------------------------------

test_plan_allows_a_started_item() {
  local case_dir id out
  id=plan-start-allowed-b1
  case_dir=$(make_home plan-start-allowed "$id")
  add_item "$case_dir" "$id"
  printf '%s\n' '{"known":true,"may_start":true,"reason":"requested work"}' \
    > "$case_dir/answer.json"
  make_work_axi_stub "$case_dir" "$id" "$case_dir/answer.json"

  out=$(run_ship_spawn "$case_dir" "$id") || fail "allowed spawn failed: $out"
  assert_contains "$out" "spawned $id" "the Plan's yes did not report success"
  [ "$(row_state "$case_dir" "$id")" = in_flight ] \
    || fail "the allowed item did not reach In flight: $(row_state "$case_dir" "$id")"
  assert_absent "$(record_of "$case_dir")" \
    "an allowed start recorded nothing it should not have"
  fm_wait_until 15 test -e "$case_dir/seen.backlog" || fail "the spawn did not start an import"
  fm_wait_until 15 fm_plan_refresh_idle "$case_dir/home/state" || fail "the import never finished"
  assert_grep "$id.meta" "$case_dir/seen.state" "the import ran before the task record was written"
  assert_contains "$(sed -n '/^## In flight/,/^## Queued/p' "$case_dir/seen.backlog")" "$id" \
    "the import ran before the item was In flight"
  pass "the Plan's may_start:true starts the task as before, unrecorded"
}

test_plan_refusal_keeps_the_item_queued_and_recorded() {
  local case_dir id out rc=0
  id=plan-start-refused-b1
  case_dir=$(make_home plan-start-refused "$id")
  add_item "$case_dir" "$id"
  printf '%s\n' '{"known":true,"may_start":false,"reason":"waiting for the captain to approve it"}' \
    > "$case_dir/answer.json"
  make_work_axi_stub "$case_dir" "$id" "$case_dir/answer.json"

  out=$(run_ship_spawn "$case_dir" "$id") || rc=$?
  expect_code 75 "$rc" "a Plan refusal must defer with the stays-queued exit"
  assert_contains "$out" "may not start yet" "the refusal did not say the task may not start"
  assert_contains "$out" "waiting for the captain to approve it" \
    "the refusal did not carry the Plan's reason"
  [ "$(row_state "$case_dir" "$id")" = queued ] \
    || fail "the refused item left the queue: $(row_state "$case_dir" "$id")"
  assert_absent "$(home_of "$case_dir")/state/$id.meta" \
    "the refused spawn published a task record"
  assert_equals refused "$(record_verdict "$case_dir" "$id")" \
    "the refusal was not recorded as refused"
  assert_contains "$(record_reason "$case_dir" "$id")" \
    "waiting for the captain to approve it" \
    "the recorded refusal lost the Plan's reason"
  pass "the Plan's may_start:false defers the task queued with its reason recorded"
}

test_waiting_idea_is_refused() {
  local case_dir id out rc=0
  id=plan-start-wave-b1
  case_dir=$(make_home plan-start-wave "$id")
  add_item "$case_dir" "$id"
  printf '%s\n' '{"known":true,"may_start":false,"reason":"this idea waits for a yes"}' \
    > "$case_dir/answer.json"
  make_work_axi_stub "$case_dir" "$id" "$case_dir/answer.json"
  # A waiting idea is not a Plan item yet: only its wave entry names its home.
  rm -f "$case_dir/item.json"
  printf '{"ideas":[{"key":"%s","home":"Main","state":"waiting"}]}\n' "$id" \
    > "$case_dir/wave.json"

  out=$(run_ship_spawn "$case_dir" "$id") || rc=$?
  expect_code 75 "$rc" "a waiting idea must not start"
  [ "$(row_state "$case_dir" "$id")" = queued ] \
    || fail "the waiting idea left the queue: $(row_state "$case_dir" "$id")"
  assert_equals refused "$(record_verdict "$case_dir" "$id")" \
    "the waiting idea was not recorded as refused"
  pass "an idea still waiting in the Plan's wave is deferred"
}

test_unknown_item_skips_and_starts() {
  local case_dir id out
  id=plan-start-unknown-b1
  case_dir=$(make_home plan-start-unknown "$id")
  add_item "$case_dir" "$id"
  printf '%s\n' '{"known":false,"may_start":false,"reason":""}' \
    > "$case_dir/answer.json"
  make_work_axi_stub "$case_dir" "$id" "$case_dir/answer.json"

  out=$(run_ship_spawn "$case_dir" "$id") || fail "the unknown-item spawn failed: $out"
  assert_contains "$out" "spawned $id" "the unknown item did not start as before"
  [ "$(row_state "$case_dir" "$id")" = in_flight ] \
    || fail "the unknown item did not reach In flight: $(row_state "$case_dir" "$id")"
  assert_equals skipped "$(record_verdict "$case_dir" "$id")" \
    "the unknown item did not record a skipped check"
  pass "an item the Plan does not hold starts as before with the skip recorded"
}

test_old_work_axi_skips_and_starts() {
  local case_dir id out
  id=plan-start-old-build-b1
  case_dir=$(make_home plan-start-old-build "$id")
  add_item "$case_dir" "$id"
  printf '%s\n' '{"error":"unknown command may-start","help":"work-axi --help"}' \
    > "$case_dir/answer.json"
  make_work_axi_stub "$case_dir" "$id" "$case_dir/answer.json" 2

  out=$(run_ship_spawn "$case_dir" "$id") || fail "the old-build spawn failed: $out"
  assert_contains "$out" "spawned $id" "the old build did not start the task as before"
  assert_equals skipped "$(record_verdict "$case_dir" "$id")" \
    "the old build did not record a skipped check"
  assert_contains "$(record_reason "$case_dir" "$id")" "may-start command" \
    "the skip did not name the missing command"
  pass "a work-axi without may-start starts the task as before with the skip recorded"
}

test_absent_work_axi_skips_and_starts() {
  local case_dir id out
  id=plan-start-no-tool-b1
  case_dir=$(make_home plan-start-no-tool "$id")
  add_item "$case_dir" "$id"

  out=$(run_ship_spawn_sans_workaxi "$case_dir" "$id") || fail "the no-tool spawn failed: $out"
  assert_contains "$out" "spawned $id" "the absent Plan tool did not start the task as before"
  assert_equals skipped "$(record_verdict "$case_dir" "$id")" \
    "the absent Plan tool did not record a skipped check"
  pass "an absent work-axi starts the task as before with the skip recorded"
}

test_failed_check_skips_and_starts() {
  local case_dir id out
  id=plan-start-failed-b1
  case_dir=$(make_home plan-start-failed "$id")
  add_item "$case_dir" "$id"
  printf 'not json at all\n' > "$case_dir/answer.json"
  make_work_axi_stub "$case_dir" "$id" "$case_dir/answer.json" 1

  out=$(run_ship_spawn "$case_dir" "$id") || fail "the failed-check spawn failed: $out"
  assert_contains "$out" "spawned $id" "a failed check did not start the task as before"
  assert_equals skipped "$(record_verdict "$case_dir" "$id")" \
    "the failed check did not record a skipped check"
  pass "a failed check starts the task as before with the skip recorded"
}

test_other_home_refusal_does_not_block() {
  local case_dir id out
  id=plan-start-foreign-b1
  case_dir=$(make_home plan-start-foreign "$id")
  add_item "$case_dir" "$id"
  printf '%s\n' '{"known":true,"may_start":false,"reason":"waiting for the captain to approve it"}' \
    > "$case_dir/answer.json"
  make_work_axi_stub "$case_dir" "$id" "$case_dir/answer.json"
  # The Plan item belongs to another home: its refusal is not this start's.
  printf '%s\n' '{"home":{"name":"Other"}}' > "$case_dir/item.json"

  out=$(run_ship_spawn "$case_dir" "$id") || fail "the foreign-item spawn failed: $out"
  assert_contains "$out" "spawned $id" "another home's refusal did not start the task as before"
  [ "$(row_state "$case_dir" "$id")" = in_flight ] \
    || fail "the foreign-item case did not reach In flight: $(row_state "$case_dir" "$id")"
  assert_equals skipped "$(record_verdict "$case_dir" "$id")" \
    "another home's refusal did not record a skipped check"
  assert_contains "$(record_reason "$case_dir" "$id")" "another home" \
    "the skip did not name the other home"
  pass "another home's refused item does not block this home's start"
}

test_home_not_in_plan_skips_and_starts() {
  local case_dir id out
  id=plan-start-nohome-b1
  case_dir=$(make_home plan-start-nohome "$id")
  add_item "$case_dir" "$id"
  make_work_axi_stub "$case_dir" "$id" "$case_dir/answer.json"
  # A home the Plan does not list never reaches the may-start call.
  rm "$case_dir/qd/config.json"

  out=$(run_ship_spawn "$case_dir" "$id") || fail "the unlisted-home spawn failed: $out"
  assert_contains "$out" "spawned $id" "the unlisted home did not start the task as before"
  assert_equals skipped "$(record_verdict "$case_dir" "$id")" \
    "the unlisted home did not record a skipped check"
  assert_contains "$(record_reason "$case_dir" "$id")" "not in the Plan" \
    "the skip did not name the unlisted home"
  pass "a home the Plan does not list starts the task as before with the skip recorded"
}

test_refused_relaunch_is_never_blocked() {
  local case_dir id out rc=0
  id=plan-start-relaunch-b1
  case_dir=$(make_home plan-start-relaunch "$id")
  add_item "$case_dir" "$id"
  start_item "$case_dir" "$id"
  printf '%s\n' '{"known":true,"may_start":true,"reason":"requested work"}' \
    > "$case_dir/answer-yes.json"
  make_work_axi_stub "$case_dir" "$id" "$case_dir/answer-yes.json"
  out=$(run_ship_spawn "$case_dir" "$id") || fail "first spawn failed: $out"
  assert_contains "$out" "spawned $id" "the first spawn did not report success"

  # The Plan now refuses the same key: a relaunch of work already under way
  # must not ask, and must never be blocked by the answer.
  printf '%s\n' '{"known":true,"may_start":false,"reason":"stopped by the captain"}' \
    > "$case_dir/answer-no.json"
  make_work_axi_stub "$case_dir" "$id" "$case_dir/answer-no.json"

  out=$(run_spawn "$case_dir" "$id" --relaunch) || rc=$?
  assert_not_contains "$out" "may not start yet" \
    "the relaunch was blocked by the Plan check"
  [ "$rc" -eq 0 ] || fail "the relaunch failed for another reason: $out"
  pass "a relaunch of work already under way is never blocked by the Plan check"
}

# The launch brief lists the item's open Plan checks under the Plan's own
# numbers, before the captain's words that run to the end of the brief, and a
# relaunch reads the Plan again (bin/fm-plan-checks-lib.sh).
test_launch_lists_the_plan_checks_and_relaunch_reads_them_again() {
  local case_dir id out launch
  id=plan-checks-launch-b1
  case_dir=$(make_home plan-checks-launch "$id")
  add_item "$case_dir" "$id"
  launch="$(home_of "$case_dir")/data/$id/launch-brief.md"
  printf '%s\n' '{"known":true,"may_start":true,"reason":"requested work"}' > "$case_dir/answer.json"
  printf '%s\n' '{"item":{"level":"task","closed_as":null},"home":{"name":"Main"},"criteria":[
    {"position":1,"text":"Seen before","met_at":"2026-01-01"},
    {"position":3,"text":"The list\nloads","met_at":null}]}' > "$case_dir/item.json"
  make_work_axi_stub "$case_dir" "$id" "$case_dir/answer.json"
  out=$(run_ship_spawn "$case_dir" "$id") || fail "spawn failed: $out"
  assert_grep "3. The list loads" "$launch" "the launch brief does not list the open check"
  assert_no_grep "Seen before" "$launch" "the launch brief asks for a met check"
  assert_grep "/data/$id/checks.tsv" "$launch" "the launch brief does not say where answers go"
  awk '/^# Checks to prove/ { checks = NR } { last = $0 } /Exercise the Plan approval check/ { words = NR }
    END { exit !(checks && words > checks) }' "$launch" \
    || fail "the checks sit inside the captain's words at the end of the brief"

  printf '%s\n' '{"item":{"level":"task","closed_as":null},"home":{"name":"Main"},"criteria":[
    {"position":5,"text":"Added later","met_at":null}]}' > "$case_dir/item.json"
  out=$(run_spawn "$case_dir" "$id" --relaunch) || fail "relaunch failed: $out"
  assert_grep "5. Added later" "$launch" "the relaunch did not read the checks again"
  assert_no_grep "The list loads" "$launch" "the relaunch kept an old check"

  rm "$case_dir/fakebin/work-axi"
  printf '{"fleetHomes": []}\n' > "$case_dir/qd/config.json"
  out=$(run_spawn "$case_dir" "$id" --relaunch) || fail "relaunch outside the Plan failed: $out"
  assert_no_grep "Checks to prove" "$launch" "a home outside the Plan got a checks section"
  pass "a launch lists the numbered open checks, a relaunch reads them again, and a home outside the Plan gets none"
}

test_direct_task_hold_refuses_and_lifted_hold_starts() {
  local case_dir id out rc=0
  id=plan-hold-task-b1
  case_dir=$(make_home plan-hold-task "$id")
  add_item "$case_dir" "$id"
  printf '%s\n' '{"known":true,"may_start":true,"reason":"The captain asked for it."}' \
    > "$case_dir/answer.json"
  printf '%s\n' '{"item":{"key":"plan-hold-task-b1"},"home":{"name":"Main"},"holds":[{"kind":"parked","reason":"waiting on design sign-off","released_at":null}],"holdsAbove":[]}' \
    > "$case_dir/item.json"
  make_work_axi_stub "$case_dir" "$id" "$case_dir/answer.json"

  out=$(run_ship_spawn "$case_dir" "$id") || rc=$?
  expect_code 75 "$rc" "a directly held task must defer with exit 75"
  assert_contains "$out" "may not start yet" "the direct hold refusal did not say the task may not start"
  assert_contains "$out" "task $id" "the direct hold refusal did not name the task"
  assert_contains "$out" "waiting on design sign-off" "the direct hold refusal lost the hold reason"
  [ "$(row_state "$case_dir" "$id")" = queued ] \
    || fail "the directly held item left the queue: $(row_state "$case_dir" "$id")"
  assert_absent "$(home_of "$case_dir")/state/$id.meta" \
    "the directly held spawn published a task record"
  assert_equals refused "$(record_verdict "$case_dir" "$id")" \
    "the direct hold refusal was not recorded as refused"
  assert_contains "$(record_reason "$case_dir" "$id")" "waiting on design sign-off" \
    "the recorded refusal lost the direct hold reason"

  # Lifting the hold lets the task start with no other step.
  printf '%s\n' '{"item":{"key":"plan-hold-task-b1"},"home":{"name":"Main"},"holds":[{"kind":"parked","reason":"waiting on design sign-off","released_at":"2026-12-25T17:00:00Z"}],"holdsAbove":[]}' \
    > "$case_dir/item.json"
  out=$(run_ship_spawn "$case_dir" "$id") || fail "lifted task hold did not start: $out"
  assert_contains "$out" "spawned $id" "a task with a lifted hold did not start"
  [ "$(row_state "$case_dir" "$id")" = in_flight ] \
    || fail "the unheld item did not reach In flight: $(row_state "$case_dir" "$id")"
  pass "a direct non-capacity Plan hold refuses with task and reason, and lifting it lets the task start"
}

test_epic_and_initiative_holds_refuse_naming_group_and_reason() {
  local case_dir id out rc=0
  id=plan-hold-epic-b1
  case_dir=$(make_home plan-hold-epic "$id")
  add_item "$case_dir" "$id"
  printf '%s\n' '{"known":true,"may_start":true,"reason":"The captain asked for it."}' \
    > "$case_dir/answer.json"
  printf '%s\n' '{"item":{"key":"plan-hold-epic-b1"},"home":{"name":"Main"},"holds":[],"holdsAbove":[{"key":"ep-alpha","level":"epic","name":"Alpha rollout","kind":"parked","reason":"paused until beta finishes","until":null}]}' \
    > "$case_dir/item.json"
  make_work_axi_stub "$case_dir" "$id" "$case_dir/answer.json"

  out=$(run_ship_spawn "$case_dir" "$id") || rc=$?
  expect_code 75 "$rc" "an epic hold must defer with exit 75"
  assert_contains "$out" "epic Alpha rollout (ep-alpha)" "the refusal did not name the held epic"
  assert_contains "$out" "paused until beta finishes" "the refusal did not carry the epic hold reason"
  [ "$(row_state "$case_dir" "$id")" = queued ] \
    || fail "the epic-held item left the queue: $(row_state "$case_dir" "$id")"

  # Now hold the initiative instead.
  id=plan-hold-init-b1
  case_dir=$(make_home plan-hold-init "$id")
  add_item "$case_dir" "$id"
  printf '%s\n' '{"known":true,"may_start":true,"reason":"The captain asked for it."}' \
    > "$case_dir/answer.json"
  printf '%s\n' '{"item":{"key":"plan-hold-init-b1"},"home":{"name":"Main"},"holds":[],"holdsAbove":[{"key":"init-v2","level":"initiative","name":"Release 2.0","kind":"external","reason":"waiting on partner review","until":null}]}' \
    > "$case_dir/item.json"
  make_work_axi_stub "$case_dir" "$id" "$case_dir/answer.json"

  rc=0
  out=$(run_ship_spawn "$case_dir" "$id") || rc=$?
  expect_code 75 "$rc" "an initiative hold must defer with exit 75"
  assert_contains "$out" "initiative Release 2.0 (init-v2)" "the refusal did not name the held initiative"
  assert_contains "$out" "waiting on partner review" "the refusal did not carry the initiative hold reason"
  [ "$(row_state "$case_dir" "$id")" = queued ] \
    || fail "the initiative-held item left the queue: $(row_state "$case_dir" "$id")"
  pass "an epic or initiative hold refuses the start and names the held group and its reason"
}

test_capacity_hold_allows_start_and_capacity_plus_parked_refuses() {
  local case_dir id out rc=0
  id=plan-hold-cap-b1
  case_dir=$(make_home plan-hold-cap "$id")
  add_item "$case_dir" "$id"
  printf '%s\n' '{"known":true,"may_start":true,"reason":"The captain asked for it."}' \
    > "$case_dir/answer.json"
  printf '%s\n' '{"item":{"key":"plan-hold-cap-b1"},"home":{"name":"Main"},"holds":[{"kind":"capacity","reason":"at lane limit","released_at":null}],"holdsAbove":[{"key":"init-cap","level":"initiative","name":"Busy Init","kind":"capacity","reason":"slots full","until":null}]}' \
    > "$case_dir/item.json"
  make_work_axi_stub "$case_dir" "$id" "$case_dir/answer.json"

  out=$(run_ship_spawn "$case_dir" "$id") || fail "a capacity-only hold blocked start: $out"
  assert_contains "$out" "spawned $id" "a capacity-only hold did not start as before"
  [ "$(row_state "$case_dir" "$id")" = in_flight ] \
    || fail "the capacity-held item did not reach In flight: $(row_state "$case_dir" "$id")"

  # Capacity paired with a parked hold (on task or ancestor) still refuses.
  id=plan-hold-cap-parked-b1
  case_dir=$(make_home plan-hold-cap-parked "$id")
  add_item "$case_dir" "$id"
  printf '%s\n' '{"known":true,"may_start":true,"reason":"The captain asked for it."}' \
    > "$case_dir/answer.json"
  printf '%s\n' '{"item":{"key":"plan-hold-cap-parked-b1"},"home":{"name":"Main"},"holds":[{"kind":"capacity","reason":"at lane limit","released_at":null}],"holdsAbove":[{"key":"ep-stop","level":"epic","name":"Stopped Epic","kind":"parked","reason":"paused by captain","until":null}]}' \
    > "$case_dir/item.json"
  make_work_axi_stub "$case_dir" "$id" "$case_dir/answer.json"

  rc=0
  out=$(run_ship_spawn "$case_dir" "$id") || rc=$?
  expect_code 75 "$rc" "capacity plus parked must refuse"
  assert_contains "$out" "epic Stopped Epic (ep-stop)" "capacity+parked did not name the parked group"
  assert_contains "$out" "paused by captain" "capacity+parked lost the parked hold reason"
  pass "a capacity-only hold allows start, while capacity paired with a parked hold refuses"
}

test_unreadable_plan_warns_and_allows_start() {
  local case_dir id out
  id=plan-unreadable-show-b1
  case_dir=$(make_home plan-unreadable-show "$id")
  add_item "$case_dir" "$id"
  printf '%s\n' '{"known":true,"may_start":true,"reason":"The captain asked for it."}' \
    > "$case_dir/answer.json"
  # Malformed holds array in show output: must warn on stderr and allow start.
  printf '%s\n' '{"home":{"name":"Main"},"holds":"not-an-array"}' \
    > "$case_dir/item.json"
  make_work_axi_stub "$case_dir" "$id" "$case_dir/answer.json"

  out=$(run_ship_spawn "$case_dir" "$id") || fail "malformed show blocked start: $out"
  assert_contains "$out" "could not read the Plan" "malformed show did not warn on stderr: $out"
  assert_contains "$out" "spawned $id" "malformed show did not allow start"
  assert_equals skipped "$(record_verdict "$case_dir" "$id")" "malformed show did not record a skip"

  # Failing show (non-zero exit) when may-start said true must warn and allow.
  id=plan-failed-show-b1
  case_dir=$(make_home plan-failed-show "$id")
  add_item "$case_dir" "$id"
  printf '%s\n' '{"known":true,"may_start":true,"reason":"The captain asked for it."}' \
    > "$case_dir/answer.json"
  rm -f "$case_dir/item.json" "$case_dir/wave.json"
  make_work_axi_stub "$case_dir" "$id" "$case_dir/answer.json"

  out=$(run_ship_spawn "$case_dir" "$id") || fail "failed show blocked start: $out"
  assert_contains "$out" "could not read the Plan" "failed show did not warn on stderr: $out"
  assert_contains "$out" "spawned $id" "failed show did not allow start"
  assert_equals skipped "$(record_verdict "$case_dir" "$id")" "failed show did not record a skip"
  pass "an unreadable Plan show answer warns on stderr, records a skip, and allows start"
}

# End-to-end check against the real installed work-axi on a temporary database.
test_real_work_axi_holds_and_release() {
  local real_work_axi case_dir id db out rc
  real_work_axi=$(command -v work-axi 2>/dev/null || true)
  if [ -z "$real_work_axi" ]; then
    pass "skip: real work-axi end-to-end hold test needs work-axi"
    return 0
  fi
  id='real-plan-hold-b1'
  case_dir=$(make_home real-plan-hold "$id")
  add_item "$case_dir" "$id"
  db="$case_dir/work-store.sqlite"
  rm -f "$db"
  # Wrap work-axi only to no-op background import so the test stays deterministic.
  cat > "$case_dir/fakebin/work-axi" <<SH
#!/usr/bin/env bash
[ "\${1:-}" != import ] || exit 0
exec "$real_work_axi" "\$@"
SH
  chmod +x "$case_dir/fakebin/work-axi"

  WORK_DB_PATH="$db" "$real_work_axi" home add Main --role first_mate --records-path "$(home_of "$case_dir")" >/dev/null
  WORK_DB_PATH="$db" "$real_work_axi" add initiative init-real --name "Real Init" --home Main --by captain --asked "captain asked for init" >/dev/null
  WORK_DB_PATH="$db" "$real_work_axi" add epic epic-real --parent init-real --name "Real Epic" --home Main --by captain --asked "captain asked for epic" >/dev/null
  WORK_DB_PATH="$db" "$real_work_axi" add task "$id" --parent epic-real --name "Real Task" --home Main --by captain --asked "captain asked for task" >/dev/null

  # 1. Direct task hold refuses.
  WORK_DB_PATH="$db" "$real_work_axi" hold "$id" parked --reason "task paused directly" >/dev/null
  rc=0; out=$(run_ship_spawn "$case_dir" "$id") || rc=$?
  expect_code 75 "$rc" "real work-axi direct hold must refuse"
  assert_contains "$out" "task $id" "real direct hold did not name task: $out"
  assert_contains "$out" "task paused directly" "real direct hold lost reason: $out"
  WORK_DB_PATH="$db" "$real_work_axi" release "$id" >/dev/null

  # 2. Epic hold refuses.
  WORK_DB_PATH="$db" "$real_work_axi" hold epic-real parked --reason "epic paused in Plan" >/dev/null
  rc=0; out=$(run_ship_spawn "$case_dir" "$id") || rc=$?
  expect_code 75 "$rc" "real work-axi epic hold must refuse"
  assert_contains "$out" "epic Real Epic (epic-real)" "real epic hold did not name epic: $out"
  assert_contains "$out" "epic paused in Plan" "real epic hold lost reason: $out"
  WORK_DB_PATH="$db" "$real_work_axi" release epic-real >/dev/null

  # 3. Initiative hold refuses.
  WORK_DB_PATH="$db" "$real_work_axi" hold init-real external --reason "waiting on external launch" >/dev/null
  rc=0; out=$(run_ship_spawn "$case_dir" "$id") || rc=$?
  expect_code 75 "$rc" "real work-axi initiative hold must refuse"
  assert_contains "$out" "initiative Real Init (init-real)" "real initiative hold did not name initiative: $out"
  assert_contains "$out" "waiting on external launch" "real initiative hold lost reason: $out"

  # 4. Lifting the initiative hold lets the task start with no other step.
  WORK_DB_PATH="$db" "$real_work_axi" release init-real >/dev/null
  WORK_DB_PATH="$db" "$real_work_axi" hold init-real capacity --reason "waiting for free lane" >/dev/null
  out=$(run_ship_spawn "$case_dir" "$id") || fail "lifted hold with capacity-only hold failed to start: $out"
  assert_contains "$out" "spawned $id" "task did not start after lifting group hold"
  pass "real work-axi refuses task, epic, and initiative holds and allows start once lifted (even with capacity hold)"
}

test_hold_until_date_rule_on_task_epic_and_initiative() {
  local case_dir id out rc today past future
  today=$(date +%Y-%m-%d)
  past='2000-01-01'
  future='2099-12-31'

  # 1. Task hold whose until date has passed starts (released_at stays null).
  id='plan-until-task-past-b1'
  case_dir=$(make_home plan-until-task-past "$id")
  add_item "$case_dir" "$id"
  printf '%s\n' '{"known":true,"may_start":true,"reason":"The captain asked for it."}' > "$case_dir/answer.json"
  printf '{"item":{"key":"%s"},"home":{"name":"Main"},"holds":[{"kind":"future","reason":"wait until past","until":"%s","released_at":null}],"holdsAbove":[]}\n' \
    "$id" "$past" > "$case_dir/item.json"
  make_work_axi_stub "$case_dir" "$id" "$case_dir/answer.json"
  out=$(run_ship_spawn "$case_dir" "$id") || fail "a hold with a passed until date blocked start: $out"
  assert_contains "$out" "spawned $id" "a hold with a passed until date did not start"

  # 2. Task hold whose until date is today starts (same day rule as tasks-axi ready: inactive on and after until).
  id='plan-until-task-today-b1'
  case_dir=$(make_home plan-until-task-today "$id")
  add_item "$case_dir" "$id"
  printf '%s\n' '{"known":true,"may_start":true,"reason":"The captain asked for it."}' > "$case_dir/answer.json"
  printf '{"item":{"key":"%s"},"home":{"name":"Main"},"holds":[{"kind":"future","reason":"wait until today","until":"%s","released_at":null}],"holdsAbove":[]}\n' \
    "$id" "$today" > "$case_dir/item.json"
  make_work_axi_stub "$case_dir" "$id" "$case_dir/answer.json"
  out=$(run_ship_spawn "$case_dir" "$id") || fail "a hold whose until date is today blocked start: $out"
  assert_contains "$out" "spawned $id" "a hold whose until date is today did not start"

  # 3. Task hold whose until date is ahead refuses.
  id='plan-until-task-future-b1'
  case_dir=$(make_home plan-until-task-future "$id")
  add_item "$case_dir" "$id"
  printf '%s\n' '{"known":true,"may_start":true,"reason":"The captain asked for it."}' > "$case_dir/answer.json"
  printf '{"item":{"key":"%s"},"home":{"name":"Main"},"holds":[{"kind":"future","reason":"wait for launch","until":"%s","released_at":null}],"holdsAbove":[]}\n' \
    "$id" "$future" > "$case_dir/item.json"
  make_work_axi_stub "$case_dir" "$id" "$case_dir/answer.json"
  rc=0; out=$(run_ship_spawn "$case_dir" "$id") || rc=$?
  expect_code 75 "$rc" "a task hold with a future until date must defer with exit 75"
  assert_contains "$out" "task $id" "future task hold did not name the task"
  assert_contains "$out" "wait for launch" "future task hold lost the reason"

  # 4. Task hold with no until date refuses.
  id='plan-until-task-nodate-b1'
  case_dir=$(make_home plan-until-task-nodate "$id")
  add_item "$case_dir" "$id"
  printf '%s\n' '{"known":true,"may_start":true,"reason":"The captain asked for it."}' > "$case_dir/answer.json"
  printf '{"item":{"key":"%s"},"home":{"name":"Main"},"holds":[{"kind":"future","reason":"undated wait","until":null,"released_at":null}],"holdsAbove":[]}\n' \
    "$id" > "$case_dir/item.json"
  make_work_axi_stub "$case_dir" "$id" "$case_dir/answer.json"
  rc=0; out=$(run_ship_spawn "$case_dir" "$id") || rc=$?
  expect_code 75 "$rc" "a task hold with no until date must defer with exit 75"
  assert_contains "$out" "undated wait" "undated task hold lost the reason"

  # 5. Epic and initiative holds with passed or today until dates start.
  id='plan-until-group-past-b1'
  case_dir=$(make_home plan-until-group-past "$id")
  add_item "$case_dir" "$id"
  printf '%s\n' '{"known":true,"may_start":true,"reason":"The captain asked for it."}' > "$case_dir/answer.json"
  printf '{"item":{"key":"%s"},"home":{"name":"Main"},"holds":[],"holdsAbove":[{"key":"ep-past","level":"epic","name":"Past Epic","kind":"future","reason":"epic done waiting","until":"%s"},{"key":"init-today","level":"initiative","name":"Today Init","kind":"future","reason":"init starts today","until":"%s"}]}\n' \
    "$id" "$past" "$today" > "$case_dir/item.json"
  make_work_axi_stub "$case_dir" "$id" "$case_dir/answer.json"
  out=$(run_ship_spawn "$case_dir" "$id") || fail "expired epic/initiative holds blocked start: $out"
  assert_contains "$out" "spawned $id" "expired epic/initiative holds did not start"

  # 6. Epic hold with until ahead refuses (even when task hold has passed).
  id='plan-until-epic-future-b1'
  case_dir=$(make_home plan-until-epic-future "$id")
  add_item "$case_dir" "$id"
  printf '%s\n' '{"known":true,"may_start":true,"reason":"The captain asked for it."}' > "$case_dir/answer.json"
  printf '{"item":{"key":"%s"},"home":{"name":"Main"},"holds":[{"kind":"future","reason":"old task hold","until":"%s","released_at":null}],"holdsAbove":[{"key":"ep-fut","level":"epic","name":"Future Epic","kind":"future","reason":"epic waits for Q4","until":"%s"}]}\n' \
    "$id" "$past" "$future" > "$case_dir/item.json"
  make_work_axi_stub "$case_dir" "$id" "$case_dir/answer.json"
  rc=0; out=$(run_ship_spawn "$case_dir" "$id") || rc=$?
  expect_code 75 "$rc" "an epic hold with a future until date must defer with exit 75"
  assert_contains "$out" "epic Future Epic (ep-fut)" "future epic hold did not name the epic"
  assert_contains "$out" "epic waits for Q4" "future epic hold lost the reason"

  # 7. Initiative hold with until ahead refuses; initiative hold with no until refuses.
  id='plan-until-init-future-b1'
  case_dir=$(make_home plan-until-init-future "$id")
  add_item "$case_dir" "$id"
  printf '%s\n' '{"known":true,"may_start":true,"reason":"The captain asked for it."}' > "$case_dir/answer.json"
  printf '{"item":{"key":"%s"},"home":{"name":"Main"},"holds":[],"holdsAbove":[{"key":"init-fut","level":"initiative","name":"Future Init","kind":"future","reason":"initiative waits","until":"%s"}]}\n' \
    "$id" "$future" > "$case_dir/item.json"
  make_work_axi_stub "$case_dir" "$id" "$case_dir/answer.json"
  rc=0; out=$(run_ship_spawn "$case_dir" "$id") || rc=$?
  expect_code 75 "$rc" "an initiative hold with a future until date must defer with exit 75"
  assert_contains "$out" "initiative Future Init (init-fut)" "future initiative hold did not name the initiative"
  assert_contains "$out" "initiative waits" "future initiative hold lost the reason"

  id='plan-until-init-nodate-b1'
  case_dir=$(make_home plan-until-init-nodate "$id")
  add_item "$case_dir" "$id"
  printf '%s\n' '{"known":true,"may_start":true,"reason":"The captain asked for it."}' > "$case_dir/answer.json"
  printf '{"item":{"key":"%s"},"home":{"name":"Main"},"holds":[],"holdsAbove":[{"key":"init-open","level":"initiative","name":"Open Hold Init","kind":"future","reason":"indefinite init hold","until":null}]}\n' \
    "$id" > "$case_dir/item.json"
  make_work_axi_stub "$case_dir" "$id" "$case_dir/answer.json"
  rc=0; out=$(run_ship_spawn "$case_dir" "$id") || rc=$?
  expect_code 75 "$rc" "an initiative hold with no until date must defer with exit 75"
  assert_contains "$out" "initiative Open Hold Init (init-open)" "undated initiative hold did not name the initiative"
  assert_contains "$out" "indefinite init hold" "undated initiative hold lost the reason"
  pass "hold until dates: passed and today start, future and undated refuse for task, epic, and initiative"
}

main() {
  test_plan_allows_a_started_item
  test_plan_refusal_keeps_the_item_queued_and_recorded
  test_waiting_idea_is_refused
  test_other_home_refusal_does_not_block
  test_home_not_in_plan_skips_and_starts
  test_unknown_item_skips_and_starts
  test_old_work_axi_skips_and_starts
  test_absent_work_axi_skips_and_starts
  test_failed_check_skips_and_starts
  test_refused_relaunch_is_never_blocked
  test_launch_lists_the_plan_checks_and_relaunch_reads_them_again
  test_direct_task_hold_refuses_and_lifted_hold_starts
  test_epic_and_initiative_holds_refuse_naming_group_and_reason
  test_capacity_hold_allows_start_and_capacity_plus_parked_refuses
  test_unreadable_plan_warns_and_allows_start
  test_real_work_axi_holds_and_release
  test_hold_until_date_rule_on_task_epic_and_initiative
}

main "$@"