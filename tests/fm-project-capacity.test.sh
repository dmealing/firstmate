#!/usr/bin/env bash
# Behavior tests for project capacity admission: a project that declares how
# many workers it admits at once on this machine never gets a fresh worker
# launched beyond that number (bin/fm-project-capacity-lib.sh owns the
# contract; bin/fm-spawn.sh runs the check). The opt-in lane capacity spawn
# gate (config/lane-capacity admit-spawns; bin/fm-capacity.sh owns the verdict)
# is covered here too, because it defers through the same spawn path.
#
# Every case drives the real bin/fm-spawn.sh against a real project clone with
# an origin, fake tmux and treehouse binaries that log every call, and a real
# markdown backlog when tasks-axi is installed. A deferred spawn is judged by
# what it left behind - no task record, no rendered launch brief, no endpoint,
# no worktree allocation, and a backlog item still queued - never by wording
# alone. Only a lane with a live session holds a place: the fake tmux answers
# the real liveness probe (bin/fm-backend.sh's fm_backend_agent_state), so a
# parked lane, a live lane, and a lane whose liveness cannot be read are each
# driven through the real classifier.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

unset TASKS_AXI_BACKEND || :

SPAWN="$ROOT/bin/fm-spawn.sh"
TEARDOWN="$ROOT/bin/fm-teardown.sh"
TMP_ROOT=$(fm_test_tmproot fm-project-capacity)
DEFER_EXIT=75
HAVE_TASKS_AXI=0
command -v tasks-axi >/dev/null 2>&1 && HAVE_TASKS_AXI=1
FM_REAL_TMUX=$(command -v tmux) || FM_REAL_TMUX=
export FM_REAL_TMUX
LANE_SOCKET=
cleanup() {
  [ -z "$LANE_SOCKET" ] || "$FM_REAL_TMUX" -S "$LANE_SOCKET" kill-server >/dev/null 2>&1 || true
  fm_test_cleanup
}
trap cleanup EXIT

# --- fixture ----------------------------------------------------------------

write_brief() {  # <home> <id>
  mkdir -p "$1/data/$2"
  cat > "$1/data/$2/brief.md" <<EOF
# Task
## Captain's intent
Run the project's heavy suite for $2.

## Firstmate spec
Exercise project capacity admission.

# Definition of done
Delivery contract: mode=no-mistakes
EOF
}

# A Firstmate home with its own backlog (when tasks-axi is installed) and a
# brief for every named task.
make_home() {  # <home> [task-id...]
  local home=$1 id
  shift
  mkdir -p "$home/state" "$home/config" "$home/data" "$home/projects"
  touch "$home/state/.last-watcher-beat"
  printf '%s\n' codex > "$home/config/crew-harness"
  if [ "$HAVE_TASKS_AXI" = 1 ]; then
    printf '%s\n' '# Backlog' '' '## In flight' '' '## Queued' '' '## Done' \
      > "$home/data/backlog.md"
    cat > "$home/.tasks.toml" <<'EOF'
backend = "markdown"

[markdown]
path = "data/backlog.md"
EOF
  fi
  for id in "$@"; do
    write_brief "$home" "$id"
    add_item "$home" "$id"
  done
}

# A case: one home, a project clone with an origin, and fake tmux/treehouse
# that record every call so a deferral can be proved to have created nothing.
make_case() {  # <name> [task-id...]
  local name=$1 case_dir fakebin
  shift
  case_dir="$TMP_ROOT/$name"
  mkdir -p "$case_dir"
  fakebin=$(fm_fakebin "$case_dir")
  : > "$case_dir/calls.log"
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
# A call that names a socket is for that real private server, not the fake one.
if [ "${1:-}" = -S ]; then
  exec "$FM_REAL_TMUX" "$@"
fi
printf '%s\n' "$*" >> "$FM_FAKE_CALL_LOG"
window_file="$FM_FAKE_CALL_LOG.window"
shell_file="$FM_FAKE_CALL_LOG.shell"
# While the no-server marker exists, the tmux server cannot be reached.
if [ -e "$FM_FAKE_CALL_LOG.noserver" ]; then
  case "${1:-}" in
    list-windows|list-sessions)
      if [ -s "$FM_FAKE_CALL_LOG.noserver" ]; then
        cat "$FM_FAKE_CALL_LOG.noserver" >&2
      else
        echo "no server running on /tmp/fake-tmux/default" >&2
      fi
      exit 1
      ;;
  esac
fi
case "$*" in
  *"#{pane_tty}"*) exit 0 ;;
  *"#{socket_path}"*) printf '%s\n' "${FM_FAKE_SOCKET_PATH:-}"; exit 0 ;;
  *"#{pane_current_command}"*)
    # A window listed in the shell file holds only a shell, so no agent runs.
    target=
    previous=
    for arg in "$@"; do
      [ "$previous" = -t ] && target=$arg
      previous=$arg
    done
    if grep -Fqx -- "${target#*:}" "$shell_file" 2>/dev/null; then
      printf 'bash\n'
    else
      printf 'codex\n'
    fi
    exit 0
    ;;
  *"#{pane_current_path}"*)
    # A spawn that is told to hold waits here, after its capacity check and
    # while it still holds the project lock, until the test releases it.
    if [ -n "${FM_FAKE_HOLD:-}" ]; then
      : > "$FM_FAKE_HOLD.reached"
      i=0
      while [ ! -f "$FM_FAKE_HOLD.release" ]; do
        i=$((i + 1))
        [ "$i" -lt 400 ] || exit 1
        sleep 0.05
      done
    fi
    printf '%s\n' "${FM_FAKE_PANE_PATH:-}"
    exit 0
    ;;
esac
case "${1:-}" in
  display-message) printf 'firstmate\n' ;;
  list-windows)
    # A session named unreadable-* cannot be read, as a transient tmux failure.
    case "$*" in
      *"-t unreadable-"*) echo "error: fake tmux read failure" >&2; exit 1 ;;
    esac
    [ ! -s "$window_file" ] || cat "$window_file"
    ;;
  new-window)
    name=
    previous=
    for arg in "$@"; do
      [ "$previous" = -n ] && name=$arg
      previous=$arg
    done
    grep -Fqx -- "$name" "$window_file" 2>/dev/null || printf '%s\n' "$name" >> "$window_file"
    ;;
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
    ;;
esac
exit 0
SH
  cat > "$fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
printf 'treehouse %s\n' "$*" >> "$FM_FAKE_CALL_LOG"
exit 0
SH
  chmod +x "$fakebin/tmux" "$fakebin/treehouse"
  fm_fake_exit0 "$fakebin" gh gh-axi no-mistakes
  fm_git_init_commit "$case_dir/project"
  fm_git_add_origin "$case_dir/project" "$case_dir/project.origin.git"
  fm_git_init_commit "$case_dir/other-project"
  fm_git_add_origin "$case_dir/other-project" "$case_dir/other-project.origin.git"
  make_home "$case_dir/home" "$@"
  printf '%s\n' "$case_dir"
}

add_item() {  # <home> <id>
  [ "$HAVE_TASKS_AXI" = 1 ] || return 0
  tasks-axi add "$2" "item for $2" --kind ship --file "$1/data/backlog.md" >/dev/null
}

row_state() {  # <home> <id>
  tasks-axi show "$2" --file "$1/data/backlog.md" 2>/dev/null |
    sed -n 's/^  state: *//p' | head -1
}

declare_capacity() {  # <home> <line>...
  local home=$1
  shift
  printf '%s\n' "$@" > "$home/config/project-capacity"
}

# Register <id>'s window in the fake tmux, where an agent runs, so the real
# liveness probe reads its lane as live.
mark_live() {  # <case-dir> <id>
  printf '%s\n' "fm-$2" >> "$1/calls.log.window"
}

# Park <id>: its window is still there but holds only a shell, so no agent runs.
park_shell() {  # <case-dir> <id>
  printf '%s\n' "fm-$2" >> "$1/calls.log.shell"
}

# A live worker already on a project: the record shape bin/fm-spawn.sh
# publishes, with its backlog item In flight so cleanup can close it.
write_live() {  # <home> <id> <project-dir> [extra-line...]
  local home=$1 id=$2 project=$3
  shift 3
  mark_live "$(dirname "$home")" "$id"
  fm_write_meta "$home/state/$id.meta" \
    "window=firstmate:fm-$id" \
    "endpoint_task_id=$id" \
    "worktree=$home/absent-worktree-$id" \
    "project=$project" \
    "harness=codex" \
    "kind=ship" \
    "mode=no-mistakes" \
    "yolo=off" \
    "spawn_gen=s-$id" \
    "$@"
  if [ "$HAVE_TASKS_AXI" = 1 ]; then
    add_item "$home" "$id"
    tasks-axi start "$id" --file "$home/data/backlog.md" >/dev/null
  fi
}

# One isolated worktree per spawn, so every admitted launch has its own copy.
new_worktree() {  # <case-dir> <name>
  git -C "$1/project" worktree add --quiet -b "wt-$2" "$1/wt-$2"
  printf '%s\n' "$1/wt-$2"
}

run_spawn() {  # <case-dir> <home> <pane-path> <args...>
  local case_dir=$1 home=$2 pane=$3
  shift 3
  FM_ROOT_OVERRIDE='' FM_HOME="$home" \
    FM_STATE_OVERRIDE='' FM_DATA_OVERRIDE='' FM_PROJECTS_OVERRIDE='' FM_CONFIG_OVERRIDE='' \
    FM_SPAWN_NO_GUARD=1 TMUX="fake,1,0" FM_BACKEND=tmux \
    FM_FAKE_PANE_PATH="$pane" FM_FAKE_CALL_LOG="$case_dir/calls.log" \
    PATH="$case_dir/fakebin:$PATH" \
    "$SPAWN" "$@" 2>&1
}

