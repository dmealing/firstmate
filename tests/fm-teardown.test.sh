#!/usr/bin/env bash
# Tests for bin/fm-teardown.sh's landed-work safety and stale-lock recovery.
#
# The check refuses to tear down a worktree whose work has not LANDED, because
# treehouse return hard-resets the worktree. "Landed" means reachable from a remote
# OR - for a normal ship task whose commits are not so reachable - its PR is merged
# and GitHub reports a PR head that contains the current local work, or its content
# is already in the up-to-date default branch.
#
# The rest of this matrix, with --keep-branch and the validated-PR landed proof,
# lives in tests/fm-teardown-keep-branch.test.sh. Shared fixtures live in
# tests/teardown-helpers.sh.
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

test_teardown_missing_busy_sidecar_completes() {
  local case_dir gen rc
  case_dir=$(make_case missing-busy-sidecar)
  write_meta "$case_dir" local-only ship
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$case_dir/state" task-x1)
  printf 'busy_gen=%s\n' "$gen" >> "$case_dir/state/task-x1.meta"
  rm -f "$case_dir/state/task-x1.busy-gen"

  set +e
  run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "missing-busy-sidecar: teardown should treat the incarnation as already retired"
  assert_absent "$case_dir/state/task-x1.busy-state" \
    "missing-busy-sidecar: teardown left the orphan busy record"
  assert_absent "$case_dir/state/task-x1.meta" \
    "missing-busy-sidecar: teardown remained incomplete"
  pass "teardown completes when an exact busy-state sidecar is already absent"
}

test_teardown_removes_opencode_busy_plugin_on_pool_return() {
  local case_dir rc plugin
  case_dir=$(make_case opencode-busy-wiring)
  write_meta "$case_dir" local-only ship
  printf 'harness=opencode\n' >> "$case_dir/state/task-x1.meta"
  # Keep scratch cleanup from removing the file independently of hook retirement.
  printf '.opencode/\n' >> "$(git -C "$case_dir/wt" rev-parse --git-path info/exclude)"
  plugin="$case_dir/wt/.opencode/plugins/fm-busy-state.js"
  mkdir -p "$(dirname "$plugin")"
  printf 'prior busy plugin\n' > "$plugin"
  rc=0
  run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "opencode-busy-wiring: teardown should succeed ($(cat "$case_dir/stderr"))"
  # Like the Orca and child returns, the pool return removes firstmate's own busy
  # plugin so a reused slot cannot fire busy events for a dead task.
  assert_absent "$plugin" "opencode-busy-wiring: pool return must remove firstmate's busy plugin"
  pass "teardown removes opencode's busy plugin from the returned pool worktree"
}

test_teardown_retires_polytoken_wiring_on_pool_return() {
  local case_dir rc
  case_dir=$(make_case polytoken-wiring)
  write_meta "$case_dir" local-only ship
  printf 'harness=polytoken\n' >> "$case_dir/state/task-x1.meta"
  seed_polytoken_wiring "$case_dir"
  rc=0
  run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "polytoken-wiring: teardown should succeed ($(cat "$case_dir/stderr"))"
  assert_absent "$case_dir/wt/.polytoken/hooks.json" \
    "polytoken-wiring: the generated hook layer survived pool return"
  assert_absent "$case_dir/wt/.polytoken/facets/firstmate-worker.md" \
    "polytoken-wiring: the generated worker facet survived pool return"
  pass "teardown retires a polytoken task's generated worktree wiring on pool return"
}

test_teardown_preserves_tracked_polytoken_layer() {
  local case_dir rc
  case_dir=$(make_case polytoken-tracked)
  write_meta "$case_dir" local-only ship
  printf 'harness=polytoken\n' >> "$case_dir/state/task-x1.meta"
  seed_polytoken_wiring "$case_dir"
  git -C "$case_dir/wt" add -f .polytoken/hooks.json
  git -C "$case_dir/wt" -c user.email=t@t -c user.name=t commit -q -m "project hook layer"
  rc=0
  run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "polytoken-tracked: teardown should succeed ($(cat "$case_dir/stderr"))"
  [ -f "$case_dir/wt/.polytoken/hooks.json" ] \
    || fail "polytoken-tracked: teardown deleted the project's tracked hook layer"
  assert_absent "$case_dir/wt/.polytoken/facets/firstmate-worker.md" \
    "polytoken-tracked: the untracked generated facet survived pool return"
  pass "teardown never deletes a tracked .polytoken hook layer"
}

test_teardown_preserves_ignored_project_polytoken_layer() {
  local case_dir rc
  case_dir=$(make_case polytoken-project-own)
  # Scratch/--force cleanup deliberately discards non-ignored untracked
  # files. An ignored project layer isolates the adapter ownership check.
  printf '.polytoken/\n' >> "$(git -C "$case_dir/wt" rev-parse --git-path info/exclude)"
  write_meta "$case_dir" local-only ship
  printf 'harness=polytoken\n' >> "$case_dir/state/task-x1.meta"
  mkdir -p "$case_dir/wt/.polytoken"
  printf '[{"name":"project-own","event":"stop","handler":{"bash":"/bin/true"}}]\n' \
    > "$case_dir/wt/.polytoken/hooks.json"
  rc=0
  run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "polytoken-project-own: teardown should succeed ($(cat "$case_dir/stderr"))"
  assert_contains "$(cat "$case_dir/wt/.polytoken/hooks.json" 2>/dev/null)" "project-own" \
    "polytoken-project-own: teardown deleted a hook layer firstmate did not generate"
  pass "teardown never deletes a .polytoken hook layer firstmate did not generate"
}

test_teardown_leaves_polytoken_layer_for_other_harnesses() {
  local case_dir rc
  case_dir=$(make_case polytoken-other-harness)
  # Scratch/--force cleanup deliberately discards non-ignored untracked
  # files. An ignored project layer isolates the adapter ownership check.
  printf '.polytoken/\n' >> "$(git -C "$case_dir/wt" rev-parse --git-path info/exclude)"
  write_meta "$case_dir" local-only ship
  printf 'harness=claude\n' >> "$case_dir/state/task-x1.meta"
  seed_polytoken_wiring "$case_dir"
  rc=0
  run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "polytoken-other-harness: teardown should succeed ($(cat "$case_dir/stderr"))"
  [ -f "$case_dir/wt/.polytoken/hooks.json" ] \
    || fail "polytoken-other-harness: a non-polytoken teardown removed .polytoken/hooks.json"
  [ -f "$case_dir/wt/.polytoken/facets/firstmate-worker.md" ] \
    || fail "polytoken-other-harness: a non-polytoken teardown removed the facet file"
  pass "teardown scopes .polytoken wiring removal to polytoken tasks"
}

test_herdr_teardown_clears_escalation_marker() {
  local case_dir marker
  case_dir=$(make_case herdr-marker-cleanup)
  write_meta "$case_dir" local-only ship
  sed -i.bak 's/^window=.*/window=default:wG:pQ/' "$case_dir/state/task-x1.meta"
  rm -f "$case_dir/state/task-x1.meta.bak"
  printf '%s\n' \
    'backend=herdr' \
    'herdr_session=default' \
    'herdr_workspace_id=wG' \
    'herdr_tab_id=wG:tQ' \
    'herdr_pane_id=wG:pQ' >> "$case_dir/state/task-x1.meta"
  # A reachable session whose exact pane is already structurally gone: the
  # locked close is a no-op and the record gate sees a confirmed-gone pane.
  cat > "$case_dir/fakebin/herdr" <<SH
#!/usr/bin/env bash
case "\${1:-} \${2:-}" in
  "session list") printf '%s\n' '{"sessions":[{"name":"default","running":true,"socket_path":"$case_dir/herdr.sock"}]}' ;;
  "status --json") printf '%s\n' '{"server":{"running":true}}' ;;
  "pane get") printf '%s\n' '{"error":{"code":"pane_not_found"}}'; exit 1 ;;
  *) exit 0 ;;
esac
SH
  chmod +x "$case_dir/fakebin/herdr"
  marker="$case_dir/state/.herdr-escalated-default_wG_pQ"
  : > "$marker"

  run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "herdr-marker-cleanup: forced teardown failed: $(cat "$case_dir/stderr")"
  [ ! -e "$marker" ] || fail "herdr-marker-cleanup: teardown left the pane's escalation marker behind"
  pass "herdr teardown removes pane-owned escalation dedupe state"
}

test_herdr_flat_teardown_refuses_orphaning_records_then_retry_completes() {
  local case_dir log closed lock ready release holder_pid rc thlog
  case_dir=$(make_case herdr-orphan-refusal)
  write_meta "$case_dir" local-only ship
  configure_flat_herdr_teardown_case "$case_dir"
  log="$case_dir/herdr.log"; : > "$log"
  closed="$case_dir/closed"
  : > "$case_dir/state/task-x1.status"
  : > "$case_dir/state/task-x1.turn-ended"
  # Record every treehouse invocation: the contended-lock refusal must fire
  # BEFORE the isolated copy is returned, so phase 1 may not invoke it at all.
  thlog="$case_dir/treehouse.log"; : > "$thlog"
  cat > "$case_dir/fakebin/treehouse" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$thlog"
exit 0
SH
  chmod +x "$case_dir/fakebin/treehouse"

  lock=$(FM_FAKE_HERDR_LOG="$log" FM_FAKE_HERDR_CLOSED="$closed" PATH="$case_dir/fakebin:$PATH" \
    bash -c '. "$0/bin/backends/herdr.sh"; fm_backend_herdr_presentation_session_lock_path default' "$ROOT") \
    || fail "herdr-orphan-refusal: could not resolve the fixture presentation lock path"
  ready="$case_dir/lock-ready"; release="$case_dir/lock-release"
  ROOT="$ROOT" LOCK="$lock" READY="$ready" RELEASE="$release" bash -c '
    . "$ROOT/bin/fm-wake-lib.sh"
    fm_lock_try_acquire "$LOCK" || exit 1
    : > "$READY"
    while [ ! -e "$RELEASE" ]; do sleep 0.1; done
    fm_lock_release "$LOCK"
  ' &
  holder_pid=$!
  local waited=0
  while [ ! -e "$ready" ] && [ "$waited" -lt 50 ]; do sleep 0.1; waited=$((waited + 1)); done
  [ -e "$ready" ] || fail "herdr-orphan-refusal: the contending lock holder never started"

  rc=0
  FM_FAKE_HERDR_LOG="$log" FM_FAKE_HERDR_CLOSED="$closed" \
    run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  if [ "$rc" -eq 0 ]; then
    : > "$release"; wait "$holder_pid" 2>/dev/null || true
    fail "herdr-orphan-refusal: teardown reported success while the exact pane still existed under lock contention"
  fi
  [ -e "$case_dir/state/task-x1.meta" ] || { : > "$release"; fail "herdr-orphan-refusal: refusal erased the durable endpoint metadata"; }
  [ -e "$case_dir/state/task-x1.status" ] || { : > "$release"; fail "herdr-orphan-refusal: refusal erased the task status record"; }
  [ -e "$case_dir/state/task-x1.turn-ended" ] || { : > "$release"; fail "herdr-orphan-refusal: refusal erased the turn-end record"; }
  assert_grep "presentation lock is contended" "$case_dir/stderr" \
    "herdr-orphan-refusal: the pre-return refusal was not explained visibly"
  if [ -s "$thlog" ]; then
    : > "$release"; fail "herdr-orphan-refusal: the contended refusal still returned the isolated copy: $(cat "$thlog")"
  fi
  [ -d "$case_dir/wt" ] || { : > "$release"; fail "herdr-orphan-refusal: the contended refusal removed the isolated copy"; }
  if [ "$(git -C "$case_dir/wt" rev-parse --abbrev-ref HEAD 2>/dev/null)" != "fm/task-x1" ]; then
    : > "$release"; fail "herdr-orphan-refusal: the contended refusal dropped the task branch before refusing"
  fi
  if grep -q "teardown task-x1 complete" "$case_dir/stdout"; then
    : > "$release"; fail "herdr-orphan-refusal: refusal still reported cleanup complete"
  fi
  if grep -q "^pane close" "$log"; then
    : > "$release"; fail "herdr-orphan-refusal: an unlocked pane close was attempted under contention"
  fi

  : > "$release"
  wait "$holder_pid" 2>/dev/null || true
  FM_FAKE_HERDR_LOG="$log" FM_FAKE_HERDR_CLOSED="$closed" FM_BACKEND_HERDR_IDLE_SHELL_PROOF_POLLS=1 \
    run_teardown "$case_dir" --force > "$case_dir/stdout2" 2> "$case_dir/stderr2" \
    || fail "herdr-orphan-refusal: the retry after lock release failed: $(cat "$case_dir/stderr2")"
  [ -e "$closed" ] || fail "herdr-orphan-refusal: the retry never closed the pane under the lock"
  [ -s "$thlog" ] || fail "herdr-orphan-refusal: the successful retry never returned the isolated copy"
  [ ! -e "$case_dir/state/task-x1.meta" ] || fail "herdr-orphan-refusal: the successful retry left the metadata behind"
  [ ! -e "$case_dir/state/task-x1.status" ] || fail "herdr-orphan-refusal: the successful retry left the status record behind"
  grep -q "teardown task-x1 complete" "$case_dir/stdout2" \
    || fail "herdr-orphan-refusal: the successful retry did not report completion"
  pass "herdr flat teardown refuses before returning the isolated copy under lock contention and the retry completes cleanly"
}

test_herdr_flat_teardown_refuses_records_on_unparseable_presence() {
  local case_dir log closed rc
  case_dir=$(make_case herdr-garbage-presence)
  write_meta "$case_dir" local-only ship
  configure_flat_herdr_teardown_case "$case_dir"
  log="$case_dir/herdr.log"; : > "$log"
  closed="$case_dir/closed"
  : > "$case_dir/state/task-x1.status"
  rc=0
  FM_FAKE_HERDR_LOG="$log" FM_FAKE_HERDR_CLOSED="$closed" FM_FAKE_HERDR_PANE_GET_GARBAGE=1 \
    FM_BACKEND_HERDR_IDLE_SHELL_PROOF_POLLS=1 \
    run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  [ "$rc" -ne 0 ] \
    || fail "herdr-garbage-presence: teardown erased records on an unparseable pane presence"
  [ -e "$case_dir/state/task-x1.meta" ] \
    || fail "herdr-garbage-presence: ambiguous presence erased the durable endpoint metadata"
  [ -e "$case_dir/state/task-x1.status" ] \
    || fail "herdr-garbage-presence: ambiguous presence erased the task status record"
  assert_grep "ambiguous structured presence" "$case_dir/stderr" \
    "herdr-garbage-presence: the ambiguity refusal was not explained visibly"
  pass "herdr flat teardown never erases records when pane presence is unparseable"
}

test_herdr_flat_teardown_preflight_refuses_before_changes() {
  assert_herdr_teardown_preflight_refuses_before_changes unresolvable-lock
  assert_herdr_teardown_preflight_refuses_before_changes missing-adapter
  assert_herdr_teardown_preflight_refuses_before_changes missing-parser
  assert_herdr_teardown_preflight_refuses_before_changes missing-explicit-close-helper
  pass "herdr flat teardown preflight refuses before every destructive change"
}

test_herdr_teardown_presentation_lock_namespace_is_per_account() {
  local fake_uid own_ns legacy legacy_before legacy_after own_before case_dir rc lock linux_arms=0
  fake_uid=$(herdr_lock_ns_fake_uid)
  [ "$fake_uid" != "$(id -u)" ] || fail "herdr-lock-ns: fixture account uid collides with the running account"
  own_ns="/tmp/firstmate-herdr-presentation-$fake_uid"
  legacy=/tmp/firstmate-herdr-presentation
  [ ! -e "$own_ns" ] && [ ! -L "$own_ns" ] \
    || fail "herdr-lock-ns: fixture namespace $own_ns already exists; refusing to reuse it"
  printf '%s\n' "$own_ns" >> "$FM_TEST_CLEANUP_REGISTRY"
  mkdir -m 700 "$own_ns" || fail "herdr-lock-ns: could not stage $own_ns"
  legacy_before=$(herdr_lock_ns_path_state "$legacy")

  # This account's own name, really owned by another uid, is still refused and
  # is left exactly as it was.
  own_before=$(herdr_lock_ns_path_state "$own_ns")
  case_dir=$(new_herdr_lock_ns_case herdr-lock-ns-foreign-owner)
  rc=0; run_herdr_lock_ns_teardown "$case_dir" "$fake_uid" || rc=$?
  [ "$rc" -ne 0 ] || fail "herdr-lock-ns-foreign-owner: teardown adopted a namespace another uid owns"
  assert_herdr_lock_ns_refused "$case_dir" herdr-lock-ns-foreign-owner
  [ "$(herdr_lock_ns_path_state "$own_ns")" = "$own_before" ] \
    || fail "herdr-lock-ns-foreign-owner: refusal changed the foreign-owned namespace: $(herdr_lock_ns_path_state "$own_ns")"

  if [ "$(uname -s)" != Darwin ]; then
    linux_arms=1
    # The old shared name is owned by another uid whenever it exists here, as
    # on a host where a second account created it first; this account's
    # teardown no longer consults it and completes in its own namespace.
    case_dir=$(new_herdr_lock_ns_case herdr-lock-ns-other-account)
    run_herdr_lock_ns_teardown "$case_dir" "$fake_uid" "$own_ns:$fake_uid:700" \
      || fail "herdr-lock-ns-other-account: teardown was blocked: $(cat "$case_dir/stderr")"
    [ -e "$case_dir/closed" ] || fail "herdr-lock-ns-other-account: the pane was not closed under the lock"
    [ ! -e "$case_dir/state/task-x1.meta" ] || fail "herdr-lock-ns-other-account: teardown left the metadata behind"
    grep -q "teardown task-x1 complete" "$case_dir/stdout" \
      || fail "herdr-lock-ns-other-account: teardown did not report completion"
    lock=$(FM_FAKE_ACCOUNT_UID="$fake_uid" FM_FAKE_NS_STAT="$own_ns:$fake_uid:700" \
      FM_FAKE_HERDR_LOG="$case_dir/herdr.log" FM_FAKE_HERDR_CLOSED="$case_dir/closed" \
      PATH="$case_dir/fakebin:$PATH" \
      bash -c '. "$0/bin/backends/herdr.sh"; fm_backend_herdr_presentation_session_lock_path default' "$ROOT") \
      || fail "herdr-lock-ns-other-account: could not resolve the fixture account's lock path"
    case "$lock" in
      "$own_ns"/order-*.lock) ;;
      *) fail "herdr-lock-ns-other-account: the lock is not in this account's namespace: $lock" ;;
    esac

    # This account's own name with the right owner but the wrong mode is refused.
    case_dir=$(new_herdr_lock_ns_case herdr-lock-ns-wrong-mode)
    rc=0; run_herdr_lock_ns_teardown "$case_dir" "$fake_uid" "$own_ns:$fake_uid:755" || rc=$?
    [ "$rc" -ne 0 ] || fail "herdr-lock-ns-wrong-mode: teardown adopted a namespace that is not mode 700"
    assert_herdr_lock_ns_refused "$case_dir" herdr-lock-ns-wrong-mode
    [ -d "$own_ns" ] || fail "herdr-lock-ns-wrong-mode: refusal removed the namespace"
  fi

  legacy_after=$(herdr_lock_ns_path_state "$legacy")
  [ "$legacy_after" = "$legacy_before" ] \
    || fail "herdr-lock-ns: teardown changed the old shared namespace: $legacy_before -> $legacy_after"
  rm -rf "$own_ns"
  if [ "$linux_arms" = 1 ]; then
    pass "herdr teardown takes its lock in a per-account namespace another account cannot block, and still refuses a foreign-owned or wrong-mode one"
  else
    pass "herdr teardown refuses a foreign-owned per-account namespace (owner-shim arms need the non-Darwin stat branch; skipped on Darwin)"
  fi
}

test_forced_secondmate_herdr_child_preflight_refuses_before_changes() {
  local case_dir home log closed rc thlog
  case_dir=$(make_case herdr-child-preflight)
  write_meta "$case_dir" local-only secondmate
  configure_secondmate_with_herdr_child "$case_dir"
  home="$case_dir/secondmate-home"
  log="$case_dir/herdr.log"; closed="$case_dir/closed"; thlog="$case_dir/treehouse.log"
  : > "$log"; : > "$thlog"
  cat > "$case_dir/fakebin/treehouse" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$thlog"
exit 0
SH
  chmod +x "$case_dir/fakebin/treehouse"
  rc=0
  FM_FAKE_HERDR_LOG="$log" FM_FAKE_HERDR_CLOSED="$closed" \
    FM_FAKE_HERDR_SESSION_LIST_GARBAGE=1 \
    run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  [ "$rc" -ne 0 ] || fail "herdr-child-preflight: teardown continued through an unresolvable child lock"
  [ -e "$case_dir/state/task-x1.meta" ] || fail "herdr-child-preflight: refusal erased the parent record"
  [ -e "$home/state/child-herdr.meta" ] || fail "herdr-child-preflight: refusal erased the child record"
  [ -e "$home/state/child-herdr.status" ] || fail "herdr-child-preflight: refusal erased child status"
  [ -d "$home" ] || fail "herdr-child-preflight: refusal removed the secondmate home"
  [ ! -s "$thlog" ] || fail "herdr-child-preflight: refusal returned work before child preflight"
  [ ! -e "$closed" ] || fail "herdr-child-preflight: refusal attempted a child close"
  assert_grep "nothing was changed" "$case_dir/stderr" \
    "herdr-child-preflight: refusal did not explain its non-mutating boundary"
  pass "forced secondmate teardown preflights every Herdr child before cleanup mutation"
}

test_forced_secondmate_teardown_holds_descendant_lifecycle_locks() {
  local case_dir home lock ready release holder_pid rc waited=0 child
  case_dir=$(make_case descendant-locks)
  write_meta "$case_dir" local-only secondmate
  configure_secondmate_with_tmux_children "$case_dir"
  home="$case_dir/secondmate-home"
  : > "$case_dir/kill.log"
  : > "$case_dir/treehouse.log"
  cat > "$case_dir/fakebin/tmux" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$case_dir/kill.log"
exit 0
SH
  cat > "$case_dir/fakebin/treehouse" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$case_dir/treehouse.log"
exit 0
SH
  chmod +x "$case_dir/fakebin/tmux" "$case_dir/fakebin/treehouse"

  lock="$home/state/.control-child-b.lock"
  ready="$case_dir/lock-ready"
  release="$case_dir/lock-release"
  ROOT="$ROOT" LOCK="$lock" READY="$ready" RELEASE="$release" \
    HOME_STATE="$home/state" OWNER_PID="$$" bash -c '
    export FM_STATE_OVERRIDE="$HOME_STATE"
    . "$ROOT/bin/fm-wake-lib.sh"
    fm_lock_try_acquire "$LOCK" || exit 1
    : > "$READY"
    while [ ! -e "$RELEASE" ] && kill -0 "$OWNER_PID" 2>/dev/null; do sleep 0.1; done
    fm_lock_release "$LOCK"
  ' &
  holder_pid=$!
  while [ ! -e "$ready" ] && [ "$waited" -lt 50 ]; do
    sleep 0.1
    waited=$((waited + 1))
  done
  [ -e "$ready" ] || fail "descendant-locks: the contending lifecycle action never acquired its lock"

  rc=0
  run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  if [ "$rc" -eq 0 ]; then
    : > "$release"
    wait "$holder_pid" 2>/dev/null || true
    fail "descendant-locks: forced teardown ignored a descendant lifecycle lock"
  fi
  assert_grep "descendant task child-b has a lifecycle action in flight" "$case_dir/stderr" \
    "descendant-locks: refusal did not name the contended descendant"
  [ ! -e "$home/state/.control-child-a.lock" ] \
    && [ ! -e "$home/state/.meta-child-a.lock" ] \
    || { : > "$release"; wait "$holder_pid" 2>/dev/null || true; fail "descendant-locks: refusal leaked earlier descendant locks"; }
  [ ! -s "$case_dir/kill.log" ] \
    || { : > "$release"; wait "$holder_pid" 2>/dev/null || true; fail "descendant-locks: refusal killed an endpoint"; }
  [ ! -s "$case_dir/treehouse.log" ] \
    || { : > "$release"; wait "$holder_pid" 2>/dev/null || true; fail "descendant-locks: refusal returned a worktree"; }
  [ -e "$case_dir/state/task-x1.meta" ] && [ -d "$home" ] \
    || { : > "$release"; wait "$holder_pid" 2>/dev/null || true; fail "descendant-locks: refusal removed parent state"; }
  for child in child-a child-b; do
    [ -e "$home/state/$child.meta" ] && [ -d "$case_dir/$child-wt" ] \
      || { : > "$release"; wait "$holder_pid" 2>/dev/null || true; fail "descendant-locks: refusal removed $child state or worktree"; }
  done

  : > "$release"
  wait "$holder_pid" 2>/dev/null || true
  rc=0
  run_teardown "$case_dir" --force > "$case_dir/retry.stdout" 2> "$case_dir/retry.stderr" || rc=$?
  expect_code 0 "$rc" "descendant-locks: uncontended retry should complete"
  [ ! -e "$case_dir/state/task-x1.meta" ] && [ ! -d "$home" ] \
    || fail "descendant-locks: uncontended retry retained retired task state"
  [ -s "$case_dir/kill.log" ] && [ -s "$case_dir/treehouse.log" ] \
    || fail "descendant-locks: uncontended retry did not perform endpoint and worktree cleanup"
  pass "forced secondmate teardown holds every descendant lifecycle and metadata lock"
}

