#!/usr/bin/env bash
# Behavior tests for bin/fm-tasks-axi.sh home addressing and bootstrap's
# shadow-backlog check, over the split layout where the operational home lives
# outside the code root that carries the tracked .tasks.toml.
#
# The fork these guard against: .tasks.toml names data/backlog.md relative to
# the caller's working directory, and tasks-axi writes by renaming a temp file
# over its target, so a bare tasks-axi run from the code root turns a code-root
# symlink into the home's backlog into a private regular copy. The suite proves
# that every write through bin/fm-tasks-axi.sh lands in $FM_HOME/data from the
# code root (including archiving and relative --body-file arguments),
# that the command refuses addressing it cannot keep correct, and that bootstrap
# reports any code-root copy that is not this home's own file while staying
# silent for a link into the home, an absent copy, and the single-home layout.
set -u

# shellcheck source=tests/lib.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

WRAPPER="$ROOT/bin/fm-tasks-axi.sh"
BOOTSTRAP="$ROOT/bin/fm-bootstrap.sh"
TMP_ROOT=$(fm_test_tmproot fm-tasks-axi)
BASE_PATH=${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}

# The developer shell may pin any of these; each case states its own layout.
unset TASKS_AXI_FILE TASKS_AXI_BACKEND FM_HOME FM_ROOT_OVERRIDE \
  FM_DATA_OVERRIDE FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE

HAVE_TASKS_AXI=0
command -v tasks-axi >/dev/null 2>&1 && HAVE_TASKS_AXI=1

empty_backlog() {  # <path>
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$1"
}

# A code root carrying the tracked .tasks.toml and an operational home beside
# it, with the code-root backlog linked into the home the way an operator
# would try to keep the two in sync.
make_split() {  # <name>; prints the case directory
  local dir="$TMP_ROOT/$1"
  mkdir -p "$dir/code/data" "$dir/home/data" "$dir/home/state" "$dir/home/config"
  fm_test_tasks_toml "$dir/code/.tasks.toml"
  empty_backlog "$dir/home/data/backlog.md"
  ln -s "$dir/home/data/backlog.md" "$dir/code/data/backlog.md"
  printf '%s\n' "$dir"
}

