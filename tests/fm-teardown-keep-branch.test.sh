#!/usr/bin/env bash
# Tests for bin/fm-teardown.sh's --keep-branch retirement and validated-PR landed
# proof, plus the later part of the teardown matrix (record export, status
# archive, source preflight, merge-chain guard and others). The rest of the matrix
# lives in tests/fm-teardown.test.sh; the two files split it to keep each one
# inside the per-script runtime bound.
# Shared fixtures live in tests/teardown-helpers.sh.
set -u

# shellcheck source=tests/teardown-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/teardown-helpers.sh"

test_ship_nested_clone_is_refused_and_bytes_stay() {
  local case_dir wt rc head before after
  case_dir=$(make_case ship-nested-refuse)
  wt="$case_dir/wt"
  write_meta "$case_dir" no-mistakes ship
  seed_nested_clone_and_scratch "$case_dir" "$wt"
  before=$(cksum "$wt/scratch-clone/payload.txt")
  head=$(git -C "$wt" rev-parse HEAD)
  : > "$case_dir/treehouse.log"
  cat > "$case_dir/fakebin/treehouse" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$case_dir/treehouse.log"
exit 0
EOF
  chmod +x "$case_dir/fakebin/treehouse"

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "ship-nested-refuse: teardown should refuse a nested clone"
  assert_grep "REFUSED" "$case_dir/stderr" "ship-nested-refuse: no REFUSED line"
  assert_grep "uncommitted changes" "$case_dir/stderr" \
    "ship-nested-refuse: refusal did not cite uncommitted changes"
  after=$(cksum "$wt/scratch-clone/payload.txt")
  [ "$before" = "$after" ] || fail "ship-nested-refuse: nested clone bytes changed"
  assert_present "$wt/scratch-clone/.git" "ship-nested-refuse: nested repository was removed"
  assert_present "$wt/scratch.txt" "ship-nested-refuse: scratch file was removed"
  [ ! -s "$case_dir/treehouse.log" ] \
    || fail "ship-nested-refuse: refusal returned the copy: $(cat "$case_dir/treehouse.log")"
  assert_refusal_retained_task_state "$case_dir" "ship-nested-refuse" "$head"
  pass "ship copy with a nested clone is refused and its bytes stay"
}

test_dirty_return_warns_which_slot_was_lost() {
  local case_dir wt rc
  case_dir=$(make_case dirty-return)
  wt=$(move_case_to_pool_slot "$case_dir" 9)
  write_meta "$case_dir" no-mistakes scout "$wt"
  prepare_scout_teardown "$case_dir"
  add_treehouse_that_leaves_residue "$case_dir"

  set +e
  FM_HOME="$case_dir" run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 4 "$rc" "dirty-return: a lost slot should exit 4 after cleanup"
  assert_grep "pool slot 9" "$case_dir/stderr" "dirty-return: warning did not name the slot"
  assert_grep "left-behind-clone" "$case_dir/stderr" "dirty-return: warning did not name the remaining path"
  assert_grep "lost this slot" "$case_dir/stderr" "dirty-return: warning did not say the pool lost the slot"
  assert_no_grep "teardown task-x1 complete" "$case_dir/stdout" \
    "dirty-return: stdout still reported a clean return"
  assert_grep "Backlog: task-x1" "$case_dir/stdout" \
    "dirty-return: the finished teardown skipped its backlog reminder"
  assert_absent "$case_dir/state/task-x1.meta" "dirty-return: task record was not removed"
  pass "a return that leaves residue names the lost slot and the remaining paths"
}

test_dirty_return_warns_even_when_a_later_step_refuses() {
  local case_dir wt rc
  case_dir=$(make_case dirty-return-later-refusal)
  wt=$(move_case_to_pool_slot "$case_dir" 8)
  write_meta "$case_dir" no-mistakes scout "$wt"
  prepare_scout_teardown "$case_dir"
  add_treehouse_that_leaves_residue "$case_dir"
  cat > "$case_dir/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  kill-window) exit 1 ;;
  list-windows) printf '%s\n' fm-task-x1 ;;
esac
exit 0
SH
  chmod +x "$case_dir/fakebin/tmux"

  set +e
  FM_HOME="$case_dir" run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "dirty-return-later-refusal: the endpoint refusal should fail teardown"
  assert_grep "could not be closed" "$case_dir/stderr" \
    "dirty-return-later-refusal: fixture did not reach the endpoint close refusal"
  assert_grep "pool slot 8" "$case_dir/stderr" \
    "dirty-return-later-refusal: a later refusal dropped the lost-slot warning"
  assert_grep "left-behind-clone" "$case_dir/stderr" \
    "dirty-return-later-refusal: a later refusal dropped the remaining paths"
  pass "a dirty return is reported even when a later teardown step refuses"
}

test_forced_secondmate_child_scout_nested_clone_returns_clean() {
  local case_dir home child_wt rc
  case_dir=$(make_case secondmate-child-nested-clean)
  write_meta "$case_dir" local-only secondmate
  home="$case_dir/secondmate-home"
  mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects"
  printf '%s\n' task-x1 > "$home/.fm-secondmate-home"
  printf '%s\n' "home=$home" >> "$case_dir/state/task-x1.meta"
  child_wt="$case_dir/child-scout-wt"
  git -C "$case_dir/project" worktree add -q -b fm/child-scout "$child_wt" main
  fm_write_meta "$home/state/child-scout.meta" \
    "window=firstmate:fm-child-scout" \
    "endpoint_task_id=child-scout" \
    "worktree=$child_wt" \
    "project=$case_dir/project" \
    "kind=scout" \
    "mode=local-only"
  seed_nested_clone_and_scratch "$case_dir" "$child_wt"
  add_treehouse_clean_fd "$case_dir"

  rc=0
  run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 0 "$rc" "secondmate-child-nested-clean: forced secondmate teardown should succeed"
  [ -z "$(git -C "$child_wt" status --porcelain --untracked-files=all)" ] \
    || fail "secondmate-child-nested-clean: untracked entries remain: $(git -C "$child_wt" status --porcelain --untracked-files=all)"
  assert_absent "$child_wt/scratch-clone" "secondmate-child-nested-clean: nested clone survived return"
  assert_absent "$child_wt/scratch.txt" "secondmate-child-nested-clean: scratch file survived return"
  assert_no_grep "lost this slot" "$case_dir/stderr" \
    "secondmate-child-nested-clean: a clean child return was reported as a lost slot"
  pass "a forced secondmate teardown returns a child scout copy with a nested clone clean"
}

test_returned_pool_slot_is_destroyed_when_opted_in() {
  local case_dir wt rc
  case_dir=$(make_case pool-slot-destroyed)
  wt=$(move_case_to_pool_slot "$case_dir" 5)
  write_meta "$case_dir" no-mistakes scout "$wt"
  prepare_scout_teardown "$case_dir"
  add_treehouse_log_destroy "$case_dir"
  : > "$case_dir/config/reclaim-pool-slots"

  set +e
  FM_HOME="$case_dir" run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "pool-slot-destroyed: a cleanly returned slot's teardown should succeed"
  assert_present "$case_dir/treehouse-destroy.log" "pool-slot-destroyed: destroy was never invoked"
  assert_grep "destroy $wt --yes" "$case_dir/treehouse-destroy.log" \
    "pool-slot-destroyed: destroy did not target the returned slot"
  assert_no_grep "include-" "$case_dir/treehouse-destroy.log" \
    "pool-slot-destroyed: destroy must stay safe-by-default, never pass an --include-* override"
  pass "config/reclaim-pool-slots opts a home into destroying a cleanly returned pool slot"
}

test_unmerged_pool_slot_is_kept_after_destroy_skip() {
  local case_dir wt rc
  case_dir=$(make_case pool-slot-kept)
  wt=$(move_case_to_pool_slot "$case_dir" 6)
  write_meta "$case_dir" no-mistakes scout "$wt"
  prepare_scout_teardown "$case_dir"
  add_treehouse_log_destroy "$case_dir"
  : > "$case_dir/config/reclaim-pool-slots"

  set +e
  FM_HOME="$case_dir" FM_TEST_DESTROY_EXIT=1 run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "pool-slot-kept: a destroy skip must not fail an otherwise-successful teardown"
  assert_present "$wt" "pool-slot-kept: the kept slot's worktree should still exist"
  assert_grep "destroy $wt --yes" "$case_dir/treehouse-destroy.log" \
    "pool-slot-kept: destroy was never attempted"
  assert_grep "slot not removed" "$case_dir/stderr" \
    "pool-slot-kept: no warning was printed for the skipped destroy"
  pass "an opted-in destroy that skips a dirty or unmerged slot only warns, never fails teardown"
}

test_pool_slot_is_kept_by_default_without_opt_in() {
  local case_dir wt rc
  case_dir=$(make_case pool-slot-keep-flag)
  wt=$(move_case_to_pool_slot "$case_dir" 7)
  write_meta "$case_dir" no-mistakes scout "$wt"
  prepare_scout_teardown "$case_dir"
  add_treehouse_log_destroy "$case_dir"

  set +e
  FM_HOME="$case_dir" run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "pool-slot-keep-flag: teardown should still succeed"
  assert_absent "$case_dir/treehouse-destroy.log" \
    "pool-slot-keep-flag: destroy ran without the config/reclaim-pool-slots opt-in"
  pass "an unconfigured home never destroys a returned pool slot (opt-in required)"
}

# The remote host runs exactly this forced secondmate teardown for
# `fm-remote-secondmate-control.sh retire --force`; the local side finishes the
# route, record, and reply-source cleanup when it exits 0 or 4 (lost slot).
test_forced_secondmate_dirty_child_return_warns_and_completes() {
  local case_dir home child_wt rc
  case_dir=$(make_case secondmate-child-dirty-return)
  write_meta "$case_dir" local-only secondmate
  home="$case_dir/secondmate-home"
  mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects"
  printf '%s\n' task-x1 > "$home/.fm-secondmate-home"
  printf '%s\n' "home=$home" >> "$case_dir/state/task-x1.meta"
  child_wt="$case_dir/pool/6/repo"
  mkdir -p "$case_dir/pool/6"
  git -C "$case_dir/project" worktree add -q -b fm/child-scout "$child_wt" main
  printf '{"worktrees":[{"name":"6","path":"%s"}]}\n' "$child_wt" \
    > "$case_dir/pool/treehouse-state.json"
  fm_write_meta "$home/state/child-scout.meta" \
    "window=firstmate:fm-child-scout" \
    "endpoint_task_id=child-scout" \
    "worktree=$child_wt" \
    "project=$case_dir/project" \
    "kind=scout" \
    "mode=local-only"
  add_treehouse_that_leaves_residue "$case_dir"

  rc=0
  run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 4 "$rc" "secondmate-child-dirty-return: a lost child slot should exit 4 after retirement"
  assert_grep "lost this slot" "$case_dir/stderr" \
    "secondmate-child-dirty-return: no lost-slot warning for the dirty child return"
  assert_grep "left-behind-clone" "$case_dir/stderr" \
    "secondmate-child-dirty-return: warning did not name the remaining path"
  assert_absent "$case_dir/state/task-x1.meta" "secondmate-child-dirty-return: task record was not removed"
  assert_absent "$home" "secondmate-child-dirty-return: secondmate home was not removed"
  pass "a forced secondmate teardown warns about a dirty child return and still completes"
}

test_secondmate_teardown_removes_its_pool_root_and_leaves_a_sibling() {
  local case_dir home sibling pool_root sibling_root rc
  case_dir=$(make_case secondmate-pool-root)
  write_meta "$case_dir" local-only secondmate
  home="$case_dir/secondmate-home"
  sibling="$case_dir/sibling-home"
  mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects" \
    "$sibling/state" "$sibling/data" "$sibling/config" "$sibling/projects"
  printf '%s\n' task-x1 > "$home/.fm-secondmate-home"
  printf '%s\n' sibling-x > "$sibling/.fm-secondmate-home"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' \
    "$case_dir" > "$home/.fm-secondmate-parent"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' \
    "$case_dir" > "$sibling/.fm-secondmate-parent"
  printf '%s\n' "home=$home" >> "$case_dir/state/task-x1.meta"
  pool_root=$(FM_HOME="$home" /bin/bash -c '. "$1" && fm_treehouse_spawn_root "$2"' \
    _ "$ROOT/bin/fm-wake-lib.sh" "$home")
  sibling_root=$(FM_HOME="$sibling" /bin/bash -c '. "$1" && fm_treehouse_spawn_root "$2"' \
    _ "$ROOT/bin/fm-wake-lib.sh" "$sibling")
  [ -n "$pool_root" ] || fail "secondmate-pool-root: spawn root for the home under teardown was empty"
  [ -n "$sibling_root" ] || fail "secondmate-pool-root: spawn root for the sibling home was empty"
  [ "$pool_root" != "$sibling_root" ] || fail "secondmate-pool-root: sibling home shared the teardown home's pool root"
  mkdir -p "$pool_root" "$sibling_root"
  printf 'drop\n' > "$pool_root/marker"
  printf 'keep\n' > "$sibling_root/marker"

  rc=0
  run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 0 "$rc" "secondmate-pool-root: forced secondmate teardown should succeed: $(cat "$case_dir/stderr")"
  assert_absent "$home" "secondmate-pool-root: secondmate home was not removed"
  assert_absent "$pool_root" "secondmate-pool-root: per-home pool root survived teardown"
  assert_present "$sibling_root/marker" "secondmate-pool-root: sibling home's pool root was removed"
  pass "secondmate teardown removes that home's pool root and leaves a sibling's untouched"
}

test_return_that_removes_copy_warns_cannot_verify() {
  local case_dir wt rc
  case_dir=$(make_case return-removes-copy)
  wt=$(move_case_to_pool_slot "$case_dir" 7)
  write_meta "$case_dir" no-mistakes scout "$wt"
  prepare_scout_teardown "$case_dir"
  add_treehouse_that_removes_copy "$case_dir"

  rc=0
  FM_HOME="$case_dir" run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 4 "$rc" "return-removes-copy: an unverified slot should exit 4 after cleanup"
  assert_grep "lost this slot" "$case_dir/stderr" "return-removes-copy: no lost-slot warning"
  assert_grep "cannot verify" "$case_dir/stderr" "return-removes-copy: warning did not say the slot is unverified"
  assert_grep "$wt" "$case_dir/stderr" "return-removes-copy: warning did not name the copy"
  assert_no_grep "teardown task-x1 complete" "$case_dir/stdout" \
    "return-removes-copy: stdout still reported a clean return"
  assert_absent "$case_dir/state/task-x1.meta" "return-removes-copy: task record was not removed"
  pass "a return that leaves no readable copy reports the slot as unverified, not clean"
}

test_scout_ignored_files_survive_scratch_clean() {
  local case_dir wt rc
  case_dir=$(make_case scout-ignored-survives)
  wt="$case_dir/wt"
  write_meta "$case_dir" no-mistakes scout
  prepare_scout_teardown "$case_dir"
  printf '%s\n' 'ignored-cache/' > "$wt/.gitignore"
  git -C "$wt" add .gitignore
  git -C "$wt" -c user.email=t@t -c user.name=t commit -q -m "ignore cache"
  mkdir -p "$wt/ignored-cache"
  printf 'keep-me\n' > "$wt/ignored-cache/blob"
  printf 'scratch\n' > "$wt/scratch.txt"
  add_treehouse_clean_fd "$case_dir"

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "scout-ignored: teardown should succeed"
  [ "$(cat "$wt/ignored-cache/blob")" = "keep-me" ] \
    || fail "scout-ignored: ignored file was removed or changed"
  assert_absent "$wt/scratch.txt" "scout-ignored: scratch file survived"
  [ -z "$(git -C "$wt" status --porcelain --untracked-files=all)" ] \
    || fail "scout-ignored: untracked entries remain: $(git -C "$wt" status --porcelain --untracked-files=all)"
  pass "ignored files survive the scratch clean and plain scratch does not"
}

# Firstmate's own hook files are not the task's work at any git status: a project
# that tracks .claude/settings.local.json shows spawn's hook wiring as modified,
# and cleanup deletes these files itself, so neither a modified nor a deleted one
# may block teardown. Without the filter, either change alone refuses.
test_tracked_hook_file_changes_do_not_block_teardown() {
  local case_dir rc
  case_dir=$(make_case tracked-hook)
  write_meta "$case_dir" no-mistakes ship
  wt_commit_file "$case_dir" .claude/settings.local.json '{}' "track claude settings"
  wt_commit_file "$case_dir" .opencode/plugins/fm-busy-state.js '// plugin' "track opencode plugin"
  append_pr_meta_url "$case_dir"
  add_gh_pr_merged_for_head "$case_dir" "$(git -C "$case_dir/wt" rev-parse HEAD)"
  printf '%s\n' '{"hooks":{}}' > "$case_dir/wt/.claude/settings.local.json"
  rm -f "$case_dir/wt/.opencode/plugins/fm-busy-state.js"
  [ "$(git -C "$case_dir/wt" status --porcelain)" = \
    "$(printf '%s\n' ' M .claude/settings.local.json' ' D .opencode/plugins/fm-busy-state.js')" ] \
    || fail "tracked-hook: fixture did not leave exactly one modified and one deleted hook file"

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "tracked-hook: modified or deleted tracked hook files must not block teardown"$'\n'"$(cat "$case_dir/stderr")"
  ! grep -q REFUSED "$case_dir/stderr" || fail "tracked-hook: teardown printed a REFUSED line"
  assert_absent "$case_dir/state/task-x1.meta" \
    "tracked-hook: teardown left task metadata after cleanup"
  pass "tracked hook files that are modified or deleted do not block teardown"
}

# Gitignored credential files survive treehouse's return, so a reused pool slot
# would hand them to the next task. Cleanup scrubs them before the return while
# leaving ordinary ignored files and tracked credential-shaped files alone.
test_ignored_credentials_are_scrubbed_before_worktree_return() {
  local case_dir rc
  case_dir=$(make_case cred-scrub)
  write_meta "$case_dir" no-mistakes ship
  wt_commit_file "$case_dir" .gitignore $'.env\n*.log' "ignore local files"
  wt_commit_file "$case_dir" settings.xml '<settings/>' "track build settings"
  append_pr_meta_url "$case_dir"
  add_gh_pr_merged_for_head "$case_dir" "$(git -C "$case_dir/wt" rev-parse HEAD)"
  printf '%s\n' 'TOKEN=not-a-real-secret' > "$case_dir/wt/.env"
  printf '%s\n' 'build output' > "$case_dir/wt/debug.log"
  { git -C "$case_dir/wt" check-ignore -q .env && git -C "$case_dir/wt" check-ignore -q debug.log; } \
    || fail "cred-scrub: fixture files are not gitignored"
  cat > "$case_dir/fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
case " $* " in
  *" return "*)
    if [ -e "${FM_TEST_WT:?}/.env" ]; then state=present; else state=absent; fi
    printf '.env %s at return\n' "$state" >> "${FM_TEST_TREEHOUSE_LOG:?}" ;;
esac
exit 0
SH
  chmod +x "$case_dir/fakebin/treehouse"

  set +e
  FM_TEST_WT="$case_dir/wt" FM_TEST_TREEHOUSE_LOG="$case_dir/treehouse.log" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "cred-scrub: teardown should succeed"$'\n'"$(cat "$case_dir/stderr")"
  [ "$(cat "$case_dir/treehouse.log" 2>/dev/null)" = ".env absent at return" ] \
    || fail "cred-scrub: the gitignored .env was still present when the worktree was returned"
  assert_absent "$case_dir/wt/.env" "cred-scrub: gitignored .env survived cleanup"
  assert_present "$case_dir/wt/debug.log" "cred-scrub: an ordinary ignored file was removed"
  assert_present "$case_dir/wt/settings.xml" "cred-scrub: a tracked credential-shaped file was removed"
  pass "gitignored credentials are scrubbed before the worktree is returned; other files are untouched"
}

test_gh_error_and_content_absent_refuses() {
  local case_dir rc
  case_dir=$(make_case gh-error)
  write_meta "$case_dir" no-mistakes ship
  printf '%s\n' 'pr=https://github.com/example/repo/pull/7' >> "$case_dir/state/task-x1.meta"
  # Real content not pushed, the PR lookup errors, and origin/main never gained the
  # content. The fail-safe must refuse rather than allow on a transient gh failure.
  wt_commit_file "$case_dir" feature.txt hello "add feature"
  add_gh_axi_error "$case_dir"

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "gh-error: teardown should refuse when the PR lookup errors and content is not landed"
  grep -q REFUSED "$case_dir/stderr" || fail "gh-error: no REFUSED line in stderr"
  pass "gh lookup error with content not in default refuses (fail-safe)"
}

test_legacy_record_without_the_flag_refuses() {
  local case_dir rc
  case_dir=$(make_case legacy-noflag)
  write_legacy_meta "$case_dir" no-mistakes ship
  seed_backlog_in_flight "$case_dir"
  wt_commit "$case_dir" "landed legacy work"
  add_fork_with_pushed_branch "$case_dir"

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "legacy-noflag: a record without spawn_gen must refuse without --legacy-record"
  grep -q -- '--legacy-record' "$case_dir/stderr" \
    || fail "legacy-noflag: the refusal did not name the --legacy-record path"
  [ "$(legacy_meta_gen_count "$case_dir")" = 0 ] \
    || fail "legacy-noflag: the refusal stamped a spawn generation into the record"
  [ "$(backlog_row_state "$case_dir")" = in_flight ] \
    || fail "legacy-noflag: the refusal closed the backlog item anyway"
  assert_present "$case_dir/state/task-x1.meta" \
    "legacy-noflag: the refusal removed the task record"
  pass "a record predating spawn_gen refuses teardown until --legacy-record is passed"
}

test_windowless_legacy_record_with_gone_worktree_tears_down() {
  local case_dir out
  case_dir=$(make_case windowless-gone)
  write_windowless_legacy_meta "$case_dir" no-mistakes ship "$case_dir/missing-wt"
  seed_backlog_in_flight "$case_dir"

  out=$(run_teardown "$case_dir") \
    || fail "windowless-gone: teardown refused a leftover with no window, no spawn_gen, and no worktree"
  printf '%s\n' "$out" | grep -Fq 'legacy record accepted without spawn_gen: endpoint missing' \
    || fail "windowless-gone: the teardown line did not log the missing-endpoint leftover: $out"
  printf '%s\n' "$out" | grep -Fq 'window none' \
    || fail "windowless-gone: the teardown line did not say there was no window: $out"
  [ "$(backlog_row_state "$case_dir")" = "done" ] \
    || fail "windowless-gone: teardown returned success with its backlog item still open"
  assert_absent "$case_dir/state/task-x1.meta" \
    "windowless-gone: teardown left the leftover record"
  pass "a windowless leftover with no spawn_gen and no worktree tears down without --legacy-record"
}

test_windowless_legacy_record_tears_down_with_the_legacy_flag() {
  local case_dir out
  case_dir=$(make_case windowless-flag)
  write_windowless_legacy_meta "$case_dir" no-mistakes ship "$case_dir/missing-wt"
  seed_backlog_in_flight "$case_dir"

  out=$(run_teardown "$case_dir" --legacy-record) \
    || fail "windowless-flag: --legacy-record refused a leftover with no window and no spawn_gen"
  printf '%s\n' "$out" | grep -Fq 'legacy record accepted without spawn_gen: endpoint missing' \
    || fail "windowless-flag: the teardown line did not log the missing-endpoint leftover: $out"
  assert_absent "$case_dir/state/task-x1.meta" \
    "windowless-flag: teardown left the leftover record"
  [ "$(backlog_row_state "$case_dir")" = "done" ] \
    || fail "windowless-flag: teardown returned success with its backlog item still open"
  pass "a windowless leftover with no spawn_gen also tears down when --legacy-record is passed"
}