spawn_ship() {  # <case-dir> <id> [pane-path]
  local case_dir=$1 id=$2 pane=${3:-}
  [ -n "$pane" ] || pane=$(new_worktree "$case_dir" "$id")
  run_spawn "$case_dir" "$case_dir/home" "$pane" "$id" "$case_dir/project" --mode no-mistakes --yolo off
}

# Everything a deferred spawn must not have created for <id>; <worktrees-before>
# is worktree_list taken before the spawn.
assert_nothing_created() {  # <case-dir> <home> <id> <calls-before> <worktrees-before>
  local case_dir=$1 home=$2 id=$3 before=$4 worktrees=$5 after
  assert_absent "$home/state/$id.meta" "a deferred spawn published a task record for $id"
  assert_absent "$home/data/$id/launch-brief.md" "a deferred spawn rendered a launch brief for $id"
  after=$(call_count "$case_dir")
  [ "$after" -eq "$before" ] ||
    fail "a deferred spawn touched the terminal or worktree pool for $id: $(grep -vE '^(list-windows|list-sessions|display-message) ' "$case_dir/calls.log" | tail -n +"$((before + 1))")"
  assert_equals "$worktrees" "$(worktree_list "$case_dir")" "a deferred spawn left a git worktree for $id"
  if [ "$HAVE_TASKS_AXI" = 1 ]; then
    [ "$(row_state "$home" "$id")" = queued ] ||
      fail "a deferred spawn moved $id's backlog item: $(row_state "$home" "$id")"
  fi
}

# The calls that change something. The read-only liveness probes admission now
# makes against each holder's endpoint are not a touch of the terminal.
call_count() { grep -cvE '^(list-windows|list-sessions|display-message) ' "$1/calls.log" || true; }

worktree_list() { git -C "$1/project" worktree list --porcelain; }

# --- cases ------------------------------------------------------------------

# The reported incident's shape before any declaration: the project is already
# busy, and nothing caps a further launch. Absent a declaration that stays true.
test_undeclared_capacity_keeps_dispatch_uncapped() {
  local case_dir home out rc=0
  case_dir=$(make_case undeclared task-c)
  home="$case_dir/home"
  write_live "$home" live-a "$case_dir/project"
  write_live "$home" live-b "$case_dir/project"
  out=$(spawn_ship "$case_dir" task-c) || rc=$?
  expect_code 0 "$rc" "an undeclared project refused a spawn: $out"
  assert_contains "$out" "spawned task-c" "an undeclared project did not launch the worker"
  assert_present "$home/state/task-c.meta" "an undeclared project's spawn published no record"
  pass "a project with no declared capacity keeps today's uncapped dispatch"
}

test_available_capacity_admits_the_worker() {
  local case_dir home out rc=0
  case_dir=$(make_case available task-c)
  home="$case_dir/home"
  declare_capacity "$home" "# heavy suite serves two workers" "project 2" "other-project 1"
  write_live "$home" live-a "$case_dir/project"
  out=$(spawn_ship "$case_dir" task-c) || rc=$?
  expect_code 0 "$rc" "a spawn with a free place was refused: $out"
  assert_contains "$out" "spawned task-c" "a spawn with a free place did not launch"
  assert_not_contains "$out" "deferred:" "a spawn with a free place reported a deferral"
  if [ "$HAVE_TASKS_AXI" = 1 ]; then
    [ "$(row_state "$home" task-c)" = in_flight ] || fail "an admitted spawn did not move its item In flight"
  fi
  pass "a spawn is admitted while its project still has a free place"
}

test_exhausted_capacity_defers_without_leaving_anything_behind() {
  local case_dir home out rc=0 before worktrees
  case_dir=$(make_case exhausted task-c)
  home="$case_dir/home"
  declare_capacity "$home" "project 2"
  write_live "$home" live-a "$case_dir/project"
  write_live "$home" live-b "$case_dir/project"
  before=$(call_count "$case_dir")
  worktrees=$(worktree_list "$case_dir")
  out=$(spawn_ship "$case_dir" task-c "$case_dir/unused") || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "a spawn beyond capacity was not deferred: $out"
  assert_contains "$out" "deferred: project project admits 2 worker(s) at once on this machine ($home/config/project-capacity) and 2 already hold a place (live-a, live-b)" \
    "the deferral did not name the capacity and its holders"
  assert_contains "$out" "task task-c was not launched and its backlog item stays queued" \
    "the deferral did not say the task stays queued"
  assert_nothing_created "$case_dir" "$home" task-c "$before" "$worktrees"
  pass "a spawn beyond capacity is deferred before any record, brief, endpoint, worktree, or backlog move exists"
}

# The capacity is the last field, so a project whose clone directory name holds
# spaces can be declared. An indented '#' line is still a comment.
test_spaced_project_name_is_declared() {
  local case_dir home spaced out rc=0
  case_dir=$(make_case spaced task-c)
  home="$case_dir/home"
  spaced="$case_dir/my  heavy project"
  git clone -q "$(git -C "$case_dir/project" remote get-url origin)" "$spaced"
  declare_capacity "$home" "   # my  heavy project 9" "my  heavy project 1" "project 5"
  write_live "$home" live-a "$spaced"
  out=$(run_spawn "$case_dir" "$home" "$case_dir/unused" task-c "$spaced" --mode no-mistakes --yolo off) || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "a project whose name holds spaces was not capped by its declaration: $out"
  assert_contains "$out" "deferred: project my  heavy project admits 1 worker(s) at once" \
    "the deferral did not use the spaced project's declared capacity"
  assert_absent "$home/state/task-c.meta" "the deferred spaced-name spawn published a record"
  pass "a project name with spaces is declared by taking the capacity from the last field"
}

# A clone directory may be named with a leading '#'. That name is declared when
# the '#' is written against the rest of the name and the line ends with the
# capacity. A '#' followed by whitespace stays a comment even when the line
# ends with a number, and a '#' note that is not a capacity stays a comment.
test_hash_prefixed_project_name_is_declared() {
  local case_dir home hashed spaced out rc=0 wt
  case_dir=$(make_case hash-name task-c task-d)
  home="$case_dir/home"
  hashed="$case_dir/#hash-project"
  spaced="$case_dir/# serves"
  git clone -q "$(git -C "$case_dir/project" remote get-url origin)" "$hashed"
  git clone -q "$(git -C "$case_dir/other-project" remote get-url origin)" "$spaced"
  declare_capacity "$home" "# serves 2" "#not-a-capacity" "#hash-project 1"
  write_live "$home" live-a "$hashed"
  out=$(run_spawn "$case_dir" "$home" "$case_dir/unused" task-c "$hashed" --mode no-mistakes --yolo off) || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "a project whose name begins with # was not capped by its declaration: $out"
  assert_contains "$out" "deferred: project #hash-project admits 1 worker(s) at once" \
    "the deferral did not use the hash-prefixed project's declared capacity"
  assert_absent "$home/state/task-c.meta" "the deferred hash-prefixed spawn published a record"

  write_live "$home" live-b "$spaced"
  write_live "$home" live-c "$spaced"
  git -C "$spaced" worktree add --quiet -b wt-d "$case_dir/wt-d"
  wt="$case_dir/wt-d"
  rc=0
  out=$(run_spawn "$case_dir" "$home" "$wt" task-d "$spaced" --mode no-mistakes --yolo off) || rc=$?
  expect_code 0 "$rc" "a '#' comment that ends with a number was read as a capacity: $out"
  assert_contains "$out" "spawned task-d" "a project whose declaration line is a comment did not stay uncapped"
  pass "a project name beginning with # is declared, and a # comment stays a comment"
}

# A home reached through a symlink is still one home: its workers hold one
# place each, not one per spelling of its state directory.
test_symlinked_home_counts_each_worker_once() {
  local case_dir home out rc=0
  case_dir=$(make_case symlinked-home task-c)
  home="$case_dir/home"
  ln -s "$home" "$case_dir/home-link"
  declare_capacity "$home" "project 2"
  write_live "$home" live-a "$case_dir/project"
  out=$(run_spawn "$case_dir" "$case_dir/home-link" "$(new_worktree "$case_dir" task-c)" \
    task-c "$case_dir/project" --mode no-mistakes --yolo off) || rc=$?
  expect_code 0 "$rc" "a spawn through a symlinked home counted its own worker twice: $out"
  assert_contains "$out" "spawned task-c" "a spawn through a symlinked home did not launch"
  pass "a home reached through a symlink counts each of its workers once"
}

# A fresh spawn that restarts an existing task id replaces that task's own
# record, so the record does not hold a place against it. Any other task on the
# project still sees that record as a holder.
test_restart_does_not_count_its_own_record() {
  local case_dir home out rc=0
  case_dir=$(make_case restart task-c task-d)
  home="$case_dir/home"
  declare_capacity "$home" "project 1"
  fm_write_meta "$home/state/task-c.meta" \
    "window=firstmate:fm-task-c" \
    "project=$case_dir/project" \
    "kind=ship"
  out=$(spawn_ship "$case_dir" task-c) || rc=$?
  assert_not_contains "$out" "deferred:" "a restart was deferred by its own record"
  [ "$rc" -ne "$DEFER_EXIT" ] || fail "a restart exited with the deferral code: $out"
  rc=0
  out=$(spawn_ship "$case_dir" task-d "$case_dir/unused") || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "another task ignored the restarted task's place: $out"
  assert_contains "$out" "1 already hold a place (task-c)" "another task did not count the restarted task"
  pass "a restart of a task id does not count that task's own record"
}