test_forced_secondmate_herdr_child_retains_records_when_close_unconfirmed() {
  local case_dir home log closed rc
  case_dir=$(make_case herdr-child-unconfirmed-close)
  write_meta "$case_dir" local-only secondmate
  configure_secondmate_with_herdr_child "$case_dir"
  home="$case_dir/secondmate-home"
  log="$case_dir/herdr.log"; closed="$case_dir/closed"; : > "$log"
  rc=0
  FM_FAKE_HERDR_LOG="$log" FM_FAKE_HERDR_CLOSED="$closed" FM_FAKE_HERDR_PRESENCE_UNKNOWN=1 \
    run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  [ "$rc" -ne 0 ] || fail "herdr-child-unconfirmed-close: teardown erased records after an ambiguous close"
  [ -e "$closed" ] || fail "herdr-child-unconfirmed-close: fixture did not attempt the child close"
  [ -e "$home/state/child-herdr.meta" ] || fail "herdr-child-unconfirmed-close: ambiguous close erased child metadata"
  [ -e "$home/state/child-herdr.status" ] || fail "herdr-child-unconfirmed-close: ambiguous close erased child status"
  [ -e "$case_dir/state/task-x1.meta" ] || fail "herdr-child-unconfirmed-close: failed child cleanup erased parent metadata"
  [ -d "$home" ] || fail "herdr-child-unconfirmed-close: failed child cleanup removed the secondmate home"
  assert_grep "retaining that child's durable identity records" "$case_dir/stderr" \
    "herdr-child-unconfirmed-close: refusal did not explain child record retention"
  pass "forced secondmate teardown retains Herdr child identity until exact pane disappearance"
}

test_forced_teardown_retains_nested_secondmate_home_when_grandchild_close_unconfirmed() {
  local case_dir home nested_home log closed rc
  case_dir=$(make_case herdr-grandchild-unconfirmed-close)
  write_meta "$case_dir" local-only secondmate
  configure_nested_secondmate_with_herdr_grandchild "$case_dir"
  home="$case_dir/secondmate-home"; nested_home="$home/nested-home"
  log="$case_dir/herdr.log"; closed="$case_dir/closed"; : > "$log"
  rc=0
  FM_FAKE_HERDR_LOG="$log" FM_FAKE_HERDR_CLOSED="$closed" \
    run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  [ "$rc" -ne 0 ] \
    || fail "herdr-grandchild-unconfirmed-close: teardown erased records after an ambiguous grandchild close"
  [ -e "$closed" ] \
    || fail "herdr-grandchild-unconfirmed-close: fixture did not attempt the grandchild close"
  [ -d "$nested_home" ] \
    || fail "herdr-grandchild-unconfirmed-close: the recursive failure still removed the nested secondmate home"
  [ -e "$nested_home/state/grandchild-herdr.meta" ] \
    || fail "herdr-grandchild-unconfirmed-close: ambiguous close erased the grandchild's metadata"
  [ -e "$nested_home/state/grandchild-herdr.status" ] \
    || fail "herdr-grandchild-unconfirmed-close: ambiguous close erased the grandchild's status record"
  [ -e "$home/state/nested-sm.meta" ] \
    || fail "herdr-grandchild-unconfirmed-close: the recursive failure erased the nested secondmate's own record"
  [ -e "$case_dir/state/task-x1.meta" ] \
    || fail "herdr-grandchild-unconfirmed-close: the recursive failure erased the top-level secondmate's record"
  pass "forced teardown retains a nested secondmate home and its grandchild's Herdr identity when the grandchild close is unconfirmed"
}

test_herdr_projection_teardown_retires_journal_only_after_confirmed_close() {
  local case_dir log closed restored
  case_dir=$(make_case herdr-projection-confirmed-close)
  write_meta "$case_dir" local-only ship
  configure_herdr_projection_teardown_case "$case_dir"
  log="$case_dir/herdr.log"; closed="$case_dir/closed"; restored="$case_dir/restored"; : > "$log"

  FM_FAKE_HERDR_LOG="$log" FM_FAKE_HERDR_CLOSED="$closed" FM_FAKE_HERDR_RESTORED="$restored" \
    run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "herdr-projection-confirmed-close: forced teardown failed"
  [ ! -e "$case_dir/state/task-x1.herdr-presentation" ] \
    || fail "confirmed exact-pane close did not retire the presentation journal"
  assert_not_contains "$(cat "$log")" "workspace close" \
    "projected teardown must never call workspace close"
  assert_contains "$(cat "$log")" "tab focus w2:t2" \
    "projected teardown did not restore the exact pre-close active tab"
  pass "herdr projection teardown retires its journal only after confirming the exact recorded pane is gone"
}

test_herdr_projection_teardown_retains_journal_when_close_unconfirmed() {
  local case_dir log closed restored
  case_dir=$(make_case herdr-projection-unconfirmed-close)
  write_meta "$case_dir" local-only ship
  configure_herdr_projection_teardown_case "$case_dir"
  log="$case_dir/herdr.log"; closed="$case_dir/closed"; restored="$case_dir/restored"; : > "$log"

  local rc=0
  FM_FAKE_HERDR_LOG="$log" FM_FAKE_HERDR_CLOSED="$closed" FM_FAKE_HERDR_RESTORED="$restored" FM_FAKE_HERDR_PRESENCE_UNKNOWN=1 \
    run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  [ "$rc" -ne 0 ] \
    || fail "herdr-projection-unconfirmed-close: teardown reported success after an unknown post-close presence read"
  [ -e "$closed" ] \
    || fail "herdr-projection-unconfirmed-close: regression did not exercise an attempted close"
  [ -e "$case_dir/state/task-x1.herdr-presentation" ] \
    || fail "unconfirmed task-pane close incorrectly retired the presentation journal"
  [ -e "$case_dir/state/task-x1.meta" ] \
    || fail "unconfirmed task-pane close erased the durable endpoint metadata"
  assert_grep "close could not be confirmed" "$case_dir/stderr" \
    "unconfirmed projected close did not explain why the journal was retained"
  assert_grep "not confirmed gone" "$case_dir/stderr" \
    "unconfirmed projected close did not explain why the records were retained"
  assert_not_contains "$(cat "$log")" "workspace close" \
    "unconfirmed projected close must not escalate to workspace cleanup"
  pass "herdr projection teardown retains every record when post-close presence is unknown"
}

test_herdr_projection_teardown_surfaces_restore_failure_without_blocking_cleanup() {
  local case_dir log closed restored
  case_dir=$(make_case herdr-projection-restore-failure)
  write_meta "$case_dir" local-only ship
  configure_herdr_projection_teardown_case "$case_dir"
  log="$case_dir/herdr.log"; closed="$case_dir/closed"; restored="$case_dir/restored"; : > "$log"

  FM_FAKE_HERDR_LOG="$log" FM_FAKE_HERDR_CLOSED="$closed" FM_FAKE_HERDR_RESTORED="$restored" \
    FM_FAKE_HERDR_RESTORE_FAIL=1 \
    run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "herdr-projection-restore-failure: a confirmed close with a failed focus restore blocked teardown"
  [ -e "$closed" ] \
    || fail "herdr-projection-restore-failure: regression did not exercise the exact projected-pane close"
  [ ! -e "$case_dir/state/task-x1.herdr-presentation" ] \
    || fail "herdr-projection-restore-failure: confirmed closure did not retire the presentation journal"
  assert_grep "exact-tab restoration failed" "$case_dir/stderr" \
    "herdr-projection-restore-failure: teardown swallowed the focus helper's restore warning"
  pass "herdr projection teardown surfaces failed focus restoration without turning confirmed cleanup into a hard failure"
}

# A fresh Herdr task's pane shell lives in its leased copy, and `treehouse
# return` ends every process there, so returning the copy first kills the pane
# outside the focus-preserving close; Herdr below 0.8.0 then moves focus to a
# neighbouring workspace with nothing to restore it. This fake return models
# exactly that pane death and focus move.
test_herdr_projection_teardown_closes_pane_before_returning_its_copy() {
  local case_dir log closed restored
  case_dir=$(make_case herdr-projection-close-before-return)
  write_meta "$case_dir" local-only ship
  configure_herdr_projection_teardown_case "$case_dir"
  log="$case_dir/herdr.log"; closed="$case_dir/closed"; restored="$case_dir/restored"; : > "$log"
  cat > "$case_dir/fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = return ]; then
  printf 'treehouse %s\n' "$*" >> "${FM_FAKE_HERDR_LOG:?}"
  : > "${FM_FAKE_HERDR_CLOSED:?}"
fi
exit 0
SH
  chmod +x "$case_dir/fakebin/treehouse"

  FM_FAKE_HERDR_LOG="$log" FM_FAKE_HERDR_CLOSED="$closed" FM_FAKE_HERDR_RESTORED="$restored" \
    run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "herdr-projection-close-before-return: forced teardown failed: $(cat "$case_dir/stderr")"
  assert_contains "$(cat "$log")" "treehouse return" \
    "herdr-projection-close-before-return: regression did not exercise the copy return"
  [ "$(awk '/pane close/ { print "close"; exit } /treehouse return/ { print "return"; exit }' "$log")" = close ] \
    || fail "herdr-projection-close-before-return: teardown returned the copy before closing the exact pane: $(cat "$log")"
  assert_contains "$(cat "$log")" "tab focus w2:t2" \
    "herdr-projection-close-before-return: teardown did not restore the exact pre-close active tab"
  pass "herdr projection teardown closes its exact pane, restoring focus, before returning the copy that holds its shell"
}

test_herdr_projection_teardown_refused_close_preserves_task_and_copy() {
  local case_dir log closed restored wt process_pid rc=0 process_survived=0
  case_dir=$(make_case herdr-projection-refused-close)
  write_meta "$case_dir" local-only ship
  configure_herdr_projection_teardown_case "$case_dir"
  printf 'running\n' > "$case_dir/state/task-x1.status"
  wt="$case_dir/wt"
  log="$case_dir/herdr.log"; closed="$case_dir/closed"; restored="$case_dir/restored"; : > "$log"
  cat > "$case_dir/fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
printf 'treehouse %s\n' "$*" >> "${FM_FAKE_HERDR_LOG:?}"
exit 0
SH
  chmod +x "$case_dir/fakebin/treehouse"

  perl -e 'chdir $ARGV[0] or die $!; exec "sleep", "300" or die $!' "$wt" &
  process_pid=$!
  sleep 0.1
  FM_FAKE_HERDR_LOG="$log" FM_FAKE_HERDR_CLOSED="$closed" FM_FAKE_HERDR_RESTORED="$restored" \
    FM_FAKE_HERDR_CLOSE_FAIL=1 \
    run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  kill -0 "$process_pid" 2>/dev/null && process_survived=1
  kill "$process_pid" 2>/dev/null || true
  wait "$process_pid" 2>/dev/null || true

  expect_code 1 "$rc" "herdr-projection-refused-close: teardown should fail after the exact pane remains present"
  [ "$process_survived" = 1 ] \
    || fail "herdr-projection-refused-close: teardown reaped the pane shell in the task copy after the close was refused"
  assert_not_contains "$(cat "$log")" "treehouse return" \
    "herdr-projection-refused-close: teardown returned the task copy after the close was refused"
  assert_present "$case_dir/state/task-x1.meta" \
    "herdr-projection-refused-close: refusal erased the task metadata"
  assert_present "$case_dir/state/task-x1.status" \
    "herdr-projection-refused-close: refusal erased the task status"
  assert_present "$case_dir/state/task-x1.herdr-presentation" \
    "herdr-projection-refused-close: refusal erased the presentation journal"
  assert_grep "not confirmed gone" "$case_dir/stderr" \
    "herdr-projection-refused-close: refusal did not explain why teardown stopped"
  pass "herdr projection teardown retains the task, pane shell, and leased copy after a refused close"
}

test_teardown_retires_task_watcher_markers_and_orphan_journal() {
  local case_dir log closed restored marker
  case_dir=$(make_case retire-watcher-markers)
  write_meta "$case_dir" local-only ship
  configure_herdr_projection_teardown_case "$case_dir"
  log="$case_dir/herdr.log"; closed="$case_dir/closed"; restored="$case_dir/restored"; : > "$log"
  # The projected workspace is already gone before teardown runs, so the close
  # path cannot match the journal to a live workspace and leaves it behind.
  : > "$closed"
  seed_watcher_markers "$case_dir" task-x1
  seed_watcher_markers "$case_dir" task-y2
  seed_watcher_markers "$case_dir" task-x1_extra
  printf '%s\n' 'version=1' 'task_id=task-y2' 'projection_id=ZyXwVuTsRqPoNmLkJiHgFe' \
    > "$case_dir/state/task-y2.herdr-presentation"

  FM_FAKE_HERDR_LOG="$log" FM_FAKE_HERDR_CLOSED="$closed" FM_FAKE_HERDR_RESTORED="$restored" \
    run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "retire-watcher-markers: teardown failed: $(cat "$case_dir/stderr")"
  for marker in .seen-task-x1_status .seen-task-x1_turn-ended .hb-surfaced-task-x1 task-x1.herdr-presentation; do
    assert_absent "$case_dir/state/$marker" "teardown left the torn-down task's $marker behind"
  done
  for marker in .seen-task-y2_status .seen-task-y2_turn-ended .hb-surfaced-task-y2 task-y2.herdr-presentation \
    .seen-task-x1_extra_status .seen-task-x1_extra_turn-ended .hb-surfaced-task-x1_extra; do
    assert_present "$case_dir/state/$marker" "teardown removed another task's $marker"
  done
  pass "teardown retires the task's own watcher markers and orphaned presentation journal, leaving other tasks' markers alone"
}

test_teardown_retains_journal_bound_to_another_pane() {
  local case_dir log closed restored
  case_dir=$(make_case retain-drifted-journal)
  write_meta "$case_dir" local-only ship
  configure_herdr_projection_teardown_case "$case_dir"
  log="$case_dir/herdr.log"; closed="$case_dir/closed"; restored="$case_dir/restored"; : > "$log"
  : > "$closed"
  # A version 2 binding that advanced to a replacement pane the metadata never
  # recorded may still name a live quarantined space; only the sweep may judge it.
  printf '%s\n' 'version=2' 'task_id=task-x1' 'projection_id=AbCdEfGhIjKlMnOpQrStUv' \
    "home=$case_dir" 'session=fmtest' 'workspace_id=w1' 'tab_id=w1:t2' 'pane_id=w1:p9' \
    'parent_workspace_id=w0' 'parent_label=firstmate' \
    'workspace_label=└ task-x1 · p:AbCdEfGhIjKlMnOpQrStUv' 'task_label=fm-task-x1' \
    > "$case_dir/state/task-x1.herdr-presentation"

  FM_FAKE_HERDR_LOG="$log" FM_FAKE_HERDR_CLOSED="$closed" FM_FAKE_HERDR_RESTORED="$restored" \
    run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "retain-drifted-journal: teardown failed: $(cat "$case_dir/stderr")"
  assert_present "$case_dir/state/task-x1.herdr-presentation" \
    "teardown retired a journal bound to a pane it never proved gone"
  assert_absent "$case_dir/state/task-x1.meta" "retain-drifted-journal: teardown did not complete"
  assert_grep "retaining herdr presentation journal" "$case_dir/stderr" \
    "teardown kept the drifted journal without saying why"
  pass "teardown retains a presentation journal bound to a pane other than the closed endpoint"
}

test_teardown_retires_v1_journal_when_projected_workspace_gone() {
  local case_dir log closed
  case_dir=$(make_case retire-v1-journal-workspace-gone)
  write_meta "$case_dir" local-only ship
  configure_herdr_v1_orphan_workspace_case "$case_dir"
  log="$case_dir/herdr.log"; closed="$case_dir/closed"; : > "$log"

  FM_FAKE_HERDR_LOG="$log" FM_FAKE_HERDR_CLOSED="$closed" FM_FAKE_HERDR_WS_COLLAPSED=1 \
    run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "retire-v1-journal-workspace-gone: teardown failed: $(cat "$case_dir/stderr")"
  assert_absent "$case_dir/state/task-x1.herdr-presentation" \
    "a v1 journal whose token workspace is confirmed gone was not retired"
  assert_absent "$case_dir/state/task-x1.meta" \
    "retire-v1-journal-workspace-gone: teardown did not complete"
  assert_not_contains "$(cat "$log")" "workspace close" \
    "retire-v1-journal-workspace-gone: teardown must never call workspace close"
  pass "teardown retires a v1 presentation journal once its token workspace is confirmed gone"
}

test_teardown_retains_v1_journal_when_projected_workspace_present() {
  local case_dir log closed
  case_dir=$(make_case retain-v1-journal-workspace-present)
  write_meta "$case_dir" local-only ship
  configure_herdr_v1_orphan_workspace_case "$case_dir"
  log="$case_dir/herdr.log"; closed="$case_dir/closed"; : > "$log"

  FM_FAKE_HERDR_LOG="$log" FM_FAKE_HERDR_CLOSED="$closed" \
    run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "retain-v1-journal-workspace-present: teardown failed: $(cat "$case_dir/stderr")"
  assert_present "$case_dir/state/task-x1.herdr-presentation" \
    "a v1 journal whose token workspace is still present was wrongly retired, stranding the workspace"
  assert_absent "$case_dir/state/task-x1.meta" \
    "retain-v1-journal-workspace-present: teardown did not complete"
  assert_grep "retaining herdr presentation journal" "$case_dir/stderr" \
    "teardown retained the v1 journal without saying why"
  assert_not_contains "$(cat "$log")" "workspace close" \
    "retain-v1-journal-workspace-present: teardown must not escalate to workspace cleanup"
  pass "teardown retains a v1 presentation journal while its token workspace is still present"
}

test_teardown_retains_v1_journal_when_workspace_query_ambiguous() {
  local case_dir log closed
  case_dir=$(make_case retain-v1-journal-workspace-ambiguous)
  write_meta "$case_dir" local-only ship
  configure_herdr_v1_orphan_workspace_case "$case_dir"
  log="$case_dir/herdr.log"; closed="$case_dir/closed"; : > "$log"

  # A malformed workspace-list entry makes the token query ambiguous: teardown
  # cannot prove the token workspace gone, so it must keep the journal.
  FM_FAKE_HERDR_LOG="$log" FM_FAKE_HERDR_CLOSED="$closed" FM_FAKE_HERDR_WS_MALFORMED=1 \
    run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "retain-v1-journal-workspace-ambiguous: teardown failed: $(cat "$case_dir/stderr")"
  assert_present "$case_dir/state/task-x1.herdr-presentation" \
    "a v1 journal was retired even though the workspace query was ambiguous"
  assert_absent "$case_dir/state/task-x1.meta" \
    "retain-v1-journal-workspace-ambiguous: teardown did not complete"
  assert_grep "retaining herdr presentation journal" "$case_dir/stderr" \
    "teardown retained the v1 journal without saying why"
  assert_not_contains "$(cat "$log")" "workspace close" \
    "retain-v1-journal-workspace-ambiguous: teardown must not escalate to workspace cleanup"
  pass "teardown retains a v1 presentation journal when the workspace query is ambiguous"
}

test_missing_startup_source_refuses_before_cleanup() {
  local case_dir rc
  case_dir=$(make_case missing-startup-source)
  write_meta "$case_dir" local-only ship
  prepare_teardown_source_copy "$case_dir"
  rm -f "$case_dir/test-root/bin/fm-nm-run-lib.sh"
  rc=0
  run_copied_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  assert_source_refusal_preserved_state "$case_dir" "missing-startup-source" "required source fm-nm-run-lib.sh"
  pass "a missing teardown startup source refuses before cleanup"
}

test_unreadable_startup_source_refuses_before_cleanup() {
  local case_dir rc
  case_dir=$(make_case unreadable-startup-source)
  write_meta "$case_dir" local-only ship
  prepare_teardown_source_copy "$case_dir"
  rm -f "$case_dir/test-root/bin/fm-nm-run-lib.sh"
  cp "$ROOT/bin/fm-nm-run-lib.sh" "$case_dir/test-root/bin/fm-nm-run-lib.sh"
  chmod 000 "$case_dir/test-root/bin/fm-nm-run-lib.sh"
  if [ -r "$case_dir/test-root/bin/fm-nm-run-lib.sh" ]; then
    pass "unreadable startup source skipped: this user can read mode-000 files"
    return 0
  fi
  rc=0
  run_copied_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  assert_source_refusal_preserved_state "$case_dir" "unreadable-startup-source" "required source fm-nm-run-lib.sh"
  pass "an unreadable teardown startup source refuses before cleanup"
}

test_missing_adapter_sibling_refuses_before_cleanup() {
  local case_dir rc
  case_dir=$(make_case missing-adapter-sibling)
  write_meta "$case_dir" local-only ship
  prepare_teardown_source_copy "$case_dir"
  rm -f "$case_dir/test-root/bin/fm-session-lock-lib.sh"
  rc=0
  run_copied_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  assert_source_refusal_preserved_state "$case_dir" "missing-adapter-sibling" "required tmux source"
  pass "a missing adapter sibling refuses before cleanup"
}

test_forced_child_missing_adapter_sibling_refuses_before_cleanup() {
  local case_dir home rc
  case_dir=$(make_case missing-child-adapter-sibling)
  write_meta "$case_dir" local-only secondmate
  configure_secondmate_with_herdr_child "$case_dir"
  home="$case_dir/secondmate-home"
  prepare_teardown_source_copy "$case_dir"
  rm -f "$case_dir/test-root/bin/fm-transition-lib.sh"
  rc=0
  run_copied_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  assert_source_refusal_preserved_state "$case_dir" "missing-child-source" "required herdr source"
  [ -e "$home/state/child-herdr.meta" ] || fail "missing-child-source: the refusal erased the child record"
  [ -d "$home" ] || fail "missing-child-source: the refusal removed the secondmate home"
  pass "a forced descendant with a missing adapter sibling refuses before cleanup"
}

test_forced_secondmate_own_missing_adapter_sibling_refuses_before_child_cleanup() {
  local case_dir home rc
  case_dir=$(make_case missing-own-adapter-sibling)
  fm_write_meta "$case_dir/state/task-x1.meta" \
    "window=zs:3" \
    "endpoint_task_id=task-x1" \
    "worktree=$case_dir/wt" \
    "project=$case_dir/project" \
    "kind=secondmate" \
    "mode=local-only" \
    "backend=zellij" \
    "zellij_session=zs" \
    "zellij_tab_id=1" \
    "zellij_pane_id=3" \
    "spawn_gen=teardown-test-task-x1"
  home="$case_dir/secondmate-home"
  mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects"
  printf '%s\n' task-x1 > "$home/.fm-secondmate-home"
  printf '%s\n' "home=$home" >> "$case_dir/state/task-x1.meta"
  fm_write_meta "$home/state/child-tmux.meta" \
    "window=childsession:fm-child-tmux" \
    "endpoint_task_id=child-tmux" \
    "worktree=$case_dir/wt" \
    "project=$case_dir/project" \
    "kind=ship" \
    "mode=local-only"
  : > "$home/state/child-tmux.status"
  prepare_teardown_source_copy "$case_dir"
  cat > "$case_dir/fakebin/tmux" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$case_dir/tmux.log"
exit 0
SH
  chmod +x "$case_dir/fakebin/tmux"
  : > "$case_dir/tmux.log"
  rm -f "$case_dir/test-root/bin/fm-backend-hometag-lib.sh"
  rc=0
  run_copied_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  assert_source_refusal_preserved_state "$case_dir" "missing-own-source" "required zellij source"
  [ -e "$home/state/child-tmux.meta" ] || fail "missing-own-source: the refusal erased the child record"
  [ -e "$home/state/child-tmux.status" ] || fail "missing-own-source: the refusal erased the child status"
  [ -d "$home" ] || fail "missing-own-source: the refusal removed the secondmate home"
  if grep -q "kill" "$case_dir/tmux.log"; then
    fail "missing-own-source: the refusal killed the child endpoint: $(cat "$case_dir/tmux.log")"
  fi
  pass "a forced secondmate with a missing own adapter sibling refuses before child cleanup"
}

test_retained_sources_still_reach_the_ordinary_refusal() {
  local case_dir rc
  case_dir=$(make_case retained-sources)
  prepare_teardown_source_copy "$case_dir"
  rc=0
  FM_HOME="$case_dir/home" \
  FM_ROOT_OVERRIDE="$ROOT" \
  FM_STATE_OVERRIDE="$case_dir/state" \
  FM_DATA_OVERRIDE="$case_dir/data" \
  FM_CONFIG_OVERRIDE="$case_dir/config" \
  PATH="$case_dir/fakebin:$PATH" \
    "$case_dir/test-root/bin/fm-teardown.sh" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  [ "$rc" -eq 2 ] || fail "retained-sources: a present source tree should still reject a request with no task id (rc=$rc)"
  assert_grep "invalid teardown request" "$case_dir/stderr" \
    "retained-sources: the ordinary refusal was replaced"
  pass "present required sources still reach the ordinary teardown refusal"
}

test_teardown_removes_opencode_busy_plugin_on_pool_return

# An orphan status log archived by record hygiene must survive status-archive
# retention: the prune counts 30 days from archive time, not the log's last write.
test_record_hygiene_archive_survives_status_archive_prune() {
  local case_dir rc=0
  case_dir=$(make_case record-hygiene-archive-retention)
  write_meta "$case_dir" local-only ship
  touch "$case_dir/config/status-archive"
  printf 'done: complete\n' > "$case_dir/state/task-x1.status"
  printf 'failed [at=1]: orphan from a lost task\n' > "$case_dir/state/orphan-x2.status"
  touch -t 200001010000 "$case_dir/state/orphan-x2.status"
  FM_TEST_LIB_SOURCED=1 bash -c '
    SCRIPT_DIR="$1/bin"; STATE="$2/state"; DATA="$2/data"
    # shellcheck source=bin/fm-classify-lib.sh
    . "$SCRIPT_DIR/fm-classify-lib.sh"
    # shellcheck source=bin/fm-tasks-axi-lib.sh
    . "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
    # shellcheck source=bin/fm-backlog-transition-lib.sh
    . "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
    # shellcheck source=bin/fm-backend.sh
    . "$SCRIPT_DIR/fm-backend.sh"
    # shellcheck source=bin/fm-timeout-lib.sh
    . "$SCRIPT_DIR/fm-timeout-lib.sh"
    # shellcheck source=bin/fm-record-hygiene-lib.sh
    . "$SCRIPT_DIR/fm-record-hygiene-lib.sh"
    record_hygiene_report
  ' _ "$ROOT" "$case_dir" > "$case_dir/hygiene.out" 2>&1 || fail "record hygiene archive pass failed: $(cat "$case_dir/hygiene.out")"
  assert_present "$case_dir/data/orphan-x2/status.log" "record hygiene did not archive the orphan status log"
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "status-archive teardown after record hygiene: $(cat "$case_dir/stderr")"
  assert_present "$case_dir/data/task-x1/status.log" "status-archive teardown did not archive its own task"
  assert_present "$case_dir/data/orphan-x2/status.log" "teardown pruned a status log record hygiene just archived"
  pass "a status log archived by record hygiene survives the next status-archive teardown"
}

# Archive coverage uses the real teardown entry point over isolated homes.
test_status_archive_opt_in() {
  local case_dir rc mode
  for mode in off on; do
    case_dir=$(make_case "status-archive-$mode")
    write_meta "$case_dir" local-only ship
    printf 'working: started\nneeds-decision [key=choice]: choose\nresolved [key=choice]: chosen\ndone: complete\n' > "$case_dir/state/task-x1.status"
    printf 'marker\n' > "$case_dir/state/.paused-overdue-task-x1"
    cp "$case_dir/state/task-x1.status" "$case_dir/expected"
    mkdir -p "$case_dir/data/old"
    printf 'old archive\n' > "$case_dir/data/old/status.log"
    touch -t 200001010000 "$case_dir/data/old/status.log"
    [ "$mode" = off ] || touch "$case_dir/config/status-archive"
    rc=0
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 0 "$rc" "status archive $mode teardown"
    assert_absent "$case_dir/state/task-x1.status" "live status survived teardown"
    assert_absent "$case_dir/state/.paused-overdue-task-x1" "overdue marker survived task teardown"
    if [ "$mode" = on ]; then
      cmp -s "$case_dir/expected" "$case_dir/data/task-x1/status.log" || fail "opt-in archive lost history"
    else
      assert_absent "$case_dir/data/task-x1/status.log" "default-off teardown created an archive"
      assert_present "$case_dir/data/old/status.log" "default-off teardown pruned an archive"
    fi
  done
  pass "status archival is opt-in and preserves the complete log"
}

test_record_export_config_absent_never_reads_the_exporter() {
  local case_dir rc=0
  case_dir=$(make_case record-export-off)
  write_meta "$case_dir" local-only ship
  prepare_teardown_source_copy "$case_dir"
  rm -f "$case_dir/test-root/bin/fm-record-export.sh"
  mkdir -p "$case_dir/state/task-x1.inbox/handled"
  printf 'pending\n' > "$case_dir/state/task-x1.inbox/001.msg"
  run_copied_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "config-absent teardown without exporter: $(cat "$case_dir/stderr")"
  assert_absent "$case_dir/state/task-x1.meta" "config-absent teardown retained metadata"
  assert_absent "$case_dir/state/task-x1.status" "config-absent teardown retained status"
  assert_absent "$case_dir/state/task-x1.inbox" "config-absent teardown retained inbox"
  pass "config-absent teardown does not read or invoke record export"
}

test_record_export_unopted_symlinked_config_does_not_block_teardown() {
  local case_dir rc=0
  case_dir=$(make_case record-export-symlink-config-off)
  write_meta "$case_dir" local-only ship
  prepare_teardown_source_copy "$case_dir"
  rm -f "$case_dir/test-root/bin/fm-record-export.sh"
  mv "$case_dir/config" "$case_dir/config-target"
  ln -s "$case_dir/config-target" "$case_dir/config"
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "unopted symlinked config teardown: $(cat "$case_dir/stderr")"
  assert_absent "$case_dir/state/task-x1.meta" "unopted symlinked config retained metadata"
  assert_absent "$case_dir/state/task-x1.status" "unopted symlinked config retained status"
  pass "unopted teardown ignores symlinked config when record export is absent"
}

test_record_export_archives_before_teardown_or_preserves_sources_on_failure() {
  local case_dir export_root archive rc mode
  for mode in success failure inaccessible-config; do
    case_dir=$(make_case "record-export-$mode")
    write_meta "$case_dir" local-only ship
    export_root="$TMP_ROOT/record-export-$mode-out"
    printf '%s\n' "$export_root" > "$case_dir/config/record-export-root"
    mkdir -p "$case_dir/state/task-x1.inbox/handled"
    printf 'working: export me\ndone: complete\n' > "$case_dir/state/task-x1.status"
    printf 'pending captain text\n' > "$case_dir/state/task-x1.inbox/001.msg"
    printf 'handled captain text\n' > "$case_dir/state/task-x1.inbox/handled/002.msg"
    cp "$case_dir/state/task-x1.meta" "$case_dir/expected.meta"
    cp "$case_dir/state/task-x1.status" "$case_dir/expected.status"
    if [ "$mode" = failure ]; then
      printf 'not an export directory\n' > "$export_root"
    elif [ "$mode" = inaccessible-config ]; then
      mv "$case_dir/config" "$case_dir/config-target"
      ln -s "$case_dir/config-target" "$case_dir/config"
    fi
    rc=0
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    if [ "$mode" = success ]; then
      expect_code 0 "$rc" "record export teardown: $(cat "$case_dir/stderr")"
      archive="$export_root/archive/task-x1/teardown-test-task-x1"
      cmp -s "$case_dir/expected.meta" "$archive/meta" || fail "teardown archive lost metadata"
      cmp -s "$case_dir/expected.status" "$archive/status" || fail "teardown archive lost status"
      assert_grep 'pending captain text' "$archive/inbox/001.msg" "teardown archive lost a pending steer"
      assert_grep 'handled captain text' "$archive/inbox/handled/002.msg" "teardown archive lost a handled steer"
      assert_present "$archive/manifest.v1.json" "teardown archive did not commit its manifest"
      assert_absent "$case_dir/state/task-x1.meta" "successful export retained metadata"
      assert_absent "$case_dir/state/task-x1.status" "successful export retained status"
      assert_absent "$case_dir/state/task-x1.inbox" "successful export retained inbox"
    else
      [ "$rc" -ne 0 ] || fail "teardown ignored a record export failure in $mode mode: $(cat "$case_dir/stderr")"
      assert_grep 'record export' "$case_dir/stderr" \
        "teardown did not report the export failure reason"
      assert_grep 'retaining task records for retry' "$case_dir/stderr" \
        "teardown did not explain its record-preservation refusal"
      assert_present "$case_dir/state/task-x1.meta" "failed export removed metadata"
      assert_present "$case_dir/state/task-x1.status" "failed export removed status"
      assert_present "$case_dir/state/task-x1.inbox/001.msg" "failed export removed a pending steer"
      assert_present "$case_dir/state/task-x1.inbox/handled/002.msg" "failed export removed a handled steer"
    fi
  done
  pass "teardown commits the record archive before deleting sources and fails closed when export cannot commit"
}

test_record_export_captures_forced_secondmate_sub_state() {
  local case_dir home export_root archive rc=0
  case_dir=$(make_case record-export-secondmate-child)
  write_meta "$case_dir" local-only secondmate
  home="$case_dir/secondmate-home"
  export_root="$TMP_ROOT/record-export-secondmate-child-out"
  mkdir -p "$home/state/child.inbox/handled" "$home/data" "$home/config" "$home/projects"
  printf 'task-x1\n' > "$home/.fm-secondmate-home"
  printf 'home=%s\n' "$home" >> "$case_dir/state/task-x1.meta"
  fm_write_meta "$home/state/child.meta" \
    "window=firstmate:fm-child" \
    "kind=scout" \
    "mode=local-only" \
    "project=$case_dir/project" \
    "worktree=$case_dir/wt" \
    "spawn_gen=child-generation"
  printf 'done: child complete\n' > "$home/state/child.status"
  printf 'pending child steer\n' > "$home/state/child.inbox/001.msg"
  printf 'handled child steer\n' > "$home/state/child.inbox/handled/002.msg"
  printf '%s\n' "$export_root" > "$case_dir/config/record-export-root"
  run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "forced secondmate record export: $(cat "$case_dir/stderr")"
  archive="$export_root/archive/child/child-generation"
  assert_present "$archive/meta" "secondmate child archive lost metadata"
  assert_grep 'done: child complete' "$archive/status" "secondmate child archive lost status"
  assert_grep 'pending child steer' "$archive/inbox/001.msg" "secondmate child archive lost pending inbox"
  assert_grep 'handled child steer' "$archive/inbox/handled/002.msg" "secondmate child archive lost handled inbox"
  assert_present "$archive/manifest.v1.json" "secondmate child archive did not commit"
  assert_absent "$home" "forced secondmate teardown retained the child home"
  pass "forced secondmate teardown exports task records from the child sub-state"
}

test_record_export_waits_for_endpoint_quiescence_before_archiving() {
  local case_dir export_root archive rc=0
  case_dir=$(make_case record-export-close-retry)
  write_meta "$case_dir" local-only ship
  export_root="$TMP_ROOT/record-export-close-retry-out"
  printf '%s\n' "$export_root" > "$case_dir/config/record-export-root"
  mkdir -p "$case_dir/state/task-x1.inbox/handled"
  printf 'done: before refusal\n' > "$case_dir/state/task-x1.status"
  printf 'before refusal\n' > "$case_dir/state/task-x1.inbox/001.msg"
  cat > "$case_dir/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  kill-window) exit 1 ;;
  list-windows) printf '%s\n' fm-task-x1 ;;
esac
exit 0
SH
  chmod +x "$case_dir/fakebin/tmux"

  run_teardown "$case_dir" > "$case_dir/first.stdout" 2> "$case_dir/first.stderr" || rc=$?
  expect_code 1 "$rc" "record-export-close-retry: endpoint close should refuse"
  assert_grep "could not be closed" "$case_dir/first.stderr" \
    "record-export-close-retry: first attempt did not reach endpoint refusal"
  assert_absent "$export_root/archive/task-x1/teardown-test-task-x1" \
    "record-export-close-retry: archive published while the endpoint remained live"
  assert_present "$case_dir/state/task-x1.meta" \
    "record-export-close-retry: endpoint refusal removed metadata"

  printf 'done: after refusal\n' > "$case_dir/state/task-x1.status"
  printf 'after refusal\n' > "$case_dir/state/task-x1.inbox/001.msg"
  cat > "$case_dir/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$case_dir/fakebin/tmux"
  rc=0
  run_teardown "$case_dir" > "$case_dir/retry.stdout" 2> "$case_dir/retry.stderr" || rc=$?
  expect_code 0 "$rc" "record-export-close-retry: retry should complete"
  archive="$export_root/archive/task-x1/teardown-test-task-x1"
  assert_grep "done: after refusal" "$archive/status" \
    "record-export-close-retry: retry archive contains status from before endpoint quiescence"
  assert_grep "after refusal" "$archive/inbox/001.msg" \
    "record-export-close-retry: retry archive contains inbox from before endpoint quiescence"
  assert_absent "$case_dir/state/task-x1.meta" \
    "record-export-close-retry: successful retry retained task metadata"
  pass "record export waits for endpoint quiescence and retry captures records changed after refusal"
}

test_status_archive_reuse_and_retention() {
  local case_dir rc archive
  case_dir=$(make_case status-archive-reuse)
  write_meta "$case_dir" local-only ship
  touch "$case_dir/config/status-archive"
  mkdir -p "$case_dir/data/task-x1" "$case_dir/data/old" "$case_dir/outside"
  printf 'first generation\n' > "$case_dir/data/task-x1/status.log"
  printf 'outside sentinel\n' > "$case_dir/outside/status.log"
  ln -s "$case_dir/outside/status.log" "$case_dir/data/task-x1/status.1.log"
  ln -s "$case_dir/outside" "$case_dir/data/symlink-task"
  printf 'expired\n' > "$case_dir/data/old/status.log"
  printf 'report survives\n' > "$case_dir/data/old/report.md"
  printf 'unowned file survives\n' > "$case_dir/data/old/status.notes.log"
  touch -t 200001010000 "$case_dir/data/old/"* "$case_dir/outside/status.log"
  printf 'done: second generation\n' > "$case_dir/state/task-x1.status"
  touch -t 200001010000 "$case_dir/state/task-x1.status"
  rc=0
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "status archive reuse"
  assert_grep 'first generation' "$case_dir/data/task-x1/status.log" "first archive overwritten"
  archive="$case_dir/data/task-x1/status.2.log"
  assert_grep 'second generation' "$archive" "reused ID did not select a fresh archive"
  assert_grep 'outside sentinel' "$case_dir/outside/status.log" "archive or pruning followed a symlink"
  [ -L "$case_dir/data/task-x1/status.1.log" ] || fail "archive replaced an existing symlink"
  assert_absent "$case_dir/data/old/status.log" "expired status archive survived pruning"
  assert_present "$case_dir/data/old/report.md" "pruning removed other task data"
  assert_present "$case_dir/data/old/status.notes.log" "pruning removed an unowned filename"
  pass "reused task IDs never overwrite archives and retention removes only old owned logs"
}

test_status_archive_unsafe_paths_refuse() {
  local case_dir rc unsafe
  for unsafe in source data task children; do
    case_dir=$(make_case "status-archive-unsafe-$unsafe")
    write_meta "$case_dir" local-only ship
    touch "$case_dir/config/status-archive"
    mkdir -p "$case_dir/outside"
    printf 'untouched\n' > "$case_dir/outside/sentinel"
    printf 'done: complete\n' > "$case_dir/state/task-x1.status"
    case "$unsafe" in
      source) rm "$case_dir/state/task-x1.status"; ln -s "$case_dir/outside/sentinel" "$case_dir/state/task-x1.status" ;;
      data) rmdir "$case_dir/data"; ln -s "$case_dir/outside" "$case_dir/data" ;;
      task) ln -s "$case_dir/outside" "$case_dir/data/task-x1" ;;
      children) mkdir -p "$case_dir/data/task-x1"; ln -s "$case_dir/outside" "$case_dir/data/task-x1/children" ;;
    esac
    rc=0
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    if [ "$unsafe" = data ]; then
      expect_code 0 "$rc" "configured symlinked data root"
      assert_grep 'done: complete' "$case_dir/outside/task-x1/status.log" "archive did not use physical data root"
    elif [ "$unsafe" = children ]; then
      expect_code 0 "$rc" "pruning ignores symlinked children: $(cat "$case_dir/stderr")"
    else
      [ "$rc" -ne 0 ] || fail "unsafe $unsafe archive path accepted"
      assert_present "$case_dir/state/task-x1.status" "refusal lost status"
    fi
    assert_grep 'untouched' "$case_dir/outside/sentinel" "unsafe path changed outside data"
    assert_absent "$case_dir/outside/status.log" "archive escaped through symlink"
  done
  pass "archive sources and directories reject symlinks; pruning never follows children links"
}

test_status_archive_failed_publish_preserves_presentation() {
  local case_dir rc
  case_dir=$(make_case status-archive-failed-publish)
  prepare_status_archive_presentation "$case_dir"
  cp "$case_dir/state/.status-presentation-cursor" "$case_dir/cursor.before"
  cp "$case_dir/state/.seen-task-x1_status" "$case_dir/seen.before"
  install_status_archive_publish_probe "$case_dir"
  rc=0
  FM_ARCHIVE_TEST_CASE="$case_dir" FM_ARCHIVE_TEST_MODE=fail \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "failed archive publication"
  assert_present "$case_dir/publish-entered" "fixture never attempted publication"
  cmp -s "$case_dir/cursor.before" "$case_dir/state/.status-presentation-cursor" || fail "failed archive retired presentation cursor"
  cmp -s "$case_dir/seen.before" "$case_dir/state/.seen-task-x1_status" || fail "failed archive cleared seen marker"
  assert_present "$case_dir/state/.task-x1.home-appends" "failed archive cleared home append ledger"
  assert_present "$case_dir/state/task-x1.status" "failed archive lost live history"
  assert_present "$case_dir/state/task-x1.meta" "failed archive removed task metadata"
  FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/state" FM_CONFIG_OVERRIDE="$case_dir/config" FM_DATA_OVERRIDE="$case_dir/data" \
    bash "$ROOT/bin/fm-wake-drain.sh" > "$case_dir/after" 2>> "$case_dir/drain.err" || fail "retry presentation failed"
  assert_no_grep 'archived note' "$case_dir/after" "failed archive re-presented note"
  assert_no_grep 'archived outcome' "$case_dir/after" "failed archive re-presented outcome"
  pass "failed archive publication preserves presentation and watcher bookkeeping"
}

test_status_archive_cursor_failure_retries_without_duplicate() {
  local case_dir rc
  case_dir=$(make_case status-archive-cursor-retry)
  prepare_status_archive_presentation "$case_dir"
  cp "$case_dir/state/task-x1.status" "$case_dir/expected"
  cp "$case_dir/state/.status-presentation-cursor" "$case_dir/cursor.before"
  printf 'broken\tidentity\tnot-an-offset\t0\n' >> "$case_dir/state/.status-presentation-cursor"
  cp "$case_dir/state/.status-presentation-cursor" "$case_dir/cursor.malformed"
  rc=0
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "malformed presentation cursor"
  assert_present "$case_dir/state/task-x1.status" "cursor failure lost live history"
  cmp -s "$case_dir/cursor.malformed" "$case_dir/state/.status-presentation-cursor" \
    || fail "cursor failure changed presentation rows"
  assert_absent "$case_dir/data/task-x1/status.log" "failed retirement left a duplicate archive"
  assert_present "$case_dir/state/task-x1.meta" "cursor failure removed task metadata"
  cp "$case_dir/cursor.before" "$case_dir/state/.status-presentation-cursor"
  rc=0
  run_teardown "$case_dir" > "$case_dir/retry.stdout" 2> "$case_dir/retry.stderr" || rc=$?
  expect_code 0 "$rc" "retry after cursor repair"
  cmp -s "$case_dir/expected" "$case_dir/data/task-x1/status.log" || fail "retry archive lost history"
  assert_absent "$case_dir/state/task-x1.status" "successful retry retained live status"
  assert_absent "$case_dir/data/task-x1/status.1.log" "retry wrote a duplicate archive"
  pass "cursor retirement failure removes its archive so retry publishes one history"
}

test_status_archive_publish_and_cold_log_stay_inert() {
  local case_dir rc text
  case_dir=$(make_case status-archive-inert)
  prepare_status_archive_presentation "$case_dir"
  install_status_archive_publish_probe "$case_dir"
  rc=0
  FM_ARCHIVE_TEST_CASE="$case_dir" FM_ARCHIVE_TEST_MODE=scan \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "archive publication: $(cat "$case_dir/stderr")"
  assert_present "$case_dir/publish-entered" "fixture never attempted publication"
  [ ! -s "$case_dir/publish-signals" ] || fail "archival caused a spurious watcher wake"
  assert_present "$case_dir/data/task-x1/status.log" "archive absent"
  for text in task-x1.status .task-x1.home-appends .seen-task-x1_status .hb-surfaced-task-x1 .task-x1.open-decisions-cursor; do
    assert_absent "$case_dir/state/$text" "retirement left live bookkeeping"
  done
  assert_no_grep 'task-x1' "$case_dir/state/.status-presentation-cursor" "retirement left presentation cursor"
  printf 'blocked: archive must stay cold\n' >> "$case_dir/data/task-x1/status.log"
  FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/state" FM_CONFIG_OVERRIDE="$case_dir/config" FM_DATA_OVERRIDE="$case_dir/data" \
    bash "$ROOT/bin/fm-wake-drain.sh" > "$case_dir/after" 2>> "$case_dir/drain.err" || fail "post-retirement presentation failed"
  for text in task-x1 'archive must stay cold' 'archived note'; do
    assert_no_grep "$text" "$case_dir/after" "archive re-presented"
  done
  FM_STATE_OVERRIDE="$case_dir/state" FM_DATA_OVERRIDE="$case_dir/data" bash -c '
    . "$1/bin/fm-watch.sh"
    scan_signals
    status_presentation_snapshot "$STATE"
  ' _ "$ROOT" > "$case_dir/snapshot" || fail "cold archive snapshot failed"
  [ ! -s "$case_dir/snapshot" ] || fail "watcher or snapshot consumed archive"
  pass "archive publication and cold logs never re-wake or re-present"
}

test_status_archive_pruning_failure_warns_and_completes() {
  local case_dir rc operation
  for operation in rm find; do
    case_dir=$(make_case "status-archive-prune-failure-$operation")
    write_meta "$case_dir" local-only ship
    touch "$case_dir/config/status-archive"
    printf 'done: current history\n' > "$case_dir/state/task-x1.status"
    mkdir -p "$case_dir/data/unrelated-old"
    printf 'expired\n' > "$case_dir/data/unrelated-old/status.log"
    touch -t 200001010000 "$case_dir/data/unrelated-old/status.log"
    cat > "$case_dir/fakebin/$operation" <<'SH'
#!/usr/bin/env bash
for arg in "$@"; do
  case "$arg" in */unrelated-old|*/unrelated-old/status.log) exit 1 ;; esac
done
exec "${FM_ARCHIVE_TEST_COMMAND:?}" "$@"
SH
    chmod +x "$case_dir/fakebin/$operation"
    rc=0
    FM_ARCHIVE_TEST_COMMAND="$(command -v "$operation")" run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 0 "$rc" "unrelated archive $operation failure aborted teardown"
    grep -E 'warning:.*unrelated-old' "$case_dir/stderr" >/dev/null || fail "pruning failure did not name its path"
    assert_grep 'current history' "$case_dir/data/task-x1/status.log" "pruning failure lost current archive"
    assert_absent "$case_dir/state/task-x1.meta" "pruning failure retained current metadata"
    assert_present "$case_dir/data/unrelated-old/status.log" "failure fixture did not preserve expired archive"
  done
  pass "retention failures warn without aborting unrelated teardown"
}

test_status_archive_missing_status_noop() {
  local case_dir rc
  case_dir=$(make_case status-archive-missing-status)
  write_meta "$case_dir" local-only ship
  touch "$case_dir/config/status-archive"
  mkdir -p "$case_dir/state/.status-presentation-lock"
  printf '%s\n' "$$" > "$case_dir/state/.status-presentation-lock/pid"
  printf 'neighbor\tidentity\t0\t0\n' > "$case_dir/state/.status-presentation-cursor"
  cp "$case_dir/state/.status-presentation-cursor" "$case_dir/cursor.before"
  # A regression must fail within a bound, not wait forever on our live lock.
  . "$ROOT/bin/fm-timeout-lib.sh"
  rc=0
  FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$ROOT" FM_STATE_OVERRIDE="$case_dir/state" FM_DATA_OVERRIDE="$case_dir/data" \
    FM_CONFIG_OVERRIDE="$case_dir/config" PATH="$case_dir/fakebin:$PATH" \
    fm_run_timed 20 "$TEARDOWN" task-x1 > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "local missing-status retirement"
  cmp -s "$case_dir/cursor.before" "$case_dir/state/.status-presentation-cursor" || fail "missing-status no-op rewrote neighboring cursor"
  assert_present "$case_dir/state/.status-presentation-lock" "missing-status no-op contended with presentation lock"
  assert_absent "$case_dir/data/task-x1" "missing-status no-op created empty archive"
  pass "local missing-status retirement stays lock-free without creating an archive"
}

test_status_archive_nested_secondmate_children() {
  local case_dir home nested_home rc unsafe
  for unsafe in none children; do
    case_dir=$(make_case "status-archive-nested-$unsafe")
    write_meta "$case_dir" local-only secondmate
    home="$case_dir/secondmate-home"
    nested_home="$home/nested-home"
    mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects" \
      "$nested_home/state" "$nested_home/data" "$nested_home/config" "$nested_home/projects"
    printf 'task-x1\n' > "$home/.fm-secondmate-home"
    printf 'nested-sm\n' > "$nested_home/.fm-secondmate-home"
    printf 'home=%s\n' "$home" >> "$case_dir/state/task-x1.meta"
    fm_write_meta "$home/state/nested-sm.meta" "window=firstmate:fm-nested-sm" \
      "kind=secondmate" "mode=local-only" "home=$nested_home" "project=$case_dir/project" "worktree=$case_dir/wt"
    fm_write_meta "$nested_home/state/grandchild.meta" "window=firstmate:fm-grandchild" \
      "kind=scout" "mode=local-only" "project=$case_dir/project" "worktree=$case_dir/wt"
    touch "$case_dir/config/status-archive"
    printf 'done: parent history\n' > "$case_dir/state/task-x1.status"
    printf 'done: child history\n' > "$home/state/nested-sm.status"
    printf 'done: grandchild history\n' > "$nested_home/state/grandchild.status"
    printf 'marker\n' > "$case_dir/state/.paused-overdue-task-x1"
    printf 'marker\n' > "$home/state/.paused-overdue-nested-sm"
    printf 'marker\n' > "$nested_home/state/.paused-overdue-grandchild"
    if [ "$unsafe" = children ]; then
      mkdir -p "$case_dir/data/task-x1" "$case_dir/outside"
      ln -s "$case_dir/outside" "$case_dir/data/task-x1/children"
    fi
    rc=0
    run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    if [ "$unsafe" = children ]; then
      expect_code 1 "$rc" "symlinked child archive directory"
      assert_present "$nested_home/state/grandchild.status" "unsafe child archive lost history"
      assert_absent "$case_dir/outside/nested-sm" "child archive escaped through symlink"
    else
      expect_code 0 "$rc" "nested secondmate status archive: $(cat "$case_dir/stderr")"
      assert_grep 'parent history' "$case_dir/data/task-x1/status.log" "parent history missing"
      assert_grep 'child history' "$case_dir/data/task-x1/children/nested-sm/status.log" "child history missing"
      assert_grep 'grandchild history' "$case_dir/data/task-x1/children/nested-sm/children/grandchild/status.log" "grandchild history missing"
      assert_absent "$case_dir/state/.paused-overdue-task-x1" "parent overdue marker survived teardown"
      assert_absent "$home/state/.paused-overdue-nested-sm" "child overdue marker survived teardown"
      assert_absent "$nested_home/state/.paused-overdue-grandchild" "grandchild overdue marker survived teardown"
      assert_absent "$home" "forced retirement retained secondmate home"
    fi
  done
  pass "forced secondmate retirement preserves two descendant levels and refuses linked child directories"
}

# A fake lsof marks the first reaper scan and writes the worker's last change
# after the initial landed-work proof. No real endpoint or pool is touched.
test_work_written_at_reap_boundary_is_preserved() {
  local backend change case_dir rc before kind replay_rc failed=0
  for backend in orca tmux; do
    for change in reap-refusal tracked untracked commit clean force scout; do
      (
      case_dir=$(make_case "post-reap-$backend-$change")
      kind=ship
      [ "$change" != scout ] || kind=scout
      write_meta "$case_dir" no-mistakes "$kind"
      wt_commit_file "$case_dir" worker.txt baseline
      add_fork_with_pushed_branch "$case_dir"
      before=$(git -C "$case_dir/wt" rev-parse HEAD)
      seed_backlog_in_flight "$case_dir" "$kind"
      mkdir -p "$case_dir/data/task-x1" "$case_dir/state/task-x1.inbox"
      printf 'report\n' > "$case_dir/data/task-x1/report.md"
      printf 'working: retained history\n' > "$case_dir/state/task-x1.status"
      printf 'retained steer\n' > "$case_dir/state/task-x1.inbox/001.msg"
      printf 'decisions_reviewed=1\ndecision_keys=\n' >> "$case_dir/state/task-x1.meta"
      if [ "$backend" = orca ]; then
        sed 's/^window=.*/window=fm-task-x1/' "$case_dir/state/task-x1.meta" > "$case_dir/meta-new"
        mv "$case_dir/meta-new" "$case_dir/state/task-x1.meta"
        printf 'backend=orca\nterminal=term-test\norca_worktree_id=wt-test::/orca/wt-test\n' >> "$case_dir/state/task-x1.meta"
      fi
      cat > "$case_dir/fakebin/lsof" <<'SH'
#!/usr/bin/env bash
if [ ! -e "$FM_REAP_CASE/reap-boundary" ]; then
  : > "$FM_REAP_CASE/reap-boundary"
  case "$FM_REAP_CHANGE" in
    reap-refusal|tracked|force|scout) printf 'late edit\n' > "$FM_REAP_CASE/wt/worker.txt" ;;
    untracked) printf 'late file\n' > "$FM_REAP_CASE/wt/late.txt" ;;
    commit)
      printf 'late commit\n' > "$FM_REAP_CASE/wt/worker.txt"
      "$REAL_GIT_FOR_TEST" -C "$FM_REAP_CASE/wt" add worker.txt
      "$REAL_GIT_FOR_TEST" -C "$FM_REAP_CASE/wt" commit -qm 'late worker commit' || exit 2
      ;;
  esac
fi
[ "$FM_REAP_CHANGE" != reap-refusal ] || exit 1
exit 0
SH
      cat > "$case_dir/fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
printf 'return\n' >> "$FM_REAP_CASE/removal.log"
exit 0
SH
      cat > "$case_dir/fakebin/orca" <<'SH'
#!/usr/bin/env bash
case "${1:-} ${2:-}" in
  'worktree show')
    printf '{"ok":true,"result":{"worktree":{"id":"wt-test::/orca/wt-test","path":"%s"}}}\n' "$FM_REAP_CASE/wt" ;;
  'worktree rm')
    printf 'remove\n' >> "$FM_REAP_CASE/removal.log"
    printf '{"ok":true,"result":{}}\n' ;;
  'terminal close') printf '{"ok":true,"result":{}}\n' ;;
  *) printf '{"ok":true,"result":{}}\n' ;;
esac
SH
      chmod +x "$case_dir/fakebin/lsof" "$case_dir/fakebin/treehouse" "$case_dir/fakebin/orca"
      rc=0
      if [ "$change" = force ]; then
        FM_PROC_ROOT_OVERRIDE="$case_dir/no-proc" \
        FM_HOME="$case_dir" FM_REAP_CASE="$case_dir" FM_REAP_CHANGE="$change" \
          run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
      else
        FM_PROC_ROOT_OVERRIDE="$case_dir/no-proc" \
        FM_HOME="$case_dir" FM_REAP_CASE="$case_dir" FM_REAP_CHANGE="$change" \
          run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
      fi
      assert_present "$case_dir/reap-boundary" "$backend/$change: did not reach the reaper: $(cat "$case_dir/stderr")"
      case "$change" in
        reap-refusal|tracked|untracked|commit)
          expect_code 1 "$rc" "$backend/$change: late work must refuse teardown"
          assert_grep REFUSED "$case_dir/stderr" "$backend/$change: refusal missing"
          if [ "$change" = reap-refusal ]; then
            assert_grep 'lsof failed' "$case_dir/stderr" "$backend/$change: reaper refusal missing"
          fi
          assert_absent "$case_dir/removal.log" "$backend/$change: returned or removed late work"
          [ "$(git -C "$case_dir/wt" symbolic-ref --short HEAD)" = fm/task-x1 ] \
            || fail "$backend/$change: task branch was detached or deleted"
          if [ "$change" = commit ]; then
            [ "$(git -C "$case_dir/wt" rev-parse HEAD)" != "$before" ] \
              || fail "$backend/$change: late commit missing"
            assert_grep 'late commit' "$case_dir/wt/worker.txt" "$backend/$change: late bytes missing"
          elif [ "$change" = tracked ] || [ "$change" = reap-refusal ]; then
            assert_grep 'late edit' "$case_dir/wt/worker.txt" "$backend/$change: late edit missing"
          else
            assert_grep 'late file' "$case_dir/wt/late.txt" "$backend/$change: late file missing"
          fi
          # Startup replay must not consume the retained task through a close
          # marker prepared before the second proof refused.
          replay_rc=0
          FM_HOME="$case_dir" FM_ROOT_OVERRIDE="$ROOT" bash -c '
            . "$1/bin/fm-tasks-axi-lib.sh"
            . "$1/bin/fm-backlog-transition-lib.sh"
            fm_backlog_close_marker_replay "$2/state" "$2/state/task-x1.backlog-close" "$2/data" || {
              printf "replay failed: %s\n" "$FM_BACKLOG_TRANSITION_ERROR" >&2
              exit 1
            }
          ' _ "$ROOT" "$case_dir" || replay_rc=$?
          if [ "$change" = reap-refusal ]; then
            printf '%s: teardown_exit=%s replay_exit=%s metadata_after_replay=%s backlog_after_replay=%s\n' \
              "$backend/$change" "$rc" "$replay_rc" \
              "$(if [ -f "$case_dir/state/task-x1.meta" ]; then printf retained; else printf missing; fi)" \
              "$(backlog_row_state "$case_dir")"
          fi
          expect_code 0 "$replay_rc" "$backend/$change: replay failed"
          assert_present "$case_dir/state/task-x1.meta" "$backend/$change: metadata lost"
          assert_present "$case_dir/state/task-x1.status" "$backend/$change: status lost"
          assert_present "$case_dir/state/task-x1.inbox/001.msg" "$backend/$change: inbox lost"
          [ "$(backlog_row_state "$case_dir")" = in_flight ] \
            || fail "$backend/$change: backlog closed despite retained work"
          ;;
        *)
          expect_code 0 "$rc" "$backend/$change: authorized teardown should complete: $(cat "$case_dir/stderr")"
          assert_present "$case_dir/removal.log" "$backend/$change: removal missing"
          assert_absent "$case_dir/state/task-x1.meta" "$backend/$change: cleanup incomplete"
          ;;
      esac
      ) || failed=$((failed + 1))
    done
  done
  [ "$failed" -eq 0 ] || fail "$failed post-reap boundary cases failed"
  pass "post-reap proof retains late work and retry records on ordinary and Orca paths, preserving clean/force/scout behavior"
}

test_merge_chain_pipe_masked_refusal_does_not_clean_up() {
  local case_dir head rc merge_rc statuses
  case_dir=$(make_pushed_pr_case merge-chain-pipe)
  add_gh_pr_state "$case_dir" OPEN
  head=$(git -C "$case_dir/wt" rev-parse HEAD)

  set +e
  run_pr_merge "$case_dir" 2>&1 | tail -n 5 > "$case_dir/merge.out"
  statuses=("${PIPESTATUS[@]}")
  merge_rc=${statuses[0]}
  rc=${statuses[1]}
  set -e
  [ "$merge_rc" -ne 0 ] || fail "merge-chain-pipe: test setup: the merge was expected to be refused"
  expect_code 0 "$rc" "merge-chain-pipe: the pipe should mask the refused merge, as in the incidents"

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "merge-chain-pipe: cleanup after a masked merge refusal must refuse"
  assert_open_pr_cleanup_refused "$case_dir" merge-chain-pipe "$head"
  pass "a merge refusal masked by a pipe cannot be cleaned up as landed work"
}

test_merge_chain_semicolon_masked_refusal_does_not_clean_up() {
  local case_dir head rc
  case_dir=$(make_pushed_pr_case merge-chain-semicolon)
  add_gh_pr_state "$case_dir" OPEN
  head=$(git -C "$case_dir/wt" rev-parse HEAD)

  set +e
  { run_pr_merge "$case_dir" > "$case_dir/merge.out" 2>&1 ; run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" ; }
  rc=$?
  set -e
  expect_code 1 "$rc" "merge-chain-semicolon: the ';' chain must end in a refused cleanup"
  assert_open_pr_cleanup_refused "$case_dir" merge-chain-semicolon "$head"
  pass "a merge refusal followed by ';' cleanup cannot be cleaned up as landed work"
}

test_closed_unmerged_pr_refuses_and_force_discards() {
  local case_dir head rc
  case_dir=$(make_pushed_pr_case merge-chain-closed)
  add_gh_pr_state "$case_dir" CLOSED
  head=$(git -C "$case_dir/wt" rev-parse HEAD)
  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "merge-chain-closed: a closed-unmerged PR must refuse"
  grep -F 'forge state: CLOSED' "$case_dir/stderr" >/dev/null \
    || fail "merge-chain-closed: refusal did not report the forge state: $(cat "$case_dir/stderr")"
  assert_open_pr_cleanup_refused "$case_dir" merge-chain-closed "$head"

  set +e
  run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 0 "$rc" "merge-chain-closed: explicit discard authority must still clean up: $(cat "$case_dir/stderr")"
  assert_absent "$case_dir/state/task-x1.meta" "merge-chain-closed: --force left the task record"
  pass "a closed-unmerged recorded PR refuses cleanup, and --force still discards"
}

test_unreadable_forge_or_retry_without_worktree_is_not_refused() {
  local case_dir rc
  # No gh answer: the guard cannot read the forge and leaves the call to the
  # landed-work proof, which accepts the pushed branch.
  case_dir=$(make_pushed_pr_case merge-chain-unreadable)
  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 0 "$rc" "merge-chain-unreadable: an unreadable forge must keep the content-landed behaviour: $(cat "$case_dir/stderr")"
  assert_absent "$case_dir/state/task-x1.meta" "merge-chain-unreadable: cleanup left the task record"

  # A retry after an earlier attempt removed the worktree and the merge marker
  # must not be refused, even though the forge still reads the PR as open.
  case_dir=$(make_pushed_pr_case merge-chain-retry)
  add_gh_pr_state "$case_dir" OPEN
  git -C "$case_dir/project" worktree remove --force "$case_dir/wt"
  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  if grep -F "is not verified merged" "$case_dir/stderr" >/dev/null; then
    fail "merge-chain-retry: a retry without its worktree was refused by the merge-chain guard: $(cat "$case_dir/stderr")"
  fi
  pass "an unreadable forge or a retry without its worktree is not refused by the merge-chain guard"
}

test_verified_merge_allows_cleanup_of_pushed_pr_task() {
  local case_dir rc head
  # A confirmed merge recorded by this home needs no forge read.
  case_dir=$(make_pushed_pr_case merge-chain-marker)
  mark_merge_confirmed "$case_dir" "$MERGE_CHAIN_PR"
  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 0 "$rc" "merge-chain-marker: a confirmed merge should clean up: $(cat "$case_dir/stderr")"
  [ "$(backlog_row_state "$case_dir")" = "done" ] \
    || fail "merge-chain-marker: cleanup did not close the task"

  # A confirmed merge of a different PR is no proof for this one.
  case_dir=$(make_pushed_pr_case merge-chain-other-marker)
  add_gh_pr_state "$case_dir" OPEN
  mark_merge_confirmed "$case_dir" https://github.com/example/repo/pull/8
  head=$(git -C "$case_dir/wt" rev-parse HEAD)
  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "merge-chain-other-marker: another PR's merge must not count"
  assert_open_pr_cleanup_refused "$case_dir" merge-chain-other-marker "$head"

  # The captain merged on the forge and the merge poll has not seen it yet.
  case_dir=$(make_pushed_pr_case merge-chain-forge-merged)
  add_gh_pr_state "$case_dir" MERGED
  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 0 "$rc" "merge-chain-forge-merged: a forge-merged PR should clean up: $(cat "$case_dir/stderr")"
  assert_absent "$case_dir/state/task-x1.meta" "merge-chain-forge-merged: cleanup left the task record"
  pass "a recorded PR confirmed merged by this home or by the forge still cleans up"
}

test_merge_chain_pipe_masked_refusal_does_not_clean_up
test_merge_chain_semicolon_masked_refusal_does_not_clean_up
test_closed_unmerged_pr_refuses_and_force_discards
test_unreadable_forge_or_retry_without_worktree_is_not_refused
test_verified_merge_allows_cleanup_of_pushed_pr_task
test_hidden_untracked_work_refuses_before_return
test_content_fallback_git_capability_boundary
test_work_written_at_reap_boundary_is_preserved
test_status_archive_opt_in
test_record_hygiene_archive_survives_status_archive_prune
test_record_export_config_absent_never_reads_the_exporter
test_record_export_unopted_symlinked_config_does_not_block_teardown
test_record_export_archives_before_teardown_or_preserves_sources_on_failure
test_record_export_captures_forced_secondmate_sub_state
test_record_export_waits_for_endpoint_quiescence_before_archiving
test_status_archive_nested_secondmate_children
test_status_archive_missing_status_noop
test_status_archive_reuse_and_retention
test_status_archive_unsafe_paths_refuse
test_status_archive_failed_publish_preserves_presentation
test_status_archive_cursor_failure_retries_without_duplicate
test_status_archive_publish_and_cold_log_stay_inert
test_status_archive_pruning_failure_warns_and_completes
test_missing_startup_source_refuses_before_cleanup
test_unreadable_startup_source_refuses_before_cleanup
test_missing_adapter_sibling_refuses_before_cleanup
test_forced_child_missing_adapter_sibling_refuses_before_cleanup
test_forced_secondmate_own_missing_adapter_sibling_refuses_before_child_cleanup
test_retained_sources_still_reach_the_ordinary_refusal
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
test_teardown_missing_busy_sidecar_completes
test_teardown_retires_polytoken_wiring_on_pool_return
test_teardown_preserves_tracked_polytoken_layer
test_teardown_preserves_ignored_project_polytoken_layer
test_teardown_leaves_polytoken_layer_for_other_harnesses
test_herdr_teardown_clears_escalation_marker
test_herdr_flat_teardown_refuses_orphaning_records_then_retry_completes
test_herdr_flat_teardown_refuses_records_on_unparseable_presence
test_herdr_flat_teardown_preflight_refuses_before_changes
test_herdr_teardown_presentation_lock_namespace_is_per_account
test_forced_secondmate_herdr_child_preflight_refuses_before_changes
test_forced_secondmate_teardown_holds_descendant_lifecycle_locks
test_forced_secondmate_herdr_child_retains_records_when_close_unconfirmed
test_forced_teardown_retains_nested_secondmate_home_when_grandchild_close_unconfirmed
test_herdr_projection_teardown_retires_journal_only_after_confirmed_close
test_herdr_projection_teardown_retains_journal_when_close_unconfirmed
test_herdr_projection_teardown_surfaces_restore_failure_without_blocking_cleanup
test_herdr_projection_teardown_closes_pane_before_returning_its_copy
test_herdr_projection_teardown_refused_close_preserves_task_and_copy
test_teardown_retires_task_watcher_markers_and_orphan_journal
test_teardown_retains_journal_bound_to_another_pane
test_teardown_retires_v1_journal_when_projected_workspace_gone
test_teardown_retains_v1_journal_when_projected_workspace_present
test_teardown_retains_v1_journal_when_workspace_query_ambiguous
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