test_windowless_legacy_record_still_refuses_unlanded_work() {
  local case_dir rc before
  case_dir=$(make_case windowless-unlanded)
  write_windowless_legacy_meta "$case_dir" no-mistakes ship
  seed_backlog_in_flight "$case_dir"
  wt_commit_file "$case_dir" feature.txt unique-windowless-content "real unlanded work"
  before=$(cksum "$case_dir/state/task-x1.meta" | awk '{print $1, $2}')

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "windowless-unlanded: a still-present unlanded worktree must refuse"
  grep -q REFUSED "$case_dir/stderr" \
    || fail "windowless-unlanded: no REFUSED line for unlanded windowless work"
  [ "$(cksum "$case_dir/state/task-x1.meta" | awk '{print $1, $2}')" = "$before" ] \
    || fail "windowless-unlanded: the unlanded refusal modified the task record"
  [ "$(backlog_row_state "$case_dir")" = in_flight ] \
    || fail "windowless-unlanded: the unlanded refusal closed the backlog item anyway"
  pass "a windowless leftover still refuses while its worktree holds unlanded work"
}

test_windowless_record_outside_the_leftover_class_still_refuses() {
  local case_dir
  case_dir=$(make_case windowless-spawn-gen)
  write_windowless_legacy_meta "$case_dir" no-mistakes ship "$case_dir/missing-wt"
  printf '%s\n' 'spawn_gen=s1700000000.1.abc' >> "$case_dir/state/task-x1.meta"
  seed_backlog_in_flight "$case_dir"
  assert_windowless_record_refuses "$case_dir" windowless-spawn-gen "missing, empty, or ambiguous window endpoint"

  case_dir=$(make_case windowless-orca)
  write_windowless_legacy_meta "$case_dir" no-mistakes ship "$case_dir/missing-wt"
  printf '%s\n' 'backend=orca' 'terminal=term-7' >> "$case_dir/state/task-x1.meta"
  seed_backlog_in_flight "$case_dir"
  assert_windowless_record_refuses "$case_dir" windowless-orca "no spawn_gen that identifies one exact incarnation"

  case_dir=$(make_case windowless-no-backlog)
  write_windowless_legacy_meta "$case_dir" no-mistakes ship "$case_dir/missing-wt"
  assert_windowless_record_refuses "$case_dir" windowless-no-backlog "missing, empty, or ambiguous window endpoint"

  case_dir=$(make_case windowless-dup-project)
  write_windowless_legacy_meta "$case_dir" no-mistakes ship "$case_dir/missing-wt"
  printf '%s\n' "project=$case_dir/other-project" >> "$case_dir/state/task-x1.meta"
  seed_backlog_in_flight "$case_dir"
  assert_windowless_record_refuses "$case_dir" windowless-dup-project "no spawn_gen that identifies one exact incarnation"
  case_dir=$(make_case windowless-foreign-binding)
  write_windowless_legacy_meta "$case_dir" no-mistakes ship "$case_dir/missing-wt"
  printf '%s\n' 'endpoint_task_id=task-other' >> "$case_dir/state/task-x1.meta"
  seed_backlog_in_flight "$case_dir"
  assert_windowless_record_refuses "$case_dir" windowless-foreign-binding "no spawn_gen that identifies one exact incarnation"

  case_dir=$(make_case windowless-terminal)
  write_windowless_legacy_meta "$case_dir" no-mistakes ship "$case_dir/missing-wt"
  printf '%s\n' 'terminal=term-7' >> "$case_dir/state/task-x1.meta"
  seed_backlog_in_flight "$case_dir"
  assert_windowless_record_refuses "$case_dir" windowless-terminal "no spawn_gen that identifies one exact incarnation"

  case_dir=$(make_case windowless-herdr-identity)
  write_windowless_legacy_meta "$case_dir" no-mistakes ship "$case_dir/missing-wt"
  printf '%s\n' 'backend=tmux' 'herdr_session=s1' 'herdr_pane_id=p1' >> "$case_dir/state/task-x1.meta"
  seed_backlog_in_flight "$case_dir"
  assert_windowless_record_refuses "$case_dir" windowless-herdr-identity "no spawn_gen that identifies one exact incarnation"

  case_dir=$(make_case windowless-cmux-identity)
  write_windowless_legacy_meta "$case_dir" no-mistakes ship "$case_dir/missing-wt"
  printf '%s\n' 'cmux_surface_id=surface-1' >> "$case_dir/state/task-x1.meta"
  seed_backlog_in_flight "$case_dir"
  assert_windowless_record_refuses "$case_dir" windowless-cmux-identity "no spawn_gen that identifies one exact incarnation"

  case_dir=$(make_case windowless-control-char)
  write_windowless_legacy_meta "$case_dir" no-mistakes ship "$case_dir/missing"$'\t'"wt"
  seed_backlog_in_flight "$case_dir"
  assert_windowless_record_refuses "$case_dir" windowless-control-char "no spawn_gen that identifies one exact incarnation"
  pass "a windowless record with a spawn_gen, a non-tmux backend or endpoint identity, no backlog validation, or ambiguous, foreign, or malformed identity still refuses"
}

test_windowless_leftover_retries_its_retained_legacy_stamp_without_the_flag() {
  local case_dir rc out
  case_dir=$(make_case windowless-retry)
  write_windowless_legacy_meta "$case_dir" no-mistakes ship "$case_dir/missing-wt"
  printf '%s\n' 'pr=not-a-valid-url' >> "$case_dir/state/task-x1.meta"
  seed_backlog_in_flight "$case_dir"
  add_failing_truncate_perl "$case_dir"

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "windowless-retry: an unrecordable close must fail the first attempt"
  [ "$(legacy_meta_gen_count "$case_dir")" = 1 ] \
    || fail "windowless-retry: the failed attempt did not leave its legacy stamp on the record"

  rm -f "$case_dir/fakebin/perl"
  sed -i.bak '/^pr=/d' "$case_dir/state/task-x1.meta" && rm -f "$case_dir/state/task-x1.meta.bak"
  out=$(run_teardown "$case_dir") \
    || fail "windowless-retry: the flag-less retry refused the retained legacy stamp"
  printf '%s\n' "$out" | grep -Fq 'legacy record accepted without spawn_gen: endpoint missing' \
    || fail "windowless-retry: the retry did not accept the missing-endpoint leftover: $out"
  assert_absent "$case_dir/state/task-x1.meta" \
    "windowless-retry: the retry left the leftover record"
  [ "$(backlog_row_state "$case_dir")" = "done" ] \
    || fail "windowless-retry: the retry returned success with its backlog item still open"
  pass "a windowless leftover retries its retained legacy stamp without --legacy-record"
}

test_legacy_record_teardown_completes_when_landed_and_endpoint_dead() {
  local case_dir out
  case_dir=$(make_case legacy-allow)
  write_legacy_meta "$case_dir" no-mistakes ship
  seed_backlog_in_flight "$case_dir"
  wt_commit "$case_dir" "landed legacy work"
  add_fork_with_pushed_branch "$case_dir"
  # The default fakebin tmux answers every query with success and no output, so
  # the classifier reads the recorded window as authoritatively missing.

  out=$(run_teardown "$case_dir" --legacy-record) \
    || fail "legacy-allow: teardown refused a landed legacy record with a dead endpoint"
  [ "$(backlog_row_state "$case_dir")" = "done" ] \
    || fail "legacy-allow: teardown returned success with its backlog item still open"
  printf '%s\n' "$out" | grep -Fq 'legacy record accepted without spawn_gen: endpoint missing, incarnation legacy-' \
    || fail "legacy-allow: the teardown line did not log the accepted legacy incarnation: $out"
  assert_absent "$case_dir/state/task-x1.backlog-close" \
    "legacy-allow: a landed legacy close left its pending-close record behind"
  assert_absent "$case_dir/state/task-x1.meta" \
    "legacy-allow: teardown left the task record behind"
  pass "a landed legacy record with a dead endpoint tears down and logs its accepted incarnation"
}

test_legacy_record_teardown_refuses_unlanded_work() {
  local case_dir rc before
  case_dir=$(make_case legacy-unlanded)
  write_legacy_meta "$case_dir" no-mistakes ship
  seed_backlog_in_flight "$case_dir"
  # Real content committed but pushed nowhere and merged nowhere.
  wt_commit_file "$case_dir" feature.txt unique-legacy-content "real unlanded work"
  before=$(cksum "$case_dir/state/task-x1.meta" | awk '{print $1, $2}')

  set +e
  run_teardown "$case_dir" --legacy-record > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "legacy-unlanded: --legacy-record must not relax the unlanded-work refusal"
  grep -q REFUSED "$case_dir/stderr" \
    || fail "legacy-unlanded: no REFUSED line for unlanded legacy work"
  [ "$(legacy_meta_gen_count "$case_dir")" = 0 ] \
    || fail "legacy-unlanded: the unlanded refusal stamped a spawn generation into the record"
  [ "$(cksum "$case_dir/state/task-x1.meta" | awk '{print $1, $2}')" = "$before" ] \
    || fail "legacy-unlanded: the unlanded refusal modified the task record"
  [ "$(backlog_row_state "$case_dir")" = in_flight ] \
    || fail "legacy-unlanded: the unlanded refusal closed the backlog item anyway"
  pass "--legacy-record never relaxes the unlanded-work refusal"
}

test_legacy_record_teardown_refuses_an_ambiguous_endpoint() {
  local case_dir rc before
  case_dir=$(make_case legacy-ambiguous)
  write_legacy_meta "$case_dir" no-mistakes ship
  seed_backlog_in_flight "$case_dir"
  wt_commit "$case_dir" "landed legacy work"
  add_fork_with_pushed_branch "$case_dir"
  add_unreadable_tmux "$case_dir"
  before=$(cksum "$case_dir/state/task-x1.meta" | awk '{print $1, $2}')

  set +e
  run_teardown "$case_dir" --legacy-record > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "legacy-ambiguous: an unreadable endpoint must refuse the legacy acceptance"
  grep -q "not confidently dead or agent-less" "$case_dir/stderr" \
    || fail "legacy-ambiguous: the refusal did not name the endpoint state"
  [ "$(cksum "$case_dir/state/task-x1.meta" | awk '{print $1, $2}')" = "$before" ] \
    || fail "legacy-ambiguous: the endpoint refusal modified the task record"
  [ "$(backlog_row_state "$case_dir")" = in_flight ] \
    || fail "legacy-ambiguous: the endpoint refusal closed the backlog item anyway"
  pass "an endpoint that cannot be confidently read as dead refuses --legacy-record teardown"
}

test_legacy_record_rolls_the_stamp_back_when_the_marker_write_fails() {
  local case_dir rc before
  case_dir=$(make_case legacy-stamp-rollback)
  write_legacy_meta "$case_dir" no-mistakes ship
  printf '%s\n' 'pr=not-a-valid-url' >> "$case_dir/state/task-x1.meta"
  seed_backlog_in_flight "$case_dir"
  wt_commit "$case_dir" "landed legacy work"
  add_fork_with_pushed_branch "$case_dir"
  before=$(cksum "$case_dir/state/task-x1.meta" | awk '{print $1, $2}')

  set +e
  run_teardown "$case_dir" --legacy-record > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" \
    "legacy-stamp-rollback: an unrecordable close must fail the teardown after accepting the legacy record"
  [ "$(cksum "$case_dir/state/task-x1.meta" | awk '{print $1, $2}')" = "$before" ] \
    || fail "legacy-stamp-rollback: the failed marker write left the record modified"
  grep -q "rolled back" "$case_dir/stderr" \
    || fail "legacy-stamp-rollback: the refusal did not report the rolled-back stamp"
  [ "$(backlog_row_state "$case_dir")" = in_flight ] \
    || fail "legacy-stamp-rollback: the failed teardown closed the backlog item anyway"

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout2" 2> "$case_dir/stderr2"
  rc=$?
  set -e
  expect_code 1 "$rc" \
    "legacy-stamp-rollback: the flag-less retry must not sail past the endpoint gate on the rolled-back record"
  grep -q -- '--legacy-record' "$case_dir/stderr2" \
    || fail "legacy-stamp-rollback: the retry refusal did not name the flag path"
  [ "$(cksum "$case_dir/state/task-x1.meta" | awk '{print $1, $2}')" = "$before" ] \
    || fail "legacy-stamp-rollback: the flag-less retry modified the record"
  pass "--legacy-record teardown rolls its stamp back when the close marker write fails"
}

test_retained_legacy_stamp_still_faces_the_endpoint_gate() {
  local case_dir rc stamped
  case_dir=$(make_case legacy-stamp-retained)
  write_legacy_meta "$case_dir" no-mistakes ship
  printf '%s\n' 'pr=not-a-valid-url' >> "$case_dir/state/task-x1.meta"
  seed_backlog_in_flight "$case_dir"
  wt_commit "$case_dir" "landed legacy work"
  add_fork_with_pushed_branch "$case_dir"
  add_failing_truncate_perl "$case_dir"

  set +e
  run_teardown "$case_dir" --legacy-record > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" \
    "legacy-stamp-retained: an unrecordable close must fail the teardown after accepting the legacy record"
  grep -q "could not be rolled back" "$case_dir/stderr" \
    || fail "legacy-stamp-retained: the fixture did not exercise a failed rollback"
  [ "$(legacy_meta_gen_count "$case_dir")" = 1 ] \
    || fail "legacy-stamp-retained: the abandoned attempt did not leave its stamp on the record"
  stamped=$(cksum "$case_dir/state/task-x1.meta" | awk '{print $1, $2}')

  # The stamp the failed rollback left behind is the whole risk: a retry must
  # not read it as an incarnation some spawn published and sail past the
  # dead-or-agent-less endpoint gate onto a reused endpoint.
  add_unreadable_tmux "$case_dir"
  set +e
  run_teardown "$case_dir" --legacy-record > "$case_dir/stdout2" 2> "$case_dir/stderr2"
  rc=$?
  set -e
  expect_code 1 "$rc" \
    "legacy-stamp-retained: the retry must re-run the endpoint gate on the retained stamp"
  grep -q "not confidently dead or agent-less" "$case_dir/stderr2" \
    || fail "legacy-stamp-retained: the retry skipped the dead-or-agent-less endpoint gate"
  [ "$(legacy_meta_gen_count "$case_dir")" = 1 ] \
    || fail "legacy-stamp-retained: the retry stamped a second incarnation into the record"
  [ "$(cksum "$case_dir/state/task-x1.meta" | awk '{print $1, $2}')" = "$stamped" ] \
    || fail "legacy-stamp-retained: the endpoint refusal modified the task record"
  [ "$(backlog_row_state "$case_dir")" = in_flight ] \
    || fail "legacy-stamp-retained: the endpoint refusal closed the backlog item anyway"

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout3" 2> "$case_dir/stderr3"
  rc=$?
  set -e
  expect_code 1 "$rc" \
    "legacy-stamp-retained: a flag-less retry must refuse the retained legacy stamp"
  grep -q -- '--legacy-record' "$case_dir/stderr3" \
    || fail "legacy-stamp-retained: the flag-less refusal did not name the flag path"
  [ "$(cksum "$case_dir/state/task-x1.meta" | awk '{print $1, $2}')" = "$stamped" ] \
    || fail "legacy-stamp-retained: the flag-less refusal modified the task record"
  pass "a legacy stamp a failed rollback left behind still faces the endpoint gate"
}

test_legacy_record_never_accepts_a_corrupt_spawn_gen() {
  local case_dir rc
  case_dir=$(make_case legacy-corrupt)
  write_legacy_meta "$case_dir" no-mistakes ship
  printf 'spawn_gen=one\nspawn_gen=two\n' >> "$case_dir/state/task-x1.meta"
  seed_backlog_in_flight "$case_dir"
  wt_commit "$case_dir" "landed legacy work"
  add_fork_with_pushed_branch "$case_dir"

  set +e
  run_teardown "$case_dir" --legacy-record > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "legacy-corrupt: an ambiguous spawn_gen must refuse even with --legacy-record"
  grep -q "unreadable spawn_gen" "$case_dir/stderr" \
    || fail "legacy-corrupt: the refusal did not name the unreadable spawn_gen"
  [ "$(legacy_meta_gen_count "$case_dir")" = 2 ] \
    || fail "legacy-corrupt: the refusal rewrote the corrupt record"
  [ "$(backlog_row_state "$case_dir")" = in_flight ] \
    || fail "legacy-corrupt: the refusal closed the backlog item anyway"
  pass "a corrupt spawn_gen is never accepted as a legacy record"
}

test_stale_index_lock_cleared_and_teardown_succeeds() {
  local case_dir rc lock
  case_dir=$(make_case stale-index-lock)
  write_meta "$case_dir" no-mistakes ship
  wt_commit "$case_dir" "shippable work"
  git -C "$case_dir/wt" push -q origin fm/task-x1
  git -C "$case_dir/project" fetch -q origin

  add_lock_aware_treehouse "$case_dir"
  add_lsof_no_holder "$case_dir"

  lock=$(git_index_lock_path "$case_dir/wt")
  mkdir -p "$(dirname "$lock")"
  : > "$lock"
  touch -t 200001010000 "$lock"

  set +e
  FM_STALE_WORKTREE_LOCK_RETRY_WAIT_SECS=0 FM_STALE_WORKTREE_LOCK_AGE_SECS=1 \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "stale-index-lock: teardown should succeed after clearing the provably stale lock"
  assert_grep "removed provably-stale git lock" "$case_dir/stderr" \
    "stale-index-lock: teardown did not report clearing the stale lock"
  assert_absent "$lock" "stale-index-lock: stale lock file should have been removed"
  pass "provably-stale worktree index.lock (old, no live holder) is cleared and teardown succeeds"
}

test_live_index_lock_is_never_removed_and_teardown_refuses() {
  local case_dir rc lock
  case_dir=$(make_case live-index-lock)
  write_meta "$case_dir" no-mistakes ship
  wt_commit "$case_dir" "shippable work"
  git -C "$case_dir/wt" push -q origin fm/task-x1
  git -C "$case_dir/project" fetch -q origin

  add_lock_aware_treehouse "$case_dir"
  add_lsof_live_holder "$case_dir"

  lock=$(git_index_lock_path "$case_dir/wt")
  mkdir -p "$(dirname "$lock")"
  : > "$lock"
  # Even an old mtime must not be enough on its own: a live holder always wins.
  touch -t 200001010000 "$lock"

  set +e
  FM_STALE_WORKTREE_LOCK_RETRY_WAIT_SECS=0 FM_STALE_WORKTREE_LOCK_AGE_SECS=1 \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "live-index-lock: teardown should refuse when the lock has a live holder"
  assert_grep "not provably stale" "$case_dir/stderr" \
    "live-index-lock: teardown did not explain the refusal"
  assert_not_contains "$(cat "$case_dir/stderr")" "removed provably-stale git lock" \
    "live-index-lock: teardown removed a lock with a live holder"
  [ -e "$lock" ] || fail "live-index-lock: live-held lock file was removed"
  pass "live-held worktree index.lock is never removed and teardown refuses"
}

test_lsof_error_never_clears_index_lock() {
  local case_dir rc lock
  case_dir=$(make_case lsof-error-index-lock)
  write_meta "$case_dir" no-mistakes ship
  wt_commit "$case_dir" "shippable work"
  git -C "$case_dir/wt" push -q origin fm/task-x1
  git -C "$case_dir/project" fetch -q origin

  add_lock_aware_treehouse "$case_dir"
  add_lsof_error "$case_dir"

  lock=$(git_index_lock_path "$case_dir/wt")
  mkdir -p "$(dirname "$lock")"
  : > "$lock"
  touch -t 200001010000 "$lock"

  set +e
  FM_STALE_WORKTREE_LOCK_RETRY_WAIT_SECS=0 FM_STALE_WORKTREE_LOCK_AGE_SECS=1 \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "lsof-error-index-lock: teardown should refuse when lsof errors"
  if [ "$(uname -s)" = Linux ]; then
    assert_grep "not provably stale" "$case_dir/stderr" \
      "lsof-error-index-lock: teardown did not report the unproven lock after lsof failed"
  else
    assert_grep "REFUSED: cannot determine leaked processes" "$case_dir/stderr" \
      "lsof-error-index-lock: teardown did not report the lsof failure"
  fi
  assert_not_contains "$(cat "$case_dir/stderr")" "removed provably-stale git lock" \
    "lsof-error-index-lock: teardown removed a lock after lsof failed"
  [ -e "$lock" ] || fail "lsof-error-index-lock: lock file was removed after lsof failed"
  pass "lsof errors leave worktree index.lock in place and refuse teardown"
}

test_stale_index_lock_cleanup_rechecks_dirty_worktree() {
  local case_dir rc lock
  case_dir=$(make_case stale-lock-dirty-recheck)
  write_meta "$case_dir" no-mistakes ship
  wt_commit_file "$case_dir" feature.txt landed "landed work"
  git -C "$case_dir/wt" push -q origin fm/task-x1
  git -C "$case_dir/project" fetch -q origin
  printf '%s\n' dirty > "$case_dir/wt/feature.txt"

  add_lock_aware_treehouse "$case_dir"
  add_lsof_no_holder "$case_dir"
  add_git_status_lock_failure "$case_dir"

  lock=$(git_index_lock_path "$case_dir/wt")
  mkdir -p "$(dirname "$lock")"
  : > "$lock"
  touch -t 200001010000 "$lock"

  set +e
  FM_STALE_WORKTREE_LOCK_RETRY_WAIT_SECS=0 FM_STALE_WORKTREE_LOCK_AGE_SECS=1 \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "stale-lock-dirty-recheck: teardown should refuse dirty work after clearing the stale lock"
  assert_grep "removed provably-stale git lock" "$case_dir/stderr" \
    "stale-lock-dirty-recheck: teardown did not report clearing the stale lock"
  assert_grep "uncommitted changes present" "$case_dir/stderr" \
    "stale-lock-dirty-recheck: teardown did not re-run the dirty check"
  assert_absent "$lock" "stale-lock-dirty-recheck: stale lock file should have been removed"
  [ -f "$case_dir/state/task-x1.meta" ] || fail "stale-lock-dirty-recheck: teardown completed despite dirty work"
  pass "stale lock cleanup rechecks and refuses dirty worktree before return"
}

test_non_linked_index_lock_path_is_checked_from_worktree() {
  local case_dir rc lock
  case_dir=$(make_case non-linked-index-lock)
  git -C "$case_dir/project" worktree remove --force "$case_dir/wt"
  git clone -q "$case_dir/origin.git" "$case_dir/wt"
  git -C "$case_dir/wt" checkout -q -b fm/task-x1
  write_meta "$case_dir" no-mistakes ship
  wt_commit "$case_dir" "shippable normal clone work"
  git -C "$case_dir/wt" push -q origin fm/task-x1
  git -C "$case_dir/wt" fetch -q origin

  add_lock_aware_treehouse "$case_dir"
  add_lsof_no_holder "$case_dir"

  lock=$(git_index_lock_path "$case_dir/wt")
  mkdir -p "$(dirname "$lock")"
  : > "$lock"
  touch -t 200001010000 "$lock"

  set +e
  FM_STALE_WORKTREE_LOCK_RETRY_WAIT_SECS=0 FM_STALE_WORKTREE_LOCK_AGE_SECS=1 \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "non-linked-index-lock: teardown should clear a normal repo index.lock"
  assert_grep "removed provably-stale git lock" "$case_dir/stderr" \
    "non-linked-index-lock: teardown did not report clearing the stale lock"
  assert_absent "$lock" "non-linked-index-lock: stale lock file should have been removed"
  pass "normal repo index.lock is resolved from the worktree and cleared when stale"
}

test_index_lock_mtime_read_failure_refuses() {
  local case_dir rc lock
  # The mtime fault is injected by a fake stat on PATH; on Darwin the lock
  # helper now calls /usr/bin/stat directly, so the fake can never fire there.
  # Skip the Darwin run of this case.
  if [ "$(uname)" = Darwin ]; then
    pass "index-lock mtime fault injection is PATH-based; skipped on Darwin where stat is /usr/bin/stat"
    return
  fi
  case_dir=$(make_case mtime-error-index-lock)
  write_meta "$case_dir" no-mistakes ship
  wt_commit "$case_dir" "shippable work"
  git -C "$case_dir/wt" push -q origin fm/task-x1
  git -C "$case_dir/project" fetch -q origin

  add_lock_aware_treehouse "$case_dir"
  add_lsof_no_holder "$case_dir"
  add_stat_error "$case_dir"

  lock=$(git_index_lock_path "$case_dir/wt")
  mkdir -p "$(dirname "$lock")"
  : > "$lock"
  touch -t 200001010000 "$lock"

  set +e
  FM_STALE_WORKTREE_LOCK_RETRY_WAIT_SECS=0 FM_STALE_WORKTREE_LOCK_AGE_SECS=1 \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "mtime-error-index-lock: teardown should refuse when lock mtime cannot be read"
  assert_grep "cannot read mtime for git lock" "$case_dir/stderr" \
    "mtime-error-index-lock: teardown did not report the mtime read failure"
  assert_grep "not provably stale" "$case_dir/stderr" \
    "mtime-error-index-lock: teardown did not explain the refusal"
  assert_not_contains "$(cat "$case_dir/stderr")" "removed provably-stale git lock" \
    "mtime-error-index-lock: teardown removed a lock after mtime read failed"
  [ -e "$lock" ] || fail "mtime-error-index-lock: lock file was removed after mtime read failed"
  pass "lock mtime read failures leave worktree index.lock in place and refuse teardown"
}

test_transient_index_lock_clears_after_first_attempt_and_retry_succeeds() {
  local case_dir rc lock attempt_file
  case_dir=$(make_case transient-index-lock-retry)
  write_meta "$case_dir" no-mistakes ship
  wt_commit "$case_dir" "shippable work"
  git -C "$case_dir/wt" push -q origin fm/task-x1
  git -C "$case_dir/project" fetch -q origin

  add_transient_lock_treehouse "$case_dir"
  add_lsof_no_holder "$case_dir"

  lock=$(git_index_lock_path "$case_dir/wt")
  mkdir -p "$(dirname "$lock")"
  : > "$lock"
  # Fresh lock: not old enough for the force-remove path; patience must win.
  touch "$lock"

  attempt_file="$case_dir/treehouse-attempts"
  : > "$attempt_file"

  set +e
  TREEHOUSE_ATTEMPT_FILE="$attempt_file" \
  FM_TREEHOUSE_RETURN_LOCK_RETRIES=2 \
  FM_TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS=0 \
  FM_STALE_WORKTREE_LOCK_AGE_SECS=3600 \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "transient-index-lock: teardown should succeed on retry after lock self-clears"
  assert_grep "succeeded on retry" "$case_dir/stderr" \
    "transient-index-lock: teardown did not report success on retry"
  assert_not_contains "$(cat "$case_dir/stderr")" "removed provably-stale git lock" \
    "transient-index-lock: teardown force-removed a lock that only needed patience"
  [ "$(cat "$attempt_file")" = 2 ] \
    || fail "transient-index-lock: expected exactly 2 treehouse return attempts, got $(cat "$attempt_file")"
  assert_absent "$lock" "transient-index-lock: lock should remain cleared after success"
  pass "transient index.lock cleared after first failed return is retried successfully without force-remove"
}

test_persistent_index_lock_exhausts_retries_and_refuses_loudly() {
  local case_dir rc lock
  case_dir=$(make_case persistent-index-lock)
  write_meta "$case_dir" no-mistakes ship
  wt_commit "$case_dir" "shippable work"
  git -C "$case_dir/wt" push -q origin fm/task-x1
  git -C "$case_dir/project" fetch -q origin

  add_persistent_lock_treehouse "$case_dir"
  # Fresh lock with a live holder: never provably stale, never force-removed.
  add_lsof_live_holder "$case_dir"

  lock=$(git_index_lock_path "$case_dir/wt")
  mkdir -p "$(dirname "$lock")"
  : > "$lock"
  touch "$lock"

  set +e
  FM_TREEHOUSE_RETURN_LOCK_RETRIES=2 \
  FM_TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS=0 \
  FM_STALE_WORKTREE_LOCK_AGE_SECS=3600 \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "persistent-index-lock: teardown should refuse when the lock never clears"
  assert_grep "persisted across" "$case_dir/stderr" \
    "persistent-index-lock: teardown did not mention the exhausted retry window"
  assert_grep "not provably stale" "$case_dir/stderr" \
    "persistent-index-lock: teardown did not explain the refusal"
  assert_not_contains "$(cat "$case_dir/stderr")" "removed provably-stale git lock" \
    "persistent-index-lock: teardown removed a non-stale lock"
  [ -e "$lock" ] || fail "persistent-index-lock: lock file was removed"
  [ -f "$case_dir/state/task-x1.meta" ] \
    || fail "persistent-index-lock: teardown completed despite persistent lock"
  pass "persistent index.lock exhausts retries and refuses without force-removing the lock"
}

test_empty_retry_wait_uses_default_without_aborting() {
  local case_dir rc lock attempt_file
  case_dir=$(make_case empty-retry-wait)
  write_meta "$case_dir" no-mistakes ship
  wt_commit "$case_dir" "shippable work"
  git -C "$case_dir/wt" push -q origin fm/task-x1
  git -C "$case_dir/project" fetch -q origin

  add_transient_lock_treehouse "$case_dir"
  add_lsof_no_holder "$case_dir"

  lock=$(git_index_lock_path "$case_dir/wt")
  mkdir -p "$(dirname "$lock")"
  : > "$lock"

  attempt_file="$case_dir/treehouse-attempts"
  : > "$attempt_file"

  set +e
  TREEHOUSE_ATTEMPT_FILE="$attempt_file" \
  FM_TREEHOUSE_RETURN_LOCK_RETRIES=1 \
  FM_TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS='' \
  FM_STALE_WORKTREE_LOCK_RETRY_WAIT_SECS='' \
  FM_STALE_WORKTREE_LOCK_AGE_SECS=3600 \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "empty-retry-wait: teardown should fall back to the default wait"
  assert_grep "waiting 1s and retrying" "$case_dir/stderr" \
    "empty-retry-wait: teardown did not use the default retry wait"
  [ "$(cat "$attempt_file")" = 2 ] \
    || fail "empty-retry-wait: expected exactly 2 treehouse return attempts, got $(cat "$attempt_file")"
  pass "empty retry wait overrides use the default without aborting teardown"
}

test_fractional_legacy_retry_wait_refuses_without_arithmetic_error() {
  local case_dir rc lock
  case_dir=$(make_case fractional-legacy-retry-wait)
  write_meta "$case_dir" no-mistakes ship
  wt_commit "$case_dir" "shippable work"
  git -C "$case_dir/wt" push -q origin fm/task-x1
  git -C "$case_dir/project" fetch -q origin

  add_persistent_lock_treehouse "$case_dir"
  add_lsof_live_holder "$case_dir"

  lock=$(git_index_lock_path "$case_dir/wt")
  mkdir -p "$(dirname "$lock")"
  : > "$lock"

  set +e
  FM_TREEHOUSE_RETURN_LOCK_RETRIES=1 \
  FM_TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS='' \
  FM_STALE_WORKTREE_LOCK_RETRY_WAIT_SECS=0.1 \
  FM_STALE_WORKTREE_LOCK_AGE_SECS=3600 \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "fractional-legacy-retry-wait: teardown should fail only for the persistent lock"
  assert_grep "waiting 0.1s each" "$case_dir/stderr" \
    "fractional-legacy-retry-wait: teardown did not preserve the legacy fractional wait"
  assert_not_contains "$(cat "$case_dir/stderr")" "syntax error" \
    "fractional-legacy-retry-wait: teardown hit an arithmetic error"
  pass "fractional legacy retry wait remains supported without arithmetic"
}

# Cleanup keeps the task's no-mistakes pipeline spend in this home's records
# (bin/fm-pipeline-spend.sh) while the task branch that attributes its runs and
# the task record still exist, then removes both as before.
test_teardown_records_the_task_pipeline_spend() {
  local case_dir rc=0 ledger
  case_dir=$(make_case pipeline-spend)
  write_meta "$case_dir" no-mistakes ship
  : > "$case_dir/config/pipeline-spend"
  land_shippable_commit "$case_dir"
  mkdir -p "$case_dir/nm"
  python3 - "$case_dir/nm/state.sqlite" "$case_dir/project" "$(date +%s)" <<'PY'
import sqlite3
import sys

database, project, created = sys.argv[1], sys.argv[2], int(sys.argv[3])
db = sqlite3.connect(database)
db.executescript("""
    CREATE TABLE repos (id TEXT PRIMARY KEY, working_path TEXT NOT NULL UNIQUE);
    CREATE TABLE runs (id TEXT PRIMARY KEY, repo_id TEXT NOT NULL, branch TEXT NOT NULL,
                       status TEXT NOT NULL, created_at INTEGER NOT NULL);
    CREATE TABLE agent_invocations (id TEXT, run_id TEXT, purpose TEXT, session_mode TEXT,
        started_at INTEGER, exit_status TEXT, duration_ms INTEGER, input_tokens INTEGER,
        output_tokens INTEGER, cache_read_tokens INTEGER, cache_creation_tokens INTEGER,
        delta_input_tokens INTEGER, delta_output_tokens INTEGER, delta_cache_read_tokens INTEGER);
""")
db.execute("INSERT INTO repos VALUES ('r1', ?)", (project,))
db.execute("INSERT INTO runs VALUES ('01RUN', 'r1', 'fm/task-x1', 'completed', ?)", (created,))
db.execute("INSERT INTO agent_invocations VALUES ('i1', '01RUN', 'review', 'cold', ?, 'ok', 100, 7, 8, 9, 10, 7, 8, 9)",
           (created,))
db.execute("INSERT INTO agent_invocations VALUES ('i2', '01RUN', 'review', 'cold', ?, 'cancelled', 50, "
           "NULL, NULL, NULL, NULL, NULL, NULL, NULL)", (created + 1,))
db.commit()
PY
  (
    export NM_HOME="$case_dir/nm" FM_FAKE_AXI_OVERVIEW="repo: $case_dir/project"
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  ) || rc=$?

  expect_code 0 "$rc" "pipeline-spend: teardown should succeed"
  ledger=$case_dir/data/pipeline-spend.jsonl
  assert_present "$ledger" "pipeline-spend: teardown left no pipeline spend record"
  jq -e '
    .task == "task-x1" and .spawn_gen == "teardown-test-task-x1"
    and .source == "no-mistakes-state" and .branch == "fm/task-x1"
    and [.runs[].id] == ["01RUN"]
    and .total.invocations == 2 and .total.exit == {"ok": 1, "cancelled": 1}
    and .total.input_tokens == {"total": 7, "unknown": 1}
  ' "$ledger" >/dev/null || fail "pipeline-spend: the recorded spend is wrong: $(cat "$ledger")"
  assert_absent "$case_dir/state/task-x1.meta" "pipeline-spend: teardown kept the task record"
  ! git -C "$case_dir/project" show-ref --verify --quiet refs/heads/fm/task-x1 \
    || fail "pipeline-spend: teardown kept the task branch"
  pass "teardown records the task's pipeline spend before removing its branch and record"
}

test_teardown_skips_pipeline_spend_when_disabled() {
  local case_dir rc=0
  case_dir=$(make_case pipeline-spend-disabled)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "pipeline-spend-disabled: teardown should succeed"
  assert_absent "$case_dir/data/pipeline-spend.jsonl" \
    "pipeline-spend-disabled: teardown created a spend ledger without opt-in"
  assert_absent "$case_dir/state/task-x1.meta" \
    "pipeline-spend-disabled: teardown kept the task record"
  pass 'teardown skips all pipeline-spend recording when the home has not opted in'
}

# An owned ship task whose local copy is already gone still leaves a durable
# account: the recorder writes an unavailable-source line before the record goes.
test_teardown_records_unavailable_spend_for_a_gone_worktree() {
  local case_dir rc=0 ledger
  case_dir=$(make_case pipeline-spend-gone)
  write_windowless_legacy_meta "$case_dir" no-mistakes ship "$case_dir/missing-wt"
  : > "$case_dir/config/pipeline-spend"
  seed_backlog_in_flight "$case_dir"
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "pipeline-spend-gone: teardown should succeed"
  ledger=$case_dir/data/pipeline-spend.jsonl
  assert_present "$ledger" "pipeline-spend-gone: teardown left no pipeline spend record"
  jq -e '.task == "task-x1" and .source == "unavailable" and .total == null
    and (.reason | contains("is gone"))' "$ledger" >/dev/null \
    || fail "pipeline-spend-gone: the recorded spend is wrong: $(cat "$ledger")"
  assert_absent "$case_dir/state/task-x1.meta" "pipeline-spend-gone: teardown kept the task record"
  pass "teardown records unavailable pipeline spend for an owned ship task whose copy is gone"
}

test_parked_own_run_is_aborted_before_teardown() {
  local case_dir rc head
  case_dir=$(make_case parked-run-abort)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  head=$(git -C "$case_dir/wt" rev-parse HEAD)

  local rc=0
  FM_FAKE_AXI_STATUS="$(parked_axi_status_toon fm/task-x1 "$head")" \
  FM_FAKE_NM_ABORT_LOG="$case_dir/nm-abort.log" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 0 "$rc" "parked-run-abort: teardown should still succeed"
  assert_present "$case_dir/nm-abort.log" \
    "parked-run-abort: no-mistakes axi abort was never invoked for the task's own parked run"
  assert_grep "abort --run 01RUN" "$case_dir/nm-abort.log" \
    "parked-run-abort: no-mistakes axi abort did not target the verified run id"
  assert_grep "parked at a gate; aborting" "$case_dir/stderr" \
    "parked-run-abort: teardown did not report aborting the parked run before removing the worker"
  pass "a task's own parked no-mistakes run is aborted, not orphaned, before the worker is removed"
}

# A parked run that lives in a per-workspace no-mistakes home is found and
# aborted through the home's configured resolver when NM_HOME is unset.
test_parked_run_in_a_resolved_workspace_home_is_aborted() {
  local case_dir head rc=0
  case_dir=$(make_case parked-run-resolved-home)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  head=$(git -C "$case_dir/wt" rev-parse HEAD)
  mkdir -p "$case_dir/workspace-nm"
  cat > "$case_dir/resolver" <<SH
#!/usr/bin/env bash
[ "\$1" = '$case_dir/wt' ] && printf '%s\\n' '$case_dir/workspace-nm'
SH
  chmod +x "$case_dir/resolver"
  printf '%s\n' "$case_dir/resolver" > "$case_dir/config/nm-home-resolver"

  (
    unset NM_HOME
    FM_FAKE_NM_EXPECT_HOME="$case_dir/workspace-nm" \
    FM_FAKE_AXI_STATUS="$(parked_axi_status_toon fm/task-x1 "$head")" \
    FM_FAKE_NM_ABORT_LOG="$case_dir/nm-abort.log" \
      run_teardown "$case_dir"
  ) > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "parked-run-resolved-home: teardown should still succeed"
  assert_grep "abort --run 01RUN" "$case_dir/nm-abort.log" \
    "parked-run-resolved-home: the parked run in the resolved workspace home was not aborted"
  pass "a parked run in a resolved workspace no-mistakes home is aborted before the worker is removed"
}

# An abort can race a concurrent gate response: the run finishes with a
# passing-but-not-clean outcome (an explicitly approved Test/CI exception)
# instead of landing on `cancelled`. That is still a terminal, finished run,
# so teardown must conclude cleanly rather than refuse as still-parked.
test_parked_own_run_concludes_on_passed_with_override_after_abort() {
  local case_dir rc head
  case_dir=$(make_case parked-run-abort-passed-with-override)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  head=$(git -C "$case_dir/wt" rev-parse HEAD)

  local rc=0
  FM_FAKE_AXI_STATUS="$(parked_axi_status_toon fm/task-x1 "$head")" \
  FM_FAKE_NM_ABORT_LOG="$case_dir/nm-abort.log" \
  FM_FAKE_AXI_STATUS_AFTER_ABORT='run:
  id: "01RUN"
  outcome: passed-with-override
ci_override_reason: "live checks not all passed: Lint (fail)"' \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 0 "$rc" "parked-run-abort-passed-with-override: teardown should still succeed"
  assert_no_grep "REFUSED" "$case_dir/stderr" \
    "parked-run-abort-passed-with-override: a passing override outcome must not be reported as still parked"
  pass "a run that lands on passed-with-override after abort is still recognized as terminal"
}

# The same race, landing on the other automatic passing-but-not-clean outcome:
# publication or CI verification was skipped instead of an explicit override.
# That is still a terminal, finished run.
test_parked_own_run_concludes_on_passed_with_skips_after_abort() {
  local case_dir rc head
  case_dir=$(make_case parked-run-abort-passed-with-skips)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  head=$(git -C "$case_dir/wt" rev-parse HEAD)

  local rc=0
  FM_FAKE_AXI_STATUS="$(parked_axi_status_toon fm/task-x1 "$head")" \
  FM_FAKE_NM_ABORT_LOG="$case_dir/nm-abort.log" \
  FM_FAKE_AXI_STATUS_AFTER_ABORT='run:
  id: "01RUN"
  outcome: passed-with-skips
automatic_skips: "publication skipped: no-mistakes.yaml pr.enabled=false"' \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 0 "$rc" "parked-run-abort-passed-with-skips: teardown should still succeed"
  assert_no_grep "REFUSED" "$case_dir/stderr" \
    "parked-run-abort-passed-with-skips: a passing skips outcome must not be reported as still parked"
  pass "a run that lands on passed-with-skips after abort is still recognized as terminal"
}

# The pipeline advanced the parked run past the submitted head in its own
# repo, so the run head object does not exist in the task copy at all and the
# strict object-local identity rule cannot bind the run. The daemon's own
# runs ledger is what still proves the run is this task's continuation: its
# newest fm/task-x1 row is active at the unfetched head, anchored by the
# immediately older fm/task-x1 row ending exactly at this worktree's HEAD.
# Teardown must conclude the run instead of orphaning a parked gate wait that
# would otherwise hold a fleet slot forever (observed 2026-09-03). Foreign
# branches' rows interleaved in the ledger must not matter.
test_parked_run_advanced_past_unfetched_head_is_still_aborted() {
  local case_dir rc advanced_short anchor_short
  case_dir=$(make_case parked-run-pipeline-advanced-unfetched)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  anchor_short=$(git -C "$case_dir/wt" rev-parse --short=7 HEAD)
  advanced_short=$(make_unfetched_pipeline_heads "$case_dir")
  assert_head_absent_from_worktree "$case_dir/wt" "$advanced_short" "parked-run-pipeline-advanced-unfetched"

  rc=0
  FM_FAKE_AXI_STATUS="$(parked_axi_status_toon fm/task-x1 "$advanced_short")" \
  FM_FAKE_NM_RUNS_LIST="$(cat <<EOF
$(ledger_row running fm/other-task aaaaaaa 2026-09-03 22:10)
$(ledger_row running fm/task-x1 "$advanced_short" 2026-09-03 07:55)
$(ledger_row failed fm/task-x1 "$anchor_short" 2026-09-02 06:36)
$(ledger_row completed fm/third-task bbbbbbb 2026-09-01 11:00)
EOF
)" \
  FM_FAKE_NM_ABORT_LOG="$case_dir/nm-abort.log" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 0 "$rc" "parked-run-pipeline-advanced-unfetched: teardown should still succeed"
  assert_grep "abort --run 01RUN" "$case_dir/nm-abort.log" \
    "parked-run-pipeline-advanced-unfetched: teardown did not abort the parked run the ledger proves is this task's continuation"
  assert_grep "parked at a gate; aborting" "$case_dir/stderr" \
    "parked-run-pipeline-advanced-unfetched: teardown did not report aborting the parked run"
  pass "a parked run the pipeline advanced past the task copy is still concluded from the runs ledger, not orphaned"
}

test_parked_run_with_mismatched_ledger_head_is_never_aborted() {
  local case_dir rc advanced_short anchor_short
  case_dir=$(make_case parked-run-mismatched-ledger-head)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  anchor_short=$(git -C "$case_dir/wt" rev-parse --short=7 HEAD)
  advanced_short=$(make_unfetched_pipeline_heads "$case_dir")
  assert_head_absent_from_worktree "$case_dir/wt" "$advanced_short" "parked-run-mismatched-ledger-head"

  rc=0
  FM_FAKE_AXI_STATUS="$(parked_axi_status_toon fm/task-x1 "$advanced_short")" \
  FM_FAKE_NM_RUNS_LIST="$(cat <<EOF
$(ledger_row running fm/task-x1 deadbee 2026-09-03 07:55)
$(ledger_row failed fm/task-x1 "$anchor_short" 2026-09-02 06:36)
EOF
)" \
  FM_FAKE_NM_ABORT_LOG="$case_dir/nm-abort.log" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 0 "$rc" "parked-run-mismatched-ledger-head: teardown should still succeed"
  assert_absent "$case_dir/nm-abort.log" \
    "parked-run-mismatched-ledger-head: teardown aborted a ledger run with a different head"
  pass "a ledger row for a different head never authorizes a parked-run abort"
}

test_parked_run_with_malformed_ledger_row_is_never_aborted() {
  local case_dir rc advanced_short anchor_short
  case_dir=$(make_case parked-run-malformed-ledger-row)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  anchor_short=$(git -C "$case_dir/wt" rev-parse --short=7 HEAD)
  advanced_short=$(make_unfetched_pipeline_heads "$case_dir")
  assert_head_absent_from_worktree "$case_dir/wt" "$advanced_short" "parked-run-malformed-ledger-row"

  rc=0
  FM_FAKE_AXI_STATUS="$(parked_axi_status_toon fm/task-x1 "$advanced_short")" \
  FM_FAKE_NM_RUNS_LIST="$(cat <<EOF
running fm/task-x1 $advanced_short
$(ledger_row failed fm/task-x1 "$anchor_short" 2026-09-02 06:36)
EOF
)" \
  FM_FAKE_NM_ABORT_LOG="$case_dir/nm-abort.log" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 0 "$rc" "parked-run-malformed-ledger-row: teardown should still succeed"
  assert_absent "$case_dir/nm-abort.log" \
    "parked-run-malformed-ledger-row: teardown aborted from a malformed ledger row"
  pass "a malformed ledger row never authorizes a parked-run abort"
}

test_parked_run_with_impossible_ledger_date_is_never_aborted() {
  local case_dir rc advanced_short anchor_short
  case_dir=$(make_case parked-run-impossible-ledger-date)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  anchor_short=$(git -C "$case_dir/wt" rev-parse --short=7 HEAD)
  advanced_short=$(make_unfetched_pipeline_heads "$case_dir")
  assert_head_absent_from_worktree "$case_dir/wt" "$advanced_short" "parked-run-impossible-ledger-date"

  rc=0
  FM_FAKE_AXI_STATUS="$(parked_axi_status_toon fm/task-x1 "$advanced_short")" \
  FM_FAKE_NM_RUNS_LIST="$(cat <<EOF
$(ledger_row running fm/task-x1 "$advanced_short" 2026-02-31 07:55)
$(ledger_row failed fm/task-x1 "$anchor_short" 2026-02-28 06:36)
EOF
)" \
  FM_FAKE_NM_RUNS_LOG="$case_dir/nm-runs.log" \
  FM_FAKE_NM_ABORT_LOG="$case_dir/nm-abort.log" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 0 "$rc" "parked-run-impossible-ledger-date: teardown should still succeed"
  assert_present "$case_dir/nm-runs.log" \
    "parked-run-impossible-ledger-date: fixture broke - the ledger fallback never engaged"
  assert_absent "$case_dir/nm-abort.log" \
    "parked-run-impossible-ledger-date: teardown aborted from an impossible ledger date"
  pass "an impossible ledger date never authorizes a parked-run abort"
}

test_terminal_status_with_gate_never_queries_or_aborts_ledger_fallback() {
  local case_dir rc advanced_short anchor_short terminal_status
  case_dir=$(make_case parked-run-terminal-status-gate)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  anchor_short=$(git -C "$case_dir/wt" rev-parse --short=7 HEAD)
  advanced_short=$(make_unfetched_pipeline_heads "$case_dir")
  assert_head_absent_from_worktree "$case_dir/wt" "$advanced_short" "parked-run-terminal-status-gate"
  terminal_status=$(parked_axi_status_toon fm/task-x1 "$advanced_short")
  terminal_status=${terminal_status/status: awaiting_approval/status: completed}

  rc=0
  FM_FAKE_AXI_STATUS="$terminal_status" \
  FM_FAKE_NM_RUNS_LIST="$(cat <<EOF
$(ledger_row running fm/task-x1 "$advanced_short" 2026-09-03 07:55)
$(ledger_row failed fm/task-x1 "$anchor_short" 2026-09-02 06:36)
EOF
)" \
  FM_FAKE_NM_RUNS_LOG="$case_dir/nm-runs.log" \
  FM_FAKE_NM_ABORT_LOG="$case_dir/nm-abort.log" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 0 "$rc" "parked-run-terminal-status-gate: teardown should still succeed"
  assert_absent "$case_dir/nm-runs.log" \
    "parked-run-terminal-status-gate: terminal status queried the ledger fallback"
  assert_absent "$case_dir/nm-abort.log" \
    "parked-run-terminal-status-gate: terminal status with a stale gate aborted"
  pass "a terminal status with a stale gate never reaches ledger cleanup"
}

# Counterfactual twin of the unfetched defect above: the SAME parked-run shape
# with the pipeline's advanced fix head FETCHED into the task copy (objects
# only - no ref moves) resolves through the strict object-local rule alone,
# because a fix round's commits descend from this worktree's submitted HEAD.
# With an EMPTY ledger, teardown must still abort - and must never query the
# ledger at all - proving the fallback stays dormant whenever the run head's
# object is present locally (no ledger dependency on the strict-rule path).
test_parked_run_advanced_head_locally_fetched_is_still_aborted() {
  local case_dir rc advanced_short
  case_dir=$(make_case parked-run-advanced-fetched)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  advanced_short=$(make_unfetched_pipeline_heads "$case_dir")
  # The one changed condition vs the defect case: fetch the fix commits into
  # the project clone's object store (shared with the task worktree) without
  # moving any ref, so fm_nm_resolve_commit sees the head again.
  git -C "$case_dir/project" fetch -q "$case_dir/pipeline-clone" fm/task-x1
  [ -n "$(git -C "$case_dir/wt" rev-parse --verify --quiet "${advanced_short}^{commit}" 2>/dev/null)" ] \
    || fail "parked-run-advanced-fetched: fixture broke - the pipeline head never reached the task copy"

  rc=0
  FM_FAKE_AXI_STATUS="$(parked_axi_status_toon fm/task-x1 "$advanced_short")" \
  FM_FAKE_NM_RUNS_LIST="" \
  FM_FAKE_NM_RUNS_LOG="$case_dir/nm-runs.log" \
  FM_FAKE_NM_ABORT_LOG="$case_dir/nm-abort.log" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 0 "$rc" "parked-run-advanced-fetched: teardown should still succeed"
  assert_grep "abort --run 01RUN" "$case_dir/nm-abort.log" \
    "parked-run-advanced-fetched: teardown did not abort the parked run the strict object-local rule binds"
  assert_absent "$case_dir/nm-runs.log" \
    "parked-run-advanced-fetched: the ledger fallback fired even though the advanced head resolves locally"
  pass "an advanced head present locally aborts through the strict rule alone - the ledger fallback stays dormant"
}

# No anchor: the unresolvable active row is the branch's ONLY row, so nothing
# proves the run ever touched this worktree's head - a branch-name coincidence
# or an arbitrary daemon-side run must not be concluded.
test_parked_advanced_run_without_anchor_is_never_aborted() {
  local case_dir rc advanced_short
  case_dir=$(make_case parked-run-advanced-no-anchor)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  advanced_short=$(make_unfetched_pipeline_heads "$case_dir")
  assert_head_absent_from_worktree "$case_dir/wt" "$advanced_short" "parked-run-advanced-no-anchor"

  rc=0
  FM_FAKE_AXI_STATUS="$(parked_axi_status_toon fm/task-x1 "$advanced_short")" \
  FM_FAKE_NM_RUNS_LIST="$(cat <<EOF
$(ledger_row running fm/other-task aaaaaaa 2026-09-03 22:10)
$(ledger_row running fm/task-x1 "$advanced_short" 2026-09-03 07:55)
$(ledger_row completed fm/third-task bbbbbbb 2026-09-01 11:00)
EOF
)" \
  FM_FAKE_NM_ABORT_LOG="$case_dir/nm-abort.log" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 0 "$rc" "parked-run-advanced-no-anchor: teardown should still succeed"
  assert_absent "$case_dir/nm-abort.log" \
    "parked-run-advanced-no-anchor: teardown aborted an unanchored run it cannot prove is its own"
  pass "an unresolvable active row with no same-branch anchor is never concluded (conservative refusal)"
}

# The anchor row resolves but to an OLDER commit: the worktree advanced past
# it since the run was submitted, so exact-equality fails and the run is not
# provably this worktree's submission. Ancestor-only anchors must never bind.
test_parked_advanced_run_ancestor_anchor_is_never_aborted() {
  local case_dir rc advanced_short parent_short
  case_dir=$(make_case parked-run-advanced-ancestor-anchor)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  parent_short=$(git -C "$case_dir/wt" rev-parse --short=7 HEAD~1)
  advanced_short=$(make_unfetched_pipeline_heads "$case_dir")
  assert_head_absent_from_worktree "$case_dir/wt" "$advanced_short" "parked-run-advanced-ancestor-anchor"

  rc=0
  FM_FAKE_AXI_STATUS="$(parked_axi_status_toon fm/task-x1 "$advanced_short")" \
  FM_FAKE_NM_RUNS_LIST="$(cat <<EOF
$(ledger_row running fm/task-x1 "$advanced_short" 2026-09-03 07:55)
$(ledger_row failed fm/task-x1 "$parent_short" 2026-09-02 06:36)
EOF
)" \
  FM_FAKE_NM_ABORT_LOG="$case_dir/nm-abort.log" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 0 "$rc" "parked-run-advanced-ancestor-anchor: teardown should still succeed"
  assert_absent "$case_dir/nm-abort.log" \
    "parked-run-advanced-ancestor-anchor: teardown aborted on an ancestor-only anchor"
  pass "an ancestor-only anchor never binds an advanced parked run to this task"
}

# The branch's newest same-branch row is TERMINAL at an unfetched head: a
# finished run is history, never the branch's current run, and the anchored
# older row never answers for it. Teardown must not conclude a run from a
# stale terminal row.
test_parked_terminal_unfetched_row_is_never_aborted() {
  local case_dir rc advanced_short anchor_short
  case_dir=$(make_case parked-run-terminal-unfetched)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  anchor_short=$(git -C "$case_dir/wt" rev-parse --short=7 HEAD)
  advanced_short=$(make_unfetched_pipeline_heads "$case_dir")
  assert_head_absent_from_worktree "$case_dir/wt" "$advanced_short" "parked-run-terminal-unfetched"

  rc=0
  FM_FAKE_AXI_STATUS="$(parked_axi_status_toon fm/task-x1 "$advanced_short")" \
  FM_FAKE_NM_RUNS_LIST="$(cat <<EOF
$(ledger_row failed fm/task-x1 "$advanced_short" 2026-09-03 08:20)
$(ledger_row failed fm/task-x1 "$anchor_short" 2026-09-02 06:36)
EOF
)" \
  FM_FAKE_NM_ABORT_LOG="$case_dir/nm-abort.log" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 0 "$rc" "parked-run-terminal-unfetched: teardown should still succeed"
  assert_absent "$case_dir/nm-abort.log" \
    "parked-run-terminal-unfetched: teardown concluded a run from a terminal unfetched row"
  pass "a terminal unfetched-head row is stale history and never concludes a run"
}

# The crafted d15 boundary, tightened deliberately: the axi-reported head is
# unresolvable and the branch's newest ledger row is TERMINAL at exactly this
# worktree's head - a perfectly anchored, already-finished run. A finished run
# is history, so the ledger fallback authorizes cleanup only when its proved
# answer is the explicitly active word (`running`): a terminal newest row,
# even anchored at this head, never authorizes an abort. The runs log proves
# the fallback actually engaged, so the refusal is this tightened boundary
# and not an earlier guard.
test_parked_run_terminal_newest_row_at_own_head_is_never_aborted() {
  local case_dir rc advanced_short anchor_short
  case_dir=$(make_case parked-run-terminal-newest-at-head)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  anchor_short=$(git -C "$case_dir/wt" rev-parse --short=7 HEAD)
  advanced_short=$(make_unfetched_pipeline_heads "$case_dir")
  assert_head_absent_from_worktree "$case_dir/wt" "$advanced_short" "parked-run-terminal-newest-at-head"

  rc=0
  FM_FAKE_AXI_STATUS="$(parked_axi_status_toon fm/task-x1 "$advanced_short")" \
  FM_FAKE_NM_RUNS_LIST="$(cat <<EOF
$(ledger_row running fm/other-task aaaaaaa 2026-09-03 22:10)
$(ledger_row failed fm/task-x1 "$anchor_short" 2026-09-03 06:36)
EOF
)" \
  FM_FAKE_NM_RUNS_LOG="$case_dir/nm-runs.log" \
  FM_FAKE_NM_ABORT_LOG="$case_dir/nm-abort.log" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 0 "$rc" "parked-run-terminal-newest-at-head: teardown should still succeed"
  assert_present "$case_dir/nm-runs.log" \
    "parked-run-terminal-newest-at-head: fixture broke - the ledger fallback never engaged"
  assert_absent "$case_dir/nm-abort.log" \
    "parked-run-terminal-newest-at-head: teardown aborted a run whose newest anchored ledger row is terminal"
  pass "a terminal newest row anchored at this worktree's head never authorizes an abort"
}

# The branch's newest row resolves in this copy to a head that DIVERGED from
# this worktree's HEAD (the branch was rewritten or moved on by a newer run
# from another worktree of the same project): not equal, not a descendant,
# so the shared rule answers nothing and every older row - including this
# task's parked run - stays stale history. Neither this task's run nor the
# unrelated newer run may be concluded here.
test_parked_run_behind_diverged_newer_row_is_never_aborted() {
  local case_dir rc advanced_short diverged_short
  case_dir=$(make_case parked-run-behind-newer-row)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  advanced_short=$(make_unfetched_pipeline_heads "$case_dir")
  assert_head_absent_from_worktree "$case_dir/wt" "$advanced_short" "parked-run-behind-newer-row"
  # A newer fm/task-x1 head that THIS copy resolves but that diverged from
  # the worktree's HEAD: rewritten from origin/main and pushed over the
  # branch (the fixture origin allows the non-fast-forward rewrite), then
  # fetched into the project clone (shared object store).
  git -C "$case_dir/origin.git" config receive.denyNonFastForwards false
  git clone -q "$case_dir/origin.git" "$case_dir/newer-clone"
  git -C "$case_dir/newer-clone" checkout -q origin/main
  git -C "$case_dir/newer-clone" -c user.email=t@t -c user.name=t \
    commit -q --allow-empty -m "newer run's diverged work"
  git -C "$case_dir/newer-clone" push -q --force origin HEAD:fm/task-x1
  git -C "$case_dir/project" fetch -q origin
  diverged_short=$(git -C "$case_dir/wt" rev-parse --short=7 origin/fm/task-x1)
  git -C "$case_dir/wt" merge-base --is-ancestor HEAD "$diverged_short" \
    && fail "parked-run-behind-newer-row: fixture broke - the newer row is a descendant, not diverged"

  rc=0
  FM_FAKE_AXI_STATUS="$(parked_axi_status_toon fm/task-x1 "$advanced_short")" \
  FM_FAKE_NM_RUNS_LIST="$(cat <<EOF
$(ledger_row running fm/task-x1 "$diverged_short" 2026-09-03 09:00)
$(ledger_row failed fm/task-x1 "$advanced_short" 2026-09-03 07:55)
EOF
)" \
  FM_FAKE_NM_ABORT_LOG="$case_dir/nm-abort.log" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 0 "$rc" "parked-run-behind-newer-row: teardown should still succeed"
  assert_absent "$case_dir/nm-abort.log" \
    "parked-run-behind-newer-row: teardown concluded this task from another run's ledger row"
  pass "a resolvable diverged newer same-branch row makes every older row stale history; no run is concluded"
}

# Two consecutive unresolvable running rows for the branch: the ledger cannot
# prove which row is current or where the submission boundary is. Ambiguity
# must refuse, never guess.
test_parked_advanced_run_ambiguous_rows_are_never_aborted() {
  local case_dir rc advanced_short anchor_short
  case_dir=$(make_case parked-run-advanced-ambiguous)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  anchor_short=$(git -C "$case_dir/wt" rev-parse --short=7 HEAD)
  advanced_short=$(make_unfetched_pipeline_heads "$case_dir" 2)
  assert_head_absent_from_worktree "$case_dir/wt" "$advanced_short" "parked-run-advanced-ambiguous"

  rc=0
  FM_FAKE_AXI_STATUS="$(parked_axi_status_toon fm/task-x1 "$advanced_short")" \
  FM_FAKE_NM_RUNS_LIST="$(cat <<EOF
$(ledger_row running fm/task-x1 "$advanced_short" 2026-09-03 08:30)
$(ledger_row failed fm/other-task ccccccc 2026-09-03 08:10)
$(ledger_row running fm/task-x1 ddddddd 2026-09-03 07:55)
$(ledger_row failed fm/task-x1 "$anchor_short" 2026-09-02 06:36)
EOF
)" \
  FM_FAKE_NM_ABORT_LOG="$case_dir/nm-abort.log" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 0 "$rc" "parked-run-advanced-ambiguous: teardown should still succeed"
  assert_absent "$case_dir/nm-abort.log" \
    "parked-run-advanced-ambiguous: teardown guessed through ambiguous ledger rows"
  pass "consecutive unresolvable rows are ambiguous and never conclude a run"
}

# The ledger proves the continuation, but the run is NOT parked at a gate -
# it is autonomously running/fixing against the daemon's own clone. Teardown
# must leave that work alone even when the attribution proof would bind it.
test_ledger_proven_continuation_never_aborts_active_run() {
  local case_dir rc advanced_short anchor_short
  case_dir=$(make_case parked-run-ledger-active)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  anchor_short=$(git -C "$case_dir/wt" rev-parse --short=7 HEAD)
  advanced_short=$(make_unfetched_pipeline_heads "$case_dir")
  assert_head_absent_from_worktree "$case_dir/wt" "$advanced_short" "parked-run-ledger-active"

  rc=0
  FM_FAKE_AXI_STATUS="$(running_axi_status_toon fm/task-x1 "$advanced_short")" \
  FM_FAKE_NM_RUNS_LIST="$(cat <<EOF
$(ledger_row running fm/task-x1 "$advanced_short" 2026-09-03 07:55)
$(ledger_row failed fm/task-x1 "$anchor_short" 2026-09-02 06:36)
EOF
)" \
  FM_FAKE_NM_ABORT_LOG="$case_dir/nm-abort.log" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 0 "$rc" "parked-run-ledger-active: teardown should still succeed"
  assert_absent "$case_dir/nm-abort.log" \
    "parked-run-ledger-active: teardown aborted an actively running run the ledger happened to bind"
  pass "a ledger-proven continuation is still left alone while the run is autonomously active"
}

test_mismatched_run_after_abort_refuses_unconfirmed() {
  local case_dir rc head
  case_dir=$(make_case parked-run-replaced)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  head=$(git -C "$case_dir/wt" rev-parse HEAD)

  rc=0
  FM_FAKE_AXI_STATUS="$(parked_axi_status_toon fm/task-x1 "$head" 01RUN)" \
  FM_FAKE_AXI_STATUS_AFTER_ABORT="$(parked_axi_status_toon fm/task-x1 "$head" 02RUN)" \
  FM_FAKE_NM_ABORT_LOG="$case_dir/nm-abort.log" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 1 "$rc" "parked-run-replaced: a different run does not confirm the targeted abort"
  assert_grep "abort --run 01RUN" "$case_dir/nm-abort.log" \
    "parked-run-replaced: teardown did not abort only the verified run"
  assert_present "$case_dir/wt" "parked-run-replaced: teardown removed the worktree without confirmation"
  pass "a different run cannot confirm the targeted abort"
}

test_empty_status_after_abort_refuses_unconfirmed() {
  local case_dir rc head
  case_dir=$(make_case parked-run-empty-confirmation)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  head=$(git -C "$case_dir/wt" rev-parse HEAD)

  rc=0
  FM_FAKE_AXI_STATUS="$(parked_axi_status_toon fm/task-x1 "$head")" \
  FM_FAKE_NM_ABORT_LOG="$case_dir/nm-abort.log" \
  FM_FAKE_NM_EMPTY_AFTER_ABORT=1 \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 1 "$rc" "parked-run-empty-confirmation: empty status should refuse"
  assert_present "$case_dir/wt" "parked-run-empty-confirmation: teardown removed the worktree"
  pass "empty post-abort status is not accepted as confirmation"
}

test_not_found_status_after_abort_confirms_completion() {
  local case_dir rc head
  case_dir=$(make_case parked-run-not-found-confirmation)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  head=$(git -C "$case_dir/wt" rev-parse HEAD)

  rc=0
  FM_FAKE_AXI_STATUS="$(parked_axi_status_toon fm/task-x1 "$head")" \
  FM_FAKE_NM_ABORT_LOG="$case_dir/nm-abort.log" \
  FM_FAKE_NM_NOT_FOUND_AFTER_ABORT=1 \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 0 "$rc" "parked-run-not-found-confirmation: explicit not-found should confirm completion"
  pass "the CLI's exact run-not-found signal confirms completion"
}

test_parked_own_run_refuses_when_abort_is_unconfirmed() {
  local case_dir rc head pid
  case_dir=$(make_case parked-run-abort-unconfirmed)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  head=$(git -C "$case_dir/wt" rev-parse HEAD)
  ( cd "$case_dir/wt" && exec sleep 300 ) &
  pid=$!
  disown

  cat > "$case_dir/fakebin/treehouse" <<EOF
#!/usr/bin/env bash
printf 'return\n' >> "$case_dir/treehouse.log"
EOF
  chmod +x "$case_dir/fakebin/treehouse"

  rc=0
  FM_FAKE_AXI_STATUS="$(parked_axi_status_toon fm/task-x1 "$head")" \
  FM_FAKE_NM_ABORT_LOG="$case_dir/nm-abort.log" \
  FM_FAKE_NM_ABORT_NOOP=1 \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 1 "$rc" "parked-run-abort-unconfirmed: teardown should refuse"
  assert_grep "REFUSED: no-mistakes run for task-x1 is still parked after axi abort" "$case_dir/stderr" \
    "parked-run-abort-unconfirmed: teardown did not explain the parked-run refusal"
  assert_present "$case_dir/wt" \
    "parked-run-abort-unconfirmed: teardown removed the worktree after refusing"
  assert_present "$case_dir/state/task-x1.meta" \
    "parked-run-abort-unconfirmed: teardown removed task metadata after refusing"
  assert_absent "$case_dir/treehouse.log" \
    "parked-run-abort-unconfirmed: teardown returned the worktree after refusing"
  kill -0 "$pid" 2>/dev/null || fail "parked-run-abort-unconfirmed: process reap ran before refusal"
  kill -KILL "$pid" 2>/dev/null || true
  pass "teardown refuses before reap or removal when a task-owned run remains parked"
}

test_another_branchs_parked_run_is_never_touched() {
  local case_dir rc
  case_dir=$(make_case parked-run-not-ours)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"

  local rc=0
  # A parked run reported for a DIFFERENT branch - e.g. another crew's task
  # still validating on the shared gate - must never be aborted by this task's
  # teardown.
  FM_FAKE_AXI_STATUS="$(parked_axi_status_toon fm/some-other-task deadbeef)" \
  FM_FAKE_NM_ABORT_LOG="$case_dir/nm-abort.log" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 0 "$rc" "parked-run-not-ours: teardown should still succeed"
  assert_absent "$case_dir/nm-abort.log" \
    "parked-run-not-ours: teardown called axi abort for a run on another branch"
  assert_not_contains "$(cat "$case_dir/stderr")" "aborting" \
    "parked-run-not-ours: teardown reported aborting a run it does not own"
  pass "a parked run on another branch is never aborted by this task's teardown (ownership is precise)"
}

test_own_autonomous_run_is_left_alone() {
  local case_dir rc head
  case_dir=$(make_case autonomous-run-left-alone)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  head=$(git -C "$case_dir/wt" rev-parse HEAD)

  rc=0
  FM_FAKE_AXI_STATUS="$(running_axi_status_toon fm/task-x1 "$head")" \
  FM_FAKE_NM_ABORT_LOG="$case_dir/nm-abort.log" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 0 "$rc" "autonomous-run-left-alone: teardown should still succeed"
  assert_absent "$case_dir/nm-abort.log" \
    "autonomous-run-left-alone: teardown aborted a task-owned autonomous run"
  assert_not_contains "$(cat "$case_dir/stderr")" "aborting" \
    "autonomous-run-left-alone: teardown reported aborting an autonomous run"
  pass "a task-owned autonomous running step is left alone rather than aborted"
}

test_leaked_worktree_process_is_reaped() {
  local case_dir rc pid
  case_dir=$(make_case leaked-process-reap)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"

  # A backgrounded, disowned process rooted (by cwd) under the task's own
  # worktree - the same shape the observed incident's leaked `go test`
  # binaries took (reparented to init, no live task meta to attribute them
  # to once an unpatched teardown had already run).
  ( cd "$case_dir/wt" && exec sleep 300 ) &
  pid=$!
  disown
  sleep 0.3
  kill -0 "$pid" 2>/dev/null || fail "leaked-process-reap: setup sleeper did not start"

  rc=0
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 0 "$rc" "leaked-process-reap: teardown should still succeed"
  if kill -0 "$pid" 2>/dev/null; then
    kill -KILL "$pid" 2>/dev/null || true
    fail "leaked-process-reap: leaked worktree process survived teardown"
  fi
  assert_grep "reaping leaked worktree process" "$case_dir/stderr" \
    "leaked-process-reap: teardown did not report reaping the leaked process"
  pass "a leaked descendant process rooted under the task's worktree is reaped by teardown, not left surviving"
}

test_leaked_tasktmp_process_is_reaped() {
  local case_dir rc pid
  case_dir=$(make_case leaked-tasktmp-reap)
  write_meta "$case_dir" no-mistakes ship
  printf '%s\n' "tasktmp=$case_dir/tasktmp" >> "$case_dir/state/task-x1.meta"
  mkdir -p "$case_dir/tasktmp"
  land_shippable_commit "$case_dir"

  ( cd "$case_dir/tasktmp" && exec sleep 300 ) &
  pid=$!
  disown
  sleep 0.3
  kill -0 "$pid" 2>/dev/null || fail "leaked-tasktmp-reap: setup sleeper did not start"

  rc=0
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 0 "$rc" "leaked-tasktmp-reap: teardown should still succeed"
  if kill -0 "$pid" 2>/dev/null; then
    kill -KILL "$pid" 2>/dev/null || true
    fail "leaked-tasktmp-reap: leaked tasktmp process survived teardown"
  fi
  assert_grep "reaping leaked worktree process" "$case_dir/stderr" \
    "leaked-tasktmp-reap: teardown did not report reaping the leaked tasktmp process"
  pass "a leaked descendant process rooted under the task's per-task tasktmp is reaped by teardown too"
}

test_lsof_absent_reaps_tmux_process_group() {
  local case_dir rc pid path_without_lsof
  case_dir=$(make_case lsof-absent-process-group-reap)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  path_without_lsof=$(make_path_without_lsof "$case_dir")
  PATH="$path_without_lsof" command -v lsof >/dev/null 2>&1 \
    && fail "lsof-absent-process-group-reap: fixture path unexpectedly exposes lsof"

  perl -e 'setpgrp(0, 0); chdir shift or die; exec "sleep", "300"' "$case_dir/wt" &
  pid=$!
  disown
  sleep 0.3
  kill -0 "$pid" 2>/dev/null || fail "lsof-absent-process-group-reap: setup sleeper did not start"
  cat > "$case_dir/fakebin/tmux" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = display-message ] && [ "\${*: -1}" = '#{pane_pid}' ]; then
  printf '%s\n' '$pid'
fi
exit 0
EOF
  chmod +x "$case_dir/fakebin/tmux"

  rc=0
  FM_PROC_ROOT_OVERRIDE="$case_dir/no-proc" \
  FM_TEARDOWN_TEST_PATH="$path_without_lsof" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 0 "$rc" "lsof-absent-process-group-reap: teardown should succeed"
  if kill -0 "$pid" 2>/dev/null; then
    kill -KILL "$pid" 2>/dev/null || true
    fail "lsof-absent-process-group-reap: tmux process group survived teardown"
  fi
  assert_grep "reaping leaked worktree process group" "$case_dir/stderr" \
    "lsof-absent-process-group-reap: teardown did not use the process-group fallback"
  pass "missing lsof falls back to reaping the tmux pane process group"
}

test_lsof_error_refuses_before_removal() {
  local case_dir rc
  case_dir=$(make_case lsof-error-refusal)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  cat > "$case_dir/fakebin/lsof" <<'SH'
#!/usr/bin/env bash
exit 1
SH
  cat > "$case_dir/fakebin/treehouse" <<EOF
#!/usr/bin/env bash
printf 'return\n' >> "$case_dir/treehouse.log"
EOF
  chmod +x "$case_dir/fakebin/lsof" "$case_dir/fakebin/treehouse"

  rc=0
  FM_PROC_ROOT_OVERRIDE="$case_dir/no-proc" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 1 "$rc" "lsof-error-refusal: teardown should refuse"
  assert_grep "REFUSED: cannot determine leaked processes under $case_dir/wt for task-x1 (lsof failed)" "$case_dir/stderr" \
    "lsof-error-refusal: teardown did not explain the lsof refusal"
  assert_present "$case_dir/wt" "lsof-error-refusal: teardown removed the worktree"
  assert_present "$case_dir/state/task-x1.meta" "lsof-error-refusal: teardown removed task metadata"
  assert_absent "$case_dir/treehouse.log" "lsof-error-refusal: teardown returned the worktree"
  pass "an erroring lsof scan refuses teardown and preserves the task"
}

test_cwd_reap_matches_dir_subdir_skips_sibling_and_ignores_hanging_lsof_on_linux() {
  local case_dir rc p_root p_sub p_sib start elapsed lsof_marker
  local root_alive=0 sub_alive=0 sib_alive=0
  case_dir=$(make_case cwd-reap-linux-proc)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  mkdir -p "$case_dir/wt/sub" "$case_dir/wt-sibling"
  lsof_marker="$case_dir/lsof-called"

  if [ "$(uname -s)" = Linux ]; then
    cat > "$case_dir/fakebin/lsof" <<EOF
#!/usr/bin/env bash
printf 'called\n' > '$lsof_marker'
exec sleep 30
EOF
    chmod +x "$case_dir/fakebin/lsof"
  fi

  ( cd "$case_dir/wt" && exec sleep 300 ) &
  p_root=$!
  disown
  ( cd "$case_dir/wt/sub" && exec sleep 300 ) &
  p_sub=$!
  disown
  ( cd "$case_dir/wt-sibling" && exec sleep 300 ) &
  p_sib=$!
  disown
  sleep 0.2
  kill -0 "$p_root" 2>/dev/null || fail "cwd-reap-linux-proc: root sleeper did not start"
  kill -0 "$p_sub" 2>/dev/null || fail "cwd-reap-linux-proc: subdir sleeper did not start"
  kill -0 "$p_sib" 2>/dev/null || fail "cwd-reap-linux-proc: sibling sleeper did not start"

  start=$(date +%s)
  rc=0
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  elapsed=$(( $(date +%s) - start ))

  if kill -0 "$p_root" 2>/dev/null; then
    root_alive=1
    kill -KILL "$p_root" 2>/dev/null || true
  fi
  if kill -0 "$p_sub" 2>/dev/null; then
    sub_alive=1
    kill -KILL "$p_sub" 2>/dev/null || true
  fi
  if kill -0 "$p_sib" 2>/dev/null; then
    sib_alive=1
    kill -KILL "$p_sib" 2>/dev/null || true
  fi

  expect_code 0 "$rc" "cwd-reap-linux-proc: teardown should succeed"
  [ "$root_alive" -eq 0 ] || fail "cwd-reap-linux-proc: process in worktree root survived teardown"
  [ "$sub_alive" -eq 0 ] || fail "cwd-reap-linux-proc: process in worktree subdirectory survived teardown"
  [ "$sib_alive" -eq 1 ] || fail "cwd-reap-linux-proc: process in same-prefix sibling directory was reaped"
  if [ "$(uname -s)" = Linux ]; then
    assert_absent "$lsof_marker" "cwd-reap-linux-proc: Linux path must not invoke lsof"
    [ "$elapsed" -lt 20 ] || fail "cwd-reap-linux-proc: hanging lsof delayed Linux teardown (${elapsed}s)"
  fi
  pass "cwd reap matches dir and subdir, leaves same-prefix sibling alone, and ignores hanging lsof on Linux"
}

test_proc_cwd_scan_handles_deleted_suffix_and_exited_processes() {
  local case_dir fake_proc wt_real lsof_marker rc p_gone gone_alive=0

  # Part A: exited process (no cwd), same-prefix sibling (live and deleted),
  # and a dangling non-matching target must all be skipped without calling lsof.
  case_dir=$(make_case proc-cwd-skip-cases)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  wt_real=$(cd "$case_dir/wt" && pwd -P)
  fake_proc="$case_dir/fake-proc"
  lsof_marker="$case_dir/lsof-called"
  mkdir -p "$fake_proc/999991" "$fake_proc/999992" "$fake_proc/999993" "$fake_proc/999994"
  ln -s "$wt_real-sibling" "$fake_proc/999992/cwd"
  ln -s "$wt_real-sibling (deleted)" "$fake_proc/999993/cwd"
  ln -s "$case_dir/nonexistent-share/mount" "$fake_proc/999994/cwd"
  cat > "$case_dir/fakebin/lsof" <<EOF
#!/usr/bin/env bash
printf 'called\n' > '$lsof_marker'
exec sleep 30
EOF
  chmod +x "$case_dir/fakebin/lsof"

  rc=0
  FM_PROC_ROOT_OVERRIDE="$fake_proc" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "proc-cwd-skip-cases: teardown should succeed"
  assert_absent "$lsof_marker" "proc-cwd-skip-cases: /proc scan must not call lsof"

  # Part B: a symlink target with the kernel's " (deleted)" suffix matches the
  # worktree directory itself without statting the target.
  case_dir=$(make_case proc-cwd-deleted-match)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  wt_real=$(cd "$case_dir/wt" && pwd -P)
  fake_proc="$case_dir/fake-proc"
  lsof_marker="$case_dir/lsof-called"
  mkdir -p "$fake_proc/999997"
  ln -s "$wt_real (deleted)" "$fake_proc/999997/cwd"
  cat > "$case_dir/fakebin/lsof" <<EOF
#!/usr/bin/env bash
printf 'called\n' > '$lsof_marker'
exec sleep 30
EOF
  cat > "$case_dir/fakebin/ps" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = -p ] && [ "${2:-}" = 999997 ]; then
  exit 1
fi
exec "$REAL_PS_FOR_TEST" "$@"
SH
  chmod +x "$case_dir/fakebin/lsof" "$case_dir/fakebin/ps"

  rc=0
  FM_PROC_ROOT_OVERRIDE="$fake_proc" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "proc-cwd-deleted-match: teardown should detect deleted-suffix pid"
  assert_grep "cannot verify leaked process 999997 identity" "$case_dir/stderr" \
    "proc-cwd-deleted-match: deleted-suffix cwd did not match pid 999997"
  assert_absent "$lsof_marker" "proc-cwd-deleted-match: /proc scan must not call lsof"

  # Part C: real deleted subdirectory under live Linux /proc is reaped cleanly.
  if [ "$(uname -s)" = Linux ]; then
    case_dir=$(make_case proc-cwd-deleted-live)
    write_meta "$case_dir" no-mistakes ship
    land_shippable_commit "$case_dir"
    mkdir -p "$case_dir/wt/gone"
    lsof_marker="$case_dir/lsof-called"
    cat > "$case_dir/fakebin/lsof" <<EOF
#!/usr/bin/env bash
printf 'called\n' > '$lsof_marker'
exec sleep 30
EOF
    chmod +x "$case_dir/fakebin/lsof"
    ( cd "$case_dir/wt/gone" && exec sleep 300 ) &
    p_gone=$!
    disown
    sleep 0.2
    kill -0 "$p_gone" 2>/dev/null || fail "proc-cwd-deleted-live: sleeper did not start"
    rmdir "$case_dir/wt/gone"

    rc=0
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    if kill -0 "$p_gone" 2>/dev/null; then
      gone_alive=1
      kill -KILL "$p_gone" 2>/dev/null || true
    fi
    expect_code 0 "$rc" "proc-cwd-deleted-live: teardown should succeed"
    [ "$gone_alive" -eq 0 ] || fail "proc-cwd-deleted-live: process in deleted subdir survived teardown"
    assert_absent "$lsof_marker" "proc-cwd-deleted-live: Linux path must not invoke lsof"
  fi
  pass "proc cwd scan skips exited and sibling entries and matches kernel (deleted) paths"
}

test_proc_cwd_scan_skips_permission_denied_and_reports_scan_errors() {
  local case_dir fake_proc wt_real rc p_real real_alive=0

  # Non-symlink cwd entry produces EINVAL on readlink (fails closed even as root)
  # and names the offending pid and error in the REFUSED line.
  case_dir=$(make_case proc-cwd-einval)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  fake_proc="$case_dir/fake-proc"
  mkdir -p "$fake_proc/4242"
  : > "$fake_proc/4242/cwd"
  cat > "$case_dir/fakebin/treehouse" <<EOF
#!/usr/bin/env bash
printf 'return\n' >> "$case_dir/treehouse.log"
EOF
  chmod +x "$case_dir/fakebin/treehouse"

  rc=0
  FM_PROC_ROOT_OVERRIDE="$fake_proc" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "proc-cwd-einval: teardown should refuse on non-symlink cwd entry"
  assert_grep "REFUSED: cannot determine leaked processes under $case_dir/wt for task-x1 (/proc cwd scan failed: pid 4242: readlink $fake_proc/4242/cwd: Invalid argument)" "$case_dir/stderr" \
    "proc-cwd-einval: teardown did not report the pid and error in the refusal"
  assert_present "$case_dir/wt" "proc-cwd-einval: teardown removed worktree"
  assert_present "$case_dir/state/task-x1.meta" "proc-cwd-einval: teardown removed task metadata"
  assert_absent "$case_dir/treehouse.log" "proc-cwd-einval: teardown returned worktree"

  # An unreadable same-user /proc/<pid> (EACCES) is skipped like lsof does,
  # while a real matching process in the same scan is still found and reaped.
  if [ "$(id -u)" -ne 0 ]; then
    case_dir=$(make_case proc-cwd-eacces-skip)
    write_meta "$case_dir" no-mistakes ship
    land_shippable_commit "$case_dir"
    wt_real=$(cd "$case_dir/wt" && pwd -P)
    fake_proc="$case_dir/fake-proc"
    mkdir -p "$fake_proc/4244"
    ln -s /tmp "$fake_proc/4244/cwd"
    chmod 000 "$fake_proc/4244"
    ( cd "$case_dir/wt" && exec perl -e '
        my $fp = shift;
        $SIG{TERM} = sub { unlink "$fp/$$/cwd"; exit 0; };
        sleep 300;
      ' "$fake_proc" ) &
    p_real=$!
    disown
    sleep 0.2
    kill -0 "$p_real" 2>/dev/null || fail "proc-cwd-eacces-skip: real sleeper did not start"
    mkdir -p "$fake_proc/$p_real"
    ln -s "$wt_real" "$fake_proc/$p_real/cwd"

    rc=0
    FM_PROC_ROOT_OVERRIDE="$fake_proc" \
      run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    chmod 700 "$fake_proc/4244"
    if kill -0 "$p_real" 2>/dev/null; then
      real_alive=1
      kill -KILL "$p_real" 2>/dev/null || true
    fi
    expect_code 0 "$rc" "proc-cwd-eacces-skip: teardown should skip EACCES entry and succeed"
    [ "$real_alive" -eq 0 ] || fail "proc-cwd-eacces-skip: real matching process survived teardown"
    assert_grep "reaping leaked worktree process(es) for task-x1: $p_real" "$case_dir/stderr" \
      "proc-cwd-eacces-skip: teardown did not reap the real matching process"
  fi
  pass "proc cwd scan skips permission-denied entries, still reaps real matches, and reports pid and error on genuine scan failures"
}

test_reused_pid_identity_is_not_force_killed() {
  local case_dir rc pid
  case_dir=$(make_case reused-pid-identity)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"

  perl -e '$SIG{TERM} = "IGNORE"; sleep 300' &
  pid=$!
  disown
  sleep 0.2
  cat > "$case_dir/fakebin/lsof" <<EOF
#!/usr/bin/env bash
count=0
[ ! -f '$case_dir/lsof-count' ] || count=\$(cat '$case_dir/lsof-count')
count=\$((count + 1))
printf '%s\n' "\$count" > '$case_dir/lsof-count'
if [ "\$count" -le 3 ]; then printf 'p%s\nfcwd\nn%s\n' '$pid' '$case_dir/wt'; fi
EOF
  cat > "$case_dir/fakebin/ps" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = -p ] && [ "${2:-}" = "${FM_FAKE_REUSED_PID:-}" ] \
   && [ "${3:-}" = -o ] && [ "${4:-}" = lstart= ]; then
  count=0
  [ ! -f "$FM_FAKE_PS_COUNT" ] || count=$(cat "$FM_FAKE_PS_COUNT")
  count=$((count + 1))
  printf '%s\n' "$count" > "$FM_FAKE_PS_COUNT"
  if [ "$count" -le 2 ]; then printf 'Tue Aug  4 10:00:00 2026\n'
  else printf 'Tue Aug  4 10:00:01 2026\n'; fi
  exit 0
fi
exec "$REAL_PS_FOR_TEST" "$@"
SH
  chmod +x "$case_dir/fakebin/lsof" "$case_dir/fakebin/ps"

  rc=0
  FM_PROC_ROOT_OVERRIDE="$case_dir/no-proc" \
  FM_FAKE_REUSED_PID="$pid" FM_FAKE_PS_COUNT="$case_dir/ps-count" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 0 "$rc" "reused-pid-identity: teardown should skip the replacement process"
  if ! kill -0 "$pid" 2>/dev/null; then
    fail "reused-pid-identity: teardown force-killed a process whose start time changed"
  fi
  kill -KILL "$pid" 2>/dev/null || true
  pass "a reused pid with a different start time is never force-killed"
}

test_exec_changed_process_is_still_reaped() {
  local case_dir rc pid marker done_flag survived=0
  case_dir=$(make_case exec-changed-process)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  marker="$case_dir/exec-now"
  done_flag="$case_dir/exec-done"

  ( cd "$case_dir/wt" && exec perl -e '
      my ($marker, $done) = @ARGV;
      until (-e $marker) { select undef, undef, undef, 0.01; }
      open my $fh, ">", $done or die "open";
      close $fh;
      exec "perl", "-e", '\''$SIG{TERM} = "IGNORE"; sleep 300'\'';
    ' "$marker" "$done_flag" ) &
  pid=$!
  disown
  sleep 0.2
  cat > "$case_dir/fakebin/ps" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = -p ] && [ "${2:-}" = "${FM_FAKE_EXEC_PID:-}" ] \
   && [ "${3:-}" = -o ] && [ "${4:-}" = lstart= ]; then
  out=$("$REAL_PS_FOR_TEST" "$@") || exit $?
  [ -e "$FM_FAKE_EXEC_MARKER" ] || : > "$FM_FAKE_EXEC_MARKER"
  printf '%s\n' "$out"
  exit 0
fi
exec "$REAL_PS_FOR_TEST" "$@"
SH
  cat > "$case_dir/fakebin/lsof" <<'SH'
#!/usr/bin/env bash
count=0
[ ! -f "$FM_FAKE_LSOF_COUNT" ] || count=$(cat "$FM_FAKE_LSOF_COUNT")
count=$((count + 1))
printf '%s\n' "$count" > "$FM_FAKE_LSOF_COUNT"
if [ "$count" -eq 2 ]; then
  i=0
  while [ "$i" -lt 100 ]; do
    [ ! -e "$FM_FAKE_EXEC_DONE" ] || break
    sleep 0.01
    i=$((i + 1))
  done
fi
exec "$REAL_LSOF_FOR_TEST" "$@"
SH
  chmod +x "$case_dir/fakebin/ps" "$case_dir/fakebin/lsof"

  rc=0
  FM_PROC_ROOT_OVERRIDE="$case_dir/no-proc" \
  FM_FAKE_EXEC_PID="$pid" FM_FAKE_EXEC_MARKER="$marker" \
  FM_FAKE_EXEC_DONE="$done_flag" FM_FAKE_LSOF_COUNT="$case_dir/lsof-count" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  if kill -0 "$pid" 2>/dev/null; then
    survived=1
    kill -KILL "$pid" 2>/dev/null || true
  fi
  expect_code 0 "$rc" "exec-changed-process: teardown should succeed"
  [ "$survived" -eq 0 ] || fail "exec-changed-process: exec-changed leaked process survived teardown"
  pass "an exec change preserves birth identity and the process is reaped"
}

test_process_spawned_during_grace_is_reaped_on_later_pass() {
  local case_dir rc pid child_file child_pid="" parent_survived=0 child_survived=0
  case_dir=$(make_case grace-spawn-convergence)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  child_file="$case_dir/child.pid"

  ( cd "$case_dir/wt" && exec perl -e '
      my $file = shift;
      $SIG{TERM} = sub {
        my $child = fork();
        die "fork" unless defined $child;
        if (!$child) { exec "sleep", "300"; }
        open my $fh, ">", $file or die "open";
        print {$fh} "$child\n";
        close $fh;
        exit 0;
      };
      sleep 300;
    ' "$child_file" ) &
  pid=$!
  disown
  sleep 0.2

  rc=0
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  if [ -f "$child_file" ]; then child_pid=$(cat "$child_file"); fi
  if [ -n "$child_pid" ] && kill -0 "$child_pid" 2>/dev/null; then
    child_survived=1
    kill -KILL "$child_pid" 2>/dev/null || true
  fi
  if kill -0 "$pid" 2>/dev/null; then
    parent_survived=1
    kill -KILL "$pid" 2>/dev/null || true
  fi
  expect_code 0 "$rc" "grace-spawn-convergence: teardown should converge"
  assert_present "$child_file" "grace-spawn-convergence: TERM handler did not spawn a child"
  [ "$child_survived" -eq 0 ] || fail "grace-spawn-convergence: spawned child survived"
  [ "$parent_survived" -eq 0 ] || fail "grace-spawn-convergence: original process survived"
  pass "a process spawned during grace is reaped on a later pass"
}

test_persistent_scan_refuses_after_bounded_retries() {
  local case_dir rc wt_path fake_pid=99999999
  case_dir=$(make_case persistent-reap-refusal)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  wt_path=$(cd "$case_dir/wt" && pwd -P)
  cat > "$case_dir/fakebin/lsof" <<EOF
#!/usr/bin/env bash
printf 'p%s\nfcwd\nn%s\n' '$fake_pid' '$wt_path'
EOF
  cat > "$case_dir/fakebin/ps" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = -p ] && [ "${2:-}" = "${FM_FAKE_PERSISTENT_PID:-}" ] \
   && [ "${3:-}" = -o ] && [ "${4:-}" = lstart= ]; then
  printf 'Tue Aug  4 10:00:00 2026\n'
  exit 0
fi
exec "$REAL_PS_FOR_TEST" "$@"
SH
  chmod +x "$case_dir/fakebin/lsof" "$case_dir/fakebin/ps"

  rc=0
  FM_PROC_ROOT_OVERRIDE="$case_dir/no-proc" FM_FAKE_PERSISTENT_PID="$fake_pid" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 1 "$rc" "persistent-reap-refusal: teardown should refuse"
  assert_grep "remain after 3 reap attempts" "$case_dir/stderr" \
    "persistent-reap-refusal: teardown did not report bounded non-convergence"
  assert_present "$case_dir/wt" "persistent-reap-refusal: teardown removed the worktree"
  assert_present "$case_dir/state/task-x1.meta" "persistent-reap-refusal: teardown removed task metadata"
  pass "persistent leaked processes refuse teardown after bounded retries"
}

test_process_exit_during_identity_lookup_does_not_refuse() {
  local case_dir rc wt_path fake_pid=99999998
  case_dir=$(make_case identity-exit-convergence)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  wt_path=$(cd "$case_dir/wt" && pwd -P)
  cat > "$case_dir/fakebin/lsof" <<EOF
#!/usr/bin/env bash
count=0
[ ! -f "$case_dir/lsof-count" ] || count=\$(cat "$case_dir/lsof-count")
count=\$((count + 1))
printf '%s\n' "\$count" > "$case_dir/lsof-count"
if [ "\$count" -eq 1 ]; then
  printf 'p%s\nfcwd\nn%s\n' '$fake_pid' '$wt_path'
fi
EOF
  cat > "$case_dir/fakebin/ps" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = -p ] && [ "${2:-}" = "${FM_FAKE_EXITED_PID:-}" ]; then
  exit 1
fi
exec "$REAL_PS_FOR_TEST" "$@"
SH
  cat > "$case_dir/fakebin/treehouse" <<EOF
#!/usr/bin/env bash
printf 'returned\n' > "$case_dir/treehouse.log"
EOF
  chmod +x "$case_dir/fakebin/lsof" "$case_dir/fakebin/ps" "$case_dir/fakebin/treehouse"

  rc=0
  FM_PROC_ROOT_OVERRIDE="$case_dir/no-proc" FM_FAKE_EXITED_PID="$fake_pid" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 0 "$rc" "identity-exit-convergence: teardown should succeed"
  assert_present "$case_dir/treehouse.log" \
    "identity-exit-convergence: teardown did not reach worktree return"
  ! grep -q REFUSED "$case_dir/stderr" || \
    fail "identity-exit-convergence: a disappeared process caused teardown refusal"
  pass "a process exiting during identity lookup does not block teardown"
}

test_run_abort_precedes_process_reap_precedes_worktree_removal() {
  local case_dir rc head pid abort_log
  case_dir=$(make_case abort-then-reap-then-remove-order)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  head=$(git -C "$case_dir/wt" rev-parse HEAD)
  abort_log="$case_dir/nm-abort.log"

  ( cd "$case_dir/wt" && exec sleep 300 ) &
  pid=$!
  disown
  sleep 0.3
  kill -0 "$pid" 2>/dev/null || fail "abort-then-reap-then-remove-order: setup sleeper did not start"

  # A treehouse fake that snapshots, at the exact moment the destructive
  # worktree return runs, whether the run was already aborted and whether the
  # leaked process was already reaped - direct causal proof of ordering from
  # real observed state, not a source-text or line-number correlation.
  cat > "$case_dir/fakebin/treehouse" <<EOF
#!/usr/bin/env bash
if [ -s "$abort_log" ]; then echo "abort-already-happened" >> "$case_dir/order.log"; fi
if ! kill -0 $pid 2>/dev/null; then echo "reap-already-happened" >> "$case_dir/order.log"; fi
exit 0
EOF
  chmod +x "$case_dir/fakebin/treehouse"

  rc=0
  FM_FAKE_AXI_STATUS="$(parked_axi_status_toon fm/task-x1 "$head")" \
  FM_FAKE_NM_ABORT_LOG="$abort_log" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "abort-then-reap-then-remove-order: teardown should still succeed"
  kill -0 "$pid" 2>/dev/null && { kill -KILL "$pid" 2>/dev/null || true; }

  assert_present "$case_dir/order.log" \
    "abort-then-reap-then-remove-order: the destructive worktree return was never invoked"
  assert_grep "abort-already-happened" "$case_dir/order.log" \
    "abort-then-reap-then-remove-order: the run was not yet aborted when the worktree return ran"
  assert_grep "reap-already-happened" "$case_dir/order.log" \
    "abort-then-reap-then-remove-order: the leaked process was not yet reaped when the worktree return ran"
  pass "the run abort and the leaked-process reap both complete before the destructive worktree return"
}
test_ship_nested_clone_is_refused_and_bytes_stay
test_dirty_return_warns_which_slot_was_lost
test_dirty_return_warns_even_when_a_later_step_refuses
test_forced_secondmate_child_scout_nested_clone_returns_clean
test_returned_pool_slot_is_destroyed_when_opted_in
test_unmerged_pool_slot_is_kept_after_destroy_skip
test_pool_slot_is_kept_by_default_without_opt_in
test_forced_secondmate_dirty_child_return_warns_and_completes
test_secondmate_teardown_removes_its_pool_root_and_leaves_a_sibling
test_return_that_removes_copy_warns_cannot_verify
test_scout_ignored_files_survive_scratch_clean
test_tracked_hook_file_changes_do_not_block_teardown
test_ignored_credentials_are_scrubbed_before_worktree_return
test_gh_error_and_content_absent_refuses
test_legacy_record_without_the_flag_refuses
test_windowless_legacy_record_with_gone_worktree_tears_down
test_windowless_legacy_record_tears_down_with_the_legacy_flag
test_windowless_legacy_record_still_refuses_unlanded_work
test_windowless_record_outside_the_leftover_class_still_refuses
test_windowless_leftover_retries_its_retained_legacy_stamp_without_the_flag
test_legacy_record_teardown_completes_when_landed_and_endpoint_dead
test_legacy_record_teardown_refuses_unlanded_work
test_legacy_record_teardown_refuses_an_ambiguous_endpoint
test_legacy_record_rolls_the_stamp_back_when_the_marker_write_fails
test_retained_legacy_stamp_still_faces_the_endpoint_gate
test_legacy_record_never_accepts_a_corrupt_spawn_gen
test_stale_index_lock_cleared_and_teardown_succeeds
test_live_index_lock_is_never_removed_and_teardown_refuses
test_lsof_error_never_clears_index_lock
test_stale_index_lock_cleanup_rechecks_dirty_worktree
test_non_linked_index_lock_path_is_checked_from_worktree
test_index_lock_mtime_read_failure_refuses
test_transient_index_lock_clears_after_first_attempt_and_retry_succeeds
test_persistent_index_lock_exhausts_retries_and_refuses_loudly
test_empty_retry_wait_uses_default_without_aborting
test_fractional_legacy_retry_wait_refuses_without_arithmetic_error
test_teardown_records_the_task_pipeline_spend
test_teardown_skips_pipeline_spend_when_disabled
test_teardown_records_unavailable_spend_for_a_gone_worktree
test_parked_own_run_is_aborted_before_teardown
test_parked_run_in_a_resolved_workspace_home_is_aborted
test_parked_own_run_concludes_on_passed_with_override_after_abort
test_parked_own_run_concludes_on_passed_with_skips_after_abort
test_parked_run_advanced_past_unfetched_head_is_still_aborted
test_parked_run_with_mismatched_ledger_head_is_never_aborted
test_parked_run_with_malformed_ledger_row_is_never_aborted
test_parked_run_with_impossible_ledger_date_is_never_aborted
test_terminal_status_with_gate_never_queries_or_aborts_ledger_fallback
test_parked_run_advanced_head_locally_fetched_is_still_aborted
test_parked_advanced_run_without_anchor_is_never_aborted
test_parked_advanced_run_ancestor_anchor_is_never_aborted
test_parked_terminal_unfetched_row_is_never_aborted
test_parked_run_terminal_newest_row_at_own_head_is_never_aborted
test_parked_run_behind_diverged_newer_row_is_never_aborted
test_parked_advanced_run_ambiguous_rows_are_never_aborted
test_ledger_proven_continuation_never_aborts_active_run
test_parked_own_run_refuses_when_abort_is_unconfirmed
test_mismatched_run_after_abort_refuses_unconfirmed
test_empty_status_after_abort_refuses_unconfirmed
test_not_found_status_after_abort_confirms_completion
test_another_branchs_parked_run_is_never_touched
test_own_autonomous_run_is_left_alone
test_leaked_worktree_process_is_reaped
test_leaked_tasktmp_process_is_reaped
test_lsof_absent_reaps_tmux_process_group
test_lsof_error_refuses_before_removal
test_cwd_reap_matches_dir_subdir_skips_sibling_and_ignores_hanging_lsof_on_linux
test_proc_cwd_scan_handles_deleted_suffix_and_exited_processes
test_proc_cwd_scan_skips_permission_denied_and_reports_scan_errors
test_reused_pid_identity_is_not_force_killed
test_exec_changed_process_is_still_reaped
test_process_spawned_during_grace_is_reaped_on_later_pass
test_persistent_scan_refuses_after_bounded_retries

test_keep_branch_retires_unmerged_ship_and_parks_backlog() {
  local case_dir head_sha show ready_out rc=0
  case_dir=$(make_case keep-branch-success)
  setup_keep_branch_backlog "$case_dir"
  write_meta "$case_dir" local-only ship
  wt_commit_file "$case_dir" kept.txt "unmerged work" "keep this commit"
  head_sha=$(git -C "$case_dir/wt" rev-parse HEAD)
  printf 'done [at=1700000000]: finished unmerged work\n' > "$case_dir/state/task-x1.status"

  # Make fake treehouse simulate real pool return: detach & reset wt to main,
  # leaving refs/heads/fm/task-x1 in project untouched.
  cat > "$case_dir/fakebin/treehouse" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = return ]; then
  wt="\${@: -1}"
  "$REAL_GIT_FOR_TEST" -C "\$wt" checkout --detach -q main
  "$REAL_GIT_FOR_TEST" -C "\$wt" reset --hard -q main
  printf 'returned %s\n' "\$wt" >> "$case_dir/treehouse.log"
fi
exit 0
SH
  chmod +x "$case_dir/fakebin/treehouse"

  # Ordinary teardown still refuses unmerged work and leaves everything intact.
  run_keep_branch_teardown "$case_dir" > "$case_dir/plain.out" 2> "$case_dir/plain.err" || rc=$?
  expect_code 1 "$rc" "ordinary teardown must still refuse unmerged ship work"
  assert_grep "REFUSED:" "$case_dir/plain.err" "ordinary teardown refusal text missing"
  assert_contains "$(cat "$case_dir/plain.err")" "--keep-branch" "ordinary teardown refusal should name --keep-branch"
  assert_present "$case_dir/state/task-x1.meta" "ordinary refusal must preserve meta"

  # Explicit keep-branch path retires copy + card, keeps branch, parks backlog.
  rc=0
  run_keep_branch_teardown "$case_dir" --keep-branch \
    --reason "kept for later (waiting on upstream)" \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "keep-branch teardown failed: $(cat "$case_dir/stderr")"
  assert_absent "$case_dir/state/task-x1.meta" "keep-branch did not remove task meta"
  assert_absent "$case_dir/state/task-x1.status" "keep-branch did not retire task status"
  assert_absent "$case_dir/state/task-x1.backlog-close" "keep-branch left pending close marker behind"
  assert_grep "returned $case_dir/wt" "$case_dir/treehouse.log" "keep-branch did not return the worktree copy"
  assert_equals "$head_sha" "$(git -C "$case_dir/project" rev-parse refs/heads/fm/task-x1)" \
    "retained branch in project did not keep the exact commit"
  assert_equals "true" "$(git -C "$case_dir/project" config --bool --get branch.fm/task-x1.firstmate-keep)" \
    "retained branch was not marked firstmate-keep"
  assert_grep "kept branch fm/task-x1" "$case_dir/stdout" "stdout did not report kept branch"

  show=$(FM_HOME="$case_dir" FM_DATA_OVERRIDE="$case_dir/data" \
    "$ROOT/bin/fm-tasks-axi.sh" show task-x1 --full) || fail "could not read parked backlog row"
  assert_contains "$show" "state: queued" "keep-branch did not return row to Queued"
  assert_contains "$show" "held: yes" "keep-branch did not hold row"
  assert_contains "$show" "hold_kind: parked" "keep-branch did not park row"
  assert_contains "$show" "kept for later (waiting on upstream)" \
    "keep-branch did not preserve plain hold reason"
  assert_contains "$show" "Retained branch: fm/task-x1" \
    "keep-branch did not record retained branch in task body"

  ready_out=$(FM_HOME="$case_dir" FM_DATA_OVERRIDE="$case_dir/data" \
    "$ROOT/bin/fm-tasks-axi.sh" ready) || fail "ready failed"
  assert_not_contains "$ready_out" "task-x1" "parked task must not appear in ready"

  pass "keep-branch retires unmerged ship, keeps branch, removes copy/card, and parks backlog with plain reason"
}

test_keep_branch_refuses_dirty_and_untracked_work() {
  local case_dir head_sha rc=0
  case_dir=$(make_case keep-branch-dirty)
  setup_keep_branch_backlog "$case_dir"
  write_meta "$case_dir" no-mistakes ship
  wt_commit_file "$case_dir" tracked.txt v1 "base work"
  head_sha=$(git -C "$case_dir/wt" rev-parse HEAD)

  # Tracked uncommitted edit refuses, changing nothing.
  printf 'edited\n' > "$case_dir/wt/tracked.txt"
  run_keep_branch_teardown "$case_dir" --keep-branch --reason "keep for review" \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "keep-branch must refuse uncommitted tracked edit"
  assert_grep "uncommitted or untracked" "$case_dir/stderr" "dirty refusal did not explain why"
  assert_present "$case_dir/state/task-x1.meta" "dirty refusal removed meta"
  assert_equals "edited" "$(cat "$case_dir/wt/tracked.txt")" "dirty refusal modified uncommitted file"
  assert_equals "fm/task-x1" "$(git -C "$case_dir/wt" symbolic-ref --short HEAD)" "dirty refusal detached branch"
  assert_equals "" "$(git -C "$case_dir/project" config --get branch.fm/task-x1.firstmate-keep 2>/dev/null || true)" \
    "dirty refusal mutated project git config"

  # Restore tracked file, add untracked file (with status.showUntrackedFiles=no): still refuses.
  git -C "$case_dir/wt" checkout -- tracked.txt
  git -C "$case_dir/wt" config status.showUntrackedFiles no
  printf 'scratch\n' > "$case_dir/wt/untracked-note.txt"
  rc=0
  run_keep_branch_teardown "$case_dir" --keep-branch --reason "keep for review" \
    > "$case_dir/stdout2" 2> "$case_dir/stderr2" || rc=$?
  expect_code 1 "$rc" "keep-branch must refuse hidden untracked file"
  assert_grep "untracked-note.txt" "$case_dir/stderr2" "untracked refusal did not name file"
  assert_present "$case_dir/wt/untracked-note.txt" "untracked refusal discarded file"
  assert_present "$case_dir/state/task-x1.meta" "untracked refusal removed meta"
  assert_equals "$head_sha" "$(git -C "$case_dir/wt" rev-parse HEAD)" "untracked refusal moved HEAD"

  pass "keep-branch refuses tracked edits and hidden untracked files without changing anything"
}

test_keep_branch_refuses_detached_and_unretained_heads() {
  local standalone_case standalone_wt rc=0

  # Standalone clone whose local branch or detached HEAD does not exist in surviving project repo.
  standalone_case=$(make_case keep-branch-unretained)
  setup_keep_branch_backlog "$standalone_case"
  standalone_wt="$standalone_case/standalone-wt"
  git clone -q "$standalone_case/origin.git" "$standalone_wt"
  git -C "$standalone_wt" checkout -q -b fm/standalone-only
  printf 'only here\n' > "$standalone_wt/local.txt"
  git -C "$standalone_wt" add local.txt
  git -C "$standalone_wt" -c user.email=t@t -c user.name=t commit -q -m "standalone commit"
  write_meta "$standalone_case" local-only ship "$standalone_wt"

  rc=0
  run_keep_branch_teardown "$standalone_case" --keep-branch --reason "keep standalone" \
    > "$standalone_case/stdout" 2> "$standalone_case/stderr" || rc=$?
  expect_code 1 "$rc" "keep-branch must refuse unretained standalone branch"
  assert_grep "not retained in surviving repository" "$standalone_case/stderr" \
    "unretained branch refusal message missing"
  assert_present "$standalone_case/state/task-x1.meta" "unretained refusal removed meta"

  # Detached HEAD in standalone clone whose commit is absent from surviving project repo also refuses.
  git -C "$standalone_wt" checkout --detach -q HEAD
  rc=0
  run_keep_branch_teardown "$standalone_case" --keep-branch --reason "keep standalone detached" \
    > "$standalone_case/stdout-det" 2> "$standalone_case/stderr-det" || rc=$?
  expect_code 1 "$rc" "keep-branch must refuse unretained standalone detached HEAD"
  assert_grep "not present in surviving repository" "$standalone_case/stderr-det" \
    "standalone detached refusal message missing"
  assert_present "$standalone_case/state/task-x1.meta" "standalone detached refusal removed meta"
  git -C "$standalone_wt" checkout -q fm/standalone-only

  # Even when project has a same-named branch at an older commit, missing newer commits refuse.
  git -C "$standalone_case/project" branch fm/standalone-only main
  rc=0
  run_keep_branch_teardown "$standalone_case" --keep-branch --reason "keep standalone" \
    > "$standalone_case/stdout2" 2> "$standalone_case/stderr2" || rc=$?
  expect_code 1 "$rc" "keep-branch must refuse when project branch lacks worktree commits"
  assert_grep "not present in surviving repository" "$standalone_case/stderr2" \
    "missing commit refusal message missing"
  assert_present "$standalone_case/state/task-x1.meta" "missing commit refusal removed meta"

  pass "keep-branch refuses unretained standalone branches and detached commits whose objects would not survive"
}

test_keep_branch_refuses_live_worker_and_allows_exited_shell() {
  local case_dir rc=0
  case_dir=$(make_case keep-branch-live-worker)
  setup_keep_branch_backlog "$case_dir"
  write_meta "$case_dir" local-only ship
  wt_commit_file "$case_dir" work.txt v1 "finished commit"

  cat > "$case_dir/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  list-windows)
    printf 'fm-task-x1\n'
    exit 0
    ;;
  list-panes)
    case "${*: -1}" in
      '#{pane_current_command}') printf '%s\n' "${FM_TEST_PANE_CMD:-claude}"; exit 0 ;;
      '#{pane_pid}') printf '999999\n'; exit 0 ;;
    esac
    ;;
  display-message)
    case "${*: -1}" in
      '#{pane_current_command}') printf '%s\n' "${FM_TEST_PANE_CMD:-claude}"; exit 0 ;;
    esac
    ;;
  kill-window) exit 0 ;;
esac
exit 0
SH
  chmod +x "$case_dir/fakebin/tmux"

  # Live agent running in pane -> REFUSE, changing nothing.
  FM_TEST_PANE_CMD=claude run_keep_branch_teardown "$case_dir" --keep-branch --reason "keep work" \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "keep-branch must refuse a live worker"
  assert_grep "live worker" "$case_dir/stderr" "live worker refusal text missing"
  assert_present "$case_dir/state/task-x1.meta" "live worker refusal removed meta"
  assert_equals "fm/task-x1" "$(git -C "$case_dir/wt" symbolic-ref --short HEAD)" "live worker refusal detached branch"

  # Same pane at a plain shell (agent exited -> dead) -> ALLOW.
  rc=0
  FM_TEST_PANE_CMD=zsh run_keep_branch_teardown "$case_dir" --keep-branch --reason "keep work" \
    > "$case_dir/stdout2" 2> "$case_dir/stderr2" || rc=$?
  expect_code 0 "$rc" "keep-branch should allow an exited worker pane: $(cat "$case_dir/stderr2")"
  assert_absent "$case_dir/state/task-x1.meta" "keep-branch did not remove meta once worker exited"

  pass "keep-branch refuses a live worker and succeeds once the worker has exited"
}

test_keep_branch_refuses_running_or_parked_validation() {
  local case_dir head_sha short_sha abort_log rc=0
  case_dir=$(make_case keep-branch-validation)
  setup_keep_branch_backlog "$case_dir"
  write_meta "$case_dir" no-mistakes ship
  wt_commit_file "$case_dir" val.txt v1 "under validation"
  head_sha=$(git -C "$case_dir/wt" rev-parse HEAD)
  short_sha=$(git -C "$case_dir/wt" rev-parse --short HEAD)
  abort_log="$case_dir/nm-abort.log"

  # Executing validation run -> REFUSE without aborting.
  FM_FAKE_NM_ABORT_LOG="$abort_log" \
  FM_FAKE_AXI_OVERVIEW="$(printf 'repo: %s\ncount: 1 of 1 total\nruns[1]{id,branch,status,head,pr}:\n  01JTESTRUN0000000000000001,fm/task-x1,running,%s,""\n' "$case_dir/project" "$short_sha")" \
  FM_FAKE_AXI_STATUS="$(printf 'run:\n  id: "01JTESTRUN0000000000000001"\n  branch: "fm/task-x1"\n  head: "%s"\n  status: running\n' "$head_sha")" \
    run_keep_branch_teardown "$case_dir" --keep-branch --reason "keep branch" \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "keep-branch must refuse a running validation"
  assert_grep "running no-mistakes validation" "$case_dir/stderr" "running validation refusal missing"
  assert_absent "$abort_log" "keep-branch must never abort a running validation"
  assert_present "$case_dir/state/task-x1.meta" "running validation refusal removed meta"

  # Gate-parked validation run -> REFUSE without aborting.
  rc=0
  FM_FAKE_NM_ABORT_LOG="$abort_log" \
  FM_FAKE_AXI_OVERVIEW="$(printf 'repo: %s\ncount: 1 of 1 total\nruns[1]{id,branch,status,head,pr}:\n  01JTESTRUN0000000000000002,fm/task-x1,running,%s,""\n' "$case_dir/project" "$short_sha")" \
  FM_FAKE_AXI_STATUS="$(printf 'run:\n  id: "01JTESTRUN0000000000000002"\n  branch: "fm/task-x1"\n  head: "%s"\n  status: awaiting_approval\n  gate: review\n' "$head_sha")" \
    run_keep_branch_teardown "$case_dir" --keep-branch --reason "keep branch" \
    > "$case_dir/stdout2" 2> "$case_dir/stderr2" || rc=$?
  expect_code 1 "$rc" "keep-branch must refuse a gate-parked validation"
  assert_grep "parked at a gate" "$case_dir/stderr2" "gate-parked validation refusal missing"
  assert_absent "$abort_log" "keep-branch must never abort a gate-parked validation"
  assert_present "$case_dir/state/task-x1.meta" "gate-parked refusal removed meta"

  pass "keep-branch refuses running and gate-parked validations without aborting them"
}

test_keep_branch_refuses_open_decisions_and_invalid_requests() {
  local case_dir case_status rc=0
  # Open backlog captain hold -> REFUSE, changing nothing.
  case_dir=$(make_case keep-branch-open-captain)
  setup_keep_branch_backlog "$case_dir"
  write_meta "$case_dir" local-only ship
  wt_commit_file "$case_dir" held.txt v1 "waiting on call"
  FM_HOME="$case_dir" FM_STATE_OVERRIDE="$case_dir/state" \
    FM_DATA_OVERRIDE="$case_dir/data" FM_CONFIG_OVERRIDE="$case_dir/config" \
    "$ROOT/bin/fm-captain-hold.sh" hold task-x1 --reason "choose option A or B" >/dev/null \
    || fail "could not place captain hold"

  run_keep_branch_teardown "$case_dir" --keep-branch --reason "keep branch" \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "keep-branch must refuse an open captain hold"
  assert_grep "open captain decision" "$case_dir/stderr" "open captain decision refusal missing"
  assert_present "$case_dir/state/task-x1.meta" "open captain hold refusal removed meta"

  # Open status-log needs-decision -> REFUSE, changing nothing.
  case_status=$(make_case keep-branch-open-status)
  setup_keep_branch_backlog "$case_status"
  write_meta "$case_status" local-only ship
  wt_commit_file "$case_status" q.txt v1 "needs choice"
  printf 'needs-decision [at=1700000000] [key=q1]: pick direction\n' > "$case_status/state/task-x1.status"

  rc=0
  run_keep_branch_teardown "$case_status" --keep-branch --reason "keep branch" \
    > "$case_status/stdout" 2> "$case_status/stderr" || rc=$?
  expect_code 1 "$rc" "keep-branch must refuse an open status decision"
  assert_grep "open decision" "$case_status/stderr" "open status decision refusal missing"
  assert_present "$case_status/state/task-x1.meta" "open status decision refusal removed meta"

  # Invalid flag combinations: --force, missing --reason, --reason alone, non-ship scout.
  rc=0
  run_keep_branch_teardown "$case_status" --keep-branch --force --reason "nope" \
    >/dev/null 2>"$case_status/bad1.err" || rc=$?
  expect_code 2 "$rc" "--keep-branch --force must exit 2"

  rc=0
  run_keep_branch_teardown "$case_status" --keep-branch \
    >/dev/null 2>"$case_status/bad2.err" || rc=$?
  expect_code 2 "$rc" "--keep-branch without --reason must exit 2"

  rc=0
  run_keep_branch_teardown "$case_status" --reason "orphan reason" \
    >/dev/null 2>"$case_status/bad3.err" || rc=$?
  expect_code 2 "$rc" "--reason without --keep-branch must exit 2"

  rc=0
  run_keep_branch_teardown "$case_status" --until 2099-01-01 \
    >/dev/null 2>"$case_status/bad3b.err" || rc=$?
  expect_code 2 "$rc" "--until without --keep-branch must exit 2"

  rc=0
  run_keep_branch_teardown "$case_status" --keep-branch --reason "bad date" --until not-a-date \
    >/dev/null 2>"$case_status/bad3c.err" || rc=$?
  expect_code 2 "$rc" "--until with invalid date must exit 2"

  write_meta "$case_status" local-only secondmate
  rc=0
  run_keep_branch_teardown "$case_status" --keep-branch --reason "not a ship or scout" \
    >/dev/null 2>"$case_status/bad4.err" || rc=$?
  expect_code 1 "$rc" "--keep-branch must refuse kind=secondmate"
  assert_grep "applies only to ship or scout jobs" "$case_status/bad4.err" "secondmate refusal message missing"

  pass "keep-branch refuses open captain/status decisions, invalid flag combos, and non-ship/scout tasks"
}

test_keep_branch_refuses_ship_awaiting_pr_review() {
  local case_dir rc=0 watch

  case_dir=$(keep_branch_fixture_with_pr keep-branch-open-pr OPEN)
  : > "$case_dir/state/task-x1.pr-poll"
  run_keep_branch_teardown "$case_dir" --keep-branch --reason "keep" \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "keep-branch must refuse an open recorded PR"
  assert_keep_branch_refused_untouched "$case_dir" "open PR" "still awaiting review"
  assert_present "$case_dir/state/task-x1.pr-poll" "open PR refusal removed the PR watch"

  case_dir=$(keep_branch_fixture_with_pr keep-branch-unreadable-pr unreadable)
  rc=0
  run_keep_branch_teardown "$case_dir" --keep-branch --reason "keep" \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "keep-branch must refuse an unreadable recorded PR"
  assert_keep_branch_refused_untouched "$case_dir" "unreadable PR" "cannot read the forge state"

  for watch in task-x1.pr-poll task-x1.check.sh task-x1.review-park; do
    case_dir=$(make_case "keep-branch-watch-$watch")
    setup_keep_branch_backlog "$case_dir"
    write_meta "$case_dir" local-only ship
    wt_commit_file "$case_dir" kept.txt "unmerged work" "keep this commit"
    : > "$case_dir/state/$watch"
    rc=0
    run_keep_branch_teardown "$case_dir" --keep-branch --reason "keep" \
      > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 1 "$rc" "keep-branch must refuse while $watch exists"
    assert_keep_branch_refused_untouched "$case_dir" "$watch" "active review watch or review park"
    assert_present "$case_dir/state/$watch" "$watch refusal removed the watch"
  done

  case_dir=$(make_case keep-branch-review-meta)
  setup_keep_branch_backlog "$case_dir"
  write_meta "$case_dir" local-only ship
  wt_commit_file "$case_dir" kept.txt "unmerged work" "keep this commit"
  printf 'review=https://review.example.org/c/7\n' >> "$case_dir/state/task-x1.meta"
  rc=0
  run_keep_branch_teardown "$case_dir" --keep-branch --reason "keep" \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "keep-branch must refuse a recorded review="
  assert_keep_branch_refused_untouched "$case_dir" "review=" "active review watch or review park"

  pass "keep-branch refuses a ship awaiting PR review, changing nothing"
}

test_keep_branch_allows_confirmed_closed_pr_despite_leftover_watch() {
  local case_dir rc=0
  case_dir=$(keep_branch_fixture_with_pr keep-branch-closed-pr CLOSED)
  : > "$case_dir/state/task-x1.pr-poll"
  : > "$case_dir/state/task-x1.review-park"
  run_keep_branch_teardown "$case_dir" --keep-branch --reason "closed unmerged, kept" \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "keep-branch must retire a ship whose PR is closed unmerged: $(cat "$case_dir/stderr")"
  assert_absent "$case_dir/state/task-x1.meta" "closed-PR keep-branch did not remove task meta"
  assert_equals "true" "$(git -C "$case_dir/project" config --bool --get branch.fm/task-x1.firstmate-keep)" \
    "closed-PR keep-branch did not retain the branch"

  pass "keep-branch retires a ship whose recorded PR is closed unmerged even with leftover watch files"
}

test_keep_branch_interrupted_reruns_converge_safely() {
  local case_dir case_detach head_sha show stored_reason rc=0

  # Interruption 0: mid-detach (HEAD already detached at kept commit, copy not yet returned).
  case_detach=$(make_case keep-branch-interrupted-mid-detach)
  setup_keep_branch_backlog "$case_detach"
  write_meta "$case_detach" local-only ship
  wt_commit_file "$case_detach" detach.txt "mid detach" "mid detach commit"
  head_sha=$(git -C "$case_detach/wt" rev-parse HEAD)
  git -C "$case_detach/wt" checkout --detach -q HEAD
  stored_reason=$(bash -c '. "$1" && fm_hold_reason_encode "resumed mid detach"' _ "$ROOT/bin/fm-hold-reason-lib.sh")
  cat > "$case_detach/state/task-x1.backlog-close" <<EOF
id=task-x1
data=$case_detach/data
spawn_gen=teardown-test-task-x1
cleanup_incomplete=0
mode=park
branch=fm/task-x1
head=$head_sha
reason=$stored_reason
copy_released=0
EOF
  run_keep_branch_teardown "$case_detach" --keep-branch --reason "resumed mid detach" \
    > "$case_detach/out" 2> "$case_detach/err" || rc=$?
  expect_code 0 "$rc" "mid-detach rerun failed: $(cat "$case_detach/err")"
  assert_absent "$case_detach/state/task-x1.meta" "mid-detach rerun did not remove meta"
  assert_equals "$head_sha" "$(git -C "$case_detach/project" rev-parse refs/heads/fm/task-x1)" \
    "mid-detach rerun lost retained branch"

  # Interruption 1: copy already returned and detached, endpoint close failed before meta removal.
  case_dir=$(make_case keep-branch-interrupted-post-return)
  setup_keep_branch_backlog "$case_dir"
  write_meta "$case_dir" local-only ship
  wt_commit_file "$case_dir" retry.txt "kept commit" "interrupted commit"
  head_sha=$(git -C "$case_dir/wt" rev-parse HEAD)

  cat > "$case_dir/fakebin/treehouse" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = return ]; then
  wt="\${@: -1}"
  "$REAL_GIT_FOR_TEST" -C "\$wt" checkout --detach -q main
  "$REAL_GIT_FOR_TEST" -C "\$wt" reset --hard -q main
  printf 'returned %s\n' "\$wt" >> "$case_dir/treehouse.log"
fi
exit 0
SH
  cat > "$case_dir/fakebin/tmux" <<SH
#!/usr/bin/env bash
case "\${1:-}" in
  list-windows)
    [ ! -e "$case_dir/tmux-killed" ] && printf 'fm-task-x1\n'
    exit 0
    ;;
  list-panes)
    case "\${*: -1}" in
      '#{pane_current_command}') printf 'zsh\n'; exit 0 ;;
      '#{pane_pid}') printf '999999\n'; exit 0 ;;
    esac
    ;;
  display-message)
    case "\${*: -1}" in
      '#{pane_current_command}') printf 'zsh\n'; exit 0 ;;
    esac
    ;;
  kill-window)
    if [ "\${FM_TEST_KILL_FAIL:-0}" = 1 ]; then
      echo "simulated kill failure" >&2
      exit 1
    fi
    : > "$case_dir/tmux-killed"
    exit 0
    ;;
esac
exit 0
SH
  chmod +x "$case_dir/fakebin/treehouse" "$case_dir/fakebin/tmux"

  rc=0
  FM_TEST_KILL_FAIL=1 run_keep_branch_teardown "$case_dir" --keep-branch --reason "kept after crash" \
    > "$case_dir/run1.out" 2> "$case_dir/run1.err" || rc=$?
  expect_code 1 "$rc" "simulated endpoint-close failure should fail first run"
  assert_present "$case_dir/state/task-x1.meta" "failed endpoint close must preserve meta"
  assert_present "$case_dir/state/task-x1.backlog-close" "pending park marker must survive interruption"
  assert_grep "copy_released=1" "$case_dir/state/task-x1.backlog-close" \
    "marker must record copy_released=1 after worktree return"
  assert_equals "$head_sha" "$(git -C "$case_dir/project" rev-parse refs/heads/fm/task-x1)" \
    "interrupted run must preserve retained branch"

  # Rerun after endpoint close clears: must succeed without re-returning the already-detached worktree.
  rc=0
  FM_TEST_KILL_FAIL=0 run_keep_branch_teardown "$case_dir" --keep-branch --reason "kept after crash" \
    > "$case_dir/run2.out" 2> "$case_dir/run2.err" || rc=$?
  expect_code 0 "$rc" "rerun after post-return interruption failed: $(cat "$case_dir/run2.err")"
  assert_equals "1" "$(wc -l < "$case_dir/treehouse.log" | tr -d ' ')" \
    "rerun must not return an already-released worktree a second time"
  assert_absent "$case_dir/state/task-x1.meta" "rerun did not remove meta"
  assert_absent "$case_dir/state/task-x1.backlog-close" "rerun left pending marker behind"
  assert_equals "$head_sha" "$(git -C "$case_dir/project" rev-parse refs/heads/fm/task-x1)" \
    "rerun lost retained branch"
  show=$(FM_HOME="$case_dir" FM_DATA_OVERRIDE="$case_dir/data" \
    "$ROOT/bin/fm-tasks-axi.sh" show task-x1 --full) || fail "show failed after rerun"
  assert_contains "$show" "state: queued" "rerun did not reopen row"
  assert_contains "$show" "hold_kind: parked" "rerun did not park row"
  assert_contains "$show" "kept after crash" "rerun lost park reason"

  # Interruption 2: meta already removed, pending mode=park marker still present;
  # rerunning fm-teardown --keep-branch completes the backlog park cleanly.
  local case_post_meta
  case_post_meta=$(make_case keep-branch-interrupted-post-meta)
  setup_keep_branch_backlog "$case_post_meta"
  stored_reason=$(bash -c '. "$1" && fm_hold_reason_encode "parked on rerun"' _ "$ROOT/bin/fm-hold-reason-lib.sh")
  cat > "$case_post_meta/state/task-x1.backlog-close" <<EOF
id=task-x1
data=$case_post_meta/data
spawn_gen=teardown-test-task-x1
cleanup_incomplete=0
mode=park
branch=fm/task-x1
head=$head_sha
reason=$stored_reason
copy_released=1
EOF
  rc=0
  run_keep_branch_teardown "$case_post_meta" --keep-branch --reason "parked on rerun" \
    > "$case_post_meta/out" 2> "$case_post_meta/err" || rc=$?
  expect_code 0 "$rc" "post-meta rerun failed: $(cat "$case_post_meta/err")"
  assert_absent "$case_post_meta/state/task-x1.backlog-close" "post-meta rerun left marker behind"
  show=$(FM_HOME="$case_post_meta" FM_DATA_OVERRIDE="$case_post_meta/data" \
    "$ROOT/bin/fm-tasks-axi.sh" show task-x1 --full) || fail "show failed after post-meta rerun"
  assert_contains "$show" "state: queued" "post-meta rerun did not reopen row"
  assert_contains "$show" "hold_kind: parked" "post-meta rerun did not park row"
  assert_contains "$show" "parked on rerun" "post-meta rerun did not record reason"
  assert_contains "$show" "Retained branch: fm/task-x1" "post-meta rerun did not record branch"

  # Interruption 3: session-start replay (fm_backlog_close_marker_replay) also parks cleanly.
  local case_replay replay_result
  case_replay=$(make_case keep-branch-replay)
  setup_keep_branch_backlog "$case_replay"
  cat > "$case_replay/state/task-x1.backlog-close" <<EOF
id=task-x1
data=$case_replay/data
spawn_gen=teardown-test-task-x1
cleanup_incomplete=0
mode=park
branch=fm/task-x1
head=$head_sha
reason=$stored_reason
copy_released=1
EOF
  replay_result=$(FM_HOME="$case_replay" FM_DATA_OVERRIDE="$case_replay/data" \
    bash -c '. "$1" && . "$2" && fm_backlog_close_marker_replay "$3/state" "$3/state/task-x1.backlog-close" "$3/data" && printf "%s\n" "$FM_BACKLOG_CLOSE_REPLAY_RESULT"' \
    _ "$ROOT/bin/fm-tasks-axi-lib.sh" "$ROOT/bin/fm-backlog-transition-lib.sh" "$case_replay") \
    || fail "fm_backlog_close_marker_replay failed for mode=park"
  assert_equals "parked" "$replay_result" "replay result must be parked"
  assert_absent "$case_replay/state/task-x1.backlog-close" "replay left marker behind"
  show=$(FM_HOME="$case_replay" FM_DATA_OVERRIDE="$case_replay/data" \
    "$ROOT/bin/fm-tasks-axi.sh" show task-x1 --full) || fail "show failed after replay"
  assert_contains "$show" "state: queued" "replay did not reopen row"
  assert_contains "$show" "hold_kind: parked" "replay did not park row"

  pass "keep-branch interrupted reruns (mid-detach, post-return, post-meta, and replay) converge safely"
}

test_keep_branch_retires_paused_scout_before_report_and_keeps_data() {
  local case_dir dirty_case show rc=0
  case_dir=$(make_case keep-branch-paused-scout)
  FM_HOME="$case_dir" FM_DATA_OVERRIDE="$case_dir/data" \
    "$ROOT/bin/fm-tasks-axi.sh" add task-x1 "Paused scout" --kind scout --repo project >/dev/null
  FM_HOME="$case_dir" FM_DATA_OVERRIDE="$case_dir/data" \
    "$ROOT/bin/fm-tasks-axi.sh" start task-x1 >/dev/null
  write_meta "$case_dir" local-only scout
  git -C "$case_dir/wt" checkout --detach -q main
  mkdir -p "$case_dir/data/task-x1"
  printf 'scout brief body\n' > "$case_dir/data/task-x1/brief.md"
  printf 'scratch notes\n' > "$case_dir/data/task-x1/notes.txt"
  printf 'paused [at=1700000000]: waiting for staging access\n' > "$case_dir/state/task-x1.status"

  # No report.md exists and no config/status-archive exists, yet --keep-branch retires cleanly.
  run_keep_branch_teardown "$case_dir" --keep-branch \
    --reason "waiting for staging access" --until 2099-02-03 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "paused scout keep-branch failed: $(cat "$case_dir/stderr")"
  assert_absent "$case_dir/state/task-x1.meta" "paused scout meta must be removed"
  assert_absent "$case_dir/state/task-x1.status" "paused scout status must be archived"
  assert_present "$case_dir/data/task-x1/brief.md" "paused scout brief.md must survive"
  assert_present "$case_dir/data/task-x1/notes.txt" "paused scout notes.txt must survive"
  assert_present "$case_dir/data/task-x1/status.log" "paused scout status.log must be archived without config/status-archive"
  assert_grep "waiting for staging access" "$case_dir/data/task-x1/status.log" "archived status log lost last line"
  assert_present "$case_dir/data/task-x1/resume.md" "paused scout resume.md must be written"
  assert_grep "branch: none" "$case_dir/data/task-x1/resume.md" "clean scout resume.md should record branch: none"
  assert_grep "hold_until: 2099-02-03" "$case_dir/data/task-x1/resume.md" "resume.md lost hold_until"

  show=$(FM_HOME="$case_dir" FM_DATA_OVERRIDE="$case_dir/data" \
    "$ROOT/bin/fm-tasks-axi.sh" show task-x1 --full) || fail "show failed"
  assert_contains "$show" "state: queued" "paused scout must return to Queued"
  assert_contains "$show" "hold_kind: parked" "paused scout must be parked"
  assert_contains "$show" "hold_until: 2099-02-03" "paused scout must preserve --until date"
  assert_contains "$show" "waiting for staging access" "paused scout must preserve reason"
  assert_contains "$show" "Resume notes:" "paused scout must record resume notes path"

  # Dirty paused scout before report still refuses without discarding untracked files.
  dirty_case=$(make_case keep-branch-dirty-scout)
  FM_HOME="$dirty_case" FM_DATA_OVERRIDE="$dirty_case/data" \
    "$ROOT/bin/fm-tasks-axi.sh" add task-x1 "Dirty scout" --kind scout --repo project >/dev/null
  FM_HOME="$dirty_case" FM_DATA_OVERRIDE="$dirty_case/data" \
    "$ROOT/bin/fm-tasks-axi.sh" start task-x1 >/dev/null
  write_meta "$dirty_case" local-only scout
  printf 'unsaved draft\n' > "$dirty_case/wt/draft.md"
  rc=0
  run_keep_branch_teardown "$dirty_case" --keep-branch --reason "paused" \
    > "$dirty_case/stdout" 2> "$dirty_case/stderr" || rc=$?
  expect_code 1 "$rc" "dirty paused scout must refuse"
  assert_grep "uncommitted or untracked" "$dirty_case/stderr" "dirty scout refusal text missing"
  assert_present "$dirty_case/wt/draft.md" "dirty scout refusal discarded file"
  assert_present "$dirty_case/state/task-x1.meta" "dirty scout refusal removed meta"

  pass "keep-branch retires clean paused scouts before report while preserving data/<id>/ and refusing dirty copies"
}

test_keep_branch_and_scout_save_detached_head_commits() {
  local case_dir coll_case scout_case sha1 sha2 old_sha scout_sha show rc=0

  # Subcase A: Ship commits on detached HEAD are saved onto a named kept branch.
  case_dir=$(make_case keep-branch-detached-save)
  setup_keep_branch_backlog "$case_dir"
  write_meta "$case_dir" local-only ship
  git -C "$case_dir/wt" checkout --detach -q main
  wt_commit_file "$case_dir" det.txt "detached work" "detached ship commit"
  sha1=$(git -C "$case_dir/wt" rev-parse HEAD)
  git -C "$case_dir/project" branch -D fm/task-x1 >/dev/null 2>&1 || true

  run_keep_branch_teardown "$case_dir" --keep-branch --reason "paused on detached head" \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "keep-branch detached save failed: $(cat "$case_dir/stderr")"
  assert_absent "$case_dir/state/task-x1.meta" "detached save did not remove meta"
  assert_equals "$sha1" "$(git -C "$case_dir/project" rev-parse refs/heads/fm/task-x1)" \
    "detached ship commit was not saved on fm/task-x1"
  assert_equals "true" "$(git -C "$case_dir/project" config --bool --get branch.fm/task-x1.firstmate-keep)" \
    "saved detached ship branch was not marked firstmate-keep"
  assert_grep "branch: fm/task-x1" "$case_dir/data/task-x1/resume.md" "resume.md did not record saved branch"

  # Subcase B: Collision safety when fm/task-x1 already exists at a different commit.
  coll_case=$(make_case keep-branch-detached-collision)
  setup_keep_branch_backlog "$coll_case"
  write_meta "$coll_case" local-only ship
  wt_commit_file "$coll_case" existing.txt "old branch commit" "existing branch commit"
  old_sha=$(git -C "$coll_case/wt" rev-parse HEAD)
  git -C "$coll_case/wt" checkout --detach -q main
  wt_commit_file "$coll_case" new.txt "new detached commit" "detached commit colliding name"
  sha2=$(git -C "$coll_case/wt" rev-parse HEAD)

  rc=0
  run_keep_branch_teardown "$coll_case" --keep-branch --reason "collision safe save" \
    > "$coll_case/stdout" 2> "$coll_case/stderr" || rc=$?
  expect_code 0 "$rc" "collision-safe detached save failed: $(cat "$coll_case/stderr")"
  local coll_branch="fm/task-x1-detached-${sha2:0:8}"
  assert_equals "$old_sha" "$(git -C "$coll_case/project" rev-parse refs/heads/fm/task-x1)" \
    "collision-safe save overwrote existing fm/task-x1"
  assert_equals "$sha2" "$(git -C "$coll_case/project" rev-parse "refs/heads/$coll_branch")" \
    "collision-safe save did not create $coll_branch at detached commit"
  assert_equals "true" "$(git -C "$coll_case/project" config --bool --get "branch.$coll_branch.firstmate-keep")" \
    "collision-safe branch was not marked firstmate-keep"
  show=$(FM_HOME="$coll_case" FM_DATA_OVERRIDE="$coll_case/data" \
    "$ROOT/bin/fm-tasks-axi.sh" show task-x1 --full)
  assert_contains "$show" "Retained branch: $coll_branch" "backlog did not record collision-safe branch"

  # Subcase C: Ordinary scout cleanup (with report.md) also saves detached-HEAD commits instead of discarding them.
  scout_case=$(make_case scout-ordinary-detached-save)
  write_meta "$scout_case" local-only scout
  prepare_scout_teardown "$scout_case"
  git -C "$scout_case/wt" checkout --detach -q main
  git -C "$scout_case/project" branch -D fm/task-x1 >/dev/null 2>&1 || true
  wt_commit_file "$scout_case" proto.txt "prototype work" "scout prototype commit"
  scout_sha=$(git -C "$scout_case/wt" rev-parse HEAD)

  rc=0
  run_teardown "$scout_case" > "$scout_case/stdout" 2> "$scout_case/stderr" || rc=$?
  expect_code 0 "$rc" "ordinary scout teardown with detached commits failed: $(cat "$scout_case/stderr")"
  assert_absent "$scout_case/state/task-x1.meta" "ordinary scout teardown did not remove meta"
  assert_equals "$scout_sha" "$(git -C "$scout_case/project" rev-parse refs/heads/fm/task-x1)" \
    "ordinary scout teardown discarded detached-HEAD commits instead of saving on fm/task-x1"
  assert_equals "true" "$(git -C "$scout_case/project" config --bool --get branch.fm/task-x1.firstmate-keep)" \
    "ordinary scout saved branch was not marked firstmate-keep"

  pass "detached-HEAD commits are saved on named kept branches under both --keep-branch and ordinary scout cleanup"
}

test_keep_branch_creates_missing_backlog_item_and_refuses_merged_pr() {
  local case_dir replay_case merged_case sha stored_reason replay_result show rc=0

  # Gap 4a: --keep-branch with no backlog row creates a parked Queued item.
  case_dir=$(make_case keep-branch-missing-backlog)
  FM_HOME="$case_dir" FM_DATA_OVERRIDE="$case_dir/data" \
    "$ROOT/bin/fm-tasks-axi.sh" add unrelated-item "Unrelated" --kind ship --repo project >/dev/null
  write_meta "$case_dir" local-only ship
  wt_commit_file "$case_dir" work.txt "no-card work" "commit with no backlog item"
  sha=$(git -C "$case_dir/wt" rev-parse HEAD)

  run_keep_branch_teardown "$case_dir" --keep-branch --reason "paused without backlog card" --until 2099-03-04 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "keep-branch with missing backlog row failed: $(cat "$case_dir/stderr")"
  assert_absent "$case_dir/state/task-x1.meta" "missing-backlog keep-branch did not remove meta"
  assert_equals "$sha" "$(git -C "$case_dir/project" rev-parse refs/heads/fm/task-x1)" "branch was not kept"
  show=$(FM_HOME="$case_dir" FM_DATA_OVERRIDE="$case_dir/data" \
    "$ROOT/bin/fm-tasks-axi.sh" show task-x1 --full) || fail "backlog item was not created"
  assert_contains "$show" "state: queued" "created item must be Queued"
  assert_contains "$show" "hold_kind: parked" "created item must be parked"
  assert_contains "$show" "hold_until: 2099-03-04" "created item must carry --until"
  assert_contains "$show" "paused without backlog card" "created item must carry reason"
  assert_contains "$show" "Retained branch: fm/task-x1" "created item must carry retained branch"
  assert_contains "$show" "Resume notes:" "created item must carry resume notes"

  # Gap 4b: Interrupted rerun after meta removal replays missing-row creation cleanly.
  replay_case=$(make_case keep-branch-missing-replay)
  FM_HOME="$replay_case" FM_DATA_OVERRIDE="$replay_case/data" \
    "$ROOT/bin/fm-tasks-axi.sh" add unrelated-item "Unrelated" --kind ship --repo project >/dev/null
  stored_reason=$(bash -c '. "$1" && fm_hold_reason_encode "replayed missing row"' _ "$ROOT/bin/fm-hold-reason-lib.sh")
  cat > "$replay_case/state/task-x1.backlog-close" <<EOF
id=task-x1
data=$replay_case/data
spawn_gen=teardown-test-task-x1
cleanup_incomplete=0
mode=park
branch=fm/task-x1
head=$sha
reason=$stored_reason
copy_released=1
create_kind=ship
create_repo=project
hold_until=2099-04-05
resume_note=data/task-x1/resume.md
EOF
  replay_result=$(FM_HOME="$replay_case" FM_DATA_OVERRIDE="$replay_case/data" \
    bash -c '. "$1" && . "$2" && fm_backlog_close_marker_replay "$3/state" "$3/state/task-x1.backlog-close" "$3/data" && printf "%s\n" "$FM_BACKLOG_CLOSE_REPLAY_RESULT"' \
    _ "$ROOT/bin/fm-tasks-axi-lib.sh" "$ROOT/bin/fm-backlog-transition-lib.sh" "$replay_case") \
    || fail "replay failed for missing backlog row"
  assert_equals "parked" "$replay_result" "missing-row replay must return parked"
  assert_absent "$replay_case/state/task-x1.backlog-close" "replay left marker behind"
  show=$(FM_HOME="$replay_case" FM_DATA_OVERRIDE="$replay_case/data" \
    "$ROOT/bin/fm-tasks-axi.sh" show task-x1 --full) || fail "replay did not create missing row"
  assert_contains "$show" "hold_kind: parked" "replayed item must be parked"
  assert_contains "$show" "hold_until: 2099-04-05" "replayed item lost hold_until"

  # Already-merged PR refuses --keep-branch and directs caller to ordinary teardown.
  merged_case=$(keep_branch_fixture_with_pr keep-branch-merged-pr MERGED)
  rc=0
  run_keep_branch_teardown "$merged_case" --keep-branch --reason "should not park merged" \
    > "$merged_case/stdout" 2> "$merged_case/stderr" || rc=$?
  expect_code 1 "$rc" "keep-branch must refuse an already-merged PR"
  assert_keep_branch_refused_untouched "$merged_case" "merged PR" "is already merged"

  pass "keep-branch creates missing backlog items (including on replay) and refuses already-merged PRs"
}

test_validated_pr_diverged_copy_passes_after_sync_refusal() {
  local case_dir shas submitted_head pushed_head rc=0
  case_dir=$(make_case validated-pr-pass)
  shas=$(setup_validated_pr_diverged_case "$case_dir" MERGED)
  submitted_head=${shas%% *}
  pushed_head=${shas#* }

  FM_FAKE_NM_SYNC_LOG="$case_dir/nm-sync.log" \
  FM_FAKE_NM_SYNC_RC=1 \
  FM_FAKE_AXI_SYNC="$(format_validated_pr_sync_refusal 01VALPASS00000000000000001 fm/task-x1 completed "$submitted_head" "$pushed_head")" \
  FM_FAKE_AXI_STATUS="$(format_validated_pr_status 01VALPASS00000000000000001 fm/task-x1 completed passed "$submitted_head" "$pushed_head")" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 0 "$rc" "validated-PR pass case failed: $(cat "$case_dir/stderr")"
  assert_present "$case_dir/nm-sync.log" "teardown did not run normal no-mistakes axi sync before the validated-PR test"
  assert_grep "sync" "$case_dir/nm-sync.log" "sync log did not record axi sync invocation"
  assert_absent "$case_dir/state/task-x1.meta" "validated-PR pass case did not remove task meta"
  pass "validated-PR diverged clean copy counts as landed after sync refusal when submitted_head, pushed_head, and merged PR all match"
}

test_validated_pr_refuses_later_local_commit() {
  local case_dir shas submitted_head pushed_head later_head rc=0
  case_dir=$(make_case validated-pr-later-commit)
  shas=$(setup_validated_pr_diverged_case "$case_dir" MERGED)
  submitted_head=${shas%% *}
  pushed_head=${shas#* }
  wt_commit_file "$case_dir" followup.txt "after validation" "later local commit"
  later_head=$(git -C "$case_dir/wt" rev-parse HEAD)

  FM_FAKE_NM_SYNC_LOG="$case_dir/nm-sync.log" \
  FM_FAKE_NM_SYNC_RC=1 \
  FM_FAKE_AXI_SYNC="$(format_validated_pr_sync_refusal 01VALLATER0000000000000001 fm/task-x1 completed "$submitted_head" "$pushed_head")" \
  FM_FAKE_AXI_STATUS="$(format_validated_pr_status 01VALLATER0000000000000001 fm/task-x1 completed passed "$submitted_head" "$pushed_head")" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 1 "$rc" "later local commit must be refused"
  assert_grep "later local commits" "$case_dir/stderr" "refusal did not report later local commits"
  assert_grep "$submitted_head" "$case_dir/stderr" "refusal did not name submitted_head"
  assert_present "$case_dir/state/task-x1.meta" "refusal must preserve task meta"
  assert_equals "$later_head" "$(git -C "$case_dir/wt" rev-parse HEAD)" "refusal must never reset or move HEAD"
  pass "validated-PR landed check refuses a later local commit beyond submitted_head"
}

test_validated_pr_refuses_dirty_copy() {
  local case_dir shas submitted_head pushed_head rc=0
  case_dir=$(make_case validated-pr-dirty)
  shas=$(setup_validated_pr_diverged_case "$case_dir" MERGED)
  submitted_head=${shas%% *}
  pushed_head=${shas#* }
  printf 'dirty edit\n' > "$case_dir/wt/app.txt"

  FM_FAKE_NM_SYNC_LOG="$case_dir/nm-sync.log" \
  FM_FAKE_NM_SYNC_RC=1 \
  FM_FAKE_AXI_SYNC="$(format_validated_pr_sync_refusal 01VALDIRTY0000000000000001 fm/task-x1 completed "$submitted_head" "$pushed_head")" \
  FM_FAKE_AXI_STATUS="$(format_validated_pr_status 01VALDIRTY0000000000000001 fm/task-x1 completed passed "$submitted_head" "$pushed_head")" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 1 "$rc" "dirty copy must be refused even when validation heads and PR match"
  assert_grep "uncommitted changes" "$case_dir/stderr" "dirty refusal did not report uncommitted changes"
  assert_absent "$case_dir/nm-sync.log" "dirty copy must refuse before running axi sync"
  assert_present "$case_dir/state/task-x1.meta" "dirty refusal must preserve task meta"
  assert_equals "dirty edit" "$(cat "$case_dir/wt/app.txt")" "dirty refusal must never reset uncommitted edits"
  pass "validated-PR landed check refuses a dirty copy without running sync or resetting edits"
}

test_validated_pr_refuses_pushed_head_mismatch() {
  local case_dir shas submitted_head pushed_head wrong_pushed rc=0
  case_dir=$(make_case validated-pr-pushed-mismatch)
  shas=$(setup_validated_pr_diverged_case "$case_dir" MERGED)
  submitted_head=${shas%% *}
  pushed_head=${shas#* }
  wrong_pushed="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

  FM_FAKE_NM_SYNC_LOG="$case_dir/nm-sync.log" \
  FM_FAKE_NM_SYNC_RC=1 \
  FM_FAKE_AXI_SYNC="$(format_validated_pr_sync_refusal 01VALMISMATCH0000000000001 fm/task-x1 completed "$submitted_head" "$wrong_pushed")" \
  FM_FAKE_AXI_STATUS="$(format_validated_pr_status 01VALMISMATCH0000000000001 fm/task-x1 completed passed "$submitted_head" "$wrong_pushed")" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 1 "$rc" "pushed_head mismatch must be refused"
  assert_grep "pushed_head ($wrong_pushed) does not match recorded PR" "$case_dir/stderr" \
    "refusal did not explain pushed_head vs PR head mismatch"
  assert_present "$case_dir/state/task-x1.meta" "pushed_head refusal must preserve task meta"
  assert_equals "$submitted_head" "$(git -C "$case_dir/wt" rev-parse HEAD)" "refusal must not change HEAD"
  pass "validated-PR landed check refuses when run pushed_head differs from the recorded PR head"
}

test_validated_pr_refuses_incomplete_run() {
  local case_dir shas submitted_head pushed_head rc=0
  case_dir=$(make_case validated-pr-incomplete)
  shas=$(setup_validated_pr_diverged_case "$case_dir" MERGED)
  submitted_head=${shas%% *}
  pushed_head=${shas#* }

  FM_FAKE_NM_SYNC_LOG="$case_dir/nm-sync.log" \
  FM_FAKE_NM_SYNC_RC=1 \
  FM_FAKE_AXI_SYNC="$(format_validated_pr_sync_refusal 01VALFAIL00000000000000001 fm/task-x1 failed "$submitted_head" "$pushed_head")" \
  FM_FAKE_AXI_STATUS="$(format_validated_pr_status 01VALFAIL00000000000000001 fm/task-x1 failed failed "$submitted_head" "$pushed_head")" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 1 "$rc" "incomplete validation run must be refused"
  assert_grep "did not complete" "$case_dir/stderr" "refusal did not report that the validation run did not complete"
  assert_present "$case_dir/state/task-x1.meta" "incomplete run refusal must preserve task meta"
  assert_equals "$submitted_head" "$(git -C "$case_dir/wt" rev-parse HEAD)" "refusal must not change HEAD"
  pass "validated-PR landed check refuses a validation run that did not complete"
}

test_validated_pr_refuses_unmerged_pr() {
  local case_dir shas submitted_head pushed_head rc=0
  case_dir=$(make_case validated-pr-unmerged)
  shas=$(setup_validated_pr_diverged_case "$case_dir" OPEN)
  submitted_head=${shas%% *}
  pushed_head=${shas#* }

  FM_FAKE_NM_SYNC_LOG="$case_dir/nm-sync.log" \
  FM_FAKE_NM_SYNC_RC=1 \
  FM_FAKE_AXI_SYNC="$(format_validated_pr_sync_refusal 01VALOPEN00000000000000001 fm/task-x1 completed "$submitted_head" "$pushed_head")" \
  FM_FAKE_AXI_STATUS="$(format_validated_pr_status 01VALOPEN00000000000000001 fm/task-x1 completed passed "$submitted_head" "$pushed_head")" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 1 "$rc" "unmerged PR must be refused"
  assert_grep "not verified merged" "$case_dir/stderr" "unmerged PR refusal did not name PR merge state"
  assert_present "$case_dir/state/task-x1.meta" "unmerged PR refusal must preserve task meta"

  # Even if a stale merge-notified marker bypassed require_recorded_pr_merged,
  # validated_pr_is_landed itself re-reads the forge and still refuses OPEN.
  fm_test_mark_merge_confirmed "$case_dir/state" task-x1 "https://github.com/example/repo/pull/34"
  rc=0
  FM_FAKE_NM_SYNC_LOG="$case_dir/nm-sync2.log" \
  FM_FAKE_NM_SYNC_RC=1 \
  FM_FAKE_AXI_SYNC="$(format_validated_pr_sync_refusal 01VALOPEN00000000000000001 fm/task-x1 completed "$submitted_head" "$pushed_head")" \
  FM_FAKE_AXI_STATUS="$(format_validated_pr_status 01VALOPEN00000000000000001 fm/task-x1 completed passed "$submitted_head" "$pushed_head")" \
    run_teardown "$case_dir" > "$case_dir/stdout2" 2> "$case_dir/stderr2" || rc=$?

  expect_code 1 "$rc" "validated-PR check must still refuse OPEN PR even with stale merge marker"
  assert_grep "is not merged (state: OPEN)" "$case_dir/stderr2" "validated-PR check did not cite live forge state"
  assert_present "$case_dir/state/task-x1.meta" "live forge refusal must preserve task meta"
  pass "validated-PR landed check refuses an unmerged PR on both merge-chain and live forge checks"
}

test_validated_pr_refuses_unreadable_record_and_forge_failure() {
  local case_dir shas submitted_head pushed_head rc=0
  case_dir=$(make_case validated-pr-unreadable)
  shas=$(setup_validated_pr_diverged_case "$case_dir" MERGED)
  submitted_head=${shas%% *}
  pushed_head=${shas#* }

  # Subcase 1: no-mistakes axi status fails (unreadable validation record).
  FM_FAKE_NM_SYNC_LOG="$case_dir/nm-sync1.log" \
  FM_FAKE_NM_SYNC_RC=1 \
  FM_FAKE_NM_STATUS_RC=1 \
  FM_FAKE_AXI_STATUS="error: database unreadable" \
    run_teardown "$case_dir" > "$case_dir/stdout1" 2> "$case_dir/stderr1" || rc=$?
  expect_code 1 "$rc" "unreadable validation status must be refused"
  assert_grep "validation run record is unreadable" "$case_dir/stderr1" \
    "refusal did not report unreadable validation record"
  assert_present "$case_dir/state/task-x1.meta" "unreadable status refusal must preserve task meta"

  # Subcase 2: validation record missing submitted_head.
  rc=0
  FM_FAKE_NM_SYNC_LOG="$case_dir/nm-sync2.log" \
  FM_FAKE_NM_SYNC_RC=1 \
  FM_FAKE_AXI_STATUS="$(format_validated_pr_status 01VALBAD000000000000000001 fm/task-x1 completed passed "" "$pushed_head")" \
    run_teardown "$case_dir" > "$case_dir/stdout2" 2> "$case_dir/stderr2" || rc=$?
  expect_code 1 "$rc" "missing submitted_head must be refused"
  assert_grep "missing or has an invalid submitted_head" "$case_dir/stderr2" \
    "refusal did not report missing submitted_head"
  assert_present "$case_dir/state/task-x1.meta" "missing submitted_head refusal must preserve task meta"

  # Subcase 3: forge read fails while checking recorded PR.
  rc=0
  FM_TEST_GH_FAIL=1 \
  FM_FAKE_NM_SYNC_LOG="$case_dir/nm-sync3.log" \
  FM_FAKE_NM_SYNC_RC=1 \
  FM_FAKE_AXI_SYNC="$(format_validated_pr_sync_refusal 01VALGHFAIL000000000000001 fm/task-x1 completed "$submitted_head" "$pushed_head")" \
  FM_FAKE_AXI_STATUS="$(format_validated_pr_status 01VALGHFAIL000000000000001 fm/task-x1 completed passed "$submitted_head" "$pushed_head")" \
    run_teardown "$case_dir" > "$case_dir/stdout3" 2> "$case_dir/stderr3" || rc=$?
  expect_code 1 "$rc" "failed forge read must be refused"
  assert_grep "failed to read recorded PR" "$case_dir/stderr3" \
    "refusal did not report failed forge read"
  assert_present "$case_dir/state/task-x1.meta" "failed forge read refusal must preserve task meta"
  assert_equals "$submitted_head" "$(git -C "$case_dir/wt" rev-parse HEAD)" "refusal must not change HEAD"

  pass "validated-PR landed check refuses unreadable validation records, missing heads, and failed forge reads"
}

test_secondmate_checkout_isolation_leaves_parent_untouched() {
  local case_dir scratch_checkout scratch_parent control_parent pr_head rc lib_env
  case_dir=$(make_case secondmate-checkout-isolation)
  scratch_checkout="$case_dir/secondmate-checkout"
  scratch_parent="$case_dir/scratch-parent"
  control_parent="$case_dir/control-parent"
  mkdir -p "$scratch_checkout" "$scratch_parent/state" "$control_parent/state"
  ln -s "$ROOT/bin" "$scratch_checkout/bin"
  ln -s "$ROOT/tests" "$scratch_checkout/tests"
  printf 'scratch-mate\n' > "$scratch_checkout/.fm-secondmate-home"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$control_parent" \
    > "$scratch_checkout/.fm-secondmate-parent"

  # Non-vacuous control: prove the scratch checkout's secondmate markers really
  # publish child-pr-task-x1 to the recorded parent when FM_HOME is NOT pinned.
  write_meta "$case_dir" no-mistakes ship
  wt_commit_file "$case_dir" feature.txt hello "add feature"
  pr_head=$(git -C "$case_dir/wt" rev-parse HEAD)
  add_gh_pr_merged_for_head "$case_dir" "$pr_head"
  FM_ROOT_OVERRIDE="$scratch_checkout" \
  FM_STATE_OVERRIDE="$case_dir/state" \
  PATH="$case_dir/fakebin:$PATH" \
    "$scratch_checkout/bin/fm-pr-check.sh" task-x1 https://github.com/example/repo/pull/7 >/dev/null
  assert_present "$control_parent/state/scratch-mate.status" \
    "control check did not publish through the scratch checkout's secondmate markers"
  assert_grep 'child-pr-task-x1' "$control_parent/state/scratch-mate.status" \
    "control check did not emit the child-pr-task-x1 parent line"

  # Now point the scratch checkout at scratch_parent and run with polluted
  # inherited FM_* home/inbox/parent env through tests/lib.sh + pinned helpers.
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$scratch_parent" \
    > "$scratch_checkout/.fm-secondmate-parent"

  lib_env=$(FM_HOME="$scratch_parent" FM_TASK_INBOX="$scratch_parent/state/leaked.inbox" \
    FM_SECONDMATE_PARENT_HOME="$scratch_parent" FM_PARENT_CHANNEL_ID="leaked" \
    bash -c '. "$1" && printf "%s|%s|%s|%s\n" "${FM_HOME:-}" "${FM_TASK_INBOX:-}" "${FM_SECONDMATE_PARENT_HOME:-}" "${FM_PARENT_CHANNEL_ID:-}"' \
    _ "$scratch_checkout/tests/lib.sh") || fail "scratch tests/lib.sh failed to scrub inherited FM_* vars"
  assert_equals '|||' "$lib_env" "tests/lib.sh leaked inherited FM_* home/inbox/parent env: $lib_env"

  # Fresh task under the scratch secondmate checkout: PR check + teardown with
  # ROOT pointed at the scratch checkout must leave scratch_parent untouched.
  local isolated_case
  isolated_case=$(make_case secondmate-checkout-isolated-run)
  write_meta "$isolated_case" no-mistakes ship
  wt_commit_file "$isolated_case" feature.txt hello "add feature"
  pr_head=$(git -C "$isolated_case/wt" rev-parse HEAD)
  add_gh_pr_merged_for_head "$isolated_case" "$pr_head"
  fm_test_mark_merge_confirmed "$isolated_case/state" task-x1 https://github.com/example/repo/pull/7
  printf 'done: finished task-x1\n' > "$isolated_case/state/task-x1.status"

  (
    ROOT="$scratch_checkout"
    TEARDOWN="$scratch_checkout/bin/fm-teardown.sh"
    PR_CHECK="$scratch_checkout/bin/fm-pr-check.sh"
    FM_HOME="$isolated_case/home" \
    FM_ROOT_OVERRIDE="$ROOT" \
    FM_STATE_OVERRIDE="$isolated_case/state" \
    PATH="$isolated_case/fakebin:$PATH" \
      "$PR_CHECK" task-x1 https://github.com/example/repo/pull/7 >/dev/null
    run_teardown "$isolated_case" > "$isolated_case/stdout" 2> "$isolated_case/stderr"
  ) || fail "isolated run against scratch secondmate checkout failed: $(cat "$isolated_case/stderr" 2>/dev/null || true)"

  assert_absent "$scratch_parent/state/scratch-mate.status" \
    "isolated run from scratch secondmate checkout wrote to scratch parent status log"
  [ -z "$(find "$scratch_parent/state" -mindepth 1 -print 2>/dev/null)" ] \
    || fail "isolated run wrote unexpected files under scratch parent state: $(find "$scratch_parent/state" -mindepth 1)"

  # Callers that explicitly pass FM_HOME to run_teardown still keep theirs.
  local explicit_case explicit_home
  explicit_case=$(make_case secondmate-checkout-explicit-fm-home)
  explicit_home="$explicit_case/explicit-mate"
  mkdir -p "$explicit_home/state" "$explicit_home/data" "$explicit_home/config" \
    "$explicit_case/explicit-parent/state" "$explicit_case/explicit-parent/data"
  printf 'explicit-mate\n' > "$explicit_home/.fm-secondmate-home"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$explicit_case/explicit-parent" \
    > "$explicit_home/.fm-secondmate-parent"
  fm_write_meta "$explicit_case/explicit-parent/state/explicit-mate.meta" \
    "kind=secondmate" "home=$explicit_home"
  printf -- '- explicit-mate - fixture scope (home: %s; scope: fixture; projects: alpha; added 2026-07-14)\n' \
    "$explicit_home" > "$explicit_case/explicit-parent/data/secondmates.md"
  write_meta "$explicit_case" local-only ship
  wt_commit_file "$explicit_case" feature.txt hello "add feature"
  add_fork_with_pushed_branch "$explicit_case"
  printf 'done: finished task-x1\n' > "$explicit_case/state/task-x1.status"
  rc=0
  FM_HOME="$explicit_home" run_teardown "$explicit_case" > "$explicit_case/stdout" 2> "$explicit_case/stderr" || rc=$?
  expect_code 0 "$rc" "explicit FM_HOME caller teardown failed: $(cat "$explicit_case/stderr")"
  assert_present "$explicit_case/explicit-parent/state/explicit-mate.status" \
    "run_teardown overwrote an explicit caller FM_HOME instead of keeping it"
  assert_absent "$scratch_parent/state/scratch-mate.status" \
    "explicit FM_HOME teardown leaked into scratch parent"

  pass "tests run from a scratch secondmate checkout leave its scratch parent untouched while preserving explicit FM_HOME"
}

test_process_exit_during_identity_lookup_does_not_refuse
test_run_abort_precedes_process_reap_precedes_worktree_removal
test_secondmate_checkout_isolation_leaves_parent_untouched
test_keep_branch_retires_unmerged_ship_and_parks_backlog
test_keep_branch_refuses_dirty_and_untracked_work
test_keep_branch_refuses_detached_and_unretained_heads
test_keep_branch_refuses_live_worker_and_allows_exited_shell
test_keep_branch_refuses_running_or_parked_validation
test_keep_branch_refuses_open_decisions_and_invalid_requests
test_keep_branch_refuses_ship_awaiting_pr_review
test_keep_branch_allows_confirmed_closed_pr_despite_leftover_watch
test_keep_branch_interrupted_reruns_converge_safely
test_keep_branch_retires_paused_scout_before_report_and_keeps_data
test_keep_branch_and_scout_save_detached_head_commits
test_keep_branch_creates_missing_backlog_item_and_refuses_merged_pr
test_validated_pr_diverged_copy_passes_after_sync_refusal
test_validated_pr_refuses_later_local_commit
test_validated_pr_refuses_dirty_copy
test_validated_pr_refuses_pushed_head_mismatch
test_validated_pr_refuses_incomplete_run
test_validated_pr_refuses_unmerged_pr
test_validated_pr_refuses_unreadable_record_and_forge_failure
