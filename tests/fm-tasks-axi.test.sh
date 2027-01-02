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
# that the command refuses addressing it cannot keep correct, that a write
# carrying a title over 70 characters draws one warning line and still writes,
# and that bootstrap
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

# The plain-job-title check (AGENTS.md section 10 owns the convention): a
# title over 70 characters on add/create or update/edit draws exactly one
# warning line on stderr and still writes with tasks-axi's own exit status,
# and a title of exactly 70 characters draws nothing; the wrapper never
# refuses and never shortens a title.
test_wrapper_warns_on_long_title_but_still_writes() {
  local dir dir2 out rc body warns
  local t70 t71
  t70=$(awk 'BEGIN { for (i = 0; i < 70; i++) printf "x" }')
  t71=$(awk 'BEGIN { for (i = 0; i < 71; i++) printf "y" }')

  dir=$(make_split title-warn-add)
  out=$(wrapper_from_code "$dir" add tw-70 "$t70" 2>&1); rc=$?
  expect_code 0 "$rc" "add with a 70-character title"
  assert_not_contains "$out" "warning" "a 70-character title drew a warning"
  assert_grep "$t70" "$dir/home/data/backlog.md" "the 70-character title did not land"

  out=$(wrapper_from_code "$dir" add tw-71 "$t71" 2>&1); rc=$?
  expect_code 0 "$rc" "add with a 71-character title"
  warns=$(printf '%s\n' "$out" | grep -c '^fm-tasks-axi: warning:')
  [ "$warns" = 1 ] || fail "a 71-character title drew $warns warnings, expected 1: $out"
  assert_grep "$t71" "$dir/home/data/backlog.md" "the 71-character title was not written whole"

  out=$(wrapper_from_code "$dir" create tw-flag --title "$t71" 2>&1); rc=$?
  expect_code 0 "$rc" "create with a 71-character --title"
  warns=$(printf '%s\n' "$out" | grep -c '^fm-tasks-axi: warning:')
  [ "$warns" = 1 ] || fail "a 71-character --title drew $warns warnings, expected 1: $out"

  out=$(wrapper_from_code "$dir" add "$t71" --mint 2>&1); rc=$?
  expect_code 0 "$rc" "add --mint with a 71-character title"
  warns=$(printf '%s\n' "$out" | grep -c '^fm-tasks-axi: warning:')
  [ "$warns" = 1 ] || fail "a 71-character --mint title drew $warns warnings, expected 1: $out"

  dir2=$(make_split title-warn-update)
  wrapper_from_code "$dir2" add up-1 "update target" >/dev/null || fail "could not add up-1"
  out=$(wrapper_from_code "$dir2" update up-1 --title "$t70" 2>&1); rc=$?
  expect_code 0 "$rc" "update with a 70-character --title"
  assert_not_contains "$out" "warning" "a 70-character --title drew a warning"
  body=$(cat "$dir2/home/data/backlog.md")
  assert_not_contains "$body" "update target" "the 70-character retitle did not replace the old title"
  assert_grep "$t70" "$dir2/home/data/backlog.md" "the 70-character retitle did not land"

  out=$(wrapper_from_code "$dir2" update up-1 --title="$t71" 2>&1); rc=$?
  expect_code 0 "$rc" "update with a 71-character --title= form"
  warns=$(printf '%s\n' "$out" | grep -c '^fm-tasks-axi: warning:')
  [ "$warns" = 1 ] || fail "a 71-character --title= form drew $warns warnings, expected 1: $out"
  body=$(cat "$dir2/home/data/backlog.md")
  assert_grep "$t71" "$dir2/home/data/backlog.md" "the 71-character retitle did not land whole"
  assert_not_contains "$body" "$t70" "the second retitle left the first new title behind"

  out=$(wrapper_from_code "$dir2" start up-1 2>&1); rc=$?
  expect_code 0 "$rc" "start a row"
  assert_not_contains "$out" "warning" "a non-write command drew the title warning"
  pass "fm-tasks-axi.sh warns once on a title over 70 characters, stays silent at 70, and still writes both"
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

held_ids_from_ready() {  # <case-dir>
  wrapper_from_code "$1" ready --include-held \
    | awk '/^held\[/ { h = 1; next } h && /^[[:space:]]/ { sub(/^[[:space:]]+/, ""); sub(/,.*/, ""); print; next } { h = 0 }' \
    | tr '\n' ' '
}

test_wrapper_ready_honours_explicit_queue_order_and_drops_stale_ids() {
  local dir out
  dir=$(make_split ready-queue-order)
  for id in plain-a low-b next-c plain-d now-e; do
    wrapper_from_code "$dir" add "$id" "task $id" >/dev/null || fail "could not add $id"
  done
  wrapper_from_code "$dir" update now-e --priority 0 >/dev/null || fail "could not prioritize now-e"
  wrapper_from_code "$dir" update next-c --priority 1 >/dev/null || fail "could not prioritize next-c"
  wrapper_from_code "$dir" update low-b --priority 3 >/dev/null || fail "could not deprioritize low-b"
  for id in held-1 held-2 held-3; do
    wrapper_from_code "$dir" add "$id" "held $id" >/dev/null || fail "could not add $id"
    wrapper_from_code "$dir" hold "$id" --reason "waiting" >/dev/null || fail "could not hold $id"
  done
  wrapper_from_code "$dir" add done-z "closed task" >/dev/null || fail "could not add done-z"
  wrapper_from_code "$dir" 'done' done-z >/dev/null || fail "could not close done-z"
  wrapper_from_code "$dir" add flight-w "in-flight task" >/dev/null || fail "could not add flight-w"
  wrapper_from_code "$dir" start flight-w >/dev/null || fail "could not start flight-w"

  cat > "$dir/home/data/queue-order" <<'EOF'
# captain-set order
done-z
vanished-x
flight-w
plain-d
low-b
plain-d
held-3
held-1
EOF
  [ "$(ready_ids "$dir")" = "plain-d low-b now-e next-c plain-a " ] \
    || fail "explicit queue order did not lead before priority order: $(ready_ids "$dir")"
  [ "$(held_ids_from_ready "$dir")" = "held-3 held-1 held-2 " ] \
    || fail "held items in ready --include-held did not honour explicit queue order: $(held_ids_from_ready "$dir")"

  # Explicit order beats an earlier priority 0 on a listed task.
  printf 'plain-a\nnow-e\n' > "$dir/home/data/queue-order"
  [ "$(ready_ids "$dir")" = "plain-a now-e next-c plain-d low-b " ] \
    || fail "explicit queue order did not override priority 0: $(ready_ids "$dir")"

  if command -v gawk >/dev/null 2>&1; then
    mkdir -p "$dir/fakebin"
    printf '#!/usr/bin/env bash\nexec gawk --posix "$@"\n' > "$dir/fakebin/awk"
    chmod +x "$dir/fakebin/awk"
    [ "$(PATH="$dir/fakebin:$PATH" ready_ids "$dir")" = "plain-a now-e next-c plain-d low-b " ] \
      || fail "queue-order reorder failed under strict POSIX awk"
  fi
  out=$(wrapper_from_code "$dir" ready --include-held) || fail "ready --include-held failed"
  assert_not_contains "$out" "done-z" "closed id leaked into ready output: $out"
  assert_not_contains "$out" "vanished-x" "vanished id leaked into ready output: $out"
  pass "fm-tasks-axi.sh ready and ready --include-held honour data/queue-order first, drop closed/vanished ids, and fall back to priority order"
}

test_session_start_backlog_honours_explicit_queue_order() {
  local dir out ready_lines held_lines
  dir=$(make_split session-start-queue-order)
  for id in plain-a now-b plain-c; do
    wrapper_from_code "$dir" add "$id" "task $id" >/dev/null || fail "could not add $id"
  done
  wrapper_from_code "$dir" update now-b --priority 0 >/dev/null || fail "could not prioritize now-b"
  for id in held-a held-b held-c; do
    wrapper_from_code "$dir" add "$id" "held $id" >/dev/null || fail "could not add $id"
    wrapper_from_code "$dir" hold "$id" --reason "waiting" --kind captain >/dev/null || fail "could not hold $id"
  done
  printf 'plain-c\nplain-a\nheld-c\nheld-a\n' > "$dir/home/data/queue-order"
  # Exercise session-start's compact backlog renderer in read-only reemit-free mode.
  out=$(
    FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$dir/home" \
    FM_DATA_OVERRIDE="$dir/home/data" FM_STATE_OVERRIDE="$dir/home/state" \
    FM_CONFIG_OVERRIDE="$dir/home/config" FM_PROJECTS_OVERRIDE="$dir/home/projects" \
    FM_SESSION_START_SKIP_NETWORK=1 \
    bash "$ROOT/bin/fm-session-start.sh" 2>/dev/null
  ) || true
  ready_lines=$(printf '%s\n' "$out" \
    | awk '/^ready queued / { s = 1; next } s && /^ready\[/ { r = 1; next } r && /^[[:space:]]/ { sub(/^[[:space:]]+/, ""); sub(/,.*/, ""); print; next } r { exit }' \
    | tr '\n' ' ')
  held_lines=$(printf '%s\n' "$out" \
    | awk '/^held / { s = 1; next } s && /^tasks\[/ { r = 1; next } r && /^[[:space:]]/ { sub(/^[[:space:]]+/, ""); sub(/,.*/, ""); print; next } r { exit }' \
    | tr '\n' ' ')
  [ "$ready_lines" = "plain-c plain-a now-b " ] \
    || fail "session-start ready group did not honour data/queue-order: '$ready_lines'"
  [ "$held_lines" = "held-c held-a held-b " ] \
    || fail "session-start held group did not honour data/queue-order: '$held_lines'"
  pass "fm-session-start.sh lists both ready and held backlog groups in explicit queue order"
}

# A home the Plan copies, over a temporary store: add names the task's epic.
test_add_names_its_plan_parent() {
  local dir out rc
  if ! command -v work-axi >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1; then
    pass "skip: add parent rule needs work-axi and jq"
    return 0
  fi
  dir=$(make_split plan-parent)
  mkdir -p "$dir/deck"
  jq -n --arg h "t=$dir/home" '{fleetHomes: [$h]}' > "$dir/deck/config.json"
  # shellcheck disable=SC2030,SC2031 # each case's environment ends with it
  (
    export WORK_DB_PATH="$dir/work.sqlite" QUARTERDECK_HOME="$dir/deck"
    # The background copy is a separate case; here only the add itself writes.
    mkdir -p "$dir/plainbin"
    # shellcheck disable=SC2016 # the stub expands $1 and $@ when it runs, not here
    printf '#!/usr/bin/env bash\n[ "$1" != import ] || exit 0\nif [ "$1 $2 $3" = "project show alpha" ] && [ -e %q ]; then %q "$@" | jq ".document_rules = [{}]"; exit; fi\nexec %q "$@"\n' \
      "$dir/ruled" "$(command -v work-axi)" "$(command -v work-axi)" > "$dir/plainbin/work-axi"
    chmod +x "$dir/plainbin/work-axi"
    PATH="$dir/plainbin:$PATH"
    work-axi home add t --role first_mate >/dev/null
    work-axi project set alpha --origin acme/alpha-web >/dev/null
    work-axi add initiative ini --name Ini --home t --asked "test fixture" >/dev/null
    work-axi add epic ep --parent ini --name Ep --home t >/dev/null
    parent_of() { work-axi show "$1" --json | jq -r .parent.key; }

    rc=0
    out=$(wrapper_from_code "$dir" add t0 "no place" 2>&1) || rc=$?
    assert_equals 2 "$rc" "add with no parent must refuse"
    assert_contains "$out" "--unsorted" "the refusal must name the choices"
    ! grep -q 't0' "$dir/home/data/backlog.md" || fail "a refused add wrote a row"
    rc=0
    wrapper_from_code "$dir" add t0 "bad epic" --epic nope >/dev/null 2>&1 || rc=$?
    assert_equals 2 "$rc" "an unknown epic must refuse"

    wrapper_from_code "$dir" add t1 "fix a crash" --epic ep --asked "test fixture" >/dev/null || fail "--epic add failed"
    assert_equals ep "$(parent_of t1)" "--epic did not set the parent"
    assert_equals feature "$(work-axi show t1 --json | jq -r .item.work_type)" "a title must not set the work type"
    long='Require every new backlog task to name an existing epic or propose one under an "initiative"'
    wrapper_from_code "$dir" add t7 "$long" --epic ep --asked "test fixture" >/dev/null || fail "long title add failed"
    assert_equals "$long" "$(work-axi show t7 --json | jq -r .item.name)" "a long title reached the Plan shortened"
    wrapper_from_code "$dir" add t2 "follow up" --epic=t1 --json --repo alpha --piece-of t1 >/dev/null || fail "task --epic failed"
    project_of() { work-axi show "$1" --json | jq -r '.project.name // "none"'; }
    assert_equals alpha "$(project_of t2)" "the row's repository did not become its project"
    assert_equals none "$(project_of t1)" "a row with no repository was given a project"
    wrapper_from_code "$dir" add t12 "text output" --epic ep --repo alpha --asked "test fixture" >/dev/null || fail "--repo add failed"
    assert_equals alpha "$(project_of t12)" "the repository was lost from the plain output"
    out=$(wrapper_from_code "$dir" add t13 "stranger" --epic ep --repo not-in-plan --asked "test fixture" 2>&1) \
      || fail "a repository the Plan does not know failed the add: $out"
    assert_equals none "$(project_of t13)" "an unknown repository became a project"
    assert_contains "$out" "the Plan has no project for the repository not-in-plan" "an unknown repository was dropped in silence"
    # The project is found by its repository: its name alone, or the origin of this home's clone.
    wrapper_from_code "$dir" add t20 "by repository" --epic ep --repo alpha-web --size-hours 1.5 --asked "test fixture" >/dev/null \
      || fail "an add under the repository's own name failed"
    assert_equals alpha "$(project_of t20)" "the repository's own name did not find the project"
    assert_equals 1.5 "$(work-axi show t20 --json | jq -r .item.size_hours)" "--size-hours did not reach the Plan"
    git init -q "$dir/home/projects/local-name"
    git -C "$dir/home/projects/local-name" remote add origin https://github.com/acme/alpha-web.git
    wrapper_from_code "$dir" add t21 "by clone" --epic ep --repo local-name --asked "test fixture" >/dev/null \
      || fail "an add under the clone's name failed"
    assert_equals alpha "$(project_of t21)" "the origin of the clone did not find the project"
    # Once a project has rules, a new feature is not filed under an unknown one.
    : > "$dir/ruled"
    rc=0
    out=$(wrapper_from_code "$dir" add t22 "stranger" --epic ep --repo not-in-plan --asked "test fixture" 2>&1) || rc=$?
    assert_equals 2 "$rc" "a feature under an unknown repository was filed: $out"
    assert_contains "$out" "work-axi project list" "the refusal does not say how to go on: $out"
    ! grep -q t22 "$dir/home/data/backlog.md" || fail "a refused feature wrote a row"
    rc=0
    out=$(wrapper_from_code "$dir" add t24 "nameless" --epic ep --asked "test fixture" 2>&1) || rc=$?
    assert_equals 2 "$rc" "a feature that names no repository was filed: $out"
    assert_contains "$out" "name it with --repo" "the refusal does not say how to go on: $out"
    ! grep -q t24 "$dir/home/data/backlog.md" || fail "a refused nameless feature wrote a row"
    wrapper_from_code "$dir" add t22 "stranger" --epic ep --repo not-in-plan --bug "it breaks" >/dev/null 2>&1 \
      || fail "a bug fix under an unknown repository was refused"
    wrapper_from_code "$dir" add t23 "look" --epic ep --repo=not-in-plan --kind=scout --asked "test fixture" >/dev/null 2>&1 \
      || fail "research under an unknown repository was refused"
    rm "$dir/ruled"
    assert_equals ep "$(parent_of t13)" "an unknown repository lost the task's place"
    assert_equals ep "$(parent_of t2)" "a task --epic did not share its epic"
    wrapper_from_code "$dir" add t3 "new area" --new-epic "New Area" --initiative ini --asked "test fixture" >/dev/null \
      || fail "--new-epic add failed"
    assert_equals new-area "$(parent_of t3)" "--new-epic did not create the parent"
    wrapper_from_code "$dir" add t4 "odd one" --unsorted "no area fits" --asked "test fixture" >/dev/null || fail "--unsorted failed"
    assert_equals unsorted-t "$(parent_of t4)" "--unsorted did not file under Unsorted"
    assert_contains "$(work-axi show t4 --json)" "Unsorted: no area fits" "--unsorted lost its reason"
    # Without a reason, --new-epic under an approved initiative keeps the row,
    # never marks the task as approved, and reports when the Plan holds it back
    # (work-axi before 0.2) or does not take it (0.2 on).
    rc=0
    out=$(wrapper_from_code "$dir" add t8 "approved area" --new-epic "Approved Area" --initiative ini 2>&1) || rc=$?
    grep -q 't8' "$dir/home/data/backlog.md" || fail "a --new-epic add without a reason lost its row"
    if work-axi show t8 >/dev/null 2>&1; then
      assert_equals 0 "$rc" "a --new-epic add the Plan took failed: $out"
      assert_equals approved-area "$(parent_of t8)" "--new-epic did not create the parent"
      assert_equals parent "$(work-axi show t8 --json | jq -r .item.approval_basis)" \
        "a task filed without --asked was marked as asked for"
    elif [ "$rc" -eq 0 ]; then
      assert_contains "$out" "holds t8 back" "a held-back --new-epic add did not report being held back: $out"
      assert_equals false "$(work-axi may-start t8 --json | jq -r .may_start)" \
        "a task filed with no reason was recorded as approved"
    else
      assert_equals 1 "$rc" "a --new-epic add the Plan refused has the wrong exit"
      assert_contains "$out" "the row is added, but the Plan was not written" "the refused Plan write was not reported: $out"
      assert_contains "$out" "--asked" "the refused Plan write does not name the reasons to give: $out"
      ! work-axi show approved-area >/dev/null 2>&1 || fail "a refused task still left its new epic in the Plan"
    fi
    # What the Plan would not take refuses before the backlog row.
    work-axi add initiative waiting --name Waiting --home t --benefit b --source s --size small --about-tasks 2 >/dev/null
    work-axi add initiative old --name Old --home t --asked "test fixture" >/dev/null
    work-axi add initiative shut --name Shut --home t --asked "test fixture" >/dev/null
    for key in bugfix shut-epic gone-epic; do
      work-axi add epic "$key" --parent ini --name "$key" --home t >/dev/null
      work-axi add task "in-$key" --parent "$key" --name "in $key" --home t --asked "test fixture" >/dev/null
    done
    before=$(cat "$dir/home/data/backlog.md")
    rc=0
    out=$(wrapper_from_code "$dir" add t9 "no asked" --unsorted "no area fits" 2>&1) || rc=$?
    assert_equals 2 "$rc" "--unsorted without --asked must refuse"
    assert_contains "$out" "--asked" "the --unsorted refusal must name --asked"
    for refused in 'add --kind ship t10 late-id --unsorted why' 'add t11 question --kind captain --unsorted why' \
      'add title --mint --unsorted why' 'add t12 waiting --new-epic Fresh --initiative waiting' \
      'add t14 sized --epic ep --size huge' \
      'add t14 sized --epic ep --asked words --size-hours huge'; do
      rc=0
      # shellcheck disable=SC2086 # Split the case into words.
      wrapper_from_code "$dir" $refused >/dev/null 2>&1 || rc=$?
      assert_equals 2 "$rc" "must refuse: $refused"
    done
    assert_equals "$before" "$(cat "$dir/home/data/backlog.md")" "a refused add changed the backlog"
    # A parent the Plan does not count as approved, or a closed one, cannot take
    # a task unasked, whether it is named itself or through a task in it.
    mkdir -p "$dir/unapproved"
    cat > "$dir/unapproved/work-axi" <<SH
#!/usr/bin/env bash
case "\$1 \$2" in
  "show old") set_to='.item.approval_basis = "earlier"' ;;
  "show bugfix") set_to='.item.approval_basis = "bug"' ;;
  "show shut"|"show shut-epic") set_to='.item.closed_as = "done"' ;;
  "show gone-epic") set_to='.item.closed_at = "2026-01-01T00:00:00Z"' ;;
  *) exec "$(command -v work-axi)" "\$@" ;;
