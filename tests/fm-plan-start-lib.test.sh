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
}

main "$@"