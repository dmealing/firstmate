#!/usr/bin/env bash
# Tests for bin/fm-teardown.sh's landed-work safety and stale-lock recovery.
#
# The check refuses to tear down a worktree whose work has not LANDED, because
# treehouse return hard-resets the worktree. "Landed" means reachable from a remote
# OR - for a normal ship task whose commits are not so reachable - its PR is merged
# and GitHub reports a PR head that contains the current local work, or its content
# is already in the up-to-date default branch.
#
# The rest of this matrix lives in tests/fm-teardown-herdr-archive.test.sh,
# tests/fm-teardown-locks-slots.test.sh, and tests/fm-teardown-keep-branch.test.sh.
# Shared fixtures live in tests/teardown-helpers.sh.
#
# Covers three fixes:
#   - local-only fork-remote: a fork IS a remote, so fork-pushed upstream-
#     contribution PRs are teardown-eligible (the pre-fix code false-refused them).
#   - squash-merge-then-delete-branch: the branch's own commits live nowhere on a
#     remote after a squash merge deletes the head branch, yet the change is fully in
#     main. Reachability alone false-refused this common GitHub flow; the check now
#     recognizes a merged PR head containing the local work (or the content already
#     in main) as landed.
#   - teardown-lock-race: a killed crew process can leave a transient worktree
#     git index.lock that blocks teardown. The return path retries on the lock
#     error signature (even if the lock self-clears mid-check), then only removes a
#     provably stale lock before re-running safety checks.
#
# Matrix:
#   (a) local-only + HEAD on a fork remote-tracking branch     -> ALLOW  (fork fix)
#   (b) local-only + truly unpushed work (no remote, not main) -> REFUSE (safety)
#   (c) local-only + merged into local main, no remote         -> ALLOW  (no regression)
#   (d) no-mistakes + HEAD on origin remote-tracking branch    -> ALLOW  (no regression)
#   (e) no-mistakes + unpushed, no PR, content not in default  -> REFUSE (safety)
#   (f) local-only + truly unpushed + --force                  -> ALLOW  (escape hatch)
#   (g) no-mistakes + squash-merged PR, exact PR head          -> ALLOW  (squash fix)
#   (h) no-mistakes + no PR but content already in default     -> ALLOW  (content fallback)
#   (i) no-mistakes + dirty worktree, even when work landed     -> REFUSE (dirty wins)
#   (j) no-mistakes + gh lookup errors + content not in default -> REFUSE (fail-safe)
#   (k) no-mistakes + merged PR but HEAD moved afterward        -> REFUSE (stale PR)
#   (l) no-mistakes + stale origin/main but fetched content     -> ALLOW  (fresh fetch)
#   (m) no-mistakes + local HEAD ancestor of merged PR head     -> ALLOW  (lagging local)
#   (n) no-mistakes + replayed unpushed patch in merged PR head -> ALLOW  (replayed local)
#   (o) fm-pr-check rerun after HEAD moved                      -> no stale pr_head
#   (p) fm-pr-check when local HEAD lags                        -> record remote PR head
#   (q) no-mistakes + NO pr= recorded, PR discovered by branch  -> ALLOW  (yolo/no-CI merge)
#   (q2) no-mistakes + squash-merged, local followed pipeline rebase -> ALLOW
#   (q3) no-mistakes + squash-merged, same file, different content   -> REFUSE
#   (q4) no-mistakes + squash-merged rebased local plus extra commit -> REFUSE
#   (q5) gh down + squash-merged stale local, content not in default -> REFUSE
#   (q6) GitLab MR merged by squash or train, main moved on, MR head unfetched,
#        config/park-on-review or config/auto-land present -> ALLOW; open MR -> REFUSE;
#        neither flag -> REFUSE without a glab read, as before the opt-in
#
# Also covers backlog teardown-lock-race: a git index.lock left in the worktree by a
# killed crew process (bin/fm-teardown.sh's teardown_treehouse_return).
#   (r) provably-stale index.lock (old mtime, no live holder) -> lock removed, ALLOW
#   (s) index.lock with a live holder, any age                -> lock kept, REFUSE
#   (t) lsof error while checking index.lock                  -> lock kept, REFUSE
#   (u) dirty worktree after stale lock cleanup               -> lock removed, REFUSE
#   (v) non-linked repo index.lock                            -> lock removed, ALLOW
#   (w) index.lock mtime read failure                         -> lock kept, REFUSE
#   (x) transient lock cleared after first failed return      -> retry ALLOW
#   (y) persistent lock (never clears, not provably stale)    -> REFUSE loudly
#
# Nested repositories survive Treehouse's own `git clean -fd`:
#   (z1) scout + nested clone + scratch file                 -> no untracked entries
#   (z2) ship + nested clone, no --force                     -> REFUSE, bytes unchanged
#   (z3) return leaves residue                               -> lost-slot warning, cleanup, exit 4
#   (z3b) residue, then a later step refuses                 -> lost-slot warning still printed
#   (z3c) forced secondmate + child scout nested clone       -> child copy returns clean
#   (z3d) forced secondmate + child return leaves residue    -> warning, retirement completes, exit 4
#   (z3e) return removes the copy                            -> cannot-verify warning, exit 4
#   (z4) scout + ignored file                                -> ignored file survives
#
# Landed-work proof from current remote state, not stale tracking refs:
#   (aa) work on another origin branch, pushed from another clone -> ALLOW (any mode)
#   (ab) same, but the refresh fails                              -> REFUSE, names remote
#   (ac) refresh runs, commits on no remote branch                -> REFUSE
#   (ad) same landed work plus uncommitted changes                -> REFUSE
#   (ae) no remote at all                                         -> REFUSE, no fetch
#   (af) remote dropped a branch, fetch.prune=true                -> tracking ref kept
#   (ag) work already reachable                                   -> ALLOW, no fetch
#   (ah) hung fetch                                               -> bounded, REFUSE
#   (ai) commits held only by the no-mistakes gate                -> REFUSE, gate not fetched
#   (aj) file saved during the refresh, work landed                -> REFUSE, file intact
#
# Merge-chain guard: a pushed branch is not a finished PR-based ship.
#   (ak) fm-pr-merge.sh refused, masked by `| tail`, then teardown -> REFUSE, task open
#   (al) fm-pr-merge.sh refused; teardown chained with `;`        -> REFUSE, task open
#   (am) recorded PR closed unmerged                              -> REFUSE; --force discards
#        forge unreadable, or worktree gone on a retry            -> guard steps aside
#   (an) confirmed merge recorded for this PR, or forge MERGED    -> ALLOW; another PR's -> REFUSE
set -u

# shellcheck source=tests/teardown-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/teardown-helpers.sh"
PR_CHECK="$ROOT/bin/fm-pr-check.sh"

test_local_only_fork_remote_allows() {
  local case_dir rc
  case_dir=$(make_case fork-allow)
  write_meta "$case_dir" local-only ship
  wt_commit "$case_dir" "fix the thing"
  add_fork_with_pushed_branch "$case_dir"
  # The supervision branch's bounded per-task outcome cache is a footprint of
  # the retired task, not a record anything reads after it is gone.
  printf 'fm-branch-outcome-index-v1\t5\t0\t-\n' > "$case_dir/state/.task-x1.branch-outcome-index"

  set +e
  FM_TEARDOWN_GUARD_DONE=0 FM_GUARD_DONE=0 FM_TEST_SKIP_HOME_SUMMARY=0 \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "fork-allow: teardown should succeed when HEAD is on a fork remote"
  ! grep -q REFUSED "$case_dir/stderr" || fail "fork-allow: teardown printed a REFUSED line"
  [ ! -e "$case_dir/state/.task-x1.branch-outcome-index" ] \
    || fail "fork-allow: teardown left the task's branch outcome index behind"
  # The supervision branch reports the teardown it just performed AFTER the
  # task's records are gone (bin/fm-branch-prompt.sh); that report must be
  # stored, must publish its ready sequence, and must not recreate the index.
  post_seq=$(FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/state" "$ROOT/bin/fm-branch-outcome.sh" append \
    --task task-x1 --verdict captain --summary 'PR merged and cleaned up') \
    || fail "fork-allow: post-teardown branch report was refused"
  [ "$post_seq" = 1 ] || fail "fork-allow: post-teardown branch report got seq $post_seq, expected 1"
  grep -q '"task":"task-x1"' "$case_dir/state/branch-outcomes.jsonl" \
    || fail "fork-allow: post-teardown branch report was not stored"
  [ ! -e "$case_dir/state/.task-x1.branch-outcome-index" ] \
    || fail "fork-allow: post-teardown branch report recreated the retired task index"
  [ "$(cat "$case_dir/state/.branch-outcome-index-ready")" = 1 ] \
    || fail "fork-allow: post-teardown branch report did not publish its ready sequence"
  jq -e --arg id task-x1 '
    .schema == "fm-secondmate-home-summary.v1"
    and all(.endpoints[]; .id != $id)
  ' "$case_dir/state/home-summary.json" >/dev/null \
    || fail "successful task teardown did not publish the task's removal from the home summary ledger"
  pass "local-only worktree with HEAD on a fork remote is torn down and the home summary is refreshed"
}

test_teardown_closes_the_backlog_item_itself() {
  local case_dir out
  case_dir=$(make_case tasks-axi-close)
  write_meta "$case_dir" no-mistakes ship
  printf '%s\n' 'pr=https://github.com/example/repo/pull/7' >> "$case_dir/state/task-x1.meta"
  mark_merge_confirmed "$case_dir" https://github.com/example/repo/pull/7
  seed_backlog_in_flight "$case_dir"

  out=$(run_teardown "$case_dir") || fail "teardown failed with a real backlog"
  [ "$(backlog_row_state "$case_dir")" = "done" ] \
    || fail "teardown returned success while its backlog item was still open: $(backlog_row_state "$case_dir")"
  assert_grep 'https://github.com/example/repo/pull/7' "$case_dir/data/backlog.md" \
    "closed backlog item did not record the task's PR"
  assert_absent "$case_dir/state/task-x1.backlog-close" \
    "a landed close left its pending-close record behind"
  printf '%s\n' "$out" | grep -F 'bin/fm-tasks-axi.sh ready' >/dev/null \
    || fail "teardown dropped the dependency-cleared follow-up: $out"
  printf '%s\n' "$out" | grep -F 'check date gates' >/dev/null \
    || fail "teardown did not preserve date-gate check: $out"
  printf '%s\n' "$out" | grep -F 'Run tasks-axi done' >/dev/null \
    && fail "teardown still asked a later turn to close the item it already closed: $out"
  pass "teardown closes its own backlog item before reporting success"
}

test_teardown_closes_a_gerrit_task_with_its_change_url_as_a_note() {
  local case_dir out real_tasks_axi gerrit_url=https://gerrit.example.com/c/project/+/12345
  case_dir=$(make_case tasks-axi-close-gerrit)
  write_meta "$case_dir" no-mistakes ship
  printf 'pr=%s\n' "$gerrit_url" >> "$case_dir/state/task-x1.meta"
  seed_backlog_in_flight "$case_dir"
  # Pin the refusal tasks-axi applies to a --pr link that is not a canonical
  # GitHub pull request, so this case keeps reproducing whatever the installed
  # release accepts.
  real_tasks_axi=$(command -v tasks-axi)
  cat > "$case_dir/fakebin/tasks-axi" <<SH
#!/usr/bin/env bash
previous=
for arg in "\$@"; do
  if [ "\$previous" = --pr ] && ! [[ "\$arg" =~ ^https://github\.com/[^/]+/[^/]+/pull/[0-9]+\$ ]]; then
    echo "error: \"Task pr link must be a canonical pull request URL\""
    exit 1
  fi
  previous=\$arg
done
exec "$real_tasks_axi" "\$@"
SH
  chmod +x "$case_dir/fakebin/tasks-axi"

  out=$(run_teardown "$case_dir" 2>&1) || fail "teardown of a landed Gerrit task failed: $out"
  [ "$(backlog_row_state "$case_dir")" = "done" ] \
    || fail "teardown left a landed Gerrit task's backlog item at $(backlog_row_state "$case_dir"): $out"
  tasks-axi show task-x1 --file "$case_dir/data/backlog.md" --full \
    | grep -F "body: \"Gerrit change $gerrit_url\"" >/dev/null \
    || fail "closed Gerrit backlog item did not record its change URL as a note"
  assert_absent "$case_dir/state/task-x1.backlog-close" \
    "a landed Gerrit close left its pending-close record behind"

  case_dir=$(make_case tasks-axi-close-github-under-refusal)
  write_meta "$case_dir" no-mistakes ship
  printf '%s\n' 'pr=https://github.com/example/repo/pull/7' >> "$case_dir/state/task-x1.meta"
  mark_merge_confirmed "$case_dir" https://github.com/example/repo/pull/7
  seed_backlog_in_flight "$case_dir"
  cp "$TMP_ROOT/tasks-axi-close-gerrit/fakebin/tasks-axi" "$case_dir/fakebin/tasks-axi"
  out=$(run_teardown "$case_dir" 2>&1) || fail "teardown of a landed GitHub task failed: $out"
  tasks-axi show task-x1 --file "$case_dir/data/backlog.md" \
    | grep -F 'links: "pr:https://github.com/example/repo/pull/7"' >/dev/null \
    || fail "a GitHub pull request no longer closed as the item's pr link"
  pass "teardown closes a landed Gerrit task with its change URL as a note and a GitHub task with --pr"
}

test_teardown_closes_a_gitlab_task_with_its_merge_request_url_as_a_note() {
  local case_dir out real_tasks_axi url forge
  local gitlab_url=https://gitlab.example.com/group/sub/repo/-/merge_requests/12
  case_dir=$(make_case tasks-axi-close-gitlab)
  write_meta "$case_dir" no-mistakes ship
  printf 'pr=%s\n' "$gitlab_url" >> "$case_dir/state/task-x1.meta"
  mark_merge_confirmed "$case_dir" "$gitlab_url"
  seed_backlog_in_flight "$case_dir"
  # Pin the refusal tasks-axi applies to a --pr link that is neither a GitHub
  # nor a Forgejo pull request, so this case keeps reproducing whatever the
  # installed release accepts.
  real_tasks_axi=$(command -v tasks-axi)
  cat > "$case_dir/fakebin/tasks-axi" <<SH
#!/usr/bin/env bash
previous=
for arg in "\$@"; do
  if [ "\$previous" = --pr ] && ! [[ "\$arg" =~ ^https://[^/]+/[^/]+/[^/]+/pulls?/[0-9]+\$ ]]; then
    echo "error: \"Task pr link must be a canonical pull request URL\""
    exit 1
  fi
  previous=\$arg
done
exec "$real_tasks_axi" "\$@"
SH
  chmod +x "$case_dir/fakebin/tasks-axi"

  out=$(run_teardown "$case_dir" 2>&1) || fail "teardown of a landed GitLab task failed: $out"
  [ "$(backlog_row_state "$case_dir")" = "done" ] \
    || fail "teardown left a landed GitLab task's backlog item at $(backlog_row_state "$case_dir"): $out"
  tasks-axi show task-x1 --file "$case_dir/data/backlog.md" --full \
    | grep -F "body: \"GitLab merge request $gitlab_url\"" >/dev/null \
    || fail "closed GitLab backlog item did not record its merge request URL as a note"
  assert_absent "$case_dir/state/task-x1.backlog-close" \
    "a landed GitLab close left its pending-close record behind"

  for url in https://github.com/example/repo/pull/7 https://forgejo.example.com/example/repo/pulls/7; do
    forge=${url#https://}
    case_dir=$(make_case "tasks-axi-close-pr-under-gitlab-refusal-${forge%%.*}")
    write_meta "$case_dir" no-mistakes ship
    printf 'pr=%s\n' "$url" >> "$case_dir/state/task-x1.meta"
    mark_merge_confirmed "$case_dir" "$url"
    seed_backlog_in_flight "$case_dir"
    cp "$TMP_ROOT/tasks-axi-close-gitlab/fakebin/tasks-axi" "$case_dir/fakebin/tasks-axi"
    out=$(run_teardown "$case_dir" 2>&1) || fail "teardown of a landed task with $url failed: $out"
    tasks-axi show task-x1 --file "$case_dir/data/backlog.md" \
      | grep -F "links: \"pr:$url\"" >/dev/null \
      || fail "$url no longer closed as the item's pr link"
  done
  pass "teardown closes a landed GitLab task with its merge request URL as a note and GitHub and Forgejo tasks with --pr"
}

test_teardown_manual_backend_leaves_the_backlog_to_the_operator() {
  local case_dir out backlog_path
  case_dir=$(make_case tasks-axi-manual-optout)
  write_meta "$case_dir" no-mistakes ship
  printf '%s\n' 'pr=https://github.com/example/repo/pull/7' >> "$case_dir/state/task-x1.meta"
  mark_merge_confirmed "$case_dir" https://github.com/example/repo/pull/7
  printf '%s\n' manual > "$case_dir/config/backlog-backend"
  seed_backlog_in_flight "$case_dir"

  out=$(run_teardown "$case_dir") || fail "teardown failed with manual backlog backend"
  [ "$(backlog_row_state "$case_dir")" = in_flight ] \
    || fail "manual backlog backend was mutated by teardown anyway"
  backlog_path=$(cd "$case_dir/data" && pwd -P)/backlog.md
  printf '%s\n' "$out" | grep -F "Update $backlog_path - move task-x1 to Done" >/dev/null \
    || fail "teardown did not prompt manual backlog update under opt-out: $out"
  pass "teardown honors config/backlog-backend=manual and still finishes cleanly"
}

test_local_only_truly_unpushed_refuses() {
  local case_dir rc
  case_dir=$(make_case truly-unpushed)
  write_meta "$case_dir" local-only ship
  wt_commit "$case_dir" "unpushed work"
  # No fork, no push to origin, not merged into main.

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "truly-unpushed: teardown should refuse"
  grep -q REFUSED "$case_dir/stderr" || fail "truly-unpushed: no REFUSED line in stderr"
  pass "local-only worktree with truly unpushed work is refused (safety preserved)"
}

test_local_only_merged_to_local_main_allows() {
  local case_dir rc
  case_dir=$(make_case merged-main)
  write_meta "$case_dir" local-only ship
  wt_commit "$case_dir" "merged work"
  # Fast-forward the project's main to the worktree's HEAD commit so HEAD is
  # reachable from main. update-ref works whether or not main is checked out,
  # and the worktree shares the project's object db so the commit is visible.
  local wt_head
  wt_head=$(git -C "$case_dir/wt" rev-parse HEAD)
  git -C "$case_dir/project" update-ref refs/heads/main "$wt_head"

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "merged-main: teardown should succeed when work is merged into local main"
  ! grep -q REFUSED "$case_dir/stderr" || fail "merged-main: teardown printed a REFUSED line"
  pass "local-only worktree with work merged into local main is torn down (no regression)"
}

# A local-only task that recorded a base branch is judged landed against that
# local branch - the one bin/fm-merge-local.sh fast-forwarded - never against
# the default branch the clone's origin/HEAD record names, and a recorded base
# the project no longer carries refuses by name.
test_local_only_landed_check_uses_recorded_base_branch() {
  local case_dir rc landed wt_head
  for landed in base default; do
    case_dir=$(make_case "local-base-$landed")
    write_meta "$case_dir" local-only ship
    printf 'base_branch=feature/hub\n' >> "$case_dir/state/task-x1.meta"
    git -C "$case_dir/project" branch feature/hub main
    wt_commit "$case_dir" "work on the base"
    wt_head=$(git -C "$case_dir/wt" rev-parse HEAD)
    if [ "$landed" = base ]; then
      git -C "$case_dir/project" update-ref refs/heads/feature/hub "$wt_head"
    else
      git -C "$case_dir/project" update-ref refs/heads/main "$wt_head"
    fi

    set +e
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e
    if [ "$landed" = base ]; then
      expect_code 0 "$rc" "local-base: work fast-forwarded onto the recorded base branch should count as landed"
      ! grep -q REFUSED "$case_dir/stderr" || fail "local-base: teardown printed a REFUSED line"
      assert_absent "$case_dir/state/task-x1.meta" "local-base: teardown kept the record of landed work"
    else
      expect_code 1 "$rc" "local-base: work only on the default branch should not count as landed for a task based on feature/hub"
      grep -q 'not yet merged into feature/hub' "$case_dir/stderr" \
        || fail "local-base: the refusal did not name the recorded base branch: $(cat "$case_dir/stderr")"
      assert_present "$case_dir/state/task-x1.meta" "local-base: a refused teardown removed the task record"
    fi
  done

  case_dir=$(make_case local-base-missing)
  write_meta "$case_dir" local-only ship
  printf 'base_branch=feature/gone\n' >> "$case_dir/state/task-x1.meta"
  wt_commit "$case_dir" "work on a vanished base"
  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "local-base-missing: teardown should refuse when the recorded base branch is gone"
  grep -q 'no local branch of that name' "$case_dir/stderr" \
    || fail "local-base-missing: the refusal did not explain the missing base: $(cat "$case_dir/stderr")"
  assert_present "$case_dir/state/task-x1.meta" "local-base-missing: a refused teardown removed the task record"
  pass "local-only landed check reads the recorded base branch, not the clone's default-branch record"
}

# A merge-time cleanup request belongs to the detached cleanup that runs this
# teardown: only that cleanup removes it, after its outcome report is saved, so
# a cleanup that dies mid-teardown is still retried by the next park tick.
test_teardown_leaves_the_merge_cleanup_request_to_its_cleanup() {
  local case_dir wt_head rc
  case_dir=$(make_case keep-cleanup-request)
  write_meta "$case_dir" local-only ship
  wt_commit "$case_dir" "merged work"
  wt_head=$(git -C "$case_dir/wt" rev-parse HEAD)
  git -C "$case_dir/project" update-ref refs/heads/main "$wt_head"
  printf 'pr=https://github.com/example/repo/pull/7\n' > "$case_dir/state/task-x1.review-park-land"
  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 0 "$rc" "keep-cleanup-request: teardown should succeed when work is merged into local main"
  assert_present "$case_dir/state/task-x1.review-park-land" "teardown removed the merge cleanup request its cleanup still owns"
  pass "teardown leaves a merge cleanup request for the detached cleanup that owns it"
}

test_landed_on_other_origin_branch_with_stale_refs_allows() {
  local mode case_dir rc
  for mode in local-only direct-PR no-mistakes; do
    case_dir=$(make_case "stale-refs-$mode")
    write_meta "$case_dir" "$mode" ship
    wt_commit_file "$case_dir" feature.txt landed
    land_task_commits_from_other_clone "$case_dir" release

    set +e
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e

    expect_code 0 "$rc" "stale-refs-$mode: work on origin should be proven landed"
    ! grep -q REFUSED "$case_dir/stderr" || fail "stale-refs-$mode: teardown printed a REFUSED line"
  done
  pass "work landed on another origin branch from another clone is proven after a refresh"
}

test_refresh_failure_does_not_read_as_landed() {
  local case_dir rc
  case_dir=$(make_case stale-refs-fetch-fails)
  write_meta "$case_dir" local-only ship
  wt_commit_file "$case_dir" feature.txt landed
  land_task_commits_from_other_clone "$case_dir" release
  git -C "$case_dir/project" remote set-url origin "$case_dir/missing.git"

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "stale-refs-fetch-fails: a failed refresh must refuse"
  grep -q REFUSED "$case_dir/stderr" || fail "stale-refs-fetch-fails: no REFUSED line"
  grep -q 'Could not refresh remote: origin' "$case_dir/stderr" || fail "stale-refs-fetch-fails: refusal does not name the remote"
  [ -d "$case_dir/wt" ] || fail "stale-refs-fetch-fails: worktree was removed"

  case_dir=$(make_case stale-refs-fetch-fails-pr)
  write_meta "$case_dir" direct-PR ship
  wt_commit_file "$case_dir" feature.txt landed
  land_task_commits_from_other_clone "$case_dir" release
  git -C "$case_dir/project" remote set-url origin "$case_dir/missing.git"

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "stale-refs-fetch-fails-pr: a failed refresh must refuse"
  grep -q 'Could not refresh remote: origin' "$case_dir/stderr" || fail "stale-refs-fetch-fails-pr: refusal does not name the remote"
  pass "a failed refresh refuses and names the remote it could not reach"
}

test_refreshed_refs_still_refuse_unreachable_commits() {
  local case_dir rc
  case_dir=$(make_case refreshed-unreachable)
  write_meta "$case_dir" local-only ship
  wt_commit_file "$case_dir" feature.txt never-landed
  land_on_origin_main "$case_dir" other.txt unrelated
  add_fetch_logging_git "$case_dir"

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "refreshed-unreachable: unreachable commits must refuse"
  grep -q REFUSED "$case_dir/stderr" || fail "refreshed-unreachable: no REFUSED line"
  [ -s "$case_dir/fetch.log" ] || fail "refreshed-unreachable: no refresh ran, so the case proves nothing"
  ! grep -q 'Could not refresh' "$case_dir/stderr" || fail "refreshed-unreachable: reported a failure for a working remote"
  pass "commits on no remote branch still refuse after a successful refresh"
}

test_uncommitted_work_refuses_even_when_commits_landed() {
  local case_dir rc
  case_dir=$(make_case stale-refs-dirty)
  write_meta "$case_dir" local-only ship
  wt_commit_file "$case_dir" feature.txt landed
  land_task_commits_from_other_clone "$case_dir" release
  printf 'unsaved\n' > "$case_dir/wt/unsaved.txt"

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "stale-refs-dirty: uncommitted work must refuse"
  grep -q REFUSED "$case_dir/stderr" || fail "stale-refs-dirty: no REFUSED line"
  [ -f "$case_dir/wt/unsaved.txt" ] || fail "stale-refs-dirty: uncommitted file was lost"
  pass "uncommitted work refuses even when the commits have landed"
}

test_edit_saved_during_refresh_refuses() {
  local mode case_dir rc
  for mode in local-only direct-PR no-mistakes; do
    case_dir=$(make_case "edit-during-refresh-$mode")
    write_meta "$case_dir" "$mode" ship
    wt_commit_file "$case_dir" feature.txt landed
    land_task_commits_from_other_clone "$case_dir" release
    add_fetch_logging_git "$case_dir"

    set +e
    FM_TEST_FETCH_WRITES="$case_dir/wt/saved-during-fetch.txt" run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e

    expect_code 1 "$rc" "edit-during-refresh-$mode: an edit saved during the refresh must refuse"
    grep -q REFUSED "$case_dir/stderr" || fail "edit-during-refresh-$mode: no REFUSED line"
    [ -f "$case_dir/wt/saved-during-fetch.txt" ] || fail "edit-during-refresh-$mode: the saved file was lost"
  done
  pass "a file saved during the refresh refuses teardown and survives"
}

test_no_remote_project_refuses_without_fetching() {
  local case_dir rc
  case_dir=$(make_case no-remote-unpushed)
  write_meta "$case_dir" local-only ship
  wt_commit_file "$case_dir" feature.txt never-landed
  git -C "$case_dir/project" remote remove origin
  add_fetch_logging_git "$case_dir"

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "no-remote-unpushed: unlanded work must refuse"
  grep -q REFUSED "$case_dir/stderr" || fail "no-remote-unpushed: no REFUSED line"
  [ ! -e "$case_dir/fetch.log" ] || fail "no-remote-unpushed: a project with no remote ran a fetch"
  ! grep -q 'Could not refresh' "$case_dir/stderr" || fail "no-remote-unpushed: reported a refresh failure with no remote"
  pass "a project with no remote refuses as before and fetches nothing"
}

test_refresh_never_prunes_a_dropped_branch() {
  local case_dir rc
  case_dir=$(make_case refresh-no-prune)
  write_meta "$case_dir" local-only ship
  git -C "$case_dir/project" config fetch.prune true
  git -C "$case_dir/origin.git" update-ref refs/heads/dropped refs/heads/main
  git -C "$case_dir/project" fetch -q origin
  git -C "$case_dir/origin.git" update-ref -d refs/heads/dropped
  wt_commit_file "$case_dir" feature.txt never-landed

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "refresh-no-prune: unlanded work must refuse"
  git -C "$case_dir/project" rev-parse --verify -q refs/remotes/origin/dropped >/dev/null \
    || fail "refresh-no-prune: the refresh pruned a branch the remote dropped"
  pass "the refresh keeps a dropped branch's tracking ref even with fetch.prune set"
}

test_reachable_work_needs_no_fetch() {
  local case_dir rc
  case_dir=$(make_case reachable-no-fetch)
  write_meta "$case_dir" local-only ship
  wt_commit_file "$case_dir" feature.txt pushed
  git -C "$case_dir/wt" push -q origin fm/task-x1
  add_fetch_logging_git "$case_dir"

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "reachable-no-fetch: reachable work should be torn down"
  [ ! -e "$case_dir/fetch.log" ] || fail "reachable-no-fetch: work the refs already show still paid for a fetch"
  pass "work the tracking refs already show adds no network call"
}

test_hung_fetch_is_bounded_and_refuses() {
  local case_dir rc started elapsed
  case_dir=$(make_case hung-fetch)
  write_meta "$case_dir" local-only ship
  wt_commit_file "$case_dir" feature.txt landed
  land_task_commits_from_other_clone "$case_dir" release
  add_fetch_logging_git "$case_dir"

  started=$(date +%s)
  set +e
  FM_TEST_FETCH_HANG=1 run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  elapsed=$(( $(date +%s) - started ))

  expect_code 1 "$rc" "hung-fetch: a hung refresh must refuse"
  grep -q 'Could not refresh remote: origin' "$case_dir/stderr" || fail "hung-fetch: refusal does not name the remote"
  [ "$elapsed" -ge 29 ] || fail "hung-fetch: teardown gave up after ${elapsed}s, before the 30-second bound"
  [ "$elapsed" -lt 60 ] || fail "hung-fetch: teardown waited ${elapsed}s, past the 30-second bound"
  pass "a hung refresh is cut off at its bound and refuses"
}

test_gate_remote_is_not_refreshed_into_landed() {
  local case_dir rc
  case_dir=$(make_case gate-not-refreshed)
  write_meta "$case_dir" local-only ship
  wt_commit_file "$case_dir" feature.txt validating
  git init -q --bare "$case_dir/gate.git"
  git -C "$case_dir/project" remote add no-mistakes "$case_dir/gate.git"
  git -C "$case_dir/wt" push -q "$case_dir/gate.git" fm/task-x1

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "gate-not-refreshed: commits only on the gate must refuse"
  grep -q REFUSED "$case_dir/stderr" || fail "gate-not-refreshed: no REFUSED line"
  pass "commits held only by the no-mistakes gate are not refreshed into landed"
}

test_no_mistakes_origin_remote_allows() {
  local case_dir rc
  case_dir=$(make_case nm-origin)
  write_meta "$case_dir" no-mistakes ship
  wt_commit "$case_dir" "shippable work"
  # Push the task branch to origin and fetch so the worktree sees it.
  git -C "$case_dir/wt" push -q origin fm/task-x1
  git -C "$case_dir/project" fetch -q origin

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "nm-origin: teardown should succeed when HEAD is on origin"
  ! grep -q REFUSED "$case_dir/stderr" || fail "nm-origin: teardown printed a REFUSED line"
  grep -F 'blockers are gone and date is due' "$case_dir/stdout" >/dev/null \
    || fail "nm-origin: teardown manual prompt did not preserve date-gate check"
  pass "no-mistakes worktree with HEAD on origin is torn down (no regression)"
}

test_no_mistakes_truly_unpushed_refuses() {
  local case_dir rc
  case_dir=$(make_case nm-unpushed)
  write_meta "$case_dir" no-mistakes ship
  # Real content that is not pushed, has no PR (default gh-axi mock), and never
  # landed on origin/main: genuinely unlanded work that must still refuse.
  wt_commit_file "$case_dir" feature.txt hello "unpushed work"

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "nm-unpushed: teardown should refuse"
  grep -q REFUSED "$case_dir/stderr" || fail "nm-unpushed: no REFUSED line in stderr"
  pass "no-mistakes worktree with genuinely unlanded work is refused (safety preserved)"
}

test_no_mistakes_mirror_only_branch_refuses() {
  local case_dir rc local_head
  case_dir=$(make_case nm-mirror-only)
  write_meta "$case_dir" no-mistakes ship
  wt_commit_file "$case_dir" feature.txt hello "mirror-only work"
  # A branch pushed only to the local pipeline mirror is not on a forge.
  git init -q --bare "$case_dir/mirror.git"
  git -C "$case_dir/project" remote add no-mistakes "$case_dir/mirror.git"
  git -C "$case_dir/wt" push -q no-mistakes fm/task-x1
  git -C "$case_dir/project" fetch -q no-mistakes
  git -C "$case_dir/wt" rev-parse --verify -q refs/remotes/no-mistakes/fm/task-x1 >/dev/null \
    || fail "nm-mirror-only: mirror remote-tracking ref was not created"
  local_head=$(git -C "$case_dir/wt" rev-parse HEAD)

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "nm-mirror-only: teardown should refuse mirror-only work"
  grep -q REFUSED "$case_dir/stderr" || fail "nm-mirror-only: no REFUSED line in stderr"
  assert_refusal_retained_task_state "$case_dir" nm-mirror-only "$local_head"
  pass "branch pushed only to the no-mistakes mirror is refused as unlanded"
}

test_squash_merged_branch_deleted_allows() {
  local case_dir rc pr_head
  case_dir=$(make_case squash-merged)
  write_meta "$case_dir" no-mistakes ship
  # Real branch content that is NOT pushed and NOT on origin/main: a squash merge
  # rewrote it into a different commit on main and auto-deleted the head branch, so
  # HEAD is unreachable from every remote-tracking branch. The matching merged PR is
  # the only signal that the work landed.
  wt_commit_file "$case_dir" feature.txt hello "add feature"
  append_pr_meta_for_current_head "$case_dir"
  pr_head=$(git -C "$case_dir/wt" rev-parse HEAD)
  add_gh_pr_merged_for_head "$case_dir" "$pr_head"

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "squash-merged: teardown should succeed when the PR is merged"
  ! grep -q REFUSED "$case_dir/stderr" || fail "squash-merged: teardown printed a REFUSED line"
  pass "squash-merged + deleted-branch worktree (PR merged) is torn down (the fix)"
}

test_squash_merged_pr_allows_when_head_ancestor_of_pr_head() {
  local case_dir rc local_head pr_head
  case_dir=$(make_case squash-ancestor)
  write_meta "$case_dir" no-mistakes ship
  wt_commit_file "$case_dir" feature.txt hello "add feature"
  append_pr_meta_url "$case_dir"
  local_head=$(git -C "$case_dir/wt" rev-parse HEAD)
  pr_head=$(commit_tree_from_wt_head "$case_dir" "$local_head" "no-mistakes follow-up")
  add_gh_pr_merged_for_head "$case_dir" "$pr_head"

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "squash-ancestor: teardown should succeed when local HEAD is in the merged PR head"
  ! grep -q REFUSED "$case_dir/stderr" || fail "squash-ancestor: teardown printed a REFUSED line"
  pass "squash-merged PR accepts a local HEAD that is an ancestor of the final PR head"
}

test_no_pr_recorded_discovers_merged_pr_by_branch_allows() {
  local case_dir rc local_head pr_head
  case_dir=$(make_case no-pr-branch-discovery)
  write_meta "$case_dir" no-mistakes ship
  # Reproduces the real false-refusal report exactly, with NO pr=/pr_head=
  # recorded in meta at all (fm-pr-check.sh was never run, e.g. a yolo merge on
  # a repo with no PR CI so the "checks green" trigger that fires it never
  # happened): a branch with a commit, a no-mistakes auto-fix commit pushed on
  # top that never made it back into the local worktree, a squash merge onto
  # main under a brand-new SHA, and the head branch deleted (simulated here by
  # never pushing fm/task-x1 at all, so no refs/remotes/origin/fm/task-x1
  # exists to make HEAD "reachable").
  wt_commit_file "$case_dir" feature.txt hello "add feature"
  local_head=$(git -C "$case_dir/wt" rev-parse HEAD)
  pr_head=$(commit_tree_from_wt_head "$case_dir" "$local_head" "no-mistakes auto-fix")
  land_on_origin_main "$case_dir" feature.txt hello
  add_gh_pr_merged_for_head "$case_dir" "$pr_head"
  seed_backlog_in_flight "$case_dir"
  # No append_pr_meta_* call: state/task-x1.meta has no pr= or pr_head= line.

  ! grep -qE '^(pr|pr_head)=' "$case_dir/state/task-x1.meta" \
    || fail "no-pr-branch-discovery: test setup bug, meta unexpectedly has a pr= line"

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "no-pr-branch-discovery: teardown should succeed by discovering the merged PR from the branch name"
  ! grep -q REFUSED "$case_dir/stderr" || fail "no-pr-branch-discovery: teardown printed a REFUSED line"
  assert_grep 'https://github.com/example/repo/pull/7' "$case_dir/data/backlog.md" \
    "no-pr-branch-discovery: resolved PR URL was not recorded on completion"
  pass "teardown discovers a merged PR by branch name and tears down when no pr= was ever recorded"
}

test_squash_merged_pr_allows_replayed_unpushed_patch() {
  local case_dir rc parent_head pr_head
  case_dir=$(make_case squash-replayed-patch)
  write_meta "$case_dir" no-mistakes ship
  wt_commit_file "$case_dir" local-parent.txt parent "local parent"
  parent_head=$(git -C "$case_dir/wt" rev-parse HEAD)
  git -C "$case_dir/wt" push -q origin "$parent_head:refs/heads/fm/task-x1"
  git -C "$case_dir/project" fetch -q origin fm/task-x1
  wt_commit_file "$case_dir" feature.txt hello "add feature"
  append_pr_meta_url "$case_dir"
  pr_head=$(land_equivalent_patch_on_origin_branch "$case_dir" pr-head feature.txt hello "add feature")
  add_gh_pr_merged_for_head "$case_dir" "$pr_head"

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "squash-replayed-patch: teardown should succeed when unpushed local patch is in the merged PR head"
  ! grep -q REFUSED "$case_dir/stderr" || fail "squash-replayed-patch: teardown printed a REFUSED line"
  pass "squash-merged PR accepts replayed unpushed local patches contained in the PR head"
}

test_merged_pr_patch_matching_preserves_indentation() {
  local case_dir mode rc pr_head local_head expected
  for mode in exact amended old-git; do
    case_dir=$(make_case "pr-indentation-$mode")
    write_meta "$case_dir" no-mistakes ship
    # A pushed parent makes the YAML patch the only unpushed commit, while
    # giving the local replay a different parent from the recorded PR head.
    wt_commit_file "$case_dir" local-parent.txt parent "local parent"
    git -C "$case_dir/wt" push -q origin HEAD:refs/heads/fm/task-x1
    git -C "$case_dir/project" fetch -q origin fm/task-x1
    wt_commit_file "$case_dir" config.yml $'a:\n  b: 1' "add YAML"
    append_pr_meta_url "$case_dir"
    pr_head=$(land_equivalent_patch_on_origin_branch "$case_dir" pr-head config.yml $'a:\n  b: 1' "add YAML")
    printf 'pr_head=%s\n' "$pr_head" >> "$case_dir/state/task-x1.meta"
    add_gh_pr_merged_for_head "$case_dir" "$pr_head"
    if [ "$mode" = amended ]; then
      printf 'a:\nb: 1\n' > "$case_dir/wt/config.yml"
      git -C "$case_dir/wt" add -- config.yml
      git -C "$case_dir/wt" commit -q --amend --no-edit
    elif [ "$mode" = old-git ]; then
      cat > "$case_dir/fakebin/git" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = patch-id ]; then
  printf '%s\n' "$*" >> "$FM_PATCH_ID_LOG"
  if [ "${2:-}" = --verbatim ]; then
    echo 'error: unknown option `verbatim`' >&2
    exit 129
  fi
fi
exec "$REAL_GIT_FOR_TEST" "$@"
SH
      chmod +x "$case_dir/fakebin/git"
    fi
    local_head=$(git -C "$case_dir/wt" rev-parse HEAD)
    [ "$local_head" != "$pr_head" ] || fail "$mode: fixture did not diverge"

    set +e
    FM_PATCH_ID_LOG="$case_dir/patch-id.log" run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e

    expected=1
    [ "$mode" != exact ] || expected=0
    expect_code "$expected" "$rc" "pr-indentation-$mode: teardown exit"$'\n'"$(cat "$case_dir/stderr")"
    if [ "$expected" = 1 ]; then
      assert_grep REFUSED "$case_dir/stderr" "$mode: no refusal diagnostic"
      assert_refusal_retained_task_state "$case_dir" "$mode" "$local_head"
    fi
    if [ "$mode" = old-git ]; then
      assert_grep 'patch-id --verbatim' "$case_dir/patch-id.log" "old-git: capability rejection was not exercised"
      ! grep -q -- --stable "$case_dir/patch-id.log" || fail "old-git: fell back to whitespace-insensitive matching"
    fi
  done
  pass "merged PR patch matching preserves indentation, allows exact replays, and refuses unsupported Git"
}

test_merged_pr_with_later_local_commit_refuses() {
  local case_dir rc pr_head
  case_dir=$(make_case stale-pr-head)
  write_meta "$case_dir" no-mistakes ship
  wt_commit_file "$case_dir" feature.txt hello "add feature"
  append_pr_meta_for_current_head "$case_dir"
  pr_head=$(git -C "$case_dir/wt" rev-parse HEAD)
  wt_commit_file "$case_dir" later.txt local-only "local follow-up"
  add_gh_pr_merged_for_head "$case_dir" "$pr_head"

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "stale-pr-head: teardown should refuse when HEAD moved after PR recording"
  grep -q REFUSED "$case_dir/stderr" || fail "stale-pr-head: no REFUSED line in stderr"
  pass "merged PR does not allow teardown after a later local commit"
}

test_squash_merged_rebased_branch_allows() {
  local case_dir rc pr_head
  case_dir=$(make_case squash-rebased)
  write_meta "$case_dir" no-mistakes ship
  pr_head=$(setup_squash_rebased_history "$case_dir" rebased)
  printf '%s\n' \
    'pr=https://github.com/example/repo/pull/7' \
    "pr_head=$pr_head" >> "$case_dir/state/task-x1.meta"
  add_gh_pr_merged_for_head "$case_dir" "$pr_head"

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "squash-rebased: teardown should succeed when the worktree followed the pipeline rebase"$'\n'"$(cat "$case_dir/stderr")"
  ! grep -q REFUSED "$case_dir/stderr" || fail "squash-rebased: teardown printed a REFUSED line"
  pass "squash-merged task whose local branch followed the pipeline rebase is torn down"
}

# A Forgejo task whose default branch moved on after the squash merge, editing
# the same lines, leaves the content check inconclusive, so only the forge's
# merged record can prove the work landed. With the record merged teardown
# proceeds; with it unmerged the same history refuses.
test_squash_merged_forgejo_pr_allows_when_main_moved_on() {
  local case_dir rc pr_head tmp merged expected
  for merged in true false; do
    case_dir=$(make_case "forgejo-merged-$merged")
    write_meta "$case_dir" no-mistakes ship
    pr_head=$(setup_squash_rebased_history "$case_dir" rebased)
    tmp="$case_dir/_main_later"
    git clone -q "$case_dir/origin.git" "$tmp"
    printf '%s\n' base main-edit feature-edit-reworded > "$tmp/shared.txt"
    git -C "$tmp" add -- shared.txt
    git -C "$tmp" -c user.email=t@t -c user.name=t commit -q -m "main rewords shared"
    git -C "$tmp" push -q origin main
    rm -rf "$tmp"
    printf '%s\n' \
      'pr=https://git.example.org/team/repo/pulls/7' \
      "pr_head=$pr_head" >> "$case_dir/state/task-x1.meta"
    add_gh_axi_error "$case_dir"
    add_tea_pull_for_head "$case_dir" "$merged" "$pr_head"

    set +e
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e

    expected=1
    [ "$merged" = false ] || expected=0
    expect_code "$expected" "$rc" "forgejo-merged-$merged: teardown exit"$'\n'"$(cat "$case_dir/stderr")"
    grep -qF -- 'api --login fj --repo team/repo /repos/{owner}/{repo}/pulls/7' "$case_dir/tea.log" \
      || fail "forgejo-merged-$merged: teardown did not read the Forgejo pull request through tea"
  done
  pass "teardown proves a Forgejo task landed from the merged pull request when the content check is inconclusive"
}

# A GitLab merge request squash-merged (or merged by a merge train) lands a
# commit on main that is not the MR head, and main then moved on over the same
# lines, so the content check is inconclusive. The MR's own head is published
# only as refs/merge-requests/<n>/head, which this copy never fetched. With
# config/park-on-review or config/auto-land present, teardown must read the MR
# through glab, fetch that ref, and accept the merged record; the same history
# with the MR still open refuses. With neither flag the merged MR is never read
# through glab and teardown refuses on the inconclusive content check.
test_squash_merged_gitlab_mr_allows_when_main_moved_on() {
  local case_dir rc local_head pr_head tmp scenario state expected
  for scenario in merged:park-on-review merged:auto-land opened:park-on-review merged:; do
    state=${scenario%%:*}
    case_dir=$(make_case "gitlab-mr-$state-${scenario#*:}")
    write_meta "$case_dir" no-mistakes ship
    wt_commit_file "$case_dir" feature.txt hello "add feature"
    local_head=$(git -C "$case_dir/wt" rev-parse HEAD)
    tmp="$case_dir/_pipeline"
    git clone -q "$case_dir/origin.git" "$tmp"
    git -C "$tmp" fetch -q "$case_dir/wt" "fm/task-x1:fm/task-x1"
    git -C "$tmp" checkout -q fm/task-x1
    printf '%s\n' pipeline > "$tmp/fix.txt"
    git -C "$tmp" add -- fix.txt
    git -C "$tmp" -c user.email=t@t -c user.name=t commit -q -m "no-mistakes fix"
    pr_head=$(git -C "$tmp" rev-parse HEAD)
    git -C "$tmp" push -q origin "HEAD:refs/merge-requests/7/head"
    git -C "$tmp" checkout -q main
    printf '%s\n' reworded > "$tmp/feature.txt"
    git -C "$tmp" add -- feature.txt
    git -C "$tmp" -c user.email=t@t -c user.name=t commit -q -m "squash then main rewords"
    git -C "$tmp" push -q origin main
    rm -rf "$tmp"
    ! git -C "$case_dir/wt" cat-file -e "$pr_head^{commit}" 2>/dev/null \
      || fail "gitlab-mr-$state: test setup bug, the MR head is already local"
    printf '%s\n' 'pr=https://gitlab.example.com/team/sub/repo/-/merge_requests/7' \
      >> "$case_dir/state/task-x1.meta"
    add_gh_axi_error "$case_dir"
    add_glab_mr_for_head "$case_dir" "$state" "$pr_head"
    [ -z "${scenario#*:}" ] || : > "$case_dir/config/${scenario#*:}"

    set +e
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e

    if [ -z "${scenario#*:}" ]; then
      expect_code 1 "$rc" "gitlab-mr-no-flag: teardown exit"$'\n'"$(cat "$case_dir/stderr")"
      [ ! -e "$case_dir/glab.log" ] || fail "gitlab-mr-no-flag: teardown read the merge request through glab without an opt-in flag"
      grep -q REFUSED "$case_dir/stderr" || fail "gitlab-mr-no-flag: no REFUSED line in stderr"
      assert_refusal_retained_task_state "$case_dir" gitlab-mr-no-flag "$local_head"
      continue
    fi
    expected=1
    [ "$state" != merged ] || expected=0
    expect_code "$expected" "$rc" "gitlab-mr-$scenario: teardown exit"$'\n'"$(cat "$case_dir/stderr")"
    grep -qF -- 'mr view 7 -R https://gitlab.example.com/team/sub/repo -F json' "$case_dir/glab.log" \
      || fail "gitlab-mr-$scenario: teardown did not read the merge request through glab"
    if [ "$state" = merged ]; then
      ! grep -q REFUSED "$case_dir/stderr" || fail "gitlab-mr-merged: teardown printed a REFUSED line"
    else
      grep -q REFUSED "$case_dir/stderr" || fail "gitlab-mr-opened: no REFUSED line in stderr"
      assert_refusal_retained_task_state "$case_dir" gitlab-mr-opened "$local_head"
    fi
  done
  pass "teardown proves a squash- or train-merged GitLab MR landed from the MR head only with an opt-in flag, and refuses an open one"
}

test_squash_merged_same_file_different_content_refuses() {
  local case_dir rc pr_head local_head
  case_dir=$(make_case squash-same-path-diverged)
  write_meta "$case_dir" no-mistakes ship
  # The pipeline rebase produced a different blob for shared.txt than the stale
  # local still holds, then squash-merged. Same path is not proof the local
  # content landed.
  pr_head=$(setup_squash_rebased_history "$case_dir" stale)
  local_head=$(git -C "$case_dir/wt" rev-parse HEAD)
  printf '%s\n' \
    'pr=https://github.com/example/repo/pull/7' \
    "pr_head=$pr_head" >> "$case_dir/state/task-x1.meta"
  add_gh_pr_merged_for_head "$case_dir" "$pr_head"

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "squash-same-path-diverged: teardown should refuse when the same file has different content"$'\n'"$(cat "$case_dir/stderr")"
  grep -q REFUSED "$case_dir/stderr" || fail "squash-same-path-diverged: no REFUSED line in stderr"
  assert_refusal_retained_task_state "$case_dir" squash-same-path-diverged "$local_head"
  pass "squash-merged same-path different content still refuses"
}

# The local branch followed the pipeline rebase, so without later.txt this is the
# q2 ALLOW case exactly. The one unlanded follow-up commit is the sole difference
# and must be the sole reason teardown refuses.
test_squash_merged_rebased_local_with_unlanded_commit_refuses() {
  local case_dir rc pr_head local_head
  case_dir=$(make_case squash-rebased-unlanded)
  write_meta "$case_dir" no-mistakes ship
  pr_head=$(setup_squash_rebased_history "$case_dir" rebased-plus-unlanded)
  local_head=$(git -C "$case_dir/wt" rev-parse HEAD)
  printf '%s\n' \
    'pr=https://github.com/example/repo/pull/7' \
    "pr_head=$pr_head" >> "$case_dir/state/task-x1.meta"
  add_gh_pr_merged_for_head "$case_dir" "$pr_head"

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "squash-rebased-unlanded: teardown should refuse extra local commits that never landed"$'\n'"$(cat "$case_dir/stderr")"
  grep -q REFUSED "$case_dir/stderr" || fail "squash-rebased-unlanded: no REFUSED line in stderr"
  assert_refusal_retained_task_state "$case_dir" squash-rebased-unlanded "$local_head"
  pass "squash-merged rebased local still refuses a genuinely unlanded follow-up commit"
}

test_squash_merged_stale_local_refuses_when_forge_unreachable() {
  local case_dir rc pr_head local_head
  case_dir=$(make_case squash-stale-offline)
  write_meta "$case_dir" no-mistakes ship
  pr_head=$(setup_squash_rebased_history "$case_dir" stale)
  local_head=$(git -C "$case_dir/wt" rev-parse HEAD)
  printf '%s\n' \
    'pr=https://github.com/example/repo/pull/7' \
    "pr_head=$pr_head" >> "$case_dir/state/task-x1.meta"
  add_gh_axi_error "$case_dir"

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "squash-stale-offline: teardown should refuse when the forge is down and trees conflict"$'\n'"$(cat "$case_dir/stderr")"
  grep -q REFUSED "$case_dir/stderr" || fail "squash-stale-offline: no REFUSED line in stderr"
  assert_refusal_retained_task_state "$case_dir" squash-stale-offline "$local_head"
  pass "squash-merged stale local still refuses when the forge is unreachable"
}

test_pr_check_does_not_refresh_stale_pr_head() {
  local case_dir rc pr_head new_head count
  case_dir=$(make_case pr-check-stale)
  write_meta "$case_dir" no-mistakes ship
  wt_commit_file "$case_dir" feature.txt hello "add feature"
  pr_head=$(git -C "$case_dir/wt" rev-parse HEAD)
  add_gh_pr_merged_for_head "$case_dir" "$pr_head"

  FM_HOME="$case_dir/home" \
  FM_ROOT_OVERRIDE="$ROOT" \
  FM_STATE_OVERRIDE="$case_dir/state" \
  PATH="$case_dir/fakebin:$PATH" \
    "$PR_CHECK" task-x1 https://github.com/example/repo/pull/7 >/dev/null

  wt_commit_file "$case_dir" later.txt local-only "local follow-up"
  new_head=$(git -C "$case_dir/wt" rev-parse HEAD)

  FM_HOME="$case_dir/home" \
  FM_ROOT_OVERRIDE="$ROOT" \
  FM_STATE_OVERRIDE="$case_dir/state" \
  PATH="$case_dir/fakebin:$PATH" \
    "$PR_CHECK" task-x1 https://github.com/example/repo/pull/7 >/dev/null

  count=$(grep -c '^pr_head=' "$case_dir/state/task-x1.meta" || true)
  expect_code 1 "$count" "pr-check-stale: stale rerun should not append a second pr_head"
  ! grep -qxF "pr_head=$new_head" "$case_dir/state/task-x1.meta" \
    || fail "pr-check-stale: stale rerun recorded the later local HEAD"

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "pr-check-stale: teardown should refuse after a later local commit"
  grep -q REFUSED "$case_dir/stderr" || fail "pr-check-stale: no REFUSED line in stderr"
  pass "fm-pr-check does not refresh PR head after HEAD moves"
}

test_pr_check_records_remote_head_when_local_lags() {
  local case_dir local_head pr_head
  case_dir=$(make_case pr-check-local-lags)
  write_meta "$case_dir" no-mistakes ship
  wt_commit_file "$case_dir" feature.txt hello "add feature"
  local_head=$(git -C "$case_dir/wt" rev-parse HEAD)
  pr_head=$(commit_tree_from_wt_head "$case_dir" "$local_head" "no-mistakes follow-up")
  add_gh_pr_merged_for_head "$case_dir" "$pr_head"

  FM_HOME="$case_dir/home" \
  FM_ROOT_OVERRIDE="$ROOT" \
  FM_STATE_OVERRIDE="$case_dir/state" \
  PATH="$case_dir/fakebin:$PATH" \
    "$PR_CHECK" task-x1 https://github.com/example/repo/pull/7 >/dev/null

  grep -qxF "pr_head=$pr_head" "$case_dir/state/task-x1.meta" \
    || fail "pr-check-local-lags: did not record GitHub PR head"
  ! grep -qxF "pr_head=$local_head" "$case_dir/state/task-x1.meta" \
    || fail "pr-check-local-lags: recorded local HEAD instead of remote PR head"
  pass "fm-pr-check records the remote PR head when the local worktree lags"
}

# Exercise Git's capability/error boundary through the real teardown entry point.
# Only merge-tree is intercepted; history, fetches, and preservation checks are real.
test_content_fallback_git_capability_boundary() {
  local mode case_dir rc head
  for mode in unsupported contained conflict unlanded error; do
    case_dir=$(make_case "content-git-$mode")
    write_meta "$case_dir" no-mistakes ship
    wt_commit_file "$case_dir" feature.txt hello "add feature"
    case "$mode" in
      conflict) land_on_origin_main "$case_dir" feature.txt different ;;
      unlanded) ;;
      *) land_on_origin_main "$case_dir" feature.txt hello ;;
    esac
    head=$(git -C "$case_dir/wt" rev-parse HEAD)
    cat > "$case_dir/fakebin/git" <<'SH'
#!/usr/bin/env bash
args=("$@")
if [ "${1:-}" = -C ]; then shift 2; fi
if [ "${1:-}" = merge-tree ]; then
  printf '%s\n' "$*" >> "${FM_TEST_MERGE_TREE_LOG:?}"
  case "${FM_TEST_MERGE_TREE_MODE:?}" in
    unsupported)
      echo "error: unknown option 'write-tree'" >&2
      exit 129 ;;
    error)
      echo 'fatal: unable to read tree object' >&2
      exit 128 ;;
  esac
fi
exec "$REAL_GIT_FOR_TEST" "${args[@]}"
SH
    cat > "$case_dir/fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FM_TEST_TREEHOUSE_LOG:?}"
exit 0
SH
    chmod +x "$case_dir/fakebin/git" "$case_dir/fakebin/treehouse"

    set +e
    FM_TEST_MERGE_TREE_MODE="$mode" \
      FM_TEST_MERGE_TREE_LOG="$case_dir/merge-tree.log" \
      FM_TEST_TREEHOUSE_LOG="$case_dir/treehouse.log" \
      run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e

    grep -q -- 'merge-tree --write-tree' "$case_dir/merge-tree.log" \
      || fail "content-git-$mode: never attempted the containment proof"
    if [ "$mode" = contained ]; then
      expect_code 0 "$rc" "content-git-contained: supported containment should allow cleanup"
      assert_present "$case_dir/treehouse.log" "content-git-contained: cleanup never ran"
      assert_absent "$case_dir/state/task-x1.meta" "content-git-contained: task record survived cleanup"
      continue
    fi
    expect_code 1 "$rc" "content-git-$mode: teardown must refuse"
    assert_refusal_retained_task_state "$case_dir" "content-git-$mode" "$head"
    assert_absent "$case_dir/treehouse.log" "content-git-$mode: cleanup ran despite refusal"
    case "$mode" in
      unsupported|error)
        grep -q 'content-landed proof unavailable' "$case_dir/stderr" \
          || fail "content-git-$mode: unavailable proof was reported as unlanded work"
        ! grep -q 'not landed' "$case_dir/stderr" \
          || fail "content-git-$mode: unavailable proof still claims work is not landed"
        if [ "$mode" = unsupported ]; then
          grep -q -- 'merge-tree --write-tree.*Git 2.38' "$case_dir/stderr" \
            || fail 'content-git-unsupported: missing capability and Git requirement were not named'
        else
          grep -q 'Git exit 128' "$case_dir/stderr" \
            || fail 'content-git-error: unrelated Git failure was not identified'
          ! grep -q 'Git 2.38' "$case_dir/stderr" \
            || fail 'content-git-error: unrelated failure was mislabeled as old Git'
        fi
        ;;
      *)
        grep -q 'not landed' "$case_dir/stderr" \
          || fail "content-git-$mode: genuine unlanded-work refusal changed"
        ! grep -q 'proof unavailable' "$case_dir/stderr" \
          || fail "content-git-$mode: supported Git was reported as unavailable"
        ;;
    esac
  done
  pass 'content fallback distinguishes unavailable Git proof, containment, conflicts, and unlanded content'
}

test_content_in_default_fallback_allows() {
  local case_dir rc
  case_dir=$(make_case content-landed)
  write_meta "$case_dir" no-mistakes ship
  # No pr= recorded and the default gh-axi mock reports no PR, so the merged-PR path
  # cannot fire and the content check must carry it. The branch adds feature.txt, and
  # the same net change has independently landed on origin/main via a squash commit.
  wt_commit_file "$case_dir" feature.txt hello "add feature"
  land_on_origin_main "$case_dir" feature.txt hello
  cat > "$case_dir/fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" > "${FM_TEST_TREEHOUSE_LOG:?}"
exit 0
SH
  chmod +x "$case_dir/fakebin/treehouse"

  set +e
  FM_TEST_TREEHOUSE_LOG="$case_dir/treehouse.log" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "content-landed: teardown should succeed when content is already in the default branch"
  ! grep -q REFUSED "$case_dir/stderr" || fail "content-landed: teardown printed a REFUSED line"
  assert_present "$case_dir/treehouse.log" \
    "content-landed: teardown never reached destructive worktree cleanup"
  assert_absent "$case_dir/state/task-x1.meta" \
    "content-landed: teardown left task metadata after destructive cleanup"
  pass "worktree whose content already landed in the default branch is torn down (content fallback)"
}

# A task recording base_branch= landed when its content reached that branch, not
# the default branch: a squash merge into the base branch is the landing.
test_content_fallback_uses_recorded_base_branch() {
  local case_dir rc landed tmp
  for landed in base default; do
    case_dir=$(make_case "content-base-$landed")
    write_meta "$case_dir" direct-PR ship
    printf 'base_branch=feature/hub\n' >> "$case_dir/state/task-x1.meta"
    tmp="$case_dir/_hub"
    git clone -q "$case_dir/origin.git" "$tmp"
    git -C "$tmp" push -q origin HEAD:refs/heads/feature/hub
    rm -rf "$tmp"
    wt_commit_file "$case_dir" feature.txt hello "add feature"
    if [ "$landed" = base ]; then
      tmp="$case_dir/_land"
      git clone -q "$case_dir/origin.git" "$tmp"
      git -C "$tmp" checkout -q feature/hub
      printf 'hello\n' > "$tmp/feature.txt"
      git -C "$tmp" add feature.txt
      git -C "$tmp" -c user.email=t@t -c user.name=t commit -q -m "squash feature.txt"
      git -C "$tmp" push -q origin HEAD:feature/hub
      rm -rf "$tmp"
    else
      land_on_origin_main "$case_dir" feature.txt hello
    fi
    cat > "$case_dir/fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
exit 0
SH
    chmod +x "$case_dir/fakebin/treehouse"

    set +e
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e
    if [ "$landed" = base ]; then
      expect_code 0 "$rc" "content-base: content squashed into the recorded base branch should count as landed"
      assert_absent "$case_dir/state/task-x1.meta" "content-base: teardown kept the record of landed work"
    else
      [ "$rc" -ne 0 ] || fail "content-base: content only on the default branch passed for a task based on feature/hub"
      assert_present "$case_dir/state/task-x1.meta" "content-base: a refused teardown removed the task record"
    fi
  done
  pass "the content-landed fallback checks a task's recorded base branch, not the default branch"
}

test_content_fallback_refreshes_stale_origin_ref() {
  local case_dir rc
  case_dir=$(make_case content-stale-ref)
  write_meta "$case_dir" no-mistakes ship
  wt_commit_file "$case_dir" feature.txt hello "add feature"
  git -C "$case_dir/project" config --unset-all remote.origin.fetch
  git -C "$case_dir/project" config --add remote.origin.fetch '+refs/heads/not-main:refs/remotes/origin/not-main'
  land_on_origin_main "$case_dir" feature.txt hello

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "content-stale-ref: teardown should use the freshly fetched default branch"
  ! grep -q REFUSED "$case_dir/stderr" || fail "content-stale-ref: teardown printed a REFUSED line"
  pass "content fallback refreshes origin default before comparing trees"
}

test_dirty_worktree_refuses() {
  local case_dir rc pr_head
  case_dir=$(make_case dirty-wt)
  write_meta "$case_dir" no-mistakes ship
  printf '%s\n' 'pr=https://github.com/example/repo/pull/7' >> "$case_dir/state/task-x1.meta"
  # The committed work has fully landed (merged PR + content in default), but an
  # uncommitted edit remains. Dirtiness must refuse regardless: the reset would
  # discard those changes.
  wt_commit_file "$case_dir" feature.txt hello "add feature"
  land_on_origin_main "$case_dir" feature.txt hello
  pr_head=$(git -C "$case_dir/wt" rev-parse HEAD)
  add_gh_pr_merged_for_head "$case_dir" "$pr_head"
  printf '%s\n' "uncommitted edit" > "$case_dir/wt/feature.txt"

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "dirty-wt: teardown should refuse a dirty worktree even when the committed work has landed"
  grep -q REFUSED "$case_dir/stderr" || fail "dirty-wt: no REFUSED line in stderr"
  grep -q "uncommitted changes" "$case_dir/stderr" || fail "dirty-wt: refusal did not cite uncommitted changes"
  pass "dirty worktree is refused even when its committed work has landed (dirty always wins)"
}

test_hidden_untracked_work_refuses_before_return() {
  local case_dir rc head state
  for state in dirty clean; do
    case_dir=$(make_case "hidden-untracked-$state")
    write_meta "$case_dir" no-mistakes ship
    git -C "$case_dir/wt" config status.showUntrackedFiles no
    head=$(git -C "$case_dir/wt" rev-parse HEAD)
    cp "$case_dir/state/task-x1.meta" "$case_dir/meta-before"
    cat > "$case_dir/fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = return ]; then
  printf '%s\n' return >> "$FM_STATE_OVERRIDE/returned"
fi
exit 0
SH
    if [ "$state" = dirty ]; then
      mkdir "$case_dir/wt/new directory"
      printf '%s\n' 'unadded work' > "$case_dir/wt/new directory/newfile.txt"
      [ -z "$(git -C "$case_dir/wt" status --porcelain)" ] \
        || fail "hidden-untracked: fixture did not hide the unadded file"
    fi

    rc=0
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    if [ "$state" = dirty ]; then
      expect_code 1 "$rc" "hidden-untracked: teardown must refuse hidden unadded work"
      assert_grep 'REFUSED: worktree' "$case_dir/stderr" "hidden-untracked: no refusal"
      assert_grep 'uncommitted changes' "$case_dir/stderr" "hidden-untracked: no dirty-state diagnostic"
      assert_grep 'new directory/newfile.txt' "$case_dir/stderr" "hidden-untracked: unadded path not named"
      assert_absent "$case_dir/state/returned" "hidden-untracked: pool return ran before refusal"
      assert_refusal_retained_task_state "$case_dir" hidden-untracked "$head"
      cmp -s "$case_dir/meta-before" "$case_dir/state/task-x1.meta" \
        || fail "hidden-untracked: refusal changed task metadata"
      [ "$(cat "$case_dir/wt/new directory/newfile.txt")" = 'unadded work' ] \
        || fail "hidden-untracked: refusal changed or erased unadded work"
    else
      expect_code 0 "$rc" "hidden-untracked: clean control should complete teardown"
      assert_grep 'return' "$case_dir/state/returned" "hidden-untracked: clean control never reached pool return"
      assert_absent "$case_dir/state/task-x1.meta" "hidden-untracked: clean control kept task metadata"
    fi
  done
  pass "hidden untracked work is refused before return while a clean control returns"
}

test_untracked_only_refusal_diagnostic() {
  assert_dirty_diagnostic untracked no-mistakes
  assert_dirty_diagnostic untracked local-only
}

test_tracked_edit_refusal_diagnostic() {
  assert_dirty_diagnostic tracked no-mistakes
  assert_dirty_diagnostic tracked local-only
}

test_mixed_refusal_diagnostic() {
  assert_dirty_diagnostic mixed no-mistakes
  assert_dirty_diagnostic mixed local-only
}

test_scout_nested_clone_returns_with_no_untracked_entries() {
  local case_dir wt rc
  case_dir=$(make_case scout-nested-clean)
  wt="$case_dir/wt"
  write_meta "$case_dir" no-mistakes scout
  prepare_scout_teardown "$case_dir"
  seed_nested_clone_and_scratch "$case_dir" "$wt"
  add_treehouse_clean_fd "$case_dir"

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "scout-nested-clean: teardown should return the scratch copy"
  [ -z "$(git -C "$wt" status --porcelain --untracked-files=all)" ] \
    || fail "scout-nested-clean: untracked entries remain: $(git -C "$wt" status --porcelain --untracked-files=all)"
  assert_absent "$wt/scratch-clone" "scout-nested-clean: nested clone survived return"
  assert_absent "$wt/scratch.txt" "scout-nested-clean: scratch file survived return"
  pass "scout copy with a nested clone and a scratch file returns with no untracked entries"
}

test_local_only_force_overrides_unpushed() {
  local case_dir rc
  case_dir=$(make_case force-override)
  write_meta "$case_dir" local-only ship
  wt_commit "$case_dir" "unpushed work"

  set +e
  run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "force-override: --force should bypass the unpushed-work check"
  ! grep -q REFUSED "$case_dir/stderr" || fail "force-override: REFUSED printed despite --force"
  pass "local-only worktree with unpushed work is torn down under --force (escape hatch)"
}

# Registering a PR inside a secondmate home publishes the child's ready line
# with the canonical URL on the parent channel from fm-pr-check itself, once;
# a main home publishes nothing.
test_secondmate_pr_registration_publishes_ready_line() {
  local case_dir pr_head channel url
  url=https://github.com/example/repo/pull/7
  case_dir=$(make_case mate-pr-ready)
  configure_secondmate_home "$case_dir" local "$case_dir/parent"
  mkdir -p "$case_dir/parent/state"
  channel="$case_dir/parent/state/mate-x.status"
  write_meta "$case_dir" no-mistakes ship
  wt_commit_file "$case_dir" feature.txt hello "add feature"
  pr_head=$(git -C "$case_dir/wt" rev-parse HEAD)
  add_gh_pr_merged_for_head "$case_dir" "$pr_head"

  FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$ROOT" FM_STATE_OVERRIDE="$case_dir/state" \
    PATH="$case_dir/fakebin:$PATH" "$PR_CHECK" task-x1 "$url" > "$case_dir/pr-check.out" 2> "$case_dir/pr-check.err" \
    || fail "mate-pr-ready: fm-pr-check failed: $(cat "$case_dir/pr-check.err")"
  grep -q '^armed:' "$case_dir/pr-check.out" || fail "mate-pr-ready: poll was not armed"
  assert_grep "done [key=child-pr-task-x1]: child task-x1 PR ready: $url mode=no-mistakes" <(sed -E 's/ \[at=[0-9]+\]( \[for=[a-z]+\])?( \[class=[a-z]+\])?//' "$channel") \
    "mate-pr-ready: the ready line did not reach the parent channel"
  ! grep -q '^actionable:' "$case_dir/pr-check.err" \
    || fail "mate-pr-ready: registration reported a channel problem: $(cat "$case_dir/pr-check.err")"
  FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$ROOT" FM_STATE_OVERRIDE="$case_dir/state" \
    PATH="$case_dir/fakebin:$PATH" "$PR_CHECK" task-x1 "$url" >/dev/null 2>&1 \
    || fail "mate-pr-ready: re-registration failed"
  [ "$(grep -c 'child-pr-task-x1' "$channel")" -eq 1 ] \
    || fail "mate-pr-ready: re-registration duplicated the ready line"

  case_dir=$(make_case main-pr-ready)
  write_meta "$case_dir" no-mistakes ship
  wt_commit_file "$case_dir" feature.txt hello "add feature"
  add_gh_pr_merged_for_head "$case_dir" "$(git -C "$case_dir/wt" rev-parse HEAD)"
  FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$case_dir" FM_STATE_OVERRIDE="$case_dir/state" \
    FM_DATA_OVERRIDE="$case_dir/data" \
    PATH="$case_dir/fakebin:$PATH" "$PR_CHECK" task-x1 "$url" >/dev/null 2> "$case_dir/pr-check.err" \
    || fail "main-pr-ready: fm-pr-check failed"
  ! grep -q '^actionable:' "$case_dir/pr-check.err" \
    || fail "main-pr-ready: a main home reported a channel problem"
  [ ! -e "$case_dir/state/parent-replies.status" ] || fail "main-pr-ready: a main home wrote a parent reply"
  pass "fm-pr-check publishes the PR-ready line on a secondmate's parent channel once"
}

# With config/ready-after-green present, registering a no-mistakes PR in a
# secondmate home withholds the ready line until the child's own status holds
# the checks-green report for that exact PR; without the flag it publishes at
# registration as before.
test_secondmate_pr_ready_line_waits_for_green_when_opted_in() {
  local case_dir channel url other pr_head
  url=https://github.com/example/repo/pull/7
  other=https://github.com/example/repo/pull/8
  case_dir=$(make_case mate-pr-ready-green)
  configure_secondmate_home "$case_dir" local "$case_dir/parent"
  mkdir -p "$case_dir/parent/state" "$case_dir/home/config"
  channel="$case_dir/parent/state/mate-x.status"
  write_meta "$case_dir" no-mistakes ship
  wt_commit_file "$case_dir" feature.txt hello "add feature"
  pr_head=$(git -C "$case_dir/wt" rev-parse HEAD)
  add_gh_pr_merged_for_head "$case_dir" "$pr_head"
  run() {
    FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$ROOT" FM_STATE_OVERRIDE="$case_dir/state" \
      PATH="$case_dir/fakebin:$PATH" "$PR_CHECK" task-x1 "$url" > "$case_dir/pr-check.out" 2> "$case_dir/pr-check.err" \
      || fail "mate-pr-ready-green: fm-pr-check failed: $(cat "$case_dir/pr-check.err")"
  }

  : > "$case_dir/home/config/ready-after-green"
  printf 'working [at=1]: waiting for CI on %s\n' "$url" > "$case_dir/state/task-x1.status"
  run
  grep -q '^armed:' "$case_dir/pr-check.out" || fail "mate-pr-ready-green: the poll was not armed while checks were pending"
  [ ! -e "$channel" ] || ! grep -q 'child-pr-task-x1' "$channel" \
    || fail "mate-pr-ready-green: the ready line was published before the checks-green report"
  ! grep -q '^actionable:' "$case_dir/pr-check.err" \
    || fail "mate-pr-ready-green: a withheld ready line was reported as a channel problem"

  printf 'done [at=2]: PR %s checks green\n' "$other" >> "$case_dir/state/task-x1.status"
  run
  [ ! -e "$channel" ] || ! grep -q 'child-pr-task-x1' "$channel" \
    || fail "mate-pr-ready-green: another PR's checks-green report released this PR's ready line"

  printf 'done [at=3]: PR %s checks green\n' "$url" >> "$case_dir/state/task-x1.status"
  run
  assert_grep "done [key=child-pr-task-x1]: child task-x1 PR ready: $url mode=no-mistakes" <(sed -E 's/ \[at=[0-9]+\]( \[for=[a-z]+\])?( \[class=[a-z]+\])?//' "$channel") \
    "mate-pr-ready-green: the ready line did not follow the checks-green report"

  rm -f "$channel" "$case_dir/home/config/ready-after-green"
  printf 'working [at=4]: waiting for CI on %s\n' "$url" > "$case_dir/state/task-x1.status"
  run
  assert_grep "done [key=child-pr-task-x1]: child task-x1 PR ready: $url mode=no-mistakes" <(sed -E 's/ \[at=[0-9]+\]( \[for=[a-z]+\])?( \[class=[a-z]+\])?//' "$channel") \
    "mate-pr-ready-green: without the flag the ready line left its registration-time behavior"
  ! grep -q 'for=none' "$channel" || fail "mate-pr-ready-green: a PR the parent's captain must approve was tagged as progress"

  rm -f "$channel"
  sed 's/^yolo=.*/yolo=on/' "$case_dir/state/task-x1.meta" > "$case_dir/meta.new"
  grep -q '^yolo=on$' "$case_dir/meta.new" || printf 'yolo=on\n' >> "$case_dir/meta.new"
  mv "$case_dir/meta.new" "$case_dir/state/task-x1.meta"
  run
  assert_grep "done [key=child-pr-task-x1] [for=none] [class=progress]" "$channel" \
    "mate-pr-ready-green: a PR this home lands itself was not tagged as progress"
  pass "fm-pr-check withholds the PR-ready line until checks are green when config/ready-after-green is present"
}

# The checks-green report is read as bin/fm-crew-state.sh reads it: a note
# that names this PR and reports checks green releases the ready line even
# with text around the report, while one naming a PR whose number merely
# starts with this PR's number does not.
test_secondmate_pr_ready_line_follows_green_report_with_trailing_text() {
  local case_dir channel url pr_head
  url=https://github.com/example/repo/pull/7
  case_dir=$(make_case mate-pr-ready-green-text)
  configure_secondmate_home "$case_dir" local "$case_dir/parent"
  mkdir -p "$case_dir/parent/state" "$case_dir/home/config"
  channel="$case_dir/parent/state/mate-x.status"
  write_meta "$case_dir" no-mistakes ship
  wt_commit_file "$case_dir" feature.txt hello "add feature"
  pr_head=$(git -C "$case_dir/wt" rev-parse HEAD)
  add_gh_pr_merged_for_head "$case_dir" "$pr_head"
  : > "$case_dir/home/config/ready-after-green"
  run() {
    FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$ROOT" FM_STATE_OVERRIDE="$case_dir/state" \
      PATH="$case_dir/fakebin:$PATH" "$PR_CHECK" task-x1 "$url" > "$case_dir/pr-check.out" 2> "$case_dir/pr-check.err" \
      || fail "mate-pr-ready-green-text: fm-pr-check failed: $(cat "$case_dir/pr-check.err")"
  }

  printf 'done [at=1]: PR %s0 checks green, held for captain merge\n' "$url" > "$case_dir/state/task-x1.status"
  run
  [ ! -e "$channel" ] || ! grep -q 'child-pr-task-x1' "$channel" \
    || fail "mate-pr-ready-green-text: a report naming PR 70 released PR 7's ready line"

  printf 'done [at=2]: PR %s checks green, held for captain merge.\n' "$url" >> "$case_dir/state/task-x1.status"
  run
  assert_grep "done [key=child-pr-task-x1]: child task-x1 PR ready: $url mode=no-mistakes" <(sed -E 's/ \[at=[0-9]+\]( \[for=[a-z]+\])?( \[class=[a-z]+\])?//' "$channel") \
    "mate-pr-ready-green-text: a checks-green report with trailing text did not release the ready line"
  ! grep -q '^actionable:' "$case_dir/pr-check.err" \
    || fail "mate-pr-ready-green-text: the released ready line was reported as a channel problem"
  pass "fm-pr-check releases the PR-ready line on a checks-green report that carries surrounding text"
}