esac
"$(command -v work-axi)" "\$@" | jq "\$set_to"
SH
    chmod +x "$dir/unapproved/work-axi"
    for place in "--new-epic Fresh --initiative old" "--new-epic Fresh --initiative shut" \
      "--epic bugfix" "--epic in-bugfix" "--epic shut-epic" "--epic in-shut-epic" \
      "--epic gone-epic" "--epic in-gone-epic"; do
      rc=0
      # shellcheck disable=SC2086 # Split the place flags into words.
      out=$(PATH="$dir/unapproved:$PATH" wrapper_from_code "$dir" add t15 "unapproved" $place 2>&1) || rc=$?
      assert_equals 2 "$rc" "must refuse without --asked: $place"
      assert_contains "$out" "--asked" "the refusal must name --asked: $place"
    done
    assert_equals "$before" "$(cat "$dir/home/data/backlog.md")" "a refused add changed the backlog"
    PATH="$dir/unapproved:$PATH" wrapper_from_code "$dir" add t16 "asked for" --epic bugfix --asked "test fixture" >/dev/null \
      || fail "--asked under an unapproved epic failed"
    assert_equals bugfix "$(parent_of t16)" "--asked did not file under the named epic"
    wrapper_from_code "$dir" add auth-refresh "refresh tokens" --kind scout \
      --asked "test fixture" --new-epic "Auth refresh" --initiative ini >/dev/null || fail "new epic named like its task failed"
    assert_equals "Auth refresh" "$(work-axi show auth-refresh --json | jq -r .parent.name)" \
      "a new epic that slugs to the task id did not take the task"
    assert_equals research "$(work-axi show auth-refresh --json | jq -r .item.work_type)" "a scout is research"

    wrapper_from_code "$dir" add q1 "which one?" --kind captain >/dev/null \
      || fail "a captain question must need no place"
    wrapper_from_code "$dir" add q2 "and here?" --kind=captain --epic ep --asked "test fixture" >/dev/null \
      || fail "placed question failed"
    assert_equals ep "$(parent_of q2)" "a captain question did not take the place given"

    # A key the Plan holds as something else, or for another home, stays put.
    work-axi home add other --role first_mate >/dev/null
    work-axi add task theirs --parent ep --name "other home" --home other --asked "test fixture" >/dev/null
    for key in new-area theirs; do
      for place in "--unsorted why" "--epic ep" "--new-epic Fresh --initiative ini"; do
        wrapper_from_code "$dir" rm "$key" >/dev/null 2>&1 || true
        rc=0
        # shellcheck disable=SC2086 # Split the place flags into words.
        out=$(wrapper_from_code "$dir" add "$key" "taken key" $place 2>&1) || rc=$?
        assert_equals 1 "$rc" "a taken key must fail: $key $place"
        assert_contains "$out" "rm $key" "a taken key must say how to finish: $key $place"
        grep -q "$key" "$dir/home/data/backlog.md" || fail "the row for $key was not kept"
      done
    done
    assert_equals epic "$(work-axi show new-area --json | jq -r .item.level)" "the epic was changed"
    assert_equals 0 "$(work-axi show new-area --json | jq '.notes | length')" "the epic took a note"
    assert_equals ep "$(parent_of theirs)" "another home's task was moved"
    ! work-axi show theirs-epic >/dev/null 2>&1 || fail "a failed record left an empty epic"

    # The backlog copy can put a task in the Plan before the wrapper does.
    work-axi add task h1 --parent ep --name "copied first" --home t --asked "test fixture" >/dev/null
    wrapper_from_code "$dir" add h1 "held one" --new-epic "Later" --initiative ini >/dev/null \
      || fail "--new-epic add of a held task failed"
    assert_equals Later "$(work-axi show h1 --json | jq -r .parent.name)" "a held task did not move to the new epic"
    work-axi add task h2 --unsorted "copied" --name "held two" --home t --asked "test fixture" >/dev/null
    wrapper_from_code "$dir" add h2 "held two" --unsorted "still unplaced" >/dev/null \
      || fail "--unsorted add of a held task failed"
    assert_contains "$(work-axi show h2 --json)" "Unsorted: still unplaced" "a held task lost its reason"

    mkdir -p "$dir/fakebin"
    # shellcheck disable=SC2016 # the stub expands $1 and $2 when it runs, not here
    printf '#!/usr/bin/env bash\n[ "$1 $2" != "add task" ] || exit 1\nexec %q "$@"\n' \
      "$(command -v work-axi)" > "$dir/fakebin/work-axi"
    chmod +x "$dir/fakebin/work-axi"
    rc=0
    out=$(PATH="$dir/fakebin:$PATH" wrapper_from_code "$dir" add t6 "late one" --unsorted "no area yet" --asked "test fixture" 2>&1) || rc=$?
    assert_equals 1 "$rc" "a failed Plan write must report failure"
    grep -q 't6' "$dir/home/data/backlog.md" || fail "a failed Plan write lost the row"
    eval "$(sed -n 's/^  work-axi /work-axi /p' <<<"$out")" >/dev/null || fail "the printed command failed: $out"
    assert_equals unsorted-t "$(parent_of t6)" "the printed command did not file the task"
    wrapper_from_code "$dir" add t1 "fix a crash" >/dev/null || fail "re-adding a row must need no flag"
  ) || exit 1

  # A home the Plan does not copy behaves as before, flags and all.
  WORK_DB_PATH="$dir/absent.sqlite" wrapper_from_code "$dir" add t5 "plain" --epic ep --asked "words" >/dev/null \
    || fail "add without a Plan store must still work"
  pass "add names its Plan parent"
}

# The Plan may know a home by another name than fleetHomes does: the Plan name
# is found by the home's records path, else the fleetHomes name stands.
test_add_uses_the_plan_name_of_this_home() {
  local dir
  if ! command -v work-axi >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1; then
    pass "skip: Plan home name rule needs work-axi and jq"
    return 0
  fi
  dir=$(make_split plan-name)
  mkdir -p "$dir/deck"
  jq -n --arg h "t=$dir/home" '{fleetHomes: [$h]}' > "$dir/deck/config.json"
  # shellcheck disable=SC2030,SC2031 # each case's environment ends with it
  (
    export WORK_DB_PATH="$dir/work.sqlite" QUARTERDECK_HOME="$dir/deck"
    mkdir -p "$dir/plainbin" "$dir/nolist"
    # shellcheck disable=SC2016 # the stub expands $1 and $@ when it runs, not here
    printf '#!/usr/bin/env bash\n[ "$1" != import ] || exit 0\nexec %q "$@"\n' \
      "$(command -v work-axi)" > "$dir/plainbin/work-axi"
    # shellcheck disable=SC2016 # the stub expands $1 and $@ when it runs, not here
    printf '#!/usr/bin/env bash\n[ "$1" != home ] || exit 1\nexec %q "$@"\n' \
      "$dir/plainbin/work-axi" > "$dir/nolist/work-axi"
    chmod +x "$dir/plainbin/work-axi" "$dir/nolist/work-axi"
    PATH="$dir/plainbin:$PATH"
    # shellcheck source=bin/fm-plan-parent-lib.sh disable=SC1091
    . "$ROOT/bin/fm-plan-parent-lib.sh"
    label() { fm_plan_home_label "$dir/home" "$dir/home/data"; }

    work-axi home add t --role first_mate >/dev/null
    work-axi home add far --role second_mate --host elsewhere --records-path "$dir/home" >/dev/null
    assert_equals t "$(label)" "with no records path the fleetHomes name must stand"
    work-axi home add t --role first_mate --records-path "$dir/home" >/dev/null
    assert_equals t "$(label)" "a matching name changed"

    rm -f "$WORK_DB_PATH"*
    work-axi home add "Main (laptop)" --role first_mate --records-path "$dir/home" >/dev/null
    work-axi add initiative ini --name Ini --home "Main (laptop)" --asked "test fixture" >/dev/null
    work-axi add epic ep --parent ini --name Ep --home "Main (laptop)" >/dev/null
    wrapper_from_code "$dir" add t1 "fix a crash" --epic ep --asked "test fixture" >/dev/null \
      || fail "--epic add failed under a differing Plan name"
    assert_equals "Main (laptop)" "$(work-axi show t1 --json | jq -r .home.name)" "the task is under the wrong home"
    assert_equals t "$(PATH="$dir/nolist:$PATH" label)" "a failed home list must keep the fleetHomes name"
  ) || exit 1
  pass "add uses this home's Plan name"
}

# Passing each reason records it on the task in the Plan, and an add with no
# reason keeps the backlog row while reporting in plain words that the Plan
# holds the task back (based on what work-axi reports, never on words in the
# title).
test_add_passes_reasons_and_reports_held_back() {
  local dir out err rc before
  if ! command -v work-axi >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1; then
    pass "skip: add reason rule needs work-axi and jq"
    return 0
  fi
  dir=$(make_split plan-reasons)
  mkdir -p "$dir/deck"
  jq -n --arg h "t=$dir/home" '{fleetHomes: [$h]}' > "$dir/deck/config.json"
  # shellcheck disable=SC2030,SC2031 # each case's environment ends with it
  (
    export WORK_DB_PATH="$dir/work.sqlite" QUARTERDECK_HOME="$dir/deck"
    mkdir -p "$dir/plainbin"
    # shellcheck disable=SC2016 # the stub expands $1 and $@ when it runs, not here
    printf '#!/usr/bin/env bash\n[ "$1" != import ] || exit 0\nexec %q "$@"\n' \
      "$(command -v work-axi)" > "$dir/plainbin/work-axi"
    chmod +x "$dir/plainbin/work-axi"
    PATH="$dir/plainbin:$PATH"
    work-axi home add t --role first_mate >/dev/null
    work-axi add initiative ini --name Ini --home t --asked "test fixture" >/dev/null
    work-axi add epic ep --parent ini --name Ep --home t >/dev/null

    # 1. --asked records approval_basis=asked and the given words.
    err=$(wrapper_from_code "$dir" add r-asked "asked task" --epic ep --asked "please build this" 2>&1 >/dev/null) \
      || fail "--asked add failed: $err"
    assert_equals "" "$err" "--asked drew unexpected stderr: $err"
    assert_equals asked "$(work-axi show r-asked --json | jq -r .item.approval_basis)" "--asked did not record basis"
    assert_equals "please build this" "$(work-axi show r-asked --json | jq -r .item.approval_evidence)" "--asked did not record evidence"
    assert_equals true "$(work-axi may-start r-asked --json | jq -r .may_start)" "--asked task cannot start"

    # 2. --piece-of records approval_basis=piece against the approved task.
    err=$(wrapper_from_code "$dir" add r-piece "piece task" --epic ep --piece-of r-asked 2>&1 >/dev/null) \
      || fail "--piece-of add failed: $err"
    assert_equals "" "$err" "--piece-of drew unexpected stderr: $err"
    assert_equals piece "$(work-axi show r-piece --json | jq -r .item.approval_basis)" "--piece-of did not record basis"
    assert_equals r-asked "$(work-axi show r-piece --json | jq -r .item.approval_evidence)" "--piece-of did not record evidence"
    assert_equals true "$(work-axi may-start r-piece --json | jq -r .may_start)" "--piece-of task cannot start"

    # 3. --type bug with --bug, --bug alone (defaults to bug), and scout + --type bug --bug.
    err=$(wrapper_from_code "$dir" add r-bug "crash on empty input" --epic ep --type bug --bug "panics on empty list" 2>&1 >/dev/null) \
      || fail "--type bug --bug add failed: $err"
    assert_equals "" "$err" "--type bug --bug drew unexpected stderr: $err"
    assert_equals bug "$(work-axi show r-bug --json | jq -r .item.work_type)" "--type bug was not recorded"
    assert_equals bug "$(work-axi show r-bug --json | jq -r .item.approval_basis)" "--bug did not record basis"
    assert_equals "panics on empty list" "$(work-axi show r-bug --json | jq -r .item.approval_evidence)" "--bug did not record evidence"
    assert_equals true "$(work-axi may-start r-bug --json | jq -r .may_start)" "--bug task cannot start"

    err=$(wrapper_from_code "$dir" add r-bug-def "timeout crash" --epic ep --bug="hangs on retry" 2>&1 >/dev/null) \
      || fail "--bug without --type failed: $err"
    assert_equals "" "$err" "--bug alone drew unexpected stderr: $err"
    assert_equals bug "$(work-axi show r-bug-def --json | jq -r .item.work_type)" "--bug did not default work_type to bug"
    assert_equals bug "$(work-axi show r-bug-def --json | jq -r .item.approval_basis)" "--bug alone did not record basis"

    err=$(wrapper_from_code "$dir" add r-bug-scout "repro crash" --kind scout --epic ep --type bug --bug "intermittent panic" 2>&1 >/dev/null) \
      || fail "scout --type bug --bug failed: $err"
    assert_equals "" "$err" "scout --type bug --bug drew unexpected stderr: $err"
    assert_equals bug "$(work-axi show r-bug-scout --json | jq -r .item.work_type)" "explicit --type bug did not override scout default"
    assert_equals bug "$(work-axi show r-bug-scout --json | jq -r .item.approval_basis)" "scout --bug did not record basis"

    # 4. --urgent with --type bug, --type operation, and default bug type.
    err=$(wrapper_from_code "$dir" add r-urg-bug "login outage" --epic ep --type bug --urgent "all sign-ins fail" 2>&1 >/dev/null) \
      || fail "--type bug --urgent add failed: $err"
    assert_equals "" "$err" "--type bug --urgent drew unexpected stderr: $err"
    assert_equals bug "$(work-axi show r-urg-bug --json | jq -r .item.work_type)" "--type bug --urgent lost work_type"
    assert_equals urgent "$(work-axi show r-urg-bug --json | jq -r .item.approval_basis)" "--urgent did not record basis"
    assert_equals "all sign-ins fail" "$(work-axi show r-urg-bug --json | jq -r .item.approval_evidence)" "--urgent did not record evidence"
    assert_equals true "$(work-axi may-start r-urg-bug --json | jq -r .may_start)" "--urgent task cannot start"

    err=$(wrapper_from_code "$dir" add r-urg-op "disk full" --epic ep --type operation --urgent "root volume at 99%" 2>&1 >/dev/null) \
      || fail "--type operation --urgent add failed: $err"
    assert_equals "" "$err" "--type operation --urgent drew unexpected stderr: $err"
    assert_equals operation "$(work-axi show r-urg-op --json | jq -r .item.work_type)" "--type operation was not recorded"
    assert_equals urgent "$(work-axi show r-urg-op --json | jq -r .item.approval_basis)" "--type operation --urgent did not record basis"

    err=$(wrapper_from_code "$dir" add r-urg-def "alerting down" --epic ep --urgent "pager silent" 2>&1 >/dev/null) \
      || fail "--urgent default type add failed: $err"
    assert_equals "" "$err" "--urgent default drew unexpected stderr: $err"
    assert_equals bug "$(work-axi show r-urg-def --json | jq -r .item.work_type)" "--urgent did not default work_type to bug"
    assert_equals urgent "$(work-axi show r-urg-def --json | jq -r .item.approval_basis)" "--urgent default did not record basis"

    # 5. --unsorted works with --piece-of, --type bug --bug, and --urgent.
    wrapper_from_code "$dir" add u-piece "unsorted piece" --unsorted "area unclear" --piece-of r-asked >/dev/null \
      || fail "--unsorted --piece-of failed"
    assert_equals piece "$(work-axi show u-piece --json | jq -r .item.approval_basis)" "--unsorted --piece-of did not record basis"
    wrapper_from_code "$dir" add u-bug "unsorted bug" --unsorted "area unclear" --type bug --bug "broken export" >/dev/null \
      || fail "--unsorted --bug failed"
    assert_equals bug "$(work-axi show u-bug --json | jq -r .item.approval_basis)" "--unsorted --bug did not record basis"
    wrapper_from_code "$dir" add u-urg "unsorted urgent" --unsorted "area unclear" --type operation --urgent "cert expires tonight" >/dev/null \
      || fail "--unsorted --urgent failed"
    assert_equals urgent "$(work-axi show u-urg --json | jq -r .item.approval_basis)" "--unsorted --urgent did not record basis"

    # 6. Conflicting or malformed reason flags refuse before touching the backlog.
    before=$(cat "$dir/home/data/backlog.md")
    rc=0; wrapper_from_code "$dir" add bad-1 "two" --epic ep --asked "do it" --bug "broken" >/dev/null 2>&1 || rc=$?
    assert_equals 2 "$rc" "must refuse two reasons"
    rc=0; wrapper_from_code "$dir" add bad-2 "wrong type" --epic ep --type feature --bug "broken" >/dev/null 2>&1 || rc=$?
    assert_equals 2 "$rc" "must refuse --type feature --bug"
    rc=0; wrapper_from_code "$dir" add bad-3 "wrong urg" --epic ep --type feature --urgent "now" >/dev/null 2>&1 || rc=$?
    assert_equals 2 "$rc" "must refuse --type feature --urgent"
    rc=0; wrapper_from_code "$dir" add bad-4 "blank" --epic ep --asked "   " >/dev/null 2>&1 || rc=$?
    assert_equals 2 "$rc" "must refuse blank --asked"
    rc=0; wrapper_from_code "$dir" add bad-5 "type only unsorted" --unsorted "why" --type design >/dev/null 2>&1 || rc=$?
    assert_equals 2 "$rc" "must refuse --unsorted with --type alone and no reason"
    assert_equals "$before" "$(cat "$dir/home/data/backlog.md")" "a refused reason add changed the backlog"

    # 7. No reason under an approved epic keeps the backlog row, names the
    # options that let it in, and never records the task as approved - even when
    # the title mentions a bug or request. A Plan that keeps ideas holds it back
    # (one line, exit 0); one that asks more of an idea refuses it (exit 1).
    no_reason_add() {  # <id> <title> [<flag>]; leaves its stdout in $out
      rc=0
      out=$(wrapper_from_code "$dir" add "$1" "$2" --epic ep ${3:+"$3"} 2>"$dir/held.err") || rc=$?
      err=$(cat "$dir/held.err")
      grep -q "$1" "$dir/home/data/backlog.md" || fail "a no-reason add lost its backlog row: $err"
      case "$rc" in
        0)
          assert_equals 1 "$(printf '%s\n' "$err" | wc -l | tr -d ' ')" "expected one held-back line, got: $err"
          assert_contains "$err" "holds $1 back" "held-back message did not name the task: $err"
          assert_contains "$err" "--type bug --bug" "held-back message did not name --type bug --bug: $err"
          assert_equals waiting "$(work-axi wave list --json | jq -r --arg id "$1" '.ideas[] | select(.key == $id) | .state')" \
            "a task with no reason is not waiting in the Next wave card"
          ;;
        1)
          assert_contains "$err" "the row is added, but the Plan was not written" "the refusal did not say what was saved: $err"
          assert_contains "$err" "$1" "the refusal did not name the task: $err"
          assert_contains "$err" "--bug" "the refusal did not name --bug: $err"
          ;;
        *) fail "no-reason add of $1 exited $rc: $err" ;;
      esac
      assert_contains "$err" "--asked" "the message did not name --asked: $err"
      assert_contains "$err" "--piece-of" "the message did not name --piece-of: $err"
      assert_contains "$err" "--urgent" "the message did not name --urgent: $err"
      ! work-axi show "$1" >/dev/null 2>&1 || fail "a task with no reason was added as an approved Plan item"
      assert_equals false "$(work-axi may-start "$1" --json | jq -r .may_start)" "a task with no reason may start"
    }
    no_reason_add r-held "captain asked to fix a crash"
    no_reason_add r-held-json "another unapproved idea" --json
    [ "$rc" -ne 0 ] || assert_equals r-held-json "$(jq -r '.task.id' <<<"$out")" "the held-back notice corrupted --json stdout: $out"

    # 8. Held-back reporting follows what work-axi reports, not the caller's flags.
    mkdir -p "$dir/stub-in" "$dir/stub-held"
    cat > "$dir/stub-in/work-axi" <<SH
#!/usr/bin/env bash
case "\$1 \$2" in
  "add task") printf '{"item":{"key":"%s"},"created":true,"changed":true}\n' "\$3"; exit 0 ;;
  "import "*) exit 0 ;;
  *) exec "$(command -v work-axi)" "\$@" ;;
esac
SH
    cat > "$dir/stub-held/work-axi" <<SH
#!/usr/bin/env bash
case "\$1 \$2" in
  "add task") printf '{"result":"suggested","idea":{"key":"%s","state":"waiting"}}\n' "\$3"; exit 0 ;;
  "import "*) exit 0 ;;
  *) exec "$(command -v work-axi)" "\$@" ;;
esac
SH
    chmod +x "$dir/stub-in/work-axi" "$dir/stub-held/work-axi"
    err=$(PATH="$dir/stub-in:$PATH" wrapper_from_code "$dir" add stub-in "no flag accepted" --epic ep 2>&1 >/dev/null) \
      || fail "stub-in add failed: $err"
    assert_equals "" "$err" "reported held back even though work-axi accepted the task: $err"
    err=$(PATH="$dir/stub-held:$PATH" wrapper_from_code "$dir" add stub-held "flagged but held" --epic ep --asked "words" 2>&1 >/dev/null) \
      || fail "stub-held add failed: $err"
    assert_contains "$err" "holds stub-held back" "did not report held back when work-axi returned suggested: $err"

    # 9. --right-away is documented in --help, forwarded to work-axi add, kept
    #    out of tasks-axi, and shows work-axi's refusal when unsupported.
    help_out=$(wrapper_from_code "$dir" --help)
    assert_contains "$help_out" "--right-away" "--help did not document --right-away"
    real_wa=$(command -v work-axi)
    mkdir -p "$dir/stub-ra-ok" "$dir/stub-ra-old"
    cat > "$dir/stub-ra-ok/work-axi" <<SH
#!/usr/bin/env bash
case "\${1:-}" in
  add) printf '%s\n' "\$*" > "$dir/ra-args.txt"; printf '{"created":true,"item":{"key":"ra-ok"}}\n'; exit 0 ;;
  *) exec "$real_wa" "\$@" ;;
esac
SH
    cat > "$dir/stub-ra-old/work-axi" <<SH
#!/usr/bin/env bash
case "\${1:-}" in
  add) printf 'error: unknown flag --right-away\n'; exit 2 ;;
  *) exec "$real_wa" "\$@" ;;
esac
SH
    chmod +x "$dir/stub-ra-ok/work-axi" "$dir/stub-ra-old/work-axi"
    err=$(PATH="$dir/stub-ra-ok:$PATH" wrapper_from_code "$dir" add ra-ok "fix right away" --epic ep --right-away "fix this right now" 2>&1 >/dev/null) \
      || fail "--right-away add failed against accepting work-axi: $err"
    assert_contains "$(cat "$dir/ra-args.txt")" "--right-away fix this right now" "--right-away was not forwarded to work-axi add"
    rc=0; err=$(PATH="$dir/stub-ra-old:$PATH" wrapper_from_code "$dir" add ra-old "old cli" --epic ep --right-away "fix this right now" 2>&1 >/dev/null) || rc=$?
    assert_equals 1 "$rc" "--right-away refusal from work-axi must exit 1"
    assert_contains "$err" "unknown flag --right-away" "work-axi refusal for --right-away was hidden: $err"
    rc=0; wrapper_from_code "$dir" add ra-two "two reasons" --epic ep --asked "words" --right-away "now" >/dev/null 2>&1 || rc=$?
    assert_equals 2 "$rc" "must refuse combining --asked and --right-away"
    rc=0; wrapper_from_code "$dir" add ra-blank "blank reason" --epic ep --right-away "   " >/dev/null 2>&1 || rc=$?
    assert_equals 2 "$rc" "must refuse blank --right-away"
  ) || exit 1

  # Non-Plan homes strip the new reason and type flags cleanly.
  WORK_DB_PATH="$dir/absent.sqlite" wrapper_from_code "$dir" add non-plan-1 "plain bug" --epic ep --type bug --bug "broken" >/dev/null \
    || fail "add with --type/--bug without a Plan store failed"
  WORK_DB_PATH="$dir/absent.sqlite" wrapper_from_code "$dir" add non-plan-2 "plain piece" --epic ep --piece-of non-plan-1 >/dev/null \
    || fail "add with --piece-of without a Plan store failed"
  WORK_DB_PATH="$dir/absent.sqlite" wrapper_from_code "$dir" add non-plan-3 "plain right away" --epic ep --right-away "fix now" >/dev/null \
    || fail "add with --right-away without a Plan store failed"
  pass "add passes each Plan reason and reports when the Plan holds a task back"
}

test_add_names_its_plan_parent
test_add_uses_the_plan_name_of_this_home
test_add_passes_reasons_and_reports_held_back

# A backlog change starts one background import of this home, over a fake Plan.
test_backlog_changes_reach_the_plan_at_once() {
  local dir out rc started
  if ! command -v jq >/dev/null 2>&1; then
    pass "skip: the Plan refresh needs jq"
    return 0
  fi
  dir=$(make_split plan-refresh)
  fm_fake_plan "$dir" "$dir/home"
  # shellcheck disable=SC2030,SC2031 # each case's environment ends with it
  (
    export WORK_DB_PATH="$dir/work.sqlite" QUARTERDECK_HOME="$dir/deck" PATH="$dir/fakebin:$PATH"
    imports() { grep -c '^start' "$dir/imports"; }
    settled() { fm_wait_until 15 fm_plan_refresh_idle "$dir/home/state" || fail "the import never finished: $1"; }

    out=$(wrapper_from_code "$dir" add r1 "first" --unsorted why --asked "test fixture" 2>&1) || fail "add failed: $out"
    settled add
    assert_equals "start import $dir/home --home t --json" "$(grep '^start' "$dir/imports")" \
      "an add did not start this home's import"
    assert_contains "$(cat "$dir/seen.backlog")" r1 "the import ran before the row was written"
    wrapper_from_code "$dir" show r1 >/dev/null || fail "show failed"
    wrapper_from_code "$dir" list >/dev/null || fail "list failed"
    ! wrapper_from_code "$dir" start no-such-row >/dev/null 2>&1 || fail "starting an absent row succeeded"
    assert_equals 1 "$(imports)" "a read or a failed change started an import"

    # The caller returns while the import is still held open, keeping its own
    # output, and a captured pipe closes with it.
    : > "$dir/import-gate"
    started=$SECONDS
    out=$(wrapper_from_code "$dir" start r1 2>&1) || fail "start failed: $out"
    [ $((SECONDS - started)) -lt 10 ] || fail "the caller waited for the import"
    assert_not_contains "$out" work-axi "the import reached the caller's output"
    fm_wait_until 15 import_count_is "$dir" 2 || fail "start did not start an import"

    # Three changes during that run cost exactly one more, which sees the last.
    wrapper_from_code "$dir" update r1 --title "renamed" >/dev/null || fail "update failed"
    wrapper_from_code "$dir" hold r1 --reason "later" --kind parked >/dev/null || fail "hold failed"
    wrapper_from_code "$dir" unhold r1 >/dev/null || fail "unhold failed"
    wrapper_from_code "$dir" edit r1 --title "last change" >/dev/null || fail "edit failed"
    assert_equals 2 "$(imports)" "a second import ran beside the first"
    rm -f "$dir/import-gate"
    settled burst
    assert_equals 3 "$(imports)" "changes during a run did not cost exactly one more"
    assert_equals "start end start end start end" "$(awk '{print $1}' "$dir/imports" | paste -sd' ' -)" \
      "imports overlapped"
    assert_contains "$(cat "$dir/seen.backlog")" "last change" "the last change was missed"
    assert_absent "$dir/home/state/plan-refresh.log" "a good import was logged as a failure"

    # A failed import changes nothing for the caller and leaves one line.
    : > "$dir/import-fails"
    out=$(wrapper_from_code "$dir" "done" r1 2>&1) || fail "a failing import failed the change: $out"
    settled failure
    rm -f "$dir/import-fails"
    assert_equals 1 "$(wc -l < "$dir/home/state/plan-refresh.log" | tr -d ' ')" "a failure is one log line"
    assert_grep "import exploded" "$dir/home/state/plan-refresh.log" "the log line lost the reason"

    # A stuck import is stopped at its limit, and the next change still copies.
    mkdir "$dir/stuckbin"
    # shellcheck disable=SC2016 # the stub expands its own arguments
    printf '#!/usr/bin/env bash\ncase " $* " in *" work-axi import "*) echo "$3" >%q; exit 124 ;; esac\nshift 3\nexec "$@"\n' \
      "$dir/import-bound" > "$dir/stuckbin/timeout"
    chmod +x "$dir/stuckbin/timeout"
    PATH="$dir/stuckbin:$PATH" wrapper_from_code "$dir" reopen r1 >/dev/null || fail "reopen failed"
    settled timeout
    assert_equals 30 "$(cat "$dir/import-bound")" "the import was not bounded at 30 seconds"
    assert_grep "30-second limit" "$dir/home/state/plan-refresh.log" "a stopped import was not logged"
    # A worker that died holding the lock does not block the next one.
    mkdir "$dir/home/state/.plan-refresh.lock"
    printf '%s\n' "$(bash -c 'echo $$')" > "$dir/home/state/.plan-refresh.lock/pid"
    rc=$(imports)
    wrapper_from_code "$dir" add r2 "after" --kind captain >/dev/null || fail "captain add failed"
    settled "dead lock"
    assert_equals $((rc + 1)) "$(imports)" "a dead worker's lock stopped later imports"

    # A home the Plan does not list is left alone.
    printf '{"fleetHomes": ["t=%s/elsewhere"]}\n' "$dir" > "$dir/deck/config.json"
    rc=$(imports)
    wrapper_from_code "$dir" start r1 >/dev/null || fail "start outside the Plan failed"
    assert_absent "$dir/home/state/.plan-refresh.wanted" "a home outside the Plan asked for an import"
    assert_equals "$rc" "$(imports)" "a home outside the Plan was imported"
  ) || exit 1
  pass "a backlog change starts one bounded background import, and changes during it cost one more"
}

import_count_is() { [ "$(grep -c '^start' "$1/imports")" = "$2" ]; }

[ "$HAVE_TASKS_AXI" = 0 ] || test_backlog_changes_reach_the_plan_at_once

test_plan_refresh_runs_check_and_reports_listed_differences() {
  local dir
  if ! command -v jq >/dev/null 2>&1; then
    pass "skip: the Plan refresh check needs jq"
    return 0
  fi
  dir=$(make_split plan-refresh-check)
  fm_fake_plan "$dir" "$dir/home"
  : > "$dir/checks"
  cat > "$dir/fakebin/work-axi" <<SH
#!/usr/bin/env bash
case "\$1" in
  import)
    printf 'start %s\n' "\$*" >> "$dir/imports"
    while [ -e "$dir/import-gate" ]; do sleep 0.05; done
    echo end >> "$dir/imports"
    exit 0
    ;;
  check)
    printf '%s\n' "\$*" >> "$dir/checks"
    cat "$dir/check.out"
    exit "\$(cat "$dir/check.rc")"
    ;;
  *) exit 0 ;;
esac
SH
  chmod +x "$dir/fakebin/work-axi"
  # shellcheck disable=SC2030,SC2031 # each case's environment ends with it
  (
    export WORK_DB_PATH="$dir/work.sqlite" QUARTERDECK_HOME="$dir/deck" PATH="$dir/fakebin:$PATH"
    settled() { fm_wait_until 15 fm_plan_refresh_idle "$dir/home/state" || fail "the refresh never finished: $1"; }

    # 1. Clean check (exit 0, no differences) writes nothing to plan-refresh.log.
    printf '{"ok":true,"differences":[]}\n' > "$dir/check.out"
    printf '0\n' > "$dir/check.rc"
    FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" FM_DATA_OVERRIDE="$dir/home/data" \
      "$ROOT/bin/fm-plan-refresh.sh" || fail "clean refresh failed"
    settled clean
    assert_equals "start import $dir/home --home t --json" "$(grep '^start' "$dir/imports")" \
      "refresh kept the import off the question ledger"
    assert_equals "check $dir/home --home t --json" "$(cat "$dir/checks")" \
      "refresh kept the check off the question ledger"
    assert_absent "$dir/home/state/plan-refresh.log" "clean check wrote to plan-refresh.log"

    # 2. Differing lines across all seven watched fields are reported by name;
    # unrelated fields are ignored, and exit 1 from check is a report, not a failure.
    cat > "$dir/check.out" <<'JSON'
{
  "ok": false,
  "differences": [
    {"item": "p-missing", "field": "project", "file": "acme/p-missing", "db": "missing"},
    {"item": "p-renamed", "field": "project.name", "file": "old-name", "db": "new-name"},
    {"item": "p-origin", "field": "project.origin", "file": "acme/old", "db": "acme/new"},
    {"item": "p-listed", "field": "project.list", "file": "t: - p-listed [direct-PR]", "db": "- p-listed [no-mistakes]"},
    {"item": "sample-shop", "field": "estate", "file": "second_mate", "db": "missing"},
    {"item": "Main", "field": "estate.folder", "file": "/a", "db": "/b"},
    {"item": "data/projects.md", "field": "project.list", "issue": "t: the lines are in another order than in the Plan"},
    {"item": "task-app", "field": "approval", "db": "approved", "issue": "task-parent is not approved now"},
    {"item": "task-ignored", "field": "task", "file": "queued", "db": "building"}
  ]
}
JSON
    printf '1\n' > "$dir/check.rc"
    : > "$dir/checks"
    : > "$dir/imports"
    : > "$dir/import-gate"
    FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" FM_DATA_OVERRIDE="$dir/home/data" \
      "$ROOT/bin/fm-plan-refresh.sh" || fail "refresh with differences failed"
    fm_wait_until 15 import_count_is "$dir" 1 || fail "first import never started"
    # Queue a second import during the first; check still runs once after both imports finish.
    FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" FM_DATA_OVERRIDE="$dir/home/data" \
      "$ROOT/bin/fm-plan-refresh.sh" || fail "second queued refresh failed"
    rm -f "$dir/import-gate"
    settled diffs
    assert_equals 2 "$(grep -c '^start' "$dir/imports")" "burst did not run two imports"
    assert_equals 1 "$(wc -l < "$dir/checks" | tr -d ' ')" "check did not run once after the imports"
    for want in \
      "check diff [project] p-missing:" \
      "check diff [project.name] p-renamed:" \
      "check diff [project.origin] p-origin:" \
      "check diff [project.list] p-listed:" \
      "check diff [estate] sample-shop:" \
      "check diff [estate.folder] Main:" \
      "check diff [approval] task-app:" \
      "issue=t: the lines are in another order than in the Plan" \
      "issue=task-parent is not approved now"; do
      assert_grep "$want" "$dir/home/state/plan-refresh.log" \
        "missing reported difference: $want"
    done
    assert_no_grep "task-ignored" "$dir/home/state/plan-refresh.log" "unlisted field was reported"
    assert_no_grep "check failed" "$dir/home/state/plan-refresh.log" "differences were logged as a check failure"

    # 3. Genuine check error (no differences array) logs a check failure and still exits 0.
    rm -f "$dir/home/state/plan-refresh.log"
    printf '{"error":"work database does not exist"}\n' > "$dir/check.out"
    printf '1\n' > "$dir/check.rc"
    FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" FM_DATA_OVERRIDE="$dir/home/data" \
      "$ROOT/bin/fm-plan-refresh.sh" || fail "refresh on check error failed"
    settled error
    assert_grep "check failed with exit 1:" "$dir/home/state/plan-refresh.log" \
      "genuine check failure was not logged"
    assert_grep "work database does not exist" "$dir/home/state/plan-refresh.log" \
      "genuine check failure lost the error message"

    # 4. A home whose questions live in the Plan keeps both calls off the ledger.
    mkdir -p "$dir/home/config"
    printf 'questions=plan\n' > "$dir/home/config/quarterdeck"
    : > "$dir/checks"
    : > "$dir/imports"
    FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" FM_DATA_OVERRIDE="$dir/home/data" \
      "$ROOT/bin/fm-plan-refresh.sh" || fail "Plan-questions refresh failed"
    settled plan-questions
    assert_equals "start import $dir/home --home t --no-ledger --json" "$(grep '^start' "$dir/imports")" \
      "a Plan-questions import read the ledger"
    assert_equals "check $dir/home --home t --no-ledger --json" "$(cat "$dir/checks")" \
      "a Plan-questions check read the ledger"
  ) || exit 1
  pass "plan refresh runs work-axi check once after imports and reports differing watched fields by name"
}

[ "$HAVE_TASKS_AXI" = 0 ] || test_plan_refresh_runs_check_and_reports_listed_differences

test_wrapper_refuses_unhold_and_done_on_open_captain_hold() {
  local dir out rc before
  dir=$(make_split wrapper-captain-guard)
  wrapper_from_code "$dir" add cap-1 "Captain decision" >/dev/null || fail "add cap-1 failed"
  wrapper_from_code "$dir" hold cap-1 --reason "pick A or B" --kind captain >/dev/null || fail "hold cap-1 failed"
  wrapper_from_code "$dir" add pause-1 "Paused work" >/dev/null || fail "add pause-1 failed"
  wrapper_from_code "$dir" hold pause-1 --reason "waiting on build" --kind parked >/dev/null || fail "pause pause-1 failed"
  wrapper_from_code "$dir" add plain-1 "Plain hold" >/dev/null || fail "add plain-1 failed"
  wrapper_from_code "$dir" hold plain-1 --reason "waiting" >/dev/null || fail "hold plain-1 failed"
  before=$(cat "$dir/home/data/backlog.md")

  out=$(wrapper_from_code "$dir" unhold cap-1 2>&1)
  rc=$?
  expect_code 2 "$rc" "unhold on open captain hold"
  assert_contains "$out" "open captain hold" "unhold refusal did not state the rule: $out"
  assert_contains "$out" "bin/fm-captain-hold.sh answer cap-1 --decision-file <path> --source \"<where>\" --release" \
    "unhold refusal did not print the exact release answer command: $out"
  assert_contains "$out" "bin/fm-captain-hold.sh reconcile close cap-1 --evidence-file <path> --by <supervisor>" \
    "unhold refusal did not print the exact reconcile command: $out"
  assert_equals "$before" "$(cat "$dir/home/data/backlog.md")" "refused unhold modified the backlog"

  for cmd in "done cap-1" "close cap-1" "done --note bypass cap-1"; do
    # shellcheck disable=SC2086 # Intentional word splitting for subcommand and flags.
    out=$(wrapper_from_code "$dir" $cmd 2>&1)
    rc=$?
    expect_code 2 "$rc" "$cmd on open captain hold"
    assert_contains "$out" "bin/fm-captain-hold.sh answer cap-1 --decision-file <path> --source \"<where>\"" \
      "$cmd refusal did not print the exact answer command: $out"
    assert_contains "$out" "bin/fm-captain-hold.sh reconcile close cap-1 --evidence-file <path> --by <supervisor>" \
      "$cmd refusal did not print the exact reconcile command: $out"
    assert_equals "$before" "$(cat "$dir/home/data/backlog.md")" "refused $cmd modified the backlog"
  done

  for cmd in "rm cap-1" "delete cap-1" "hold cap-1 --reason x" "hold cap-1 --reason x --kind parked" \
    "hold cap-1 --kind=parked --reason x"; do
    # shellcheck disable=SC2086 # Intentional word splitting for subcommand and flags.
    out=$(wrapper_from_code "$dir" $cmd 2>&1)
    rc=$?
    expect_code 2 "$rc" "$cmd on open captain hold"
    assert_contains "$out" "bin/fm-captain-hold.sh answer cap-1" "$cmd refusal did not print the answer command: $out"
    assert_equals "$before" "$(cat "$dir/home/data/backlog.md")" "refused $cmd modified the backlog"
  done
  # Direct hold with a different --reason on an open captain hold refuses,
  # leaves the backlog unchanged, and prints the working fm-captain-hold.sh command.
  out=$(wrapper_from_code "$dir" hold cap-1 --reason "pick A or B, restated" --kind captain 2>&1)
  rc=$?
  expect_code 2 "$rc" "hold --kind captain with different reason on open captain hold"
  assert_contains "$out" 'bin/fm-captain-hold.sh hold cap-1 --reason "<new question>"' \
    "different-reason hold refusal did not print the replace command: $out"
  assert_equals "$before" "$(cat "$dir/home/data/backlog.md")" \
    "refused different-reason hold modified the backlog"
  wrapper_from_code "$dir" hold cap-1 --reason "pick A or B" --kind=captain >/dev/null \
    || fail "hold refused a repeat --kind=captain hold with the identical reason"

  # Pause holds (hold_kind=parked), plain holds, and --help are unaffected.
  wrapper_from_code "$dir" unhold pause-1 >/dev/null || fail "unhold refused a parked pause hold"
  wrapper_from_code "$dir" hold pause-1 --reason "paused again" --kind parked >/dev/null || fail "re-pause failed"
  wrapper_from_code "$dir" "done" pause-1 >/dev/null || fail "done refused a parked pause hold"
  wrapper_from_code "$dir" unhold plain-1 >/dev/null || fail "unhold refused an untyped hold"
  wrapper_from_code "$dir" add drop-1 "Droppable" >/dev/null || fail "add drop-1 failed"
  wrapper_from_code "$dir" hold drop-1 --reason "waiting" --kind parked >/dev/null || fail "hold drop-1 failed"
  wrapper_from_code "$dir" rm drop-1 >/dev/null || fail "rm refused a parked pause hold"
  wrapper_from_code "$dir" "done" plain-1 >/dev/null || fail "done refused an unheld task"
  wrapper_from_code "$dir" unhold --help >/dev/null || fail "unhold --help was blocked"
  wrapper_from_code "$dir" "done" --help >/dev/null || fail "done --help was blocked"

  # Already-done tasks (even retaining hold_kind=captain) still allow backfill.
  (cd "$dir/home" && tasks-axi "done" cap-1 >/dev/null) || fail "direct done for backfill fixture failed"
  wrapper_from_code "$dir" "done" cap-1 --note "backfill note" >/dev/null \
    || fail "done backfill on an already-closed captain task was refused"
  pass "fm-tasks-axi.sh refuses unhold, done, rm, and kind-changing holds on open captain holds while leaving pause holds unaffected"
}

test_ready_filters_plan_holds_and_handles_capacity_shadowing_and_unreadable() {
  local dir real_work_axi out err ids
  if ! command -v work-axi >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1; then
    pass "skip: ready Plan hold filtering needs work-axi and jq"
    return 0
  fi
  real_work_axi=$(command -v work-axi)
  dir=$(make_split ready-plan-holds)
  mkdir -p "$dir/deck" "$dir/logbin" "$dir/downbin" "$dir/badshowbin"
  jq -n --arg h "t=$dir/home" '{fleetHomes: [$h]}' > "$dir/deck/config.json"

  # Logging wrapper around real work-axi (no-ops import, logs every other call).
  # It has no ready list, which leaves the Plan's holds to decide.
  cat > "$dir/logbin/work-axi" <<SH
#!/usr/bin/env bash
[ "\${1:-}" != import ] || exit 0
printf '%s\n' "\$*" >> "$dir/work-axi.log"
[ "\${1:-}" != ready ] || { echo "error: unknown command ready" >&2; exit 1; }
exec "$real_work_axi" "\$@"
SH
  # Broken list wrapper to simulate an unreadable Plan.
  cat > "$dir/downbin/work-axi" <<SH
#!/usr/bin/env bash
case "\${1:-}" in
  import) exit 0 ;;
  list|ready) echo "error: database is locked" >&2; exit 1 ;;
  *) exec "$real_work_axi" "\$@" ;;
esac
SH
  # Broken show wrapper for one specific held task while others still work.
  cat > "$dir/badshowbin/work-axi" <<SH
#!/usr/bin/env bash
case "\${1:-} \${2:-}" in
  "import "*) exit 0 ;;
  "show r-task-held") echo "not json" ; exit 0 ;;
  "ready "*) echo "error: unknown command ready" >&2; exit 1 ;;
  *) exec "$real_work_axi" "\$@" ;;
esac
SH
  chmod +x "$dir/logbin/work-axi" "$dir/downbin/work-axi" "$dir/badshowbin/work-axi"

  # shellcheck disable=SC2030,SC2031 # each case's environment ends with it
  (
    export WORK_DB_PATH="$dir/work.sqlite" QUARTERDECK_HOME="$dir/deck"
    export PATH="$dir/logbin:$PATH"
    "$real_work_axi" home add t --role first_mate --records-path "$dir/home" >/dev/null
    "$real_work_axi" add initiative init-open --name "Open Init" --home t --asked "test fixture" >/dev/null
    "$real_work_axi" add initiative init-held --name "Held Init" --home t --asked "test fixture" >/dev/null
    "$real_work_axi" add epic ep-open --parent init-open --name "Open Epic" --home t --asked "test fixture" >/dev/null
    "$real_work_axi" add epic ep-held --parent init-open --name "Held Epic" --home t --asked "test fixture" >/dev/null
    "$real_work_axi" add epic ep-under-held-init --parent init-held --name "Child Epic" --home t --asked "test fixture" >/dev/null

    for id in r-plain r-task-held r-cap-only r-cap-parked r-person-only r-dep-only; do
      wrapper_from_code "$dir" add "$id" "task $id" --epic ep-open --asked "test fixture" >/dev/null || fail "add $id failed"
    done
    for id in r-epic-held r-person-and-hold; do
      wrapper_from_code "$dir" add "$id" "task $id" --epic ep-held --asked "test fixture" >/dev/null || fail "add $id failed"
    done
    for id in r-init-held r-dep-and-hold; do
      wrapper_from_code "$dir" add "$id" "task $id" --epic ep-under-held-init --asked "test fixture" >/dev/null || fail "add $id failed"
    done
    wrapper_from_code "$dir" add r-backlog-held "held in backlog" --epic ep-open --asked "test fixture" >/dev/null || fail "add r-backlog-held failed"
    wrapper_from_code "$dir" hold r-backlog-held --reason "paused in backlog" >/dev/null || fail "hold r-backlog-held failed"

    # Put Plan holds, asks, and dependencies in place.
    "$real_work_axi" hold r-task-held parked --reason "task paused" --asked "pause this one" >/dev/null
    "$real_work_axi" hold ep-held parked --reason "epic paused" --asked "pause this epic" >/dev/null
    "$real_work_axi" hold init-held external --reason "initiative waiting" --until 2099-01-01 >/dev/null
    # The Plan takes no new capacity hold; an older store still has some.
    for id in r-cap-only r-cap-parked; do
      "$real_work_axi" hold "$id" parked --reason "slots full" --asked "wait for a slot" >/dev/null || fail "hold $id failed"
      python3 -c 'import sqlite3, sys
db = sqlite3.connect(sys.argv[1])
assert db.execute("UPDATE holds SET kind = ? WHERE reason = ?", ("capacity", "slots full")).rowcount
db.commit()' "$WORK_DB_PATH" || fail "could not write the older capacity hold on $id"
    done
    "$real_work_axi" hold r-cap-parked parked --reason "also parked" --asked "park it too" >/dev/null || fail "hold r-cap-parked failed"
    "$real_work_axi" ask r-person-only --key q-open --question "Need input?" --by firstmate >/dev/null
    "$real_work_axi" ask r-person-and-hold --key q-held --question "Need input too?" --by firstmate >/dev/null
    "$real_work_axi" needs r-dep-only r-plain >/dev/null
    "$real_work_axi" needs r-dep-and-hold r-plain >/dev/null

    : > "$dir/work-axi.log"
    out=$(wrapper_from_code "$dir" ready 2>"$dir/ready.err") || fail "ready failed"
    err=$(cat "$dir/ready.err")
    assert_equals "" "$err" "a healthy Plan ready call printed unexpected stderr: $err"
    ids=$(printf '%s\n' "$out" | awk '/^ready\[/ { r = 1; next } r && /^[[:space:]]/ { sub(/^[[:space:]]+/, ""); sub(/,.*/, ""); print; next } { r = 0 }' | tr '\n' ' ')
    assert_equals "r-plain r-cap-only r-person-only r-dep-only " "$ids" \
      "ready kept wrong rows under Plan holds: $ids"
    assert_contains "$out" "count: 4" "ready count did not update after Plan hold filtering: $out"
    assert_contains "$out" "ready[4]{" "ready header count did not update after Plan hold filtering: $out"
    # Rows with waiting_on=null must not trigger work-axi show.
    ! grep -Fq "show r-plain" "$dir/work-axi.log" || fail "ready called show on an unheld row with waiting_on=null"

    # ready --include-held keeps backlog-held rows intact while filtering ready[...].
    out=$(wrapper_from_code "$dir" ready --include-held 2>"$dir/ready.err") || fail "ready --include-held failed"
    assert_contains "$out" "count: 4" "ready --include-held lost updated ready count: $out"
    assert_contains "$out" "held[1]{" "ready --include-held damaged the held group: $out"
    assert_contains "$out" "r-backlog-held" "ready --include-held dropped the backlog-held row: $out"

    # Strict POSIX awk compatibility for filtering.
    if command -v gawk >/dev/null 2>&1; then
      mkdir -p "$dir/posixbin"
      printf '#!/usr/bin/env bash\nexec gawk --posix "$@"\n' > "$dir/posixbin/awk"
      chmod +x "$dir/posixbin/awk"
      out=$(PATH="$dir/posixbin:$PATH" wrapper_from_code "$dir" ready) || fail "ready failed under POSIX awk"
      assert_contains "$out" "count: 4" "ready count broke under POSIX awk: $out"
    fi

    # Unreadable Plan list warns on stderr and keeps tasks-axi's full ready list.
    out=$(PATH="$dir/downbin:$PATH" wrapper_from_code "$dir" ready 2>"$dir/down.err") || fail "ready failed when list failed"
    assert_contains "$(cat "$dir/down.err")" "could not read the Plan" "unreadable list did not warn on stderr"
    assert_contains "$out" "count: 10" "unreadable list did not preserve full ready list: $out"
    assert_contains "$out" "r-init-held" "unreadable list dropped a row instead of keeping today's behavior"

    # Unreadable show for one candidate warns on stderr, keeps that row, and still filters the rest.
    out=$(PATH="$dir/badshowbin:$PATH" wrapper_from_code "$dir" ready 2>"$dir/badshow.err") || fail "ready failed when one show was unreadable"
    assert_contains "$(cat "$dir/badshow.err")" "could not read the Plan for r-task-held" "unreadable show did not warn for the affected row"
    assert_contains "$out" "count: 5" "unreadable show did not keep only the unreadable row: $out"
    assert_contains "$out" "r-task-held" "unreadable show dropped the unreadable row"
    assert_not_contains "$out" "r-init-held" "unreadable show stopped filtering other held rows"

    # Lifting the holds restores every task to ready with no other step.
    "$real_work_axi" release r-task-held >/dev/null
    "$real_work_axi" release ep-held >/dev/null
    "$real_work_axi" release init-held >/dev/null
    "$real_work_axi" release r-cap-parked >/dev/null
    out=$(wrapper_from_code "$dir" ready 2>"$dir/lifted.err") || fail "ready after lift failed"
    assert_equals "" "$(cat "$dir/lifted.err")" "ready after lift printed unexpected stderr"
    assert_contains "$out" "count: 10" "lifting holds did not restore all tasks to ready: $out"

    # When every ready row is stopped by a hold above it, ready prints the empty format.
    "$real_work_axi" hold init-open parked --reason "pause everything" --asked "pause it all" >/dev/null
    "$real_work_axi" hold init-held parked --reason "pause rest" --asked "pause the rest" >/dev/null
    out=$(wrapper_from_code "$dir" ready 2>"$dir/empty.err") || fail "ready when all held failed"
    assert_contains "$out" "count: 0" "all-held ready did not report count: 0: $out"
    assert_contains "$out" "ready: 0 unblocked queued tasks" "all-held ready did not print empty ready line: $out"
    assert_not_contains "$out" "r-plain" "all-held ready leaked a held task: $out"

    wrapper_from_code "$dir" hold r-dep-only --kind external --reason "waiting on r-plain" >/dev/null \
      || fail "an external hold on a task the Plan says needs another was refused"
  ) || exit 1
  pass "fm-tasks-axi.sh ready leaves out Plan-held tasks (including shadowed holds), keeps capacity-only/unheld waits, restores on lift, and falls back with a warning when the Plan cannot be read"
}

[ "$HAVE_TASKS_AXI" = 0 ] || test_ready_filters_plan_holds_and_handles_capacity_shadowing_and_unreadable

# A stand-in work-axi: every listed row is under way (stage review, waiting_on
# null) under a held epic. FM_FAKE_SHOW_SLEEP makes `show` slow.
test_ready_checks_under_way_rows_within_one_deadline() {
  local dir out ids
  if ! command -v jq >/dev/null 2>&1; then
    pass "skip: ready Plan hold deadline needs jq"
    return 0
  fi
  dir=$(make_split ready-plan-deadline)
  mkdir -p "$dir/deck" "$dir/fakebin"
  jq -n --arg h "t=$dir/home" '{fleetHomes: [$h]}' > "$dir/deck/config.json"
  : > "$dir/work.sqlite"
  cat > "$dir/fakebin/work-axi" <<SH
#!/usr/bin/env bash
case "\$1" in
  list) printf '{"items":[{"key":"r-one","stage":"review","waiting_on":null},{"key":"r-two","stage":"building","waiting_on":null}]}\n' ;;
  show)
    printf '%s\n' "\$2" >> "$dir/shows"
    sleep "\${FM_FAKE_SHOW_SLEEP:-0}"
    printf '{"home":{"name":"t"},"holds":[],"holdsAbove":[{"key":"ep","level":"epic","name":"Parked","kind":"parked","reason":"paused","released_at":null}]}\n'
    ;;
esac
SH
  chmod +x "$dir/fakebin/work-axi"
  for id in r-one r-two; do
    wrapper_from_code "$dir" add "$id" "task $id" >/dev/null || fail "add $id failed"
  done

  # shellcheck disable=SC2030,SC2031 # each case's environment ends with it
  (
    export WORK_DB_PATH="$dir/work.sqlite" QUARTERDECK_HOME="$dir/deck"
    export PATH="$dir/fakebin:$PATH"
    out=$(wrapper_from_code "$dir" ready 2>"$dir/held.err") || fail "ready failed"
    assert_contains "$out" "count: 0" "under-way rows below a held epic stayed ready: $out"

    : > "$dir/shows"
    out=$(FM_FAKE_SHOW_SLEEP=30 FM_PLAN_READY_TIMEOUT=3 wrapper_from_code "$dir" ready 2>"$dir/slow.err") \
      || fail "ready failed with a slow Plan"
    assert_contains "$out" "count: 2" "a slow Plan dropped rows: $out"
    ids=$(wc -l < "$dir/shows" | tr -d ' ')
    assert_equals 1 "$ids" "ready kept calling show after a timeout"
    assert_equals 1 "$(grep -c 'could not read the Plan' "$dir/slow.err")" "a slow Plan did not warn exactly once"
  ) || exit 1
  pass "fm-tasks-axi.sh ready checks under-way rows and stops at one overall deadline"
}

[ "$HAVE_TASKS_AXI" = 0 ] || test_ready_checks_under_way_rows_within_one_deadline

test_ready_hold_until_dates_and_slow_home_lookup() {
  local dir out err ids today past future
  if ! command -v jq >/dev/null 2>&1; then
    pass "skip: ready hold until date and slow home lookup need jq"
    return 0
  fi
  today=$(date +%Y-%m-%d)
  past='2000-01-01'
  future='2099-12-31'
  dir=$(make_split ready-until-and-slow-home)
  mkdir -p "$dir/deck" "$dir/fakebin"
  jq -n --arg h "t=$dir/home" '{fleetHomes: [$h]}' > "$dir/deck/config.json"
  : > "$dir/work.sqlite"
  cat > "$dir/fakebin/work-axi" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$dir/calls"
case "\$1" in
  home)
    sleep "\${FM_FAKE_HOME_SLEEP:-0}"
    printf '{"homes":[{"name":"t","host":null,"records_path":"%s"}]}\n' "$dir/home"
    ;;
  list)
    printf '%s\n' '{"items":[{"key":"u-task-past","waiting_on":"hold"},{"key":"u-task-today","waiting_on":"hold"},{"key":"u-task-future","waiting_on":"hold"},{"key":"u-task-nodate","waiting_on":"hold"},{"key":"u-epic-past","waiting_on":"hold"},{"key":"u-epic-future","waiting_on":"hold"},{"key":"u-init-future","waiting_on":"hold"}]}'
    ;;
  show)
    case "\$2" in
      u-task-past)   printf '{"home":{"name":"t"},"holds":[{"kind":"future","reason":"past","until":"$past","released_at":null}],"holdsAbove":[]}\n' ;;
      u-task-today)  printf '{"home":{"name":"t"},"holds":[{"kind":"future","reason":"today","until":"$today","released_at":null}],"holdsAbove":[]}\n' ;;
      u-task-future) printf '{"home":{"name":"t"},"holds":[{"kind":"future","reason":"ahead","until":"$future","released_at":null}],"holdsAbove":[]}\n' ;;
      u-task-nodate) printf '{"home":{"name":"t"},"holds":[{"kind":"future","reason":"open","until":null,"released_at":null}],"holdsAbove":[]}\n' ;;
      u-epic-past)   printf '{"home":{"name":"t"},"holds":[],"holdsAbove":[{"key":"ep-p","level":"epic","name":"Past","kind":"future","reason":"past","until":"$past"}]}\n' ;;
      u-epic-future) printf '{"home":{"name":"t"},"holds":[],"holdsAbove":[{"key":"ep-f","level":"epic","name":"Future","kind":"future","reason":"ahead","until":"$future"}]}\n' ;;
      u-init-future) printf '{"home":{"name":"t"},"holds":[],"holdsAbove":[{"key":"in-f","level":"initiative","name":"Future","kind":"future","reason":"ahead","until":"$future"}]}\n' ;;
    esac
    ;;
esac
SH
  chmod +x "$dir/fakebin/work-axi"
  for id in u-task-past u-task-today u-task-future u-task-nodate u-epic-past u-epic-future u-init-future; do
    wrapper_from_code "$dir" add "$id" "task $id" >/dev/null || fail "add $id failed"
  done

  # shellcheck disable=SC2030,SC2031 # each case's environment ends with it
  (
    export WORK_DB_PATH="$dir/work.sqlite" QUARTERDECK_HOME="$dir/deck"
    export PATH="$dir/fakebin:$PATH"

    # 1. Holds whose until date has passed or is today remain ready; future and undated holds are omitted.
    : > "$dir/calls"
    out=$(wrapper_from_code "$dir" ready 2>"$dir/until.err") || fail "ready failed"
    err=$(cat "$dir/until.err")
    assert_equals "" "$err" "ready with until dates printed unexpected stderr: $err"
    ids=$(printf '%s\n' "$out" | awk '/^ready\[/ { r = 1; next } r && /^[[:space:]]/ { sub(/^[[:space:]]+/, ""); sub(/,.*/, ""); print; next } { r = 0 }' | tr '\n' ' ')
    assert_equals "u-task-past u-task-today u-epic-past " "$ids" \
      "ready filtered until-date holds wrongly: $ids"
    assert_contains "$out" "count: 3" "ready count did not reflect expired until dates: $out"

    # 2. A hanging home-name lookup is capped at half of FM_PLAN_READY_TIMEOUT so `list` still runs and filters.
    : > "$dir/calls"
    out=$(FM_FAKE_HOME_SLEEP=30 FM_PLAN_READY_TIMEOUT=4 wrapper_from_code "$dir" ready 2>"$dir/slow-home.err") \
      || fail "ready failed with a slow home lookup"
    err=$(cat "$dir/slow-home.err")
    assert_equals "" "$err" "slow home lookup starved list and warned: $err"
    assert_grep 'list --home t --level task --json' "$dir/calls" \
      "list did not run after the slow home lookup hit its half-budget cap"
    ids=$(printf '%s\n' "$out" | awk '/^ready\[/ { r = 1; next } r && /^[[:space:]]/ { sub(/^[[:space:]]+/, ""); sub(/,.*/, ""); print; next } { r = 0 }' | tr '\n' ' ')
    assert_equals "u-task-past u-task-today u-epic-past " "$ids" \
      "slow home lookup prevented ready hold filtering: $ids"
  ) || exit 1
  pass "fm-tasks-axi.sh ready honours hold until dates and caps home lookup at half of FM_PLAN_READY_TIMEOUT"
}

[ "$HAVE_TASKS_AXI" = 0 ] || test_ready_hold_until_dates_and_slow_home_lookup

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
  test_wrapper_refuses_unhold_and_done_on_open_captain_hold
  test_wrapper_single_home
  test_wrapper_ready_lists_highest_priority_first
  test_wrapper_ready_keeps_tasks_axi_order_when_the_reorder_fails
  test_wrapper_ready_honours_explicit_queue_order_and_drops_stale_ids
  test_session_start_backlog_honours_explicit_queue_order
  test_wrapper_warns_on_long_title_but_still_writes
else
  echo "skip: tasks-axi not found; home-addressing cases not run"
fi