# Run the wrapper from the code root, as firstmate does.
wrapper_from_code() {  # <case-dir> <tasks-axi args...>
  local dir=$1
  shift
  (cd "$dir/code" && FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$dir/code" "$WRAPPER" "$@")
}

# Only the shadow-backlog lines matter here; the rest of a detect-only local
# bootstrap pass reports this host's toolchain, which is not under test, so it
# runs on the bare base PATH where every tool probe is a fast miss.
bootstrap_backlog_lines() {  # <code-root> [<home>]
  local code=$1 home=${2:-}
  if [ -n "$home" ]; then
    PATH="$BASE_PATH" FM_HOME="$home" FM_ROOT_OVERRIDE="$code" FM_BOOTSTRAP_DETECT_ONLY=1 \
      FM_BOOTSTRAP_NETWORK=skip "$BOOTSTRAP" 2>&1 | grep '^BACKLOG_RECONCILE: code-root' || true
  else
    PATH="$BASE_PATH" FM_ROOT_OVERRIDE="$code" FM_BOOTSTRAP_DETECT_ONLY=1 \
      FM_BOOTSTRAP_NETWORK=skip "$BOOTSTRAP" 2>&1 | grep '^BACKLOG_RECONCILE: code-root' || true
  fi
}

test_guard_reports_regular_code_root_backlog() {
  local dir out
  dir=$(make_split guard-regular)
  out=$(bootstrap_backlog_lines "$dir/code" "$dir/home")
  assert_equals "" "$out" "a code-root link into this home must stay silent"

  rm "$dir/code/data/backlog.md"
  out=$(bootstrap_backlog_lines "$dir/code" "$dir/home")
  assert_equals "" "$out" "an absent code-root backlog must stay silent"

  printf '## In flight\n\n## Queued\n\n- [ ] stray: written from the code root\n\n## Done\n' \
    > "$dir/code/data/backlog.md"
  out=$(bootstrap_backlog_lines "$dir/code" "$dir/home")
  assert_contains "$out" "BACKLOG_RECONCILE: code-root $dir/code/data/backlog.md is not this home's $dir/home/data/backlog.md" \
    "a regular code-root backlog beside a separate home was not reported"
  assert_not_contains "$out" "done-archive.md" "an absent code-root archive was reported"
  pass "bootstrap reports a regular code-root backlog and stays silent for a link into the home or no copy"
}

test_guard_reports_foreign_link_and_archive() {
  local dir out
  dir=$(make_split guard-foreign)
  empty_backlog "$dir/elsewhere.md"
  rm "$dir/code/data/backlog.md"
  ln -s "$dir/elsewhere.md" "$dir/code/data/backlog.md"
  printf '## Done\n' > "$dir/code/data/done-archive.md"
  out=$(bootstrap_backlog_lines "$dir/code" "$dir/home")
  assert_contains "$out" "code-root $dir/code/data/backlog.md is not this home's" \
    "a code-root backlog linked outside this home was not reported"
  assert_contains "$out" "code-root $dir/code/data/done-archive.md is not this home's $dir/home/data/done-archive.md" \
    "a regular code-root archive beside a separate home was not reported"
  pass "bootstrap reports a code-root backlog linked elsewhere and a forked archive"
}

test_guard_silent_for_single_home() {
  local dir out
  dir="$TMP_ROOT/single-guard"
  mkdir -p "$dir/data"
  fm_test_tasks_toml "$dir/.tasks.toml"
  empty_backlog "$dir/data/backlog.md"
  printf '## Done\n' > "$dir/data/done-archive.md"
  out=$(bootstrap_backlog_lines "$dir")
  assert_equals "" "$out" "the single-home layout's own backlog was reported as a fork"
  out=$(bootstrap_backlog_lines "$dir" "$dir")
  assert_equals "" "$out" "FM_HOME naming the code root was reported as a fork"
  pass "bootstrap stays silent when the code root is the home"
}

# The end-to-end fork: a bare tasks-axi write from the code root. Whatever the
# installed tasks-axi does to the link, bootstrap must agree with the result:
# a replaced link is reported, a written-through link is not.
test_bare_tasks_axi_fork_is_detected() {
  local dir out
  dir=$(make_split bare-fork)
  (cd "$dir/code" && tasks-axi add bare-1 "written from the code root" >/dev/null 2>&1) \
    || fail "bare tasks-axi add failed in the code root"
  out=$(bootstrap_backlog_lines "$dir/code" "$dir/home")
  if [ -L "$dir/code/data/backlog.md" ]; then
    assert_grep "bare-1" "$dir/home/data/backlog.md" "a written-through link lost the row"
    assert_equals "" "$out" "a written-through link was reported as a fork"
    pass "bare tasks-axi wrote through the code-root link and bootstrap stayed silent"
  else
    assert_no_grep "bare-1" "$dir/home/data/backlog.md" "the replaced link still reached the home"
    assert_contains "$out" "code-root $dir/code/data/backlog.md is not this home's" \
      "bootstrap missed the fork a bare tasks-axi write left behind"
    pass "bare tasks-axi replaced the code-root link and bootstrap reported the fork"
  fi
}

test_wrapper_writes_through_to_home() {
  local dir i
  dir=$(make_split wrapper-home)
  for i in 1 2; do
    wrapper_from_code "$dir" add "ship-$i" "ship $i" >/dev/null || fail "add ship-$i failed"
    wrapper_from_code "$dir" start "ship-$i" >/dev/null || fail "start ship-$i failed"
    wrapper_from_code "$dir" "done" "ship-$i" >/dev/null || fail "done ship-$i failed"
  done
  wrapper_from_code "$dir" add call-1 "captain call" >/dev/null || fail "add call-1 failed"
  wrapper_from_code "$dir" hold call-1 --reason "awaiting the captain" --kind captain >/dev/null \
    || fail "hold call-1 failed"
  printf 'RELATIVE-BODY-MARKER\n' > "$dir/code/body.md"
  wrapper_from_code "$dir" update call-1 --body-file body.md >/dev/null \
    || fail "update with a caller-relative --body-file failed"
  wrapper_from_code "$dir" prune --keep 1 >/dev/null || fail "prune failed"

  [ -L "$dir/code/data/backlog.md" ] || fail "a wrapper write replaced the code-root link"
  [ "$dir/code/data/backlog.md" -ef "$dir/home/data/backlog.md" ] \
    || fail "the code-root link no longer names the home's backlog"
  assert_grep "call-1" "$dir/home/data/backlog.md" "the held row did not land in the home"
  assert_grep "RELATIVE-BODY-MARKER" "$dir/home/data/backlog.md" \
    "a caller-relative --body-file was not read from the caller's directory"
  assert_present "$dir/home/data/done-archive.md" "archiving did not reach the home"
  assert_grep "ship-1" "$dir/home/data/done-archive.md" "the oldest closed row was not archived in the home"
  assert_absent "$dir/code/data/done-archive.md" "archiving wrote a code-root archive"
  assert_equals "" "$(bootstrap_backlog_lines "$dir/code" "$dir/home")" \
    "bootstrap reported a fork after only wrapper writes"
  pass "fm-tasks-axi.sh writes, holds, archives, and reads relative body files through to the home from the code root"
}

# The split layout with the code root carrying the REAL committed .tasks.toml
# (read from HEAD, so an operator's local edit cannot leak in) and no code-root
# backlog link, so anything written under the code root's data/ is a leak.
# Lifecycle transitions (what spawn and teardown call) and a direct write that
# names the home's backlog with --file from the code root as its working
# directory must leave that data/ empty: the tracked config used to pin the
# archive to a cwd-relative data/done-archive.md, which sent the archive of a
# foreign --file backlog into the code root.
test_transitions_never_write_code_root_data() {
  local dir home status
  dir="$TMP_ROOT/transition-leak"
  home="$dir/home"
  mkdir -p "$dir/code/data" "$home/data" "$home/state" "$home/config"
  git -C "$ROOT" show HEAD:.tasks.toml > "$dir/code/.tasks.toml" \
    || fail "could not read the committed .tasks.toml"
  printf 'backend = "markdown"\n\n[markdown]\npath = "data/backlog.md"\ndone_keep = 1\n' > "$home/.tasks.toml"
  empty_backlog "$home/data/backlog.md"
  wrapper_from_code "$dir" add tl-1 "first" >/dev/null || fail "add tl-1 failed"
  wrapper_from_code "$dir" add tl-2 "second" >/dev/null || fail "add tl-2 failed"
  status=$(cd "$dir/code" && FM_HOME="$home" FM_ROOT_OVERRIDE="$dir/code" bash -c '
    . "$1/bin/fm-tasks-axi-lib.sh"
    . "$1/bin/fm-backlog-transition-lib.sh"
    for id in tl-1 tl-2; do
      fm_backlog_start "$2/data" "$id" || { echo "start $id: $FM_BACKLOG_TRANSITION_ERROR"; exit 1; }
      fm_backlog_done "$2/data" "$id" --note "closed" || { echo "done $id: $FM_BACKLOG_TRANSITION_ERROR"; exit 1; }
    done
  ' _ "$ROOT" "$home" 2>&1) || fail "lifecycle transitions failed: $status"
  assert_grep "tl-1" "$home/data/done-archive.md" "the transition archive did not land beside the home's backlog"
  assert_equals "" "$(ls -A "$dir/code/data")" "a lifecycle transition wrote under the code root's data/"

  # A direct --file write whose working directory is the code root.
  wrapper_from_code "$dir" add tl-3 "third" >/dev/null || fail "add tl-3 failed"
  wrapper_from_code "$dir" add tl-4 "fourth" >/dev/null || fail "add tl-4 failed"
  (cd "$dir/code" && tasks-axi "done" tl-3 --file "$home/data/backlog.md" --keep 0 >/dev/null 2>&1 \
    && tasks-axi "done" tl-4 --file "$home/data/backlog.md" --keep 0 >/dev/null 2>&1) \
    || fail "direct done with --file failed"
  assert_grep "tl-3" "$home/data/done-archive.md" "the direct --file archive did not land beside the home's backlog"
  assert_equals "" "$(ls -A "$dir/code/data")" "a direct --file write wrote under the code root's data/"
  pass "lifecycle transitions and --file writes from the code root leave the code root's data/ empty"
}

test_wrapper_overrides_ambient_file() {
  local dir
  dir=$(make_split wrapper-ambient)
  empty_backlog "$dir/decoy.md"
  (cd "$dir/code" && TASKS_AXI_FILE="$dir/decoy.md" FM_HOME="$dir/home" "$WRAPPER" add amb-1 "ambient" >/dev/null) \
    || fail "add under an ambient TASKS_AXI_FILE failed"
  assert_grep "amb-1" "$dir/home/data/backlog.md" "an ambient TASKS_AXI_FILE diverted the write from the home"
  assert_no_grep "amb-1" "$dir/decoy.md" "an ambient TASKS_AXI_FILE received the write"
  wrapper_from_code "$dir" >/dev/null || fail "the no-command dashboard failed"
  pass "fm-tasks-axi.sh pins the home's backlog over an ambient TASKS_AXI_FILE and serves the dashboard"
}

test_wrapper_refusals() {
  local dir out rc before
  dir=$(make_split wrapper-refuse)
  before=$(cat "$dir/home/data/backlog.md")
  out=$(wrapper_from_code "$dir" add r-1 "explicit" --file "$dir/home/data/backlog.md" 2>&1)
  rc=$?
  expect_code 2 "$rc" "--file"
  assert_contains "$out" "drop --file" "--file refusal did not explain itself"
  out=$(wrapper_from_code "$dir" list --file="$dir/home/data/backlog.md" 2>&1)
  rc=$?
  expect_code 2 "$rc" "--file="

  mv "$dir/home/data/backlog.md" "$dir/home/real-backlog.md"
  ln -s "$dir/home/real-backlog.md" "$dir/home/data/backlog.md"
  out=$(wrapper_from_code "$dir" add r-2 "through a link" 2>&1)
  rc=$?
  expect_code 2 "$rc" "symlinked home backlog"
  assert_contains "$out" "is a symlink" "the symlinked home backlog refusal did not name the link"
  [ -L "$dir/home/data/backlog.md" ] || fail "a refused call still replaced the home link"
  assert_equals "$before" "$(cat "$dir/home/real-backlog.md")" "a refused call changed the backlog"

  out=$(cd "$dir/code" && FM_HOME="$dir/missing-home" "$WRAPPER" list 2>&1)
  rc=$?
  expect_code 2 "$rc" "missing data directory"
  pass "fm-tasks-axi.sh refuses caller --file, a symlinked home backlog, and an unresolvable home"
}

# Dispatch alone moves a row to In flight, because only bin/fm-spawn.sh
# creates the task record, status file, and inbox that go with it; a row
# hand-placed there through `add --start` would count as live work nobody runs.
test_wrapper_refuses_add_start() {
  local dir out rc before
  dir=$(make_split wrapper-add-start)
  before=$(cat "$dir/home/data/backlog.md")
  out=$(wrapper_from_code "$dir" add hs-1 "hand-started" --start 2>&1)
  rc=$?
  expect_code 2 "$rc" "add --start"
  assert_contains "$out" "bin/fm-spawn.sh" "the add --start refusal did not name the dispatch path"
  assert_equals "$before" "$(cat "$dir/home/data/backlog.md")" "a refused add --start still wrote a row"
  out=$(wrapper_from_code "$dir" create hs-c "hand-started via alias" --start 2>&1)
  rc=$?
  expect_code 2 "$rc" "create --start"
  assert_contains "$out" "bin/fm-spawn.sh" "the create --start refusal did not name the dispatch path"
  assert_equals "$before" "$(cat "$dir/home/data/backlog.md")" "a refused create --start still wrote a row"
  wrapper_from_code "$dir" add hs-2 "queued" >/dev/null || fail "plain add was refused"
  assert_grep "hs-2" "$dir/home/data/backlog.md" "plain add did not write its row"
  wrapper_from_code "$dir" start hs-2 >/dev/null || fail "start <id> was refused"
  pass "fm-tasks-axi.sh refuses add --start while plain add and start <id> pass through"
}

test_wrapper_single_home() {
  local dir
  dir="$TMP_ROOT/single-wrapper"
  mkdir -p "$dir/data"
  fm_test_tasks_toml "$dir/.tasks.toml"
  empty_backlog "$dir/data/backlog.md"
  (cd "$dir" && FM_ROOT_OVERRIDE="$dir" "$WRAPPER" add solo-1 "single home" >/dev/null) \
    || fail "add in the single-home layout failed"
  assert_grep "solo-1" "$dir/data/backlog.md" "the single-home layout lost its own backlog write"
  pass "fm-tasks-axi.sh keeps the single-home layout addressing its own code-root backlog"
}

# The ready ids, in the order the wrapper lists them.
ready_ids() {  # <case-dir>
  wrapper_from_code "$1" ready | awk '/^ready\[/ { r = 1; next } r && /^[[:space:]]/ { sub(/^[[:space:]]+/, ""); sub(/,.*/, ""); print; next } { r = 0 }' \
    | tr '\n' ' '
}

test_wrapper_ready_lists_highest_priority_first() {
  local dir out
  dir=$(make_split ready-order)
  for id in plain-a low-b next-c plain-d now-e; do
    wrapper_from_code "$dir" add "$id" "task $id, with a comma" >/dev/null || fail "could not add $id"
  done
  wrapper_from_code "$dir" add held-f "held task" >/dev/null || fail "could not add held-f"
  wrapper_from_code "$dir" hold held-f --reason "waiting" >/dev/null || fail "could not hold held-f"
  [ "$(ready_ids "$dir")" = "plain-a low-b next-c plain-d now-e " ] \
    || fail "with no priorities the wrapper changed the backlog order: $(ready_ids "$dir")"
  wrapper_from_code "$dir" update next-c --priority 1 >/dev/null || fail "could not mark next-c next"
  wrapper_from_code "$dir" update low-b --priority 3 >/dev/null || fail "could not lower low-b"
  [ "$(ready_ids "$dir")" = "next-c plain-a plain-d now-e low-b " ] \
    || fail "a next item (priority 1) is not listed first: $(ready_ids "$dir")"
  wrapper_from_code "$dir" update now-e --priority 0 >/dev/null || fail "could not mark now-e now"
  [ "$(ready_ids "$dir")" = "now-e next-c plain-a plain-d low-b " ] \
    || fail "a do-it-now item (priority 0) is not listed ahead of next: $(ready_ids "$dir")"
  out=$(wrapper_from_code "$dir" ready --include-held) || fail "ready --include-held failed: $out"
  assert_contains "$out" "count: 5" "the reorder dropped the ready count line: $out"
  assert_contains "$out" "held-f" "the reorder dropped the held group: $out"
  assert_contains "$out" "task now-e, with a comma" "the reorder damaged a row: $out"
  pass "fm-tasks-axi.sh ready lists do-it-now, then next, then normal work, keeping backlog order within a priority"
}

# An awk that fails only for the reorder, which is the one awk call that gets
# the priority listing in its environment; every other call runs the real awk.
write_failing_reorder_awk() {  # <dir>
  local real
  real=$(command -v awk)
  mkdir -p "$1"
  cat > "$1/awk" <<SH
#!/usr/bin/env bash
[ -z "\${FM_READY_PRIORITIES+set}" ] || { echo "awk: injected failure" >&2; exit 2; }
exec "$real" "\$@"
SH
  chmod +x "$1/awk"
}

test_wrapper_ready_keeps_tasks_axi_order_when_the_reorder_fails() {
  local dir plain ordered
  dir=$(make_split ready-fallback)
  for id in plain-a next-b; do
    wrapper_from_code "$dir" add "$id" "task $id" >/dev/null || fail "could not add $id"
  done
  wrapper_from_code "$dir" update next-b --priority 1 >/dev/null || fail "could not mark next-b next"
  plain=$(tasks-axi ready --file "$dir/home/data/backlog.md" | sed '/^help\[/,$d')
  write_failing_reorder_awk "$dir/fakebin"
  ordered=$(PATH="$dir/fakebin:$PATH" wrapper_from_code "$dir" ready | sed '/^help\[/,$d') \
    || fail "ready failed when the reorder failed"
  [ "$ordered" = "$plain" ] || fail "a failed reorder did not keep tasks-axi's own listing: $ordered (expected $plain)"
  assert_contains "$ordered" "next-b" "a failed reorder lost ready work: $ordered"
  if command -v gawk >/dev/null 2>&1; then
    printf '#!/usr/bin/env bash\nexec gawk --posix "$@"\n' > "$dir/fakebin/awk"
    [ "$(PATH="$dir/fakebin:$PATH" ready_ids "$dir")" = "next-b plain-a " ] \
      || fail "the reorder does not work under a strict POSIX awk: $(PATH="$dir/fakebin:$PATH" ready_ids "$dir")"
  fi
  pass "fm-tasks-axi.sh ready keeps tasks-axi's listing when the reorder fails, and reorders under a strict POSIX awk"
}

test_wrapper_guards_archiving_unanswered_captain_questions() {
  local dir home out rc
  dir=$(make_split guard-unanswered-archive)
  home="$dir/home"
  fm_test_tasks_toml "$home/.tasks.toml"

  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" "$ROOT/bin/fm-captain-hold.sh" hold q-unanswered \
    --title "Unanswered question" --reason "choose option A or B" --repo sample >/dev/null \
    || fail "could not hold q-unanswered"

  # Direct done and close refuse on an unanswered captain question.
  out=$(wrapper_from_code "$dir" "done" q-unanswered 2>&1)
  rc=$?
  expect_code 2 "$rc" "done on unanswered captain question"
  assert_contains "$out" "refusing to close captain question q-unanswered" \
    "done refusal did not name the unanswered question"
  out=$(wrapper_from_code "$dir" close q-unanswered 2>&1)
  rc=$?
  expect_code 2 "$rc" "close on unanswered captain question"
  assert_contains "$out" "refusing to close captain question q-unanswered" \
    "close refusal did not name the unanswered question"

  # Pruning Queued while an unanswered captain question would be archived refuses.
  out=$(wrapper_from_code "$dir" prune --state queued --keep 0 2>&1)
  rc=$?
  expect_code 2 "$rc" "prune queued unanswered captain question"
  assert_contains "$out" "refusing to archive unanswered captain question q-unanswered" \
    "queued prune refusal did not explain why"
  assert_absent "$home/data/done-archive.md" "refused queued prune still created an archive"

  # Out-of-band Done closure without an answer: prune refuses to archive it.
  (cd "$home" && tasks-axi "done" q-unanswered --no-prune >/dev/null) \
    || fail "could not place q-unanswered in Done for the archive guard test"
  out=$(wrapper_from_code "$dir" prune --keep 0 2>&1)
  rc=$?
  expect_code 2 "$rc" "prune done unanswered captain question"
  assert_contains "$out" "refusing to archive unanswered captain question q-unanswered" \
    "done prune refusal did not explain why"
  assert_absent "$home/data/done-archive.md" "refused done prune still archived q-unanswered"

  # Closing an unrelated task with Done retention skips archiving with a plain
  # reason rather than sweeping q-unanswered into done-archive.md.
  wrapper_from_code "$dir" add ordinary-1 "Ordinary ship work" >/dev/null
  out=$(wrapper_from_code "$dir" "done" ordinary-1 --keep 0 2>&1)
  rc=$?
  expect_code 0 "$rc" "done on unrelated task with unanswered captain question in Done"
  assert_contains "$out" "skipped Done archiving because captain question q-unanswered" \
    "done on unrelated task did not explain why Done archiving was skipped"
  assert_grep "q-unanswered" "$home/data/backlog.md" \
    "unanswered captain question disappeared from backlog.md"
  assert_absent "$home/data/done-archive.md" \
    "unrelated done archived the unanswered captain question"

  # fm_backlog_done (teardown's transition helper) also skips archiving rather
  # than sweeping q-unanswered when done_keep = 0.
  perl -0pi -e 's/done_keep = 10/done_keep = 0/' "$home/.tasks.toml"
  wrapper_from_code "$dir" add ordinary-2 "Second ordinary ship work" >/dev/null
  out=$(cd "$dir/code" && FM_HOME="$home" FM_ROOT_OVERRIDE="$dir/code" bash -c '
    . "$1/bin/fm-tasks-axi-lib.sh"
    . "$1/bin/fm-backlog-transition-lib.sh"
    fm_backlog_done "$2/data" ordinary-2 --note "closed"
  ' _ "$ROOT" "$home" 2>&1)
  rc=$?
  expect_code 0 "$rc" "fm_backlog_done with unanswered captain question in Done"
  assert_contains "$out" "skipped Done archiving because captain question q-unanswered" \
    "fm_backlog_done did not explain why Done archiving was skipped"
  assert_absent "$home/data/done-archive.md" \
    "fm_backlog_done archived the unanswered captain question"

  # Once q-unanswered points to a replacement (or is answered), prune allows archiving.
  perl -0pi -e 's/done_keep = 0/done_keep = 10/' "$home/.tasks.toml"
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" "$ROOT/bin/fm-captain-hold.sh" hold q-replacement \
    --title "Replacement question" --reason "choose option A, B, or C" --repo sample >/dev/null
  printf 'Option B.\n' > "$home/ans.txt"
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" "$ROOT/bin/fm-captain-hold.sh" answer q-replacement \
    --decision-file "$home/ans.txt" >/dev/null
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" "$ROOT/bin/fm-captain-hold.sh" supersede q-unanswered \
    --by q-replacement >/dev/null
  wrapper_from_code "$dir" prune --keep 0 >/dev/null 2> "$home/prune-ok.err" \
    || fail "prune refused after supersession pointer and answer were recorded: $(cat "$home/prune-ok.err")"
  assert_grep "q-unanswered" "$home/data/done-archive.md" \
    "superseded question was not archived after its pointer was recorded"
  assert_grep "q-replacement" "$home/data/done-archive.md" \
    "answered question was not archived after its answer was recorded"
  pass "archiving an unanswered captain question is refused or skipped with a plain reason until answered or superseded"
}

test_guard_reports_regular_code_root_backlog
test_guard_reports_foreign_link_and_archive
test_guard_silent_for_single_home
if [ "$HAVE_TASKS_AXI" = 1 ]; then
  test_bare_tasks_axi_fork_is_detected
  test_wrapper_writes_through_to_home
  test_transitions_never_write_code_root_data
  test_wrapper_overrides_ambient_file
  test_wrapper_refusals
  test_wrapper_refuses_add_start
  test_wrapper_single_home
  test_wrapper_ready_lists_highest_priority_first
  test_wrapper_ready_keeps_tasks_axi_order_when_the_reorder_fails
  test_wrapper_guards_archiving_unanswered_captain_questions
else
  echo "skip: tasks-axi not found; home-addressing cases not run"
fi