# A place frees when a worker records its ready PR and when a task is cleaned
# up; each release admits exactly one more worker.
test_release_frees_a_place() {
  local case_dir home out rc=0
  case_dir=$(make_case release task-c task-d)
  home="$case_dir/home"
  declare_capacity "$home" "project 2"
  write_live "$home" live-a "$case_dir/project"
  write_live "$home" live-b "$case_dir/project"
  out=$(spawn_ship "$case_dir" task-c "$case_dir/unused") || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "the full project admitted a worker: $out"

  # PR handoff: the line bin/fm-pr-check.sh records for a ready PR.
  printf 'pr=%s\n' "https://github.com/o/r/pull/7" >> "$home/state/live-a.meta"
  rc=0
  out=$(spawn_ship "$case_dir" task-c) || rc=$?
  expect_code 0 "$rc" "a recorded PR handoff did not free a place: $out"
  rc=0
  out=$(spawn_ship "$case_dir" task-d "$case_dir/unused") || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "one freed place admitted two workers: $out"
  assert_contains "$out" "2 already hold a place (live-b, task-c)" "the new worker did not take the freed place"

  # Cleanup: the real teardown removes the record, which frees its place.
  rc=0
  out=$(FM_ROOT_OVERRIDE='' FM_HOME="$home" FM_STATE_OVERRIDE='' FM_DATA_OVERRIDE='' FM_CONFIG_OVERRIDE='' \
    FM_FAKE_CALL_LOG="$case_dir/calls.log" PATH="$case_dir/fakebin:$PATH" \
    "$TEARDOWN" live-b 2>&1) || rc=$?
  expect_code 0 "$rc" "cleanup of a live worker failed: $out"
  assert_absent "$home/state/live-b.meta" "cleanup left the worker's record"
  rc=0
  out=$(spawn_ship "$case_dir" task-d) || rc=$?
  expect_code 0 "$rc" "cleanup did not free a place: $out"
  pass "a recorded PR handoff or a cleanup each frees exactly one place"
}

# Only workers on the same project identity hold places: a secondmate record, a
# record for another project, and a scout on another project are ignored, while
# a scout and a legacy record without kind= on this project count.
test_occupancy_counts_only_this_projects_workers() {
  local case_dir home out rc=0
  case_dir=$(make_case occupancy task-c)
  home="$case_dir/home"
  declare_capacity "$home" "project 3"
  write_live "$home" scout-a "$case_dir/project"
  sed -i.bak 's/^kind=ship$/kind=scout/' "$home/state/scout-a.meta" && rm -f "$home/state/scout-a.meta.bak"
  mark_live "$case_dir" legacy-b
  fm_write_meta "$home/state/legacy-b.meta" "window=firstmate:fm-legacy-b" "project=$case_dir/project"
  write_live "$home" other-c "$case_dir/other-project"
  fm_write_meta "$home/state/mate-d.meta" "window=remote:mate-d" "project=$case_dir/project" "kind=secondmate"
  out=$(spawn_ship "$case_dir" task-c) || rc=$?
  expect_code 0 "$rc" "records outside this project's workers took a place: $out"
  rc=0
  write_brief "$home" task-e
  add_item "$home" task-e
  out=$(spawn_ship "$case_dir" task-e "$case_dir/unused") || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "the third worker on the project was not counted: $out"
  assert_contains "$out" "3 already hold a place (legacy-b, scout-a, task-c)" \
    "occupancy counted the wrong records"
  pass "only this project's ship and scout records hold places"
}

# Capacity belongs to the machine: a local secondmate home's workers on a
# separate clone of the same origin count, the declaration comes from the root
# home even when the secondmate spawns, and a remote home's workers never count.
test_capacity_is_shared_by_every_local_home() {
  local case_dir root mate out rc=0 mate_project
  case_dir=$(make_case machine)
  root="$case_dir/home"
  mate="$case_dir/mate"
  make_home "$mate" task-m
  mate_project="$mate/projects/project"
  git clone -q "$(git -C "$case_dir/project" remote get-url origin)" "$mate_project"
  printf '%s\n' schema=fm-secondmate-parent.v1 route=local "parent_home=$root" > "$mate/.fm-secondmate-parent"
  printf -- '- mate - a local mate (home: %s; scope: project work; projects: project; added 2026-09-01)\n' "$mate" \
    > "$root/data/secondmates.md"
  printf -- '- far - a remote mate (host: far.example; root: /srv/fm; home: %s/remote-home; scope: other; projects: project; added 2026-09-01)\n' "$case_dir" \
    >> "$root/data/secondmates.md"
  mkdir -p "$case_dir/remote-home/state"
  fm_write_meta "$case_dir/remote-home/state/far-x.meta" "window=w" "project=$case_dir/project" "kind=ship"
  declare_capacity "$root" "project 1"
  write_live "$root" live-a "$case_dir/project"
  git -C "$mate_project" worktree add --quiet -b wt-m "$case_dir/wt-m"
  out=$(run_spawn "$case_dir" "$mate" "$case_dir/wt-m" task-m "$mate_project" --mode no-mistakes --yolo off) || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "a local secondmate launched past the machine's capacity: $out"
  assert_contains "$out" "admits 1 worker(s) at once on this machine ($root/config/project-capacity) and 1 already hold a place (live-a in $root)" \
    "the secondmate did not count the root home's worker against the root's declaration"
  assert_absent "$mate/state/task-m.meta" "the deferred secondmate spawn published a record"
  printf 'pr=%s\n' "https://github.com/o/r/pull/8" >> "$root/state/live-a.meta"
  rc=0
  out=$(run_spawn "$case_dir" "$mate" "$case_dir/wt-m" task-m "$mate_project" --mode no-mistakes --yolo off) || rc=$?
  expect_code 0 "$rc" "the remote home's worker, or a handed-off one, took the machine's place: $out"
  pass "every local home shares one declared capacity per project origin, and remote homes do not count"
}

# A local home's state directory or task record that cannot be read could hide a
# holder, so admission refuses instead of counting without it.
test_unreadable_holders_refuse_admission() {
  local case_dir root mate out rc=0
  if [ "$(id -u)" = 0 ]; then
    printf 'ok - skipped the unreadable-holder case (root reads files regardless of mode)\n'
    return 0
  fi
  case_dir=$(make_case unreadable-holders task-c)
  root="$case_dir/home"
  mate="$case_dir/mate"
  make_home "$mate"
  printf '%s\n' schema=fm-secondmate-parent.v1 route=local "parent_home=$root" > "$mate/.fm-secondmate-parent"
  printf -- '- mate - a local mate (home: %s; scope: project work; projects: project; added 2026-09-01)\n' "$mate" \
    > "$root/data/secondmates.md"
  declare_capacity "$root" "project 2"

  write_live "$root" live-a "$case_dir/project"
  chmod 000 "$root/state/live-a.meta"
  out=$(spawn_ship "$case_dir" task-c "$case_dir/unused") || rc=$?
  chmod 600 "$root/state/live-a.meta"
  expect_code 1 "$rc" "an unreadable task record did not refuse admission: $out"
  assert_contains "$out" "task record $root/state/live-a.meta cannot be read" \
    "the refusal did not name the unreadable task record"
  assert_absent "$root/state/task-c.meta" "a spawn published past an unreadable task record"

  chmod 000 "$mate/state"
  rc=0
  out=$(spawn_ship "$case_dir" task-c "$case_dir/unused") || rc=$?
  chmod 755 "$mate/state"
  expect_code 1 "$rc" "an unreadable local state directory did not refuse admission: $out"
  assert_contains "$out" "local Firstmate state directory $mate/state cannot be read" \
    "the refusal did not name the unreadable state directory"
  assert_absent "$root/state/task-c.meta" "a spawn published past an unreadable state directory"

  rc=0
  out=$(spawn_ship "$case_dir" task-c) || rc=$?
  expect_code 0 "$rc" "a readable machine did not admit the worker: $out"
  pass "an unreadable state directory or task record refuses admission rather than undercounting"
}

# Two spawns racing for the last place: the one holding the project lock
# publishes, the other cannot publish while it waits and is deferred afterwards.
test_concurrent_spawns_cannot_both_take_the_last_place() {
  local case_dir home out rc=0 hold i wt
  case_dir=$(make_case concurrent task-a task-b)
  home="$case_dir/home"
  declare_capacity "$home" "project 1"
  hold="$case_dir/hold"
  wt=$(new_worktree "$case_dir" task-a)
  FM_FAKE_HOLD="$hold" spawn_ship "$case_dir" task-a "$wt" > "$case_dir/a.out" 2>&1 &
  i=0
  while [ ! -f "$hold.reached" ]; do
    i=$((i + 1))
    [ "$i" -lt 400 ] || fail "the first spawn never reached its launch: $(cat "$case_dir/a.out")"
    sleep 0.05
  done
  out=$(spawn_ship "$case_dir" task-b "$case_dir/unused") || rc=$?
  [ "$rc" -ne 0 ] || fail "a concurrent spawn launched while the last place was being taken: $out"
  assert_absent "$home/state/task-b.meta" "a concurrent spawn published past the last place"
  : > "$hold.release"
  wait || true
  assert_contains "$(cat "$case_dir/a.out")" "spawned task-a" "the lock-holding spawn did not finish"
  rc=0
  out=$(spawn_ship "$case_dir" task-b "$case_dir/unused") || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "the retried spawn was not deferred once the place was taken: $out"
  assert_absent "$home/state/task-b.meta" "the retried spawn published past capacity"
  pass "concurrent spawns can never both take the last place"
}

# A spawn that fails after admission removes nothing it did not create and
# leaves no record, so it holds no place afterwards.
test_failed_spawn_after_admission_holds_no_place() {
  local case_dir home out rc=0
  case_dir=$(make_case failed task-a task-b)
  home="$case_dir/home"
  declare_capacity "$home" "project 1"
  printf '%s\n' '# Task' "## Captain's intent" '{TASK}' '' '## Firstmate spec' 'x' > "$home/data/task-a/brief.md"
  out=$(spawn_ship "$case_dir" task-a "$case_dir/unused") || rc=$?
  [ "$rc" -ne 0 ] && [ "$rc" -ne "$DEFER_EXIT" ] || fail "an invalid brief did not fail after admission (exit $rc): $out"
  assert_contains "$out" "still contains {TASK}" "the spawn did not fail where expected"
  assert_absent "$home/state/task-a.meta" "the failed spawn left a record"
  rc=0
  out=$(spawn_ship "$case_dir" task-b) || rc=$?
  expect_code 0 "$rc" "a failed spawn kept holding the only place: $out"
  pass "a spawn that fails after admission leaves no record and holds no place"
}

test_unreadable_declaration_refuses_every_spawn() {
  local case_dir home out rc label body before worktrees
  case_dir=$(make_case unreadable task-c)
  home="$case_dir/home"
  while IFS='|' read -r label body; do
    [ -n "$label" ] || continue
    printf '%b' "$body" > "$home/config/project-capacity"
    before=$(call_count "$case_dir")
    worktrees=$(worktree_list "$case_dir")
    rc=0
    out=$(spawn_ship "$case_dir" task-c "$case_dir/unused") || rc=$?
    expect_code 1 "$rc" "$label: an unreadable declaration did not refuse: $out"
    assert_contains "$out" "the project capacity declaration is unreadable" "$label: the refusal did not name the declaration"
    assert_nothing_created "$case_dir" "$home" task-c "$before" "$worktrees"
  done <<'ROWS'
missing capacity|project\n
zero capacity|project 0\n
non-numeric capacity|other-project two\n
trailing text|project 2 # suite\n
named twice|project 2\nproject 3\n
ROWS
  rm -f "$home/config/project-capacity"
  mkdir "$home/config/project-capacity"
  rc=0
  out=$(spawn_ship "$case_dir" task-c "$case_dir/unused") || rc=$?
  expect_code 1 "$rc" "a declaration that is not a file did not refuse: $out"
  pass "an unreadable declaration refuses every fresh spawn rather than guessing the limit"
}

test_batch_reports_a_deferred_pair() {
  local case_dir home out rc=0
  case_dir=$(make_case batch task-c)
  home="$case_dir/home"
  declare_capacity "$home" "project 1"
  write_live "$home" live-a "$case_dir/project"
  out=$(run_spawn "$case_dir" "$home" "$case_dir/unused" "task-c=$case_dir/project" --mode no-mistakes --yolo off) || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "a batch whose only pair was deferred did not exit with the deferral status: $out"
  assert_contains "$out" "batch: DEFERRED task-c ($case_dir/project) - its start was deferred (reason above), so it stays queued" \
    "the batch did not report the deferral"
  assert_not_contains "$out" "batch: FAILED" "the batch reported a deferral as a failure"
  pass "a batch reports a capacity deferral as deferred, not failed"
}

# Orca owns its own worktrees and never takes the Treehouse allocation lock, so
# a declared capacity is what makes an Orca spawn take the shared project lock,
# even from an uncapped clone of a capped origin whose worker would still hold a
# place: it refuses while another holder has it, and defers at capacity before
# asking Orca for anything but its runtime status.
test_orca_spawn_is_admitted_under_the_shared_project_lock() {
  local case_dir home out out2 rc=0 rc2 holder i
  command -v node >/dev/null 2>&1 || {
    printf 'ok - skipped the Orca capacity case (node, which the Orca status check needs, is not installed)\n'
    return 0
  }
  case_dir=$(make_case orca task-o)
  home="$case_dir/home"
  cat > "$case_dir/fakebin/orca" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = status ]; then
  printf '{"ok":true,"result":{"runtime":{"reachable":true,"state":"ready"}}}\n'
  exit 0
fi
printf 'orca %s\n' "$*" >> "$FM_FAKE_CALL_LOG"
exit 1
SH
  chmod +x "$case_dir/fakebin/orca"
  git clone -q "$(git -C "$case_dir/project" remote get-url origin)" "$case_dir/project-2"
  declare_capacity "$home" "project 1"

  # shellcheck disable=SC2016 # expanded by the holder's own shell
  FM_HOME="$home" FM_STATE_OVERRIDE='' bash -c '
    . "$1/bin/fm-wake-lib.sh"
    lock=$(fm_treehouse_project_lock_path "$2") || exit 1
    fm_lock_try_acquire "$lock" || exit 1
    : > "$3.held"
    while [ ! -f "$3.release" ]; do sleep 0.05; done
    fm_lock_release "$lock"
  ' _ "$ROOT" "$case_dir/project" "$case_dir/holder" &
  holder=$!
  i=0
  while [ ! -f "$case_dir/holder.held" ]; do
    i=$((i + 1))
    [ "$i" -lt 200 ] || fail "the lock holder never took the project lock"
    sleep 0.05
  done
  out=$(run_spawn "$case_dir" "$home" "$case_dir/unused" task-o "$case_dir/project" \
    --backend orca --mode no-mistakes --yolo off) || rc=$?
  rc2=0
  out2=$(run_spawn "$case_dir" "$home" "$case_dir/unused" task-o "$case_dir/project-2" \
    --backend orca --mode no-mistakes --yolo off) || rc2=$?
  : > "$case_dir/holder.release"
  wait "$holder" || true
  expect_code 1 "$rc" "an Orca spawn ignored a held project lock: $out"
  assert_contains "$out" "another spawn or cleanup holds the shared project lock for $case_dir/project; refusing to race its capacity admission" \
    "the Orca spawn did not refuse on the shared project lock"
  expect_code 1 "$rc2" "an Orca spawn from an uncapped same-origin clone ignored the held project lock: $out2"
  assert_contains "$out2" "another spawn or cleanup holds the shared project lock for $case_dir/project-2" \
    "the uncapped same-origin clone's Orca spawn did not refuse on the shared project lock"
  assert_absent "$home/state/task-o.meta" "the uncapped clone's Orca spawn published a record while the lock was held"
  assert_no_grep "orca " "$case_dir/calls.log" "the Orca spawn asked Orca for more than its runtime status"

  write_live "$home" live-a "$case_dir/project"
  rc=0
  out=$(run_spawn "$case_dir" "$home" "$case_dir/unused" task-o "$case_dir/project" \
    --backend orca --mode no-mistakes --yolo off) || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "an Orca spawn beyond capacity was not deferred: $out"
  assert_absent "$home/state/task-o.meta" "the deferred Orca spawn published a record"
  assert_no_grep "orca " "$case_dir/calls.log" "the deferred Orca spawn created an Orca worktree"
  pass "an Orca spawn takes the shared project lock whenever a same-origin clone is capped and defers before creating anything"
}

# A parked lane - no live session, only a saved branch and local copy - holds no
# place: either its endpoint is gone or its window holds only a shell. Capacity
# bounds live machine load, so it never blocks a spawn, and the deferral names
# only the live lanes.
test_parked_lanes_do_not_hold_a_place() {
  local case_dir home out rc=0
  case_dir=$(make_case parked task-c task-d)
  home="$case_dir/home"
  declare_capacity "$home" "project 1"
  fm_write_meta "$home/state/gone-a.meta" \
    "window=firstmate:fm-gone-a" "endpoint_task_id=gone-a" "project=$case_dir/project" "kind=ship"
  mark_live "$case_dir" shell-b
  park_shell "$case_dir" shell-b
  fm_write_meta "$home/state/shell-b.meta" \
    "window=firstmate:fm-shell-b" "endpoint_task_id=shell-b" "project=$case_dir/project" "kind=ship"
  out=$(spawn_ship "$case_dir" task-c) || rc=$?
  expect_code 0 "$rc" "parked lanes blocked a spawn: $out"
  assert_not_contains "$out" "deferred:" "parked lanes held a place"
  assert_present "$home/state/task-c.meta" "the spawn beside parked lanes published no record"
  rc=0
  out=$(spawn_ship "$case_dir" task-d "$case_dir/unused") || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "the live lane did not hold the only place: $out"
  assert_contains "$out" "1 already hold a place (task-c)" "the deferral did not name only the live lane"
  assert_not_contains "$out" "gone-a" "a parked lane was named as a holder"
  assert_not_contains "$out" "shell-b" "a shell-only lane was named as a holder"
  pass "exited lanes do not block a spawn while a live lane still does"
}

# Workers on a separate subscription (recorded harness gemini or agy) sit outside
# the project cap: they hold no place, a claude lane still does, and a spawn on
# an exempt harness is not deferred even when every place is held.
test_exempt_harness_lanes_hold_no_place() {
  local case_dir home out rc=0
  case_dir=$(make_case exempt task-c)
  home="$case_dir/home"
  declare_capacity "$home" "project 1"
  write_live "$home" g-a "$case_dir/project" "harness=gemini"
  write_live "$home" g-b "$case_dir/project" "harness=agy"
  out=$(spawn_ship "$case_dir" task-c) || rc=$?
  expect_code 0 "$rc" "gemini and agy lanes held a place: $out"
  assert_not_contains "$out" "deferred:" "an exempt-harness lane counted toward the cap"
  rc=0
  out=$(spawn_ship "$case_dir" task-d "$case_dir/unused") || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "a claude-style lane did not still hold its place: $out"
  assert_contains "$out" "1 already hold a place (task-c)" "the deferral counted exempt lanes"
  pass "gemini and agy lanes hold no project place while other lanes still do"
}

test_exempt_harness_spawn_is_not_deferred() {
  local case_dir home out rc=0 pane
  case_dir=$(make_case exempt-spawn task-g)
  home="$case_dir/home"
  declare_capacity "$home" "project 1"
  write_live "$home" live-a "$case_dir/project"
  pane=$(new_worktree "$case_dir" task-g)
  out=$(run_spawn "$case_dir" "$home" "$pane" task-g "$case_dir/project" gemini --mode no-mistakes --yolo off) || rc=$?
  expect_code 0 "$rc" "a gemini spawn was refused by the project cap: $out"
  assert_not_contains "$out" "deferred:" "a gemini spawn was deferred by the project cap"
  assert_present "$home/state/task-g.meta" "the gemini spawn published no record"
  pass "a spawn on an exempt harness is not deferred by a full project"
}

# A lane whose liveness cannot be read is not proven parked, so it keeps its
# place rather than letting the machine go over its limit.
test_unknown_liveness_still_holds_a_place() {
  local case_dir home out rc=0
  case_dir=$(make_case unknown task-c)
  home="$case_dir/home"
  declare_capacity "$home" "project 1"
  fm_write_meta "$home/state/unsure-a.meta" \
    "window=unreadable-s:fm-unsure-a" "endpoint_task_id=unsure-a" "project=$case_dir/project" "kind=ship"
  out=$(spawn_ship "$case_dir" task-c "$case_dir/unused") || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "a lane with unreadable liveness was treated as parked: $out"
  assert_contains "$out" "1 already hold a place (unsure-a)" "the unreadable lane was not counted"
  assert_absent "$home/state/task-c.meta" "a spawn published past a lane of unknown liveness"
  pass "a lane whose liveness cannot be determined still holds its place"
}

# A lane whose task record a spawn or lifecycle action holds locked may still be
# waiting for its launch to reach its endpoint, and a lane that
# bin/fm-control.sh is replacing is between agents while it holds the lane's
# control lock; both keep their place though their window holds only a shell.
# Once the transaction ends, the journal it leaves behind does not.
test_starting_and_replaced_lanes_keep_their_place() {
  local case_dir home out rc=0
  case_dir=$(make_case starting task-c)
  home="$case_dir/home"
  declare_capacity "$home" "project 1"
  mark_live "$case_dir" busy-a
  park_shell "$case_dir" busy-a
  fm_write_meta "$home/state/busy-a.meta" \
    "window=firstmate:fm-busy-a" "endpoint_task_id=busy-a" "project=$case_dir/project" "kind=ship"
  mkdir "$home/state/.meta-busy-a.lock"
  printf '%s\n' "$$" > "$home/state/.meta-busy-a.lock/pid"
  out=$(spawn_ship "$case_dir" task-c "$case_dir/unused") || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "a lane with a locked task record was treated as parked: $out"
  assert_contains "$out" "(busy-a)" "the lane being launched was not counted"
  rm -rf "$home/state/.meta-busy-a.lock"
  # A lane relaunched before keeps the journal of its finished transaction.
  printf 'v1\ntask=busy-a\nphase=complete\n' > "$home/state/busy-a.control-relaunch"
  mkdir "$home/state/.control-busy-a.lock"
  printf '%s\n' "$$" > "$home/state/.control-busy-a.lock/pid"
  rc=0
  out=$(spawn_ship "$case_dir" task-c "$case_dir/unused") || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "a lane under control relaunch was treated as parked: $out"
  rm -rf "$home/state/.control-busy-a.lock"
  rc=0
  out=$(spawn_ship "$case_dir" task-c) || rc=$?
  expect_code 0 "$rc" "a parked lane with only a finished relaunch journal still blocked: $out"
  pass "a lane with a locked task record and a lane under control relaunch keep their place"
}

# A tmux server that cannot be reached for a real reason says nothing about a
# lane's window, so the lane is not proven parked and keeps its place. Once the
# server answers and the window is absent, the lane is parked.
test_unreachable_tmux_server_still_holds_a_place() {
  local case_dir home out rc=0 err
  case_dir=$(make_case noserver task-c)
  home="$case_dir/home"
  declare_capacity "$home" "project 1"
  fm_write_meta "$home/state/down-a.meta" \
    "window=firstmate:fm-down-a" "endpoint_task_id=down-a" "project=$case_dir/project" "kind=ship"
  for err in "error connecting to /tmp/fake-tmux/default (Operation not permitted)" \
    "error connecting to /tmp/fake-tmux/default (Permission denied)"; do
    printf '%s\n' "$err" > "$case_dir/calls.log.noserver"
    rc=0
    out=$(spawn_ship "$case_dir" task-c "$case_dir/unused") || rc=$?
    expect_code "$DEFER_EXIT" "$rc" "a lane on an unreachable tmux server was treated as parked ($err): $out"
    assert_contains "$out" "1 already hold a place (down-a)" "the lane on the unreachable server was not counted ($err)"
    assert_absent "$home/state/task-c.meta" "a spawn published past a lane on an unreachable tmux server"
  done
  rm -f "$case_dir/calls.log.noserver"
  rc=0
  out=$(spawn_ship "$case_dir" task-c) || rc=$?
  expect_code 0 "$rc" "a lane whose window is absent on a reachable server still blocked: $out"
  pass "a lane on an unreachable tmux server still holds its place"
}

# No tmux server running means no sessions exist, the usual parked state on tmux.
# A missing socket file means the same: the server exited and its socket is gone.
# Either way the lane is parked, so admission passes and the spawn reaches its
# launch, which records a new-window call on the fake tmux.
test_no_tmux_server_reads_parked() {
  local case_dir home out rc gone n=0
  for gone in "no server running on /tmp/fake-tmux/default" \
    "error connecting to /tmp/fake-tmux/default (No such file or directory)"; do
    n=$((n + 1))
    case_dir=$(make_case "nosrv-$n" task-c)
    home="$case_dir/home"
    declare_capacity "$home" "project 1"
    fm_write_meta "$home/state/down-a.meta" \
      "window=firstmate:fm-down-a" "endpoint_task_id=down-a" "project=$case_dir/project" "kind=ship"
    printf '%s\n' "$gone" > "$case_dir/calls.log.noserver"
    rc=0
    out=$(spawn_ship "$case_dir" task-c) || rc=$?
    [ "$rc" -ne "$DEFER_EXIT" ] || fail "a lane on a tmux server that is gone still blocked a spawn ($gone): $out"
    assert_not_contains "$out" "already hold a place" "the lane on a tmux server that is gone was counted ($gone)"
    assert_grep "-n fm-task-c" "$case_dir/calls.log" "the spawn did not reach its launch past a tmux server that is gone ($gone): $out"
  done
  pass "a lane on a tmux server with no server running or a missing socket file is parked"
}

# A parked lane that goes live again takes a place: its relaunch passes the same
# admission, is refused (exit 75, lane left parked) when live lanes fill the
# project, and is admitted when there is room.
write_parked() {  # <case-dir> <home> <id>
  local case_dir=$1 home=$2 id=$3 wt
  wt=$(new_worktree "$case_dir" "$id")
  mark_live "$case_dir" "$id"
  park_shell "$case_dir" "$id"
  write_brief "$home" "$id"
  fm_write_meta "$home/state/$id.meta" \
    "window=firstmate:fm-$id" \
    "endpoint_task_id=$id" \
    "worktree=$wt" \
    "project=$case_dir/project" \
    "harness=codex" \
    "kind=ship" \
    "mode=no-mistakes" \
    "yolo=off" \
    "branch=wt-$id" \
    "spawn_gen=s-$id"
  if [ "$HAVE_TASKS_AXI" = 1 ]; then
    add_item "$home" "$id"
    tasks-axi start "$id" --file "$home/data/backlog.md" >/dev/null
  fi
}

test_relaunch_of_a_parked_lane_takes_a_place() {
  local case_dir home out rc=0 before
  case_dir=$(make_case relaunch)
  home="$case_dir/home"
  declare_capacity "$home" "project 1"
  write_live "$home" live-a "$case_dir/project"
  write_parked "$case_dir" "$home" parked-b
  before=$(cat "$home/state/parked-b.meta")
  out=$(run_spawn "$case_dir" "$home" "" parked-b --relaunch) || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "a relaunch beside a full set of live lanes was not deferred: $out"
  assert_contains "$out" "deferred:" "the refused relaunch printed no deferral"
  assert_contains "$out" "(live-a)" "the refused relaunch did not name the live lane"
  assert_equals "$before" "$(cat "$home/state/parked-b.meta")" "a refused relaunch changed the parked lane's record"
  assert_no_grep "send-keys" "$case_dir/calls.log" "a refused relaunch typed into the parked lane's endpoint"

  # The live lane records its ready PR, which frees its place: the relaunch fits.
  printf 'pr=%s\n' "https://github.com/o/r/pull/9" >> "$home/state/live-a.meta"
  rc=0
  out=$(run_spawn "$case_dir" "$home" "$case_dir/wt-parked-b" parked-b --relaunch) || rc=$?
  assert_not_contains "$out" "deferred:" "a relaunch with room was deferred: $out"
  expect_code 0 "$rc" "a relaunch with room did not complete: $out"
  [ "$rc" -ne "$DEFER_EXIT" ] || fail "a relaunch with room exited with the deferral code: $out"
  pass "a relaunch of a parked lane is refused when live lanes fill the capacity and admitted when there is room"
}

# A lane whose agent a relaunch stopped keeps its place while its record is valid
# (bin/fm-project-capacity-lib.sh "Relaunch place"). Each other record - expired,
# future-dated, malformed, or from a harness that held no place - counts as none.
test_a_kept_relaunch_place_is_counted_and_bounded() {
  local case_dir home out rc now record n=0
  now=$(date +%s)
  case_dir=$(make_case kept-place task-c)
  home="$case_dir/home"
  declare_capacity "$home" "project 1" "harness/codex 1"
  write_parked "$case_dir" "$home" down-a
  printf 'stopped_at=%s\nharness=codex\n' "$((now - 3000))" > "$home/state/down-a.relaunch-place"
  rc=0
  out=$(spawn_ship "$case_dir" task-c "$case_dir/unused") || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "a new start took a kept place: $out"
  assert_contains "$out" "(down-a)" "the lane that keeps its place was not named"
  declare_capacity "$home" "harness/codex 1"
  rc=0
  out=$(spawn_ship "$case_dir" task-c "$case_dir/unused") || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "a new start took a kept worker tool place: $out"

  # The replacement's record may already name another harness. The lane still
  # keeps the place its old agent held.
  declare_capacity "$home" "project 1"
  sed -i.bak 's/^harness=.*/harness=agy/' "$home/state/down-a.meta" && rm -f "$home/state/down-a.meta.bak"
  rc=0
  out=$(spawn_ship "$case_dir" task-c "$case_dir/unused") || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "a lane republished on an exempt harness lost its kept place: $out"
  sed -i.bak 's/^harness=.*/harness=codex/' "$home/state/down-a.meta" && rm -f "$home/state/down-a.meta.bak"

  write_live "$home" live-b "$case_dir/project"
  for record in "stopped_at=$((now - 3700))|harness=codex" "stopped_at=$((now + 3600))|harness=codex" \
    "stopped_at=soon|harness=codex" "stopped_at=$now|" "stopped_at=$((now - 60))|harness=agy"; do
    n=$((n + 1))
    printf '%s\n' "${record%%|*}" "${record#*|}" > "$home/state/down-a.relaunch-place"
    rc=0
    out=$(run_spawn "$case_dir" "$home" "" down-a --relaunch) || rc=$?
    expect_code "$DEFER_EXIT" "$rc" "record $n ($record) admitted a parked lane's relaunch: $out"
    rc=0
    out=$(spawn_ship "$case_dir" task-c "$case_dir/unused") || rc=$?
    expect_code "$DEFER_EXIT" "$rc" "the live lane stopped holding its place: $out"
    assert_contains "$out" "(live-b)" "record $n ($record) counted a parked lane"
  done
  pass "a kept relaunch place is counted against a new start, and an invalid record keeps nothing"
}

# A replacement that starts late leaves its record behind. The live lane is then
# counted by the harness it now runs on, and by that alone.
test_a_late_replacement_is_counted_once_by_its_current_harness() {
  local case_dir home out rc=0
  case_dir=$(make_case late-tool task-c task-d)
  home="$case_dir/home"
  write_live "$home" late-a "$case_dir/project" "harness=claude"
  printf 'stopped_at=%s\nharness=codex\n' "$(date +%s)" > "$home/state/late-a.relaunch-place"
  declare_capacity "$home" "harness/claude 1"
  out=$(run_spawn "$case_dir" "$home" "$case_dir/unused" task-c "$case_dir/project" \
    --harness claude --mode no-mistakes --yolo off) || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "a live replacement held no place on its own tool: $out"
  assert_contains "$out" "(late-a)" "the live replacement was not named"
  declare_capacity "$home" "harness/codex 1"
  rc=0
  out=$(spawn_ship "$case_dir" task-d) || rc=$?
  expect_code 0 "$rc" "a live replacement also held a place on its old tool: $out"
  pass "a late replacement on another tool is counted once"
}

test_a_late_exempt_replacement_holds_no_project_place() {
  local case_dir home out rc=0
  case_dir=$(make_case late-exempt task-c task-d)
  home="$case_dir/home"
  declare_capacity "$home" "project 1"
  write_live "$home" late-a "$case_dir/project" "harness=agy" "window=unreadable-late:fm-late-a"
  printf 'stopped_at=%s\nharness=codex\n' "$(date +%s)" > "$home/state/late-a.relaunch-place"
  out=$(spawn_ship "$case_dir" task-c "$case_dir/unused") || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "a lane whose liveness is unknown lost its kept place: $out"
  printf 'window=firstmate:fm-late-a\n' >> "$home/state/late-a.meta"
  rc=0
  out=$(spawn_ship "$case_dir" task-d) || rc=$?
  expect_code 0 "$rc" "a live exempt replacement held a project place: $out"
  pass "a late replacement on an exempt tool holds no project place"
}

# Only bin/fm-control.sh's own relaunch of a lane that was alive skips the
# count. The same variable from any other caller is ignored, so a parked lane
# cannot claim a place it does not hold.
test_place_held_claim_from_a_direct_relaunch_is_ignored() {
  local case_dir home out rc=0
  case_dir=$(make_case relaunch-claim)
  home="$case_dir/home"
  declare_capacity "$home" "project 1"
  write_live "$home" live-a "$case_dir/project"
  write_parked "$case_dir" "$home" held-b
  out=$(FM_CONTROL_RELAUNCH_PLACE_HELD=1 run_spawn "$case_dir" "$home" "" held-b --relaunch) || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "a direct relaunch claimed a held place it does not have: $out"
  pass "a direct relaunch cannot claim the place only the control plane's relaunch of a live lane keeps"
}

# A full lane cap gates nothing until config/lane-capacity asks for the gate.
test_lane_capacity_gate_is_opt_in() {
  local case_dir home out rc=0
  case_dir=$(make_case lane-opt-in task-c)
  home="$case_dir/home"
  printf '0\n' > "$home/config/lane-capacity"
  out=$(spawn_ship "$case_dir" task-c) || rc=$?
  expect_code 0 "$rc" "a lane cap without admit-spawns refused a spawn: $out"
  assert_contains "$out" "spawned task-c" "a lane cap without admit-spawns did not launch the worker"
  assert_absent "$home/state/.lane-admission.lock" "a spawn without admit-spawns touched the lane admission lock"
  pass "a full lane cap without admit-spawns never gates a spawn"
}

test_lane_capacity_gate_defers_without_leaving_anything_behind() {
  local case_dir home out rc=0 before worktrees
  case_dir=$(make_case lane-defer task-c)
  home="$case_dir/home"
  printf '1\nadmit-spawns\n' > "$home/config/lane-capacity"
  write_live "$home" live-a "$case_dir/project"
  before=$(call_count "$case_dir")
  worktrees=$(worktree_list "$case_dir")
  out=$(spawn_ship "$case_dir" task-c "$case_dir/unused") || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "a spawn beyond the lane cap was not deferred: $out"
  # The reasons depend on this host's own probes, so only the verdict's owner is asserted.
  assert_contains "$out" "deferred: lane capacity of this home ($home/config/lane-capacity) does not admit another lane: " \
    "the deferral did not name the lane capacity verdict"
  assert_contains "$out" "task task-c was not launched and its backlog item stays queued" "the deferral did not say the task stays queued"
  assert_nothing_created "$case_dir" "$home" task-c "$before" "$worktrees"
  assert_absent "$home/state/.lane-admission.lock" "a deferred spawn left the lane admission lock held"
  rc=0
  out=$(FM_SPAWN_IGNORE_LANE_CAPACITY=1 spawn_ship "$case_dir" task-c "$case_dir/unused") || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "an environment variable bypassed the lane capacity verdict: $out"
  assert_nothing_created "$case_dir" "$home" task-c "$before" "$worktrees"
  pass "admit-spawns defers a spawn the lane verdict refuses, leaves nothing behind, and nothing in the environment bypasses it"
}

test_lane_capacity_gate_refuses_an_unreadable_opt_in() {
  local case_dir home out rc=0 before worktrees
  case_dir=$(make_case lane-invalid task-c)
  home="$case_dir/home"
  printf 'twelve\nadmit-spawns\n' > "$home/config/lane-capacity"
  before=$(call_count "$case_dir")
  worktrees=$(worktree_list "$case_dir")
  out=$(spawn_ship "$case_dir" task-c "$case_dir/unused") || rc=$?
  expect_code 1 "$rc" "an unreadable opted-in lane capacity did not refuse: $out"
  assert_contains "$out" "this home's lane capacity cannot be read" "the refusal did not name the lane capacity"
  assert_nothing_created "$case_dir" "$home" task-c "$before" "$worktrees"
  printf 'auto\n' > "$home/config/lane-capacity"
  chmod 000 "$home/config/lane-capacity"
  if [ ! -r "$home/config/lane-capacity" ]; then
    rc=0
    out=$(spawn_ship "$case_dir" task-c "$case_dir/unused") || rc=$?
    expect_code 1 "$rc" "a lane capacity file that cannot be read did not refuse: $out"
    assert_contains "$out" "this home's lane capacity cannot be read" "the refusal did not name the unreadable lane capacity"
    assert_nothing_created "$case_dir" "$home" task-c "$before" "$worktrees"
  fi
  chmod 600 "$home/config/lane-capacity"
  printf 'twelve\n' > "$home/config/lane-capacity"
  rc=0
  out=$(spawn_ship "$case_dir" task-c) || rc=$?
  expect_code 0 "$rc" "a malformed lane capacity without admit-spawns refused a spawn: $out"
  pass "a malformed lane capacity refuses spawns only when it asks for the gate, and one that cannot be read always refuses"
}

# A lane launched on a tmux server other than the one this process addresses is
# judged on the socket its record names. The server is real and private; the one
# plain tmux calls reach is the fake, which lists no such window.
test_recorded_socket_lane_is_judged_on_its_own_server() {
  local case_dir home out rc=0 sock standin i=0
  [ -n "$FM_REAL_TMUX" ] || { echo "skip: tmux not found (recorded socket)"; return 0; }
  case_dir=$(make_case recorded-socket task-c task-d task-e)
  standin=$(fm_agent_standin "$case_dir/standin") || {
    echo "skip: no long-running stand-in binary survives a rename (recorded socket)"
    return 0
  }
  home="$case_dir/home"
  sock="$case_dir/lane.sock"
  LANE_SOCKET=$sock
  ln -s "$standin" "$case_dir/claude"
  env -u TMUX "$FM_REAL_TMUX" -f /dev/null -S "$sock" new-session -d -s firstmate -n fm-live-a \
    "exec '$case_dir/claude' 900" || fail "could not start the private tmux server"
  declare_capacity "$home" "project 1"
  write_live "$home" live-a "$case_dir/project" "tmux_socket=$sock"
  : > "$case_dir/calls.log.window"
  # The pane starts as a shell, so wait for the stand-in to replace it.
  while out=$(bash -c '. "$1"; fm_backend_on_meta_socket "$2" fm_backend_agent_state tmux firstmate:fm-live-a' \
    _ "$ROOT/bin/fm-backend.sh" "$home/state/live-a.meta"); [ "$out" != alive ] && [ "$i" -lt 50 ]; do
    sleep 0.1
    i=$((i + 1))
  done
  [ "$out" = alive ] || fail "the lane on the private server never read alive: $out"

  out=$(spawn_ship "$case_dir" task-c "$case_dir/unused") || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "a live lane on a non-default socket was counted as parked: $out"
  assert_contains "$out" "already hold a place (live-a)" "the deferral did not name the lane on the other socket"

  sed -i.bak '/^tmux_socket=/d' "$home/state/live-a.meta" && rm -f "$home/state/live-a.meta.bak"
  rc=0
  out=$(spawn_ship "$case_dir" task-d) || rc=$?
  expect_code 0 "$rc" "a lane with no recorded socket was not judged on this process's server: $out"
  rm -f "$home/state/task-d.meta"

  printf 'tmux_socket=%s\n' "$sock" >> "$home/state/live-a.meta"
  "$FM_REAL_TMUX" -S "$sock" kill-server
  i=0
  while "$FM_REAL_TMUX" -S "$sock" list-sessions >/dev/null 2>&1 && [ "$i" -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
  rc=0
  out=$(spawn_ship "$case_dir" task-e) || rc=$?
  expect_code 0 "$rc" "a lane whose recorded server is gone still held a place: $out"
  pass "a lane on a non-default tmux socket is live or parked by its own server"
}

# A spawn records the server's socket only when it is not the default one.
test_spawn_records_only_a_non_default_socket() {
  local case_dir home out rc=0 sock
  [ -n "$FM_REAL_TMUX" ] || { echo "skip: tmux not found (socket record)"; return 0; }
  case_dir=$(make_case socket-record task-c task-d)
  home="$case_dir/home"
  sock="$case_dir/lane.sock"
  LANE_SOCKET=$sock
  env -u TMUX "$FM_REAL_TMUX" -f /dev/null -S "$sock" new-session -d -s holder "exec sleep 900" \
    || fail "could not start the private tmux server"
  out=$(FM_FAKE_SOCKET_PATH="$sock" spawn_ship "$case_dir" task-c) || rc=$?
  expect_code 0 "$rc" "the spawn on a non-default socket failed: $out"
  [ "$(sed -n 's/^tmux_socket=//p' "$home/state/task-c.meta")" = "$sock" ] \
    || fail "the spawn did not record its non-default socket: $(cat "$home/state/task-c.meta")"
  out=$(FM_FAKE_SOCKET_PATH="/tmp/tmux-$(id -u)/default" spawn_ship "$case_dir" task-d) || rc=$?
  expect_code 0 "$rc" "the spawn on the default socket failed: $out"
  assert_not_contains "$(cat "$home/state/task-d.meta")" "tmux_socket=" "a default-socket spawn recorded a socket"
  "$FM_REAL_TMUX" -S "$sock" kill-server
  pass "a spawn records its tmux socket only when it is not the default one"
}

# --- the home's own start gate, for a dispatcher decision ---------------------

# A home-local Claude Code hook on Bash, as a live session would run it.
write_gate() {  # <home> <shell body>
  mkdir -p "$1/.claude"
  # shellcheck disable=SC2016 # The hook expands these.
  printf '#!/usr/bin/env bash\ninput=$(cat)\nprintf "%%s\\n" "$input" >> "$CLAUDE_PROJECT_DIR/gate.log"\n%s\n' "$2" > "$1/gate.sh"
  jq -n --arg run "bash \"\$CLAUDE_PROJECT_DIR/gate.sh\"" '{hooks: {PreToolUse: [
    {matcher: "Read", hooks: [{type: "command", command: "exit 2"}]},
    {matcher: "Bash", hooks: [{type: "command", command: $run, timeout: 2}]}]}}' > "$1/.claude/settings.local.json"
}

# Refuses while any worker has a record.
# shellcheck disable=SC2016 # The hook expands these.
ONE_AT_A_TIME='set -- "$CLAUDE_PROJECT_DIR"/state/*.meta
[ ! -e "$1" ] || printf "%s" "{\"hookSpecificOutput\":{\"hookEventName\":\"PreToolUse\",\"permissionDecision\":\"deny\",\"permissionDecisionReason\":\"1 of 1 taken\"}}"'

decision_spawn() {  # <case-dir> <id> [pane]
  mkdir -p "$1/event"
  FM_SUPERVISION_ACTOR=decision FM_LEASE_HOLDER_PID=$$ FM_DECISION_ROWS_FILE="$1/event/rows" spawn_ship "$@"
}

test_start_gate_binds_a_decision() {
  local case_dir home out rc=0 before worktrees
  case_dir=$(make_case gate task-a task-b task-c)
  home="$case_dir/home"
  write_gate "$home" "$ONE_AT_A_TIME"
  out=$(decision_spawn "$case_dir" task-a) || rc=$?
  expect_code 0 "$rc" "a start the gate admits was refused: $out"
  assert_contains "$(jq -r '.tool_name + " " + .tool_input.command' "$home/gate.log")" "Bash bin/fm-spawn.sh task-a " "the gate was not given the start as a Bash call"
  before=$(call_count "$case_dir")
  worktrees=$(worktree_list "$case_dir")
  out=$(decision_spawn "$case_dir" task-b "$case_dir/unused") || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "a start the gate refuses was not deferred: $out"
  assert_contains "$out" "1 of 1 taken" "the refusal lost the gate's reason"
  assert_nothing_created "$case_dir" "$home" task-b "$before" "$worktrees"
  assert_contains "$(jq -r '.task + ": " + .reason' "$case_dir/event/refused")" "task-b: " "the refusal was not kept with the event"
  before=$(wc -l < "$home/gate.log")
  rc=0
  out=$(spawn_ship "$case_dir" task-c) || rc=$?
  expect_code 0 "$rc" "a live session's start changed: $out"
  assert_equals "$before" "$(wc -l < "$home/gate.log")" "the gate ran a second time for a live session, whose own tool already ran it"
  pass "a decision's start passes the home's own gate, and a refusal leaves the job queued"
}

test_start_gate_that_cannot_answer_refuses() {
  local case_dir home out rc name
  case_dir=$(make_case gate-broken task-a)
  home="$case_dir/home"
  for name in exit2 crash slow unreadable; do
    case "$name" in
      exit2) write_gate "$home" 'echo "not now" >&2; exit 2' ;;
      crash) write_gate "$home" 'echo "bad gate" >&2; exit 1' ;;
      slow) write_gate "$home" 'sleep 20' ;;
      unreadable) printf '{' > "$home/.claude/settings.local.json" ;;
    esac
    rc=0
    out=$(decision_spawn "$case_dir" task-a "$case_dir/unused") || rc=$?
    expect_code "$DEFER_EXIT" "$rc" "a gate with the answer '$name' let the start through: $out"
    assert_absent "$home/state/task-a.meta" "a gate with the answer '$name' left a record"
  done
  printf '{"disableAllHooks":true,"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"exit 2"}]}]}}' > "$home/.claude/settings.local.json"
  rc=0
  out=$(decision_spawn "$case_dir" task-a) || rc=$?
  expect_code 0 "$rc" "hooks a live session would not run bound a decision: $out"
  pass "a gate that gives no verdict refuses a decision's start"
}

decision_other() {  # <case-dir> <id>
  FM_SUPERVISION_ACTOR=decision FM_LEASE_HOLDER_PID=$$ run_spawn "$1" "$1/home" "$1/unused" "$2" "$1/other-project" --mode no-mistakes --yolo off
}