# Tearing a child down inside a secondmate home delivers the child's final
# ledger line to the parent before the record goes, and refuses (retaining
# every record) while the parent channel cannot be written; a rerun after the
# repair delivers and completes.
test_secondmate_home_teardown_delivers_final_line_or_refuses() {
  local case_dir rc channel wt_head err seq generation

  case_dir=$(make_case mate-teardown-delivers)
  configure_secondmate_home "$case_dir" local "$case_dir/parent"
  mkdir -p "$case_dir/parent/state"
  channel="$case_dir/parent/state/mate-x.status"
  write_meta "$case_dir" local-only ship
  wt_commit "$case_dir" "merged work"
  wt_head=$(git -C "$case_dir/wt" rev-parse HEAD)
  git -C "$case_dir/project" update-ref refs/heads/main "$wt_head"
  printf 'working: shipping\ndone: PR https://github.com/example/repo/pull/9 checks green\n' \
    > "$case_dir/state/task-x1.status"
  set +e
  FM_HOME="$case_dir/home" run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 0 "$rc" "mate-teardown-delivers: teardown should succeed: $(cat "$case_dir/stderr")"
  sed -E 's/ \[at=[0-9]+\]( \[for=[a-z]+\])?( \[class=[a-z]+\])?//' "$channel" | grep -Eq '^done \[key=child-outcome-task-x1-done-[0-9a-f]{8}\]: child task-x1 done: PR https://github.com/example/repo/pull/9 checks green pr=https://github.com/example/repo/pull/9 mode=local-only$' \
    || fail "mate-teardown-delivers: the final ledger line did not reach the parent: $(cat "$channel" 2>/dev/null)"
  [ ! -e "$case_dir/state/task-x1.meta" ] || fail "mate-teardown-delivers: teardown left the task record"

  case_dir=$(make_case mate-teardown-refuses)
  configure_secondmate_home "$case_dir" local "$case_dir/parent"
  # The channel path is occupied by a directory, so no line can be appended.
  mkdir -p "$case_dir/parent/state/mate-x.status"
  channel="$case_dir/parent/state/mate-x.status"
  write_meta "$case_dir" local-only ship
  mkdir -p "$case_dir/tasktmp"
  printf '!\n' > "$case_dir/state/task-x1.grok-turnend-token"
  printf '!\n' > "$case_dir/state/task-x1.kimi-turnend-token"
  printf 'tasktmp=%s\n' "$case_dir/tasktmp" >> "$case_dir/state/task-x1.meta"
  wt_commit "$case_dir" "merged work"
  wt_head=$(git -C "$case_dir/wt" rev-parse HEAD)
  git -C "$case_dir/project" update-ref refs/heads/main "$wt_head"
  printf 'done: PR https://github.com/example/repo/pull/9 checks green\n' > "$case_dir/state/task-x1.status"
  set +e
  FM_HOME="$case_dir/home" run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "mate-teardown-refuses: teardown proceeded with an undelivered final line"
  grep -q 'has not reached the parent channel' "$case_dir/stderr" \
    || fail "mate-teardown-refuses: refusal did not name the parent channel: $(cat "$case_dir/stderr")"
  [ -f "$case_dir/state/task-x1.meta" ] && [ -f "$case_dir/state/task-x1.status" ] \
    || fail "mate-teardown-refuses: refusal did not retain the task records"
  [ -f "$case_dir/state/task-x1.grok-turnend-token" ] \
    && [ -f "$case_dir/state/task-x1.kimi-turnend-token" ] \
    && [ -d "$case_dir/tasktmp" ] \
    || fail "mate-teardown-refuses: refusal removed endpoint records before parent delivery"
  rmdir "$channel"
  err=$(FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/state" \
    "$ROOT/bin/fm-wake-drain.sh" 2>&1 >/dev/null)
  seq=$(printf '%s\n' "$err" | sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation .*/\1/p')
  generation=$(printf '%s\n' "$err" | sed -n 's/^WAKE_ACK_REQUIRED:.*--recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p')
  [ -z "$seq" ] || FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/state" \
    "$ROOT/bin/fm-wake-drain.sh" --ack-through "$seq" --recovery-generation "$generation" >/dev/null
  set +e
  FM_HOME="$case_dir/home" run_teardown "$case_dir" > "$case_dir/stdout2" 2> "$case_dir/stderr2"
  rc=$?
  set -e
  expect_code 0 "$rc" "mate-teardown-refuses: rerun after repair should succeed: $(cat "$case_dir/stderr2")"
  sed -E 's/ \[at=[0-9]+\]( \[for=[a-z]+\])?( \[class=[a-z]+\])?//' "$channel" | grep -Eq '^done \[key=child-outcome-task-x1-done-[0-9a-f]{8}\]: child task-x1 done: PR https://github.com/example/repo/pull/9 checks green' \
    || fail "mate-teardown-refuses: the rerun did not deliver the final line"
  [ ! -e "$case_dir/state/task-x1.meta" ] || fail "mate-teardown-refuses: rerun left the task record"
  pass "a secondmate home's teardown delivers the child's final line or refuses until it can"
}

test_teardown_fleet_sync_runs_guard_without_test_seam_skip() {
  local case_dir rc
  # Case 1: with FM_TEST_SEAM=1 and FM_GUARD_DONE=0, teardown must not prefix
  # FM_GUARD_DONE=1 onto fm-fleet-sync.sh, so fleet-sync runs fm-guard.sh.
  case_dir=$(make_case guard-no-prefix)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  prepare_teardown_source_copy "$case_dir"
  rm -f "$case_dir/test-root/bin/fm-guard.sh"
  cat > "$case_dir/test-root/bin/fm-guard.sh" <<SH
#!/usr/bin/env bash
printf 'FM_GUARD_DONE=%s\n' "\${FM_GUARD_DONE:-unset}" >> "$case_dir/guard.log"
SH
  chmod +x "$case_dir/test-root/bin/fm-guard.sh"
  : > "$case_dir/guard.log"

  set +e
  FM_HOME="$case_dir/home" \
  FM_ROOT_OVERRIDE="$case_dir/test-root" \
  FM_STATE_OVERRIDE="$case_dir/state" \
  FM_DATA_OVERRIDE="$case_dir/data" \
  FM_CONFIG_OVERRIDE="$case_dir/config" \
  FM_TEST_HARNESS=unknown \
  FM_SUPERVISION_MODEL=persistent \
  FM_TEARDOWN_GUARD_DONE=1 \
  FM_TEST_SEAM=1 \
  FM_GUARD_DONE=0 \
  FM_TEST_SKIP_HOME_SUMMARY=1 \
  PATH="$case_dir/fakebin:$PATH" \
    "$case_dir/test-root/bin/fm-teardown.sh" task-x1 > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "guard-no-prefix: teardown should succeed: $(cat "$case_dir/stderr")"
  grep -qx 'FM_GUARD_DONE=0' "$case_dir/guard.log" \
    || fail "guard-no-prefix: teardown suppressed fleet-sync's fm-guard run ($(cat "$case_dir/guard.log"))"

  # Case 2: outside FM_TEST_SEAM, even an inherited FM_GUARD_DONE=1 must not
  # stop teardown's fleet-sync from running fm-guard.sh.
  case_dir=$(make_case guard-prod)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  prepare_teardown_source_copy "$case_dir"
  rm -f "$case_dir/test-root/bin/fm-guard.sh"
  cat > "$case_dir/test-root/bin/fm-guard.sh" <<SH
#!/usr/bin/env bash
printf 'FM_GUARD_DONE=%s\n' "\${FM_GUARD_DONE:-unset}" >> "$case_dir/guard.log"
SH
  chmod +x "$case_dir/test-root/bin/fm-guard.sh"
  : > "$case_dir/guard.log"

  set +e
  env -u FM_TEST_SEAM \
    FM_HOME="$case_dir/home" \
    FM_ROOT_OVERRIDE="$case_dir/test-root" \
    FM_STATE_OVERRIDE="$case_dir/state" \
    FM_DATA_OVERRIDE="$case_dir/data" \
    FM_CONFIG_OVERRIDE="$case_dir/config" \
    FM_SUPERVISION_MODEL=persistent \
    FM_TEARDOWN_GUARD_DONE=1 \
    FM_GUARD_DONE=1 \
    FM_TEST_SKIP_HOME_SUMMARY=1 \
    PATH="$case_dir/fakebin:$PATH" \
    "$case_dir/test-root/bin/fm-teardown.sh" task-x1 > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "guard-prod: teardown should succeed: $(cat "$case_dir/stderr")"
  grep -qx 'FM_GUARD_DONE=1' "$case_dir/guard.log" \
    || fail "guard-prod: inherited FM_GUARD_DONE=1 without FM_TEST_SEAM suppressed fleet-sync's fm-guard ($(cat "$case_dir/guard.log"))"

  pass "teardown's fleet-sync runs fm-guard without FM_TEST_SEAM=1 + FM_GUARD_DONE=1"
}

test_hidden_untracked_work_refuses_before_return
test_content_fallback_git_capability_boundary
test_local_only_fork_remote_allows
test_teardown_closes_the_backlog_item_itself
test_teardown_closes_a_gerrit_task_with_its_change_url_as_a_note
test_teardown_closes_a_gitlab_task_with_its_merge_request_url_as_a_note
test_teardown_manual_backend_leaves_the_backlog_to_the_operator
test_local_only_truly_unpushed_refuses
test_local_only_merged_to_local_main_allows
test_local_only_landed_check_uses_recorded_base_branch
test_teardown_leaves_the_merge_cleanup_request_to_its_cleanup
test_landed_on_other_origin_branch_with_stale_refs_allows
test_refresh_failure_does_not_read_as_landed
test_refreshed_refs_still_refuse_unreachable_commits
test_uncommitted_work_refuses_even_when_commits_landed
test_edit_saved_during_refresh_refuses
test_no_remote_project_refuses_without_fetching
test_refresh_never_prunes_a_dropped_branch
test_reachable_work_needs_no_fetch
test_hung_fetch_is_bounded_and_refuses
test_gate_remote_is_not_refreshed_into_landed
test_no_mistakes_origin_remote_allows
test_no_mistakes_truly_unpushed_refuses
test_no_mistakes_mirror_only_branch_refuses
test_local_only_force_overrides_unpushed
test_secondmate_pr_registration_publishes_ready_line
test_secondmate_pr_ready_line_waits_for_green_when_opted_in
test_secondmate_pr_ready_line_follows_green_report_with_trailing_text
test_secondmate_home_teardown_delivers_final_line_or_refuses
test_squash_merged_branch_deleted_allows
test_squash_merged_pr_allows_when_head_ancestor_of_pr_head
test_no_pr_recorded_discovers_merged_pr_by_branch_allows
test_squash_merged_pr_allows_replayed_unpushed_patch
test_merged_pr_patch_matching_preserves_indentation
test_merged_pr_with_later_local_commit_refuses
test_squash_merged_rebased_branch_allows
test_squash_merged_forgejo_pr_allows_when_main_moved_on
test_squash_merged_gitlab_mr_allows_when_main_moved_on
test_squash_merged_same_file_different_content_refuses
test_squash_merged_rebased_local_with_unlanded_commit_refuses
test_squash_merged_stale_local_refuses_when_forge_unreachable
test_pr_check_does_not_refresh_stale_pr_head
test_pr_check_records_remote_head_when_local_lags
test_content_in_default_fallback_allows
test_content_fallback_uses_recorded_base_branch
test_content_fallback_refreshes_stale_origin_ref
test_dirty_worktree_refuses
test_untracked_only_refusal_diagnostic
test_tracked_edit_refusal_diagnostic
test_mixed_refusal_diagnostic
test_scout_nested_clone_returns_with_no_untracked_entries
test_teardown_fleet_sync_runs_guard_without_test_seam_skip