# A relaunch is not held back by a start under way, so only the lock the gate is
# asked under keeps the two from counting the same free place.
test_the_gate_is_asked_under_the_machine_wide_lock() {
  local case_dir home out rc=0 lock
  case_dir=$(make_case gate-lock task-a)
  home="$case_dir/home"
  # shellcheck disable=SC2016 # The hook expands these.
  write_gate "$home" 'set -- "$CLAUDE_PROJECT_DIR"/state/.lane-admission.lock; [ -e "$1" ] || { echo unlocked >&2; exit 2; }'
  lock="$home/state/.lane-admission.lock"
  out=$(decision_spawn "$case_dir" task-a) || rc=$?
  expect_code 0 "$rc" "the gate was asked without the lock: $out"
  assert_absent "$lock" "the lock was kept after the start"
  pass "the gate is asked under the machine-wide lock"
}

test_two_decisions_cannot_both_pass_the_gate() {
  local case_dir home out rc=0 hold i wt
  case_dir=$(make_case gate-race task-a task-b)
  home="$case_dir/home"
  write_gate "$home" "$ONE_AT_A_TIME"
  hold="$case_dir/hold"
  wt=$(new_worktree "$case_dir" task-a)
  FM_FAKE_HOLD="$hold" decision_spawn "$case_dir" task-a "$wt" > "$case_dir/a.out" 2>&1 &
  i=0
  while [ ! -f "$hold.reached" ]; do
    i=$((i + 1))
    [ "$i" -lt 400 ] || fail "the first spawn never reached its launch: $(cat "$case_dir/a.out")"
    sleep 0.05
  done
  # Another project, so its own cap does not stand between them.
  out=$(decision_other "$case_dir" task-b) || rc=$?
  [ "$rc" -ne 0 ] || fail "a second decision started a worker while the last place was being taken: $out"
  assert_absent "$home/state/task-b.meta" "the second decision published past the gate"
  : > "$hold.release"
  wait || true
  assert_contains "$(cat "$case_dir/a.out")" "spawned task-a" "the first decision's start did not finish"
  rc=0
  out=$(decision_other "$case_dir" task-b) || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "the retried start took a place that was gone: $out"
  assert_absent "$home/state/task-b.meta" "the retried start published past the gate"
  pass "two decisions cannot both take the last place"
}

register_mate() {  # <root-home> <mate-home>
  printf '%s\n' schema=fm-secondmate-parent.v1 route=local "parent_home=$1" > "$2/.fm-secondmate-parent"
  printf -- '- mate - a local mate (home: %s; scope: project work; projects: project; added 2026-09-01)\n' "$2" \
    > "$1/data/secondmates.md"
}

# The machine-wide limit on a group of worker tools.
spawn_tool() {  # <case-dir> <id> <harness> [home]
  local pane
  pane=$(new_worktree "$1" "$2")
  run_spawn "$1" "${4:-$1/home}" "$pane" "$2" "$1/project" --mode no-mistakes --yolo off --harness "$3"
}

test_worker_tool_limit_spans_homes_and_projects() {
  local case_dir home mate out rc=0 before worktrees
  case_dir=$(make_case tool-limit task-c task-d)
  home="$case_dir/home"
  mate="$case_dir/mate-home"
  make_home "$mate"
  register_mate "$home" "$mate"
  declare_capacity "$home" "project 1" "harness/gemini+agy 3"
  write_live "$home" live-a "$case_dir/project" "harness=gemini"
  write_live "$mate" live-b "$case_dir/other-project" "harness=agy" "pr=https://example.test/pull/1"
  write_live "$mate" live-c "$case_dir/project" "harness=gemini"
  before=$(call_count "$case_dir")
  new_worktree "$case_dir" task-c >/dev/null
  worktrees=$(worktree_list "$case_dir")
  out=$(run_spawn "$case_dir" "$home" "$case_dir/wt-task-c" task-c "$case_dir/project" --mode no-mistakes --yolo off --harness gemini) || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "a fourth Google worker was not deferred: $out"
  assert_contains "$out" "deferred:" "the refusal is not a deferral"
  assert_contains "$out" "live-b" "the refusal does not name a holder in another home"
  assert_nothing_created "$case_dir" "$home" task-c "$before" "$worktrees"
  rc=0
  out=$(spawn_tool "$case_dir" task-d codex) || rc=$?
  expect_code 0 "$rc" "the limit bound a worker on another tool: $out"
  park_shell "$case_dir" live-c
  rc=0
  out=$(run_spawn "$case_dir" "$home" "$case_dir/wt-task-c" task-c "$case_dir/project" --mode no-mistakes --yolo off --harness gemini) || rc=$?
  assert_not_contains "$out" "deferred:" "a worker whose session ended still held a place"
  pass "a worker tool limit counts live workers across homes and projects"
}

test_worker_tool_limit_is_opt_in() {
  local case_dir home out rc=0
  case_dir=$(make_case tool-undeclared task-c)
  home="$case_dir/home"
  declare_capacity "$home" "project 1"
  write_live "$home" live-a "$case_dir/project" "harness=gemini"
  write_live "$home" live-b "$case_dir/project" "harness=agy"
  out=$(spawn_tool "$case_dir" task-c gemini) || rc=$?
  expect_code 0 "$rc" "an undeclared worker tool limit stopped a spawn: $out"
  pass "without a declaration no worker tool limit applies"
}

test_worker_tool_limit_refuses_a_malformed_line() {
  local case_dir home out line rc
  case_dir=$(make_case tool-malformed task-c)
  home="$case_dir/home"
  for line in "harness/ 3" "harness/gemini++agy 3" "harness/Gemini 3" "harness/gemini+gemini 3"; do
    declare_capacity "$home" "$line"
    rc=0
    out=$(run_spawn "$case_dir" "$home" "$case_dir/project" task-c "$case_dir/project" --mode no-mistakes --yolo off) || rc=$?
    expect_code 1 "$rc" "'$line' was accepted: $out"
    assert_contains "$out" "line 1" "the refusal of '$line' does not name the line"
  done
  pass "a malformed worker tool limit refuses every spawn"
}

test_worker_tool_limit_admits_one_of_two_homes() {
  local case_dir home mate out rc=0 first i
  case_dir=$(make_case tool-race task-a)
  home="$case_dir/home"
  mate="$case_dir/mate-home"
  make_home "$mate" task-b
  register_mate "$home" "$mate"
  declare_capacity "$home" "harness/codex 1"
  new_worktree "$case_dir" task-a >/dev/null
  new_worktree "$case_dir" task-b >/dev/null
  FM_FAKE_HOLD="$case_dir/hold" run_spawn "$case_dir" "$home" "$case_dir/wt-task-a" task-a "$case_dir/project" \
    --mode no-mistakes --yolo off > "$case_dir/first.out" &
  first=$!
  i=0
  while [ ! -f "$case_dir/hold.reached" ]; do
    i=$((i + 1))
    [ "$i" -lt 400 ] || fail "the first spawn never reached its launch: $(cat "$case_dir/first.out")"
    sleep 0.05
  done
  # The second home uses another project, so only the machine-wide lock stands between them.
  ( sleep 1; : > "$case_dir/hold.release" ) &
  out=$(run_spawn "$case_dir" "$mate" "$case_dir/wt-task-b" task-b "$case_dir/other-project" --mode no-mistakes --yolo off) || rc=$?
  wait "$first" || fail "the first spawn failed: $(cat "$case_dir/first.out")"
  expect_code "$DEFER_EXIT" "$rc" "two homes both took the last place: $out"
  assert_contains "$out" "task-a" "the second home did not see the first one's worker"
  pass "two homes cannot both take the last place of a worker tool limit"
}

test_undeclared_capacity_keeps_dispatch_uncapped
test_worker_tool_limit_spans_homes_and_projects
test_worker_tool_limit_is_opt_in
test_worker_tool_limit_refuses_a_malformed_line
test_worker_tool_limit_admits_one_of_two_homes
test_available_capacity_admits_the_worker
test_exhausted_capacity_defers_without_leaving_anything_behind
test_spaced_project_name_is_declared
test_hash_prefixed_project_name_is_declared
test_symlinked_home_counts_each_worker_once
test_release_frees_a_place
test_restart_does_not_count_its_own_record
test_occupancy_counts_only_this_projects_workers
test_capacity_is_shared_by_every_local_home
test_unreadable_holders_refuse_admission
test_concurrent_spawns_cannot_both_take_the_last_place
test_failed_spawn_after_admission_holds_no_place
test_unreadable_declaration_refuses_every_spawn
test_batch_reports_a_deferred_pair
test_orca_spawn_is_admitted_under_the_shared_project_lock
test_parked_lanes_do_not_hold_a_place
test_starting_and_replaced_lanes_keep_their_place
test_exempt_harness_lanes_hold_no_place
test_exempt_harness_spawn_is_not_deferred
test_unknown_liveness_still_holds_a_place
test_unreachable_tmux_server_still_holds_a_place
test_no_tmux_server_reads_parked
test_recorded_socket_lane_is_judged_on_its_own_server
test_spawn_records_only_a_non_default_socket
test_relaunch_of_a_parked_lane_takes_a_place
test_a_kept_relaunch_place_is_counted_and_bounded
test_a_late_replacement_is_counted_once_by_its_current_harness
test_a_late_exempt_replacement_holds_no_project_place
test_place_held_claim_from_a_direct_relaunch_is_ignored
test_lane_capacity_gate_is_opt_in
test_lane_capacity_gate_defers_without_leaving_anything_behind
test_lane_capacity_gate_refuses_an_unreadable_opt_in
test_start_gate_binds_a_decision
test_start_gate_that_cannot_answer_refuses
test_the_gate_is_asked_under_the_machine_wide_lock
test_two_decisions_cannot_both_pass_the_gate
