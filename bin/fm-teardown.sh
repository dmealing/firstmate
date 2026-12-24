#!/usr/bin/env bash
# Tear down a finished task: return the treehouse worktree, release the Orca
# worktree, or retire a secondmate home; kill the recorded runtime endpoint,
# clear volatile state, and transition this home's backlog item for ship and
# scout tasks before reporting success (a secondmate teardown transitions none,
# since secondmates are not backlog items), then refresh/prune the project's
# clone for PR-based ship tasks.
# An endpoint whose close could not do its job REFUSES before any record naming
# it is removed: those records are the only thing that names what survived, so
# reporting such a close as a completed cleanup strands the endpoint instead of
# merely leaving it behind. endpoint_close_refusal below owns that refusal and
# the conditions for a --force override. bin/fm-backend.sh's
# fm_backend_kill owns what each backend can prove about its own close - an
# already-exited endpoint is not a failure and stays silent.
# Removing state/<id>.meta and landing the backlog transition are one step, not
# two: bin/fm-backlog-transition-lib.sh owns that invariant, and both halves run
# under the task's own meta lock before this script reports success. Because the
# completion links (the PR, the report path, a local-main or discarded note) live
# only in the record being removed, the intended transition is recorded in
# state/<id>.backlog-close first, so a process killed between the halves leaves
# the next session start enough to finish it; a landed close removes that record.
# A close that fails is fatal and loud, preserves its pending-close record, and
# is retried by the next session start. The transition is skipped on a
# config/backlog-backend=manual home and in a markdown home that keeps no
# data/backlog.md; those cases print the manual follow-up. A configured
# non-markdown adapter remains active without a markdown file; any active
# automatic backend without compatible tasks-axi refuses before cleanup.
# None of this loosens the landed-work gates below: the transition runs only on
# the paths that already proceed to remove the record.
# The close - and only the close - is replaced by `tasks-axi reopen` with the
# deliverable recorded while the backlog item is still an open captain call
# (bin/fm-captain-hold.sh `open` owns that predicate), because the policy holds
# the very work item a question gates and cleanup must never retire the
# captain's own question.
# NOTE: this uses `open`'s silent default and depends only on its unchanged
# 0/1/2 exit-code contract. The optional `--identity` output that bin/fm-watch.sh
# asks for prints only on an exit 0 and changes nothing read here.
# The same pending-close record carries that intent as
# `mode=retain`, so an interrupted cleanup replays the retention rather than a
# close. "Cannot tell" refuses before any destructive step, --force does not
# lift the deferral (it authorizes discarding unlanded WORK, never the
# captain's question), and bin/fm-captain-hold.sh answer stays the only act
# that closes the call.
# REFUSES if the worktree holds work that has not LANDED, because cleanup
# hard-resets/removes the worktree and kills its processes. Work has landed when it is
# reachable from any remote-tracking branch other than the local no-mistakes
# mirror (a fork counts as a remote, so upstream-contribution PRs pushed to a
# fork satisfy this in any mode; the mirror is not a forge), after
# refresh_remote_refs has updated those refs from each remote when the local ones
# do not show the work, OR - for a
# normal ship task whose commits are not so reachable - when its PR is merged and
# the forge (GitHub, Forgejo, or - only when config/park-on-review or
# config/auto-land opts this home in - a GitLab merge request) reports a PR head
# that contains the current local work, or its content is
# already present in the up-to-date default branch. This recognizes the common
# squash-merge-then-delete-branch flow, where the branch's own commits live nowhere
# on a remote yet the change is fully in main. A task whose meta records
# base_branch= (bin/fm-spawn.sh) runs that content check against origin's copy of
# its base branch instead of the default branch, and a local-only task with one
# is judged landed against that local base branch (the one bin/fm-merge-local.sh
# fast-forwards) instead of the branch the clone's origin/HEAD record names.
# Squash merges collapse the branch's commits, so per-commit patch ids against main
# no longer match, and a pipeline rebase or fix round can leave the local worktree
# diverged from the PR head. A diverged copy is not treated as landed by heuristic
# guessing: path-set coverage, git cherry, and merge-tree containment each fail to
# prove content landed without also accepting unlanded edits to the same paths.
# Teardown accepts a merged PR whose head contains the current local work (ancestor
# or whitespace-exact patch ids), a clean content-in-default tree match, OR - for
# a PR-based ship with a recorded pr= when those do not match - runs the normal
# `no-mistakes axi sync` in the copy first (treating its refusal as non-fatal, not
# an error) and then also accepts the copy as landed without --force only when all
# three hold: (1) the copy is clean and its HEAD is exactly the `submitted_head`
# of the task's completed validation run, (2) that run's `pushed_head` is exactly
# the head of the task's recorded PR, and (3) the forge reports that PR merged.
# A later local commit, any mismatch, a missing or unreadable validation record, or
# a failed forge read still refuses naming which condition failed, and teardown
# never resets, checks out, or pushes anything to make a copy fit. Anything else
# refuses.
# The PR itself is resolved from the task's recorded pr= when present, or - when
# no pr= was ever recorded (e.g. a yolo-authorized merge on a repo with no PR CI,
# where the usual "checks green" fm-pr-check.sh trigger never fires) - by looking
# up a merged PR whose head branch matches the worktree's branch, fetching its head
# via refs/pull/<n>/head when the branch itself was deleted. So a missing pr= never
# by itself causes a false refusal of landed work.
# A gh lookup error falls back to the content check; if that is also inconclusive,
# teardown refuses rather than risk discarding unlanded work.
# Merge-chain guard: reachability proves the work is safe, not that the task is
# finished. A ship outside local-only mode whose recorded pr= is a GitHub,
# GitLab, or Forgejo pull or merge request is refused teardown without --force
# when a fresh forge read positively reports that PR not merged (open, queued,
# or closed unmerged), unless the merge-notification marker, which
# bin/fm-merge-outcome-lib.sh publishes only after a confirmed merge, names
# exactly the recorded PR. This is what stops `fm-pr-merge.sh ... | tail` or
# `fm-pr-merge.sh ... ; fm-teardown.sh ...` from turning a refused merge into a
# cleanup that closes the task while its PR is still open: such a chain returns
# the last command's status, so the refusal never reached the caller.
# An unreadable forge (no CLI or network, or a GitLab merge request without the
# opt-in above) leaves the decision to the landed-work proof, as before. A
# retry whose worktree an earlier attempt already removed skips the guard.
# require_recorded_pr_merged owns it; --force (explicit discard authority) skips
# it, and scouts, secondmates, local-only ships, tasks with no recorded pr=, and
# a pr= on any other provider never reach it.
# A merge-tree option or execution error reports the content-landed proof as
# unavailable. The merge-tree --write-tree proof requires Git 2.38 or newer.
# Uncommitted changes are never landed. Before return, the dirty check explicitly
# requests all untracked files, even when status.showUntrackedFiles hides them.
# Dirty refusals distinguish untracked-only leftovers from tracked edits and list
# at most ten non-exempt untracked paths. tests/fm-teardown.test.sh covers hidden
# untracked work and the clean return control.
# Firstmate's own hook files (.claude/settings.local.json and the
# .opencode/plugins/fm-*.js plugins) are not the task's work at any git status,
# including tracked-and-modified or deleted, because cleanup removes them itself.
# Every worktree returned to the treehouse pool is first scrubbed of untracked or
# gitignored credential-shaped files (scrub_local_credentials), which the return
# would otherwise hand to the next task leased into that slot.
# local-only projects additionally accept work merged into the local default
# branch, or into the task's recorded base branch when it has one (firstmate
# performs that merge after configured approval), as a fallback for the common
# case where there is no remote at all.
# Safety is proved again after task processes are reaped, before backlog-close
# publication, branch deletion, or worktree return.
# Scout tasks (kind=scout in meta) carve out of that check: their worktree is
# declared scratch and the report at data/<task-id>/report.md is the work
# product. Teardown proceeds only once the report exists and the shared
# unresolved-decision completion gate verifies its captain-held inventory.
# A scratch copy (kind=scout) and a --force run discard untracked content.
# Treehouse's return resets with `git clean -fd`, which never deletes a nested
# git repository, so the pool slot stays dirty and later checkouts skip it.
# Before that return, teardown runs `git clean -ffdq` in the copy, and a forced
# secondmate teardown does the same in each child copy it returns.
# The second -f removes nested repositories, and -x stays off so ignored files remain.
# A ship teardown without --force does not run that clean: it refuses untracked
# entries, except those under the .claude/ allowance, so a nested repository
# there can still survive the return.
# After a return that succeeds, teardown reads `git status --porcelain --untracked-files=all`.
# Any remaining output, a status read that fails, or a copy that is missing or
# no longer a readable worktree is reported at once with the lost pool slot and
# what remains. Teardown then finishes every cleanup step, reports the lost slot
# instead of a clean return, and exits 4. Exit 4 means only "cleaned up, but a
# returned pool slot was lost"; refusals and errors exit 1, and an invalid
# request exits 2. A local retirement of a remote secondmate whose remote run
# exits 4 still completes locally, forwards only the remote lost-slot warning
# to stderr, and then exits 4.
# Before destructive cleanup, teardown validates task check artifacts as
# ordinary single-link files on the state device. It refuses and preserves
# task state when that proof fails; otherwise it removes the task's check,
# trust record, PR sidecar, and publication record with the rest of the
# volatile state.
# That volatile state includes the watcher's per-task .seen-* signature for
# the task's turn-ended file, minted by bin/fm-wake-lib.sh (the .seen-*
# signature for its status file and its .hb-surfaced- heartbeat marker are
# already retired by status_retire_presentation_task) - and, once the
# recorded pane is proven gone, an orphaned Herdr presentation journal: a
# binding of exactly that pane, or a version 1 attempt whose
# token-bearing projected workspace is itself confirmed gone, names nothing the
# session-start sweep could still close, while a journal bound to any other pane
# - or a version 1 attempt whose workspace is still present or unreadable - may
# name a live quarantined space and is retained for that sweep.
# data/<id>/ is deliberately left in place: a successor spawn reads brief.md
# from it.
# Worktree-slot ownership (teardown-slot-collision): a treehouse pool slot is
# reused across tasks, so a stale, duplicated, or drifted worktree= record can
# name a slot a DIFFERENT live task now holds. Cleanup kills every process under
# that path and hard-resets it before returning it, so releasing a slot that is
# not genuinely this task's destroys another worker's live work. Before the first
# cleanup step, teardown verifies record exclusivity: no OTHER task record in
# this home or any locally registered Firstmate home may name the same live path
# in its worktree= or home=. One live path with two task records is the reuse
# collision itself, whichever record is stale. The one exception is a slot whose
# owner claim (below) names another task: this teardown is then records-only and
# touches nothing under the slot, so the scan is skipped rather than stranding
# the stale record and, with it, the claimant's own teardown.
# That scan alone cannot prove THIS record is the current owner, because the task
# that took the slot next may leave no record it can reach - its own worker may
# have exited and its record been cleaned up, or it may live in a home this
# machine does not register - which is how a released-then-reassigned slot was
# returned out from under a live worker (observed 2026-09-07). So teardown also
# reads the slot's own owner claim, written by bin/fm-spawn.sh at the moment the
# slot is taken and dropped here once it is genuinely returned; bin/fm-wake-lib.sh
# owns the claim, its location, and its states. A claim naming another task is
# proof of reassignment: the slot is no longer this task's, so teardown warns,
# names the claimant, and then finishes only this task's own cleanup - endpoint,
# status, records, checks, backlog - while every step that would read or touch
# that slot is skipped: no process kill under it, no dirty or landed-work
# inspection of it, no branch or hook removal in it, no Treehouse return, and
# never the other task's claim. Skipping the inspection discards nothing of this
# task's: whatever unlanded work it had in that slot was already destroyed when
# the pool handed the slot on. Refusing instead would strand the record, because
# bin/fm-backend.sh's endpoint validation refuses an empty or missing worktree=
# unconditionally, so there is no line an operator could clear to get past it.
# A claim that cannot be read proves nothing either way and refuses; inspect or
# repair the claim file at the printed path and re-run - never remove it, since
# an absent claim proceeds and would return a slot that may be another task's. An
# absent claim - a slot taken before claims existed, or already returned - keeps
# exactly the record-scan protection it had before, because refusing it would
# strand every task in flight across that change on no evidence at all.
# Why Treehouse's own state cannot answer this for crewmate slots, and why the
# claim file sits on top of it, is owned by bin/fm-wake-lib.sh's slot-owner
# claim comment.
# The recorded endpoint's exact task identity and the record's spawn incarnation
# are validated separately
# before cleanup. Its current working directory is only incidental process
# state: the same worker remains the owner after changing directory, so cwd can
# never veto teardown of that exact recorded endpoint.
# The scan and destructive return hold a project-identity lock in the local root
# Firstmate home's state directory, as resolved by bin/fm-wake-lib.sh's
# fm_firstmate_root_home; a home seeded from another machine is its own local
# root, since a lock on this filesystem cannot be held or observed across that
# boundary. Fresh Treehouse spawns for that project in
# every local Firstmate home hold the same lock from before slot allocation
# through metadata publication, closing the publication
# gap; forced secondmate teardown takes it and runs the same checks for every
# descendant Treehouse slot before touching any child.
# These refusals are not relaxed by --force: --force authorizes discarding THIS
# task's unlanded work, never another task's live work. Nothing of this task's
# own is removed by a refusal; reconcile whichever record is wrong and re-run.
# Orca is not a pool slot and proves its path through
# require_orca_worktree_path_match instead.
# Orca tasks use the same safety checks, then close the recorded terminal and
# remove the recorded worktree through `orca worktree rm`; teardown never guesses
# an Orca target from ambient CLI state.
# A Herdr presentation journal never authorizes cleanup. Teardown still closes
# only the exact task pane from ordinary endpoint metadata and never calls
# `workspace close`. It retires the non-authoritative journal only when a
# read-only token correlation agrees with that endpoint and pane closure is
# confirmed. Otherwise the journal stays quarantined for manual inspection.
# Projected closes share the presentation-order lock, refuse to close the
# captain's active tab, and restore the exact response-derived pre-close tab
# if Herdr's last-pane cleanup focuses an unrelated neighboring workspace.
# Secondmates (kind=secondmate in meta) are retired explicitly. Normal
# teardown refuses while their home has in-flight crewmate meta files; --force
# is the approved discard path that prevalidates child removal targets, locks each
# descendant home's task set before enumeration, and holds those locks through
# child cleanup. Contention refuses the complete forced teardown before child
# mutation. Local and remote retirement serialize their destructive phase with
# that mate's backlog-handoff lock under the registry lock. Pending handoff wake
# state is retired with the home, and local removal failure restores that state
# before preserving the route for retry. After a successful local or remote
# secondmate retirement, every parent pending-reply record for that id (resolved
# leftovers included) and its delivery confirmation is removed so retired mates
# cannot leave durable reply expectations behind. Non-forced retirement refuses
# while any of those records is still unresolved. Teardown then discards child
# work, kills child runtime endpoints, and removes the retired home. Removing a
# leased home releases its durable treehouse lease so the pool slot is freed,
# never left leased forever. If the treehouse return fails, teardown leaves the
# leased home and state in place instead of hiding a still-held lease.
# Usage: fm-teardown.sh <task-id> [--force] [--legacy-record]
#        fm-teardown.sh <task-id> --keep-branch --reason <reason> [--until YYYY-MM-DD] [--legacy-record]
#   --force skips ordinary-task dirty and landed-work checks, skips scout report
#   checks and closes the scout as discarded with no report recorded, and
#   discards secondmate child work for kind=secondmate. Only use it when the
#   captain has explicitly said to discard the work.
#   --keep-branch --reason <reason> [--until YYYY-MM-DD] is the separate
#   explicit non-discarding path for retiring a finished or paused ship or
#   scout task whose work is unmerged: it proves every commit at HEAD is
#   reachable from a retained local branch in the surviving project repository
#   (saving commits on a detached HEAD onto a collision-free named kept branch
#   first, or allowing a clean copy holding no commits of its own such as a
#   scout paused before a report exists), marks any retained branch kept
#   (`branch.<name>.firstmate-keep`), detaches and returns/removes the worker
#   copy without deleting the branch, preserves the last status log and resume
#   notes under `data/<id>/` (`status.log` / `status.<N>.log` and `resume.md`),
#   removes volatile task state and metadata, and parks the backlog item on the
#   Plan (`tasks-axi reopen` + `tasks-axi hold --kind parked`, creating a parked
#   item from the record when no backlog item exists) with the plain reason,
#   any preserved `--until` date, and retained branch recorded. Mutually
#   exclusive with --force; never forces, stashes, or discards. Refuses,
#   changing nothing, on non-ship/non-scout tasks, uncommitted or untracked
#   work, an unretained head whose commits do not survive in the project repo,
#   a live worker or unreadable session read, a running or gate-parked
#   validation, an open decision (backlog captain hold or status-log open
#   decision/blocker), a ship still awaiting PR review or whose recorded PR is
#   already merged (its recorded PR open, merged, or unreadable, or a
#   pr-poll/check.sh/review-park/review= watch present, unless the PR is
#   confirmed closed unmerged), or an already-Done backlog row.
#   Ordinary non-forced scout cleanup also protects commits of its own on a
#   detached HEAD (or named branch) by saving and marking a kept branch in the
#   project repo before returning the copy instead of discarding them.
#   Safe to rerun after an interruption at any point (pre-detach, post-detach,
#   post-copy-return, or post-meta-removal) and replayed by session start when
#   interrupted before the backlog park completes.
#   --legacy-record accepts a task record that predates the spawn_gen field:
#   teardown then proceeds only when the recorded endpoint is confirmed dead or
#   agent-less (bin/fm-backend.sh's recovery-grade classifier), and without
#   --force the worktree still passes the ordinary landed-work checks. The
#   accepted legacy incarnation is stamped into the record before its close is
#   recorded and named in the teardown line; the flag never relaxes the
#   unlanded-work refusal, which --force alone can authorize. A legacy- stamp
#   an abandoned attempt left behind never counts as a published incarnation:
#   the record still reads as a legacy record, so a recorded endpoint runs the
#   endpoint gate again and the retry still needs --legacy-record. The safe
#   windowless exception below retries its retained stamp without the flag.
#   A tmux record with no window names no live endpoint, so there is nothing
#   for that classifier to inspect and nothing to kill. Combined with a
#   missing spawn_gen, that leftover would otherwise deadlock: automatic
#   teardown refuses for want of spawn_gen, and --legacy-record then refuses
#   for want of a window. When backlog incarnation validation applies, such a
#   leftover (no window, no spawn_gen or only a retained legacy stamp, no
#   backend other than tmux, no Orca terminal= or other backend's <backend>_*
#   endpoint identity, and every other identity field passing the shared
#   endpoint validator as if it named the task's own window) is accepted as a
#   missing-endpoint legacy record with or without --legacy-record; the shared
#   endpoint validator is skipped so it cannot be read as the current window,
#   kill is skipped, and a still-present worktree still faces the ordinary
#   landed-work checks. Every other windowless record, including one with a
#   spawn_gen, a non-tmux backend, or an ambiguous field, still faces the
#   validator and refuses.
#
# Transient / stale worktree git lock recovery (teardown-lock-race): a crew process
# killed mid-git-operation can leave a .git/worktrees/<wt>/index.lock (or, for a
# non-linked worktree, .git/index.lock) that makes `treehouse return --force` fail
# with Unable to create '...index.lock': File exists. That lock is usually transient
# (the dying process finishes or exits within seconds) and must never be force-deleted
# while a live git process might still own it - the fix is patience, not rm.
#
# On that failure signature only, teardown_treehouse_return:
#   1. Retries up to FM_TREEHOUSE_RETURN_LOCK_RETRIES times (default 3), waiting
#      FM_TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS (default 1s; falls back to the older
#      FM_STALE_WORKTREE_LOCK_RETRY_WAIT_SECS name when the new one is unset) between
#      attempts. Retries key off the error text, not whether the lock file still
#      exists after the failed attempt - a lock that self-clears mid-check still
#      deserves a retry of the return.
#   2. Other treehouse return failures still abort immediately and loudly (no retry).
#   3. If every retry still hits the lock signature and the lock remains, it is removed
#      and the return tried once more ONLY when the lock is provably stale per
#      bin/fm-lock-lib.sh's fm_lock_is_provably_stale, passing the worktree dir as the
#      companion directory and FM_STALE_WORKTREE_LOCK_AGE_SECS (default 30s) as the age
#      threshold. That shared proof owns the exact lsof-holder, mtime-age, and fail-safe
#      rules.
#   4. If retries exhaust and the lock is not provably stale, teardown fails as loudly
#      as a normal return failure and notes that the lock persisted across the retry
#      window. A missing `lsof`, or a lock that fails any stale check, is treated as
#      NOT provably stale (fail safe): the lock is left untouched.
# The same proof is used when non-force safety inspection cannot run because the lock
# is present; teardown clears only a provably stale lock, then re-runs the safety
# checks before any destructive return. Teardown output notes every wait, retry, and
# removal so the operator can see what happened.
#
# Pre-teardown cleanup sequence (starts after the initial landed/discard-work
# safety checks pass, and BEFORE any worktree return or branch
# deletion below - a still-active run or a leaked process may
# own live work in that worktree):
#   Fix 1 - conclude the task's own no-mistakes run. A ship task's worktree can
#     be torn down while its no-mistakes pipeline run is still PARKED at a gate
#     (awaiting_approval/fix_review/any awaiting_agent field), with no worker
#     left to ever answer it - the run then sits there holding a fleet slot
#     indefinitely (observed 2026-08-03: runs parked 7h39m and parked at a
#     post-CI approval gate after the worker was already cleaned up). A run
#     with an autonomous step still under way (running/fixing/ci) is left
#     alone: no-mistakes drives those against its own gate-repo clone, not the
#     crew's worktree, so they are not orphaned by removing the worktree.
#     conclude_task_no_mistakes_run attributes the active-or-most-recent run to
#     THIS task only when its branch AND code identity (bin/fm-nm-run-lib.sh's
#     strict fm_nm_head_matches_worktree rule) both match this worktree, then
#     runs `no-mistakes axi abort --run <id>` for that verified run instance.
#     When the run head is absent from this copy's object store - the pipeline
#     committed its fix round in its own repo and the task copy never fetched
#     it - attribution falls to the same lib's shared
#     fm_nm_runs_status_for_worktree ledger rule, whose anchored continuation
#     recognition is the only remaining path, which refuses every row shape
#     it cannot prove, and which authorizes the abort only for an explicitly
#     active (`running`) proved continuation - a terminal newest word is
#     finished history, never an abort authorization (observed 2026-09-03: a
#     run parked at a post-CI gate after fix rounds advanced its head past
#     the submitted head stayed parked forever once the task was cleaned up).
#     A run already terminal
#     (an outcome is set) or not parked at a gate is left untouched. Idempotent:
#     an already-aborted run reads back terminal and is skipped on retry.
#   Fix 2 - reap leaked descendant processes. A backgrounded/disowned process
#     started under the worktree (or its per-task tasktmp) does not receive the
#     SIGHUP/SIGTERM that closing the backend pane sends to its own foreground
#     process group, so it survives reparented to init (observed 2026-08-03:
#     two `go test` binaries, deadlines blown past by ~100x, pinning CPU for
#     hours with no live task meta to attribute them to once teardown had
#     already removed it). reap_task_worktree_processes finds every process
#     whose CURRENT WORKING DIRECTORY is this task's own worktree or tasktmp
#     root - on Linux by reading `/proc/<pid>/cwd` links without statting their
#     target paths (so a slow or hung network share cannot stall cleanup), and
#     on other systems via `lsof -a -d cwd` (cheap: bounded by process count,
#     not by walking the worktree's file tree) - and sends TERM, then KILL after
#     a short grace period to any survivor whose process identity still matches.
#     Both roots are unique per task and never
#     shared, so this can never reach another task's or the primary's
#     processes. Idempotent: nothing left to find is a silent no-op.
#   Fix 3 - sweep abandoned remote job workers. A remote job worker started
#     from a worktree's own bin/ outlives that worktree's removal without
#     being reachable by Fix 2, because its working directory is wherever it
#     was launched rather than the task worktree (observed 2026-08-07: 29
#     workers at ppid 1, 1-2 days old, each still polling and appending to a
#     log in a pruned no-mistakes gate worktree). bin/fm-remote-job-reap-orphans.sh
#     owns that sweep and its safety rule; it never touches a worker whose code
#     root still exists, so the account's healthy LaunchAgent worker and every
#     live remote secondmate worker are out of scope. Best effort: a sweep
#     failure never blocks this teardown.
# After Fix 1 and Fix 2, when config/pipeline-spend opts this home in, a ship
# task whose local copy this teardown owns has its no-mistakes pipeline spend
# recorded by bin/fm-pipeline-spend.sh, which owns the attribution and the
# ledger. It runs before the task branch it attributes runs by is deleted and
# before state/<id>.meta is removed, and is best effort: a failure warns and
# never blocks cleanup.
# Opt-in config/status-archive preserves retired status logs in
# data/<id>/status.log, then status.<N>.log for reused IDs. The presentation
# lock covers archive publication, cursor retirement, then the existing live
# status and bookkeeping removal. A failed publication leaves live state intact.
# Forced child retirement uses data/<id>/children/<child-id>/ (recursively),
# outside the home being removed. Remote-home retirement with no status is a
# no-op. Symlinked/non-regular sources and symlinked archive directories refuse
# cleanup rather than following them; the configured data root may be a symlink.
# Existing archive filenames are never overwritten. Each archival prunes owned
# logs and orphaned staging files older than 30 completed days by mtime.
# Pruning failures warn, never abort teardown, and leave other task data and
# symlinks alone.
# Opt-in config/record-export-root delegates the record archive transaction to
# bin/fm-record-export.sh immediately before status, metadata, or inbox records
# for the retiring task are removed. A failed commit retains those sources.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
SECONDMATE_REG="$DATA/secondmates.md"
SUB_HOME_MARKER=".fm-secondmate-home"
SUB_HOME_PARENT_MARKER=".fm-secondmate-parent"
# A missing `.` target is not a teardown result. Stock Bash 3.2 can abort it
# into an EXIT trap whose status is 0, and a newer Bash can print the
# diagnostic and continue into cleanup. Refuse by name before sourcing.
teardown_require_source() {  # <path>
  if [ ! -f "$1" ] || [ ! -r "$1" ]; then
    echo "error: teardown refused: required source $(basename "$1") is missing or unreadable; nothing was changed" >&2
    exit 1
  fi
}

teardown_require_backend_prerequisites() {  # <backend> <task-id>
  local backend=$1 task_id=$2
  if ! fm_backend_source "$backend"; then
    echo "error: teardown refused: required $backend source is missing or unreadable for $task_id; nothing was changed" >&2
    return 1
  fi
}

# Retiring a T3 secondmate home needs lsof to prove its provider processes
# have left it (t3code_secondmate_home_shutdown_barrier).
t3code_secondmate_lsof_check() {  # <task-id> <home>
  command -v lsof >/dev/null 2>&1 && return 0
  echo "REFUSED: cannot prove T3 secondmate $1's provider processes have left ${2:-its home} (lsof is unavailable); preserving the home and its records for retry" >&2
  return 1
}
for _teardown_source in \
  fm-tasks-axi-lib.sh \
  fm-hold-reason-lib.sh \
  fm-backlog-transition-lib.sh \
  fm-timeout-lib.sh \
  fm-backend.sh \
  fm-control-lib.sh \
  fm-lock-lib.sh \
  fm-classify-lib.sh \
  fm-gate-refuse-lib.sh \
  fm-pr-lib.sh \
  fm-public-followup-lib.sh \
  fm-x-lib.sh \
  fm-env-lib.sh \
  fm-secondmate-registry-lib.sh \
  fm-secondmate-parent-lib.sh \
  fm-pending-reply-lib.sh \
  fm-operational-input.sh \
  fm-marker-lib.sh \
  fm-tmux-lib.sh \
  fm-composer-lib.sh \
  fm-cursor-lib.sh \
  fm-nm-run-lib.sh \
  fm-dod-lib.sh \
  fm-wake-lib.sh \
  fm-path-lib.sh \
  fm-lease-lib.sh \
  fm-local-run-log-lib.sh
do
  teardown_require_source "$SCRIPT_DIR/$_teardown_source"
done
unset _teardown_source
# shellcheck source=bin/fm-tasks-axi-lib.sh
. "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
# shellcheck source=bin/fm-hold-reason-lib.sh
. "$SCRIPT_DIR/fm-hold-reason-lib.sh"
# shellcheck source=bin/fm-backlog-transition-lib.sh
. "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
# Pending replies load the shared backend dispatcher and status classifier.
# Import those graphs once rather than initializing and analyzing them twice.
# shellcheck source=bin/fm-pending-reply-lib.sh
. "$SCRIPT_DIR/fm-pending-reply-lib.sh"
# shellcheck source=bin/fm-control-lib.sh
. "$SCRIPT_DIR/fm-control-lib.sh"
# shellcheck source=bin/fm-lock-lib.sh
. "$SCRIPT_DIR/fm-lock-lib.sh"
# shellcheck source=bin/fm-gate-refuse-lib.sh
. "$SCRIPT_DIR/fm-gate-refuse-lib.sh"
# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-public-followup-lib.sh
. "$SCRIPT_DIR/fm-public-followup-lib.sh"
# shellcheck source=bin/fm-secondmate-registry-lib.sh
. "$SCRIPT_DIR/fm-secondmate-registry-lib.sh"
# shellcheck source=bin/fm-secondmate-parent-lib.sh
. "$SCRIPT_DIR/fm-secondmate-parent-lib.sh"
# shellcheck source=bin/fm-nm-run-lib.sh
. "$SCRIPT_DIR/fm-nm-run-lib.sh"
# The bounded remote-ref refresh is shared with the done-claim gate.
# shellcheck source=bin/fm-dod-lib.sh
. "$SCRIPT_DIR/fm-dod-lib.sh"
# Archive paths live only in teardown; presentation/wake readers stay unaware.
teardown_archive_directory() {  # <directory>
  if [ -L "$1" ] || { [ -e "$1" ] && [ ! -d "$1" ]; }; then
    echo "error: unsafe status archive directory: $1" >&2
    return 1
  fi
  mkdir -p -- "$1"
}

teardown_prune_status_archives() {  # <task-directory>
  local dir=$1 child file suffix
  [ -d "$dir" ] && [ ! -L "$dir" ] || return 0
  while IFS= read -r -d '' file; do
    suffix=${file##*/}
    case "$suffix" in
      status.log|.status-archive.*) ;;
      *) suffix=${suffix#status.}; suffix=${suffix%.log}
         case "$suffix" in ''|*[!0-9]*) continue ;; esac ;;
    esac
    rm -f -- "$file" || echo "warning: could not prune status archive: $file" >&2
  done < <(find "$dir" -maxdepth 1 -type f \
    \( -name status.log -o -name 'status.[0-9]*.log' -o -name '.status-archive.*' \) \
    -mtime +30 -print0 || echo "warning: could not scan status archives: $dir" >&2)
  [ ! -L "$dir/children" ] || return 0
  for child in "$dir/children"/*; do
    teardown_prune_status_archives "$child"
  done
  return 0
}

TEARDOWN_ARCHIVED_STATUS_PATH=
TEARDOWN_LAST_STATUS_LINE=
teardown_retire_status() {  # <state> <task-id> [<archive-relative-directory>] [<force-archive:0|1>]
  local state=$1 task=$2 relative=${3:-$2} force_archive=${4:-0} dir part archive n=0 entry
  TEARDOWN_ARCHIVED_STATUS_PATH=
  if [ "$force_archive" != 1 ] && [ ! -e "$CONFIG/status-archive" ]; then
    status_retire_presentation_task "$state" "$task" || return $?
    rm -f -- "$state/.paused-overdue-$task" || return 1
    return 0
  fi
  # Preserve the remote-home no-op, including its lock-free fast path.
  if [ ! -e "$state/$task.status" ] && [ ! -L "$state/$task.status" ]; then
    status_retire_presentation_task "$state" "$task" || return $?
    rm -f -- "$state/.paused-overdue-$task" || return 1
    return 0
  fi
  if [ -L "$state/$task.status" ] || [ ! -f "$state/$task.status" ]; then
    echo "error: unsafe status archive source: $state/$task.status" >&2
    return 1
  fi
  # The configured root may itself be relocated through a symlink; only
  # archive components below that trusted root must refuse symlinks.
  mkdir -p -- "$DATA" || return 1
  dir=$(CDPATH='' cd -- "$DATA" && pwd -P) || return 1
  while [ -n "$relative" ]; do
    part=${relative%%/*}
    fm_task_id_path_safe "$part" || {
      echo "error: unsafe status archive path component: $part" >&2
      return 1
    }
    dir="$dir/$part"
    teardown_archive_directory "$dir" || return 1
    case "$relative" in */*) relative=${relative#*/} ;; *) relative= ;; esac
  done
  archive="$dir/status.log"
  while [ -e "$archive" ] || [ -L "$archive" ]; do
    n=$((n + 1))
    archive="$dir/status.$n.log"
  done
  status_retire_presentation_task "$state" "$task" "$archive" || {
    echo "error: status archival failed for $task; retaining live status for retry" >&2
    return 1
  }
  TEARDOWN_ARCHIVED_STATUS_PATH=$archive
  rm -f -- "$state/.paused-overdue-$task" || return 1
  if [ -e "$CONFIG/status-archive" ]; then
    for entry in "$DATA"/*; do
      teardown_prune_status_archives "$entry"
    done
  fi
}

# Write data/<id>/resume.md for a --keep-branch retirement so a later start of
# the same job knows which kept branch, archived status log, and pause context
# to continue from. Preserves previously recorded status_log/last_status across
# interrupted reruns after state/<id>.status has already been retired.
teardown_write_resume_notes() {
  local data_real dir resume_file tmp data_rel status_rel prev_status_rel prev_last_status
  local branch_val head_val base_val pr_val last_val now_utc reason_flat
  fm_task_id_path_safe "$ID" || return 1
  mkdir -p -- "$DATA" || return 1
  data_real=$(CDPATH='' cd -- "$DATA" && pwd -P) || return 1
  dir="$data_real/$ID"
  teardown_archive_directory "$dir" || return 1
  resume_file="$dir/resume.md"
  if [ -L "$resume_file" ] || { [ -e "$resume_file" ] && [ ! -f "$resume_file" ]; }; then
    echo "error: unsafe resume notes path: $resume_file" >&2
    return 1
  fi
  data_rel=$(fm_backlog_data_relative "$DATA" 2>/dev/null || printf 'data')
  prev_status_rel=
  prev_last_status=
  if [ -f "$resume_file" ]; then
    prev_status_rel=$(sed -n 's/^- status_log: //p' "$resume_file" | head -1)
    prev_last_status=$(sed -n 's/^- last_status: //p' "$resume_file" | head -1)
  fi
  if [ -n "$TEARDOWN_ARCHIVED_STATUS_PATH" ]; then
    status_rel="$data_rel/$ID/$(basename "$TEARDOWN_ARCHIVED_STATUS_PATH")"
  elif [ -n "$prev_status_rel" ] && [ "$prev_status_rel" != none ]; then
    status_rel=$prev_status_rel
  else
    status_rel=none
  fi
  if [ -n "$TEARDOWN_LAST_STATUS_LINE" ]; then
    last_val=$TEARDOWN_LAST_STATUS_LINE
  elif [ -n "$prev_last_status" ] && [ "$prev_last_status" != none ]; then
    last_val=$prev_last_status
  else
    last_val=none
  fi
  if [ -n "$KEEP_BRANCH_NAME" ] && [ "$KEEP_BRANCH_NAME" != "-" ]; then
    branch_val=$KEEP_BRANCH_NAME
    head_val=${KEEP_BRANCH_HEAD:-none}
  else
    branch_val=none
    head_val=none
  fi
  base_val=${BASE_BRANCH:-none}
  pr_val=${PR_URL:-none}
  now_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  reason_flat=$(printf '%s' "$KEEP_BRANCH_REASON" | tr '\r\n' '  ')
  tmp=$(umask 077; mktemp "$dir/.resume.md.XXXXXX") || return 1
  {
    printf '# Resume notes for %s\n\n' "$ID"
    printf -- '- task: %s\n' "$ID"
    printf -- '- kind: %s\n' "$KIND"
    printf -- '- project: %s\n' "${PROJ:-none}"
    printf -- '- branch: %s\n' "$branch_val"
    printf -- '- head: %s\n' "$head_val"
    printf -- '- base_branch: %s\n' "$base_val"
    printf -- '- mode: %s\n' "${MODE:-none}"
    printf -- '- pr: %s\n' "$pr_val"
    printf -- '- parked_at: %s\n' "$now_utc"
    printf -- '- reason: %s\n' "$reason_flat"
    [ -z "$KEEP_BRANCH_UNTIL" ] || printf -- '- hold_until: %s\n' "$KEEP_BRANCH_UNTIL"
    printf -- '- status_log: %s\n' "$status_rel"
    printf -- '- last_status: %s\n' "$last_val"
    printf '\n## Next start\n\n'
    if [ "$branch_val" != none ]; then
      printf "Continue from kept branch \`%s\` (commit \`%s\`) instead of starting a fresh branch.\n" "$branch_val" "$head_val"
    else
      printf "No commits of its own were on a branch; check existing files under \`%s/%s/\` and continue from the current base branch.\n" "$data_rel" "$ID"
    fi
    if [ "$status_rel" != none ]; then
      printf "Prior status log archived at \`%s\`.\n" "$status_rel"
    fi
  } > "$tmp" || { rm -f -- "$tmp"; return 1; }
  mv -f -- "$tmp" "$resume_file" || { rm -f -- "$tmp"; return 1; }
}

teardown_export_records() {  # <state> <task-id>
  local state=$1 task=$2
  if [ ! -e "$CONFIG/record-export-root" ] && [ ! -L "$CONFIG/record-export-root" ]; then
    return 0
  fi
  if [ -e "$CONFIG" ] || [ -L "$CONFIG" ]; then
    if [ ! -d "$CONFIG" ] || [ -L "$CONFIG" ] || [ ! -r "$CONFIG" ] || [ ! -x "$CONFIG" ]; then
      echo "error: record export config directory is inaccessible or unsafe: $CONFIG" >&2
      echo "error: record export archive failed for $task; retaining task records for retry" >&2
      return 1
    fi
  fi
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$CONFIG" \
    FM_RECORD_EXPORT_META_LOCK_HELD=1 \
    "$SCRIPT_DIR/fm-record-export.sh" archive-task "$task" || {
      echo "error: record export archive failed for $task; retaining task records for retry" >&2
      return 1
    }
}

teardown_refresh_home_summary() {
  if [ "${FM_TEST_SEAM:-}" = 1 ] && [ "${FM_TEST_SKIP_HOME_SUMMARY:-0}" = 1 ]; then
    return 0
  fi
  "$SCRIPT_DIR/fm-home-summary-refresh.sh" --best-effort || true
}

if [ "$#" -lt 1 ] || ! fm_task_id_path_safe "$1"; then
  echo "error: invalid teardown request" >&2
  exit 2
fi
ID=$1
TEARDOWN_LOST_SLOT_EXIT=4
FORCE=
LEGACY_RECORD_GIVEN=0
KEEP_BRANCH=0
KEEP_BRANCH_REASON=
KEEP_BRANCH_REASON_GIVEN=0
KEEP_BRANCH_STORED_REASON=
KEEP_BRANCH_UNTIL=
KEEP_BRANCH_UNTIL_GIVEN=0
KEEP_BRANCH_NAME=
KEEP_BRANCH_HEAD=
KEEP_BRANCH_NEEDS_CREATE=0
KEEP_BRANCH_CREATE_BACKLOG=0
KEEP_BRANCH_CREATE_REPO=
KEEP_BRANCH_RESUME_NOTE=
KEEP_BRANCH_PARK_EXTRA_ARGS=()
KEEP_BRANCH_RESUME=0
KEEP_BRANCH_RESUME_BRANCH=
KEEP_BRANCH_RESUME_HEAD=
KEEP_BRANCH_RESUME_COPY_RELEASED=0
KEEP_BRANCH_SKIP_WORKTREE_RETURN=0
SCOUT_SAVED_BRANCH=
SCOUT_SAVED_HEAD=
SCOUT_SAVED_NEEDS_CREATE=0
shift
while [ "$#" -gt 0 ]; do
  case "$1" in
    --force) FORCE=--force ;;
    --legacy-record) LEGACY_RECORD_GIVEN=1 ;;
    --keep-branch) KEEP_BRANCH=1 ;;
    --reason)
      if [ "$#" -lt 2 ]; then
        echo "error: --reason requires a plain reason" >&2
        exit 2
      fi
      shift
      KEEP_BRANCH_REASON=$1
      KEEP_BRANCH_REASON_GIVEN=1
      ;;
    --until)
      if [ "$#" -lt 2 ]; then
        echo "error: --until requires a YYYY-MM-DD date" >&2
        exit 2
      fi
      shift
      KEEP_BRANCH_UNTIL=$1
      KEEP_BRANCH_UNTIL_GIVEN=1
      ;;
    *)
      echo "error: invalid teardown request" >&2
      exit 2
      ;;
  esac
  shift
done
if [ "$KEEP_BRANCH" = 1 ]; then
  if [ "$FORCE" = --force ]; then
    echo "error: --keep-branch cannot be combined with --force; --keep-branch never forces or discards work" >&2
    exit 2
  fi
  if [ "$KEEP_BRANCH_REASON_GIVEN" != 1 ] \
     || [ -z "$(printf '%s' "$KEEP_BRANCH_REASON" | tr -d '[:space:]')" ]; then
    echo "error: --keep-branch requires a non-empty --reason <plain reason>" >&2
    exit 2
  fi
  if [ "${#KEEP_BRANCH_REASON}" -gt 2000 ]; then
    echo "error: --reason must be at most 2000 bytes" >&2
    exit 2
  fi
  if [ "$KEEP_BRANCH_UNTIL_GIVEN" = 1 ]; then
    if ! printf '%s' "$KEEP_BRANCH_UNTIL" | grep -Eq '^[0-9]{4}-[0-9]{2}-[0-9]{2}$'; then
      echo "error: --until must be a YYYY-MM-DD date" >&2
      exit 2
    fi
  fi
  KEEP_BRANCH_STORED_REASON=$(fm_hold_reason_encode "$KEEP_BRANCH_REASON") || {
    echo "error: could not encode --reason for $ID" >&2
    exit 2
  }
elif [ "$KEEP_BRANCH_REASON_GIVEN" = 1 ]; then
  echo "error: --reason is valid only with --keep-branch" >&2
  exit 2
elif [ "$KEEP_BRANCH_UNTIL_GIVEN" = 1 ]; then
  echo "error: --until is valid only with --keep-branch" >&2
  exit 2
fi
fm_backlog_directory_present "$STATE" "state directory" || {
  echo "error: teardown refused: $FM_BACKLOG_TRANSITION_ERROR" >&2
  exit 1
}
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-local-run-log-lib.sh
. "$SCRIPT_DIR/fm-local-run-log-lib.sh"
# Supervision lease guard: post-landing cleanup is overlap territory between
# the two Pi supervision actors; refuse while the OTHER actor holds this
# task's live lease (contract: bin/fm-lease-lib.sh; no-op in homes without
# leases).
# shellcheck source=bin/fm-lease-lib.sh
. "$SCRIPT_DIR/fm-lease-lib.sh"
# Role partition: forced teardown discards work, and the supervision branch
# never discards anything - only an ordinary landed-work teardown is branch
# territory (contract: bin/fm-lease-lib.sh).
if [ "$FORCE" = --force ]; then
  case "$(fm_lease_actor)" in
    branch) echo "error: forced teardown refused - the supervision branch cannot discard work" >&2; exit "$FM_LEASE_REFUSE_EXIT" ;;
    decision) echo "error: forced teardown refused - a supervision decision cannot discard work" >&2; exit "$FM_LEASE_REFUSE_EXIT" ;;
  esac
fi
fm_lease_guard "$ID" "teardown (fm-teardown)"

META="$STATE/$ID.meta"
TREEHOUSE_PROJECT_LOCK=
TREEHOUSE_PROJECT_LOCK_HELD=0
TREEHOUSE_SLOT_LOCK_REQUIRED=0
if [ -f "$META" ] && [ ! -L "$META" ]; then
  TEARDOWN_LOCK_KIND=$(fm_meta_get "$META" kind)
  [ -n "$TEARDOWN_LOCK_KIND" ] || TEARDOWN_LOCK_KIND=ship
  TEARDOWN_LOCK_BACKEND=$(fm_meta_get "$META" backend)
  [ -n "$TEARDOWN_LOCK_BACKEND" ] || TEARDOWN_LOCK_BACKEND=tmux
  TEARDOWN_LOCK_WT=$(fm_meta_get "$META" worktree)
  TEARDOWN_LOCK_PROJECT=$(fm_meta_get "$META" project)
  if [ "$TEARDOWN_LOCK_KIND" != secondmate ] \
     && [ "$TEARDOWN_LOCK_BACKEND" != orca ] \
     && fm_treehouse_pool_slot "$TEARDOWN_LOCK_PROJECT" "$TEARDOWN_LOCK_WT"; then
    TREEHOUSE_SLOT_LOCK_REQUIRED=1
    TREEHOUSE_PROJECT_LOCK=$(fm_treehouse_project_lock_path "$TEARDOWN_LOCK_PROJECT") || {
      echo "REFUSED: cannot resolve the shared Treehouse project lock for ${TEARDOWN_LOCK_PROJECT:-<missing>}; nothing was changed" >&2
      exit 1
    }
    fm_lock_try_acquire "$TREEHOUSE_PROJECT_LOCK" || {
      echo "REFUSED: another Treehouse slot allocation or return is in progress for $TEARDOWN_LOCK_PROJECT; nothing was changed" >&2
      exit 1
    }
    TREEHOUSE_PROJECT_LOCK_HELD=1
  fi
fi
CONTROL_LOCK="$STATE/.control-$ID.lock"
CONTROL_LOCK_HELD=0
SM_LIVENESS_LOCK=
META_LOCK=
META_LOCK_HELD=0
DESCENDANT_LOCK_PATHS=()
DESCENDANT_TASK_STATES=()
DESCENDANT_TASK_IDS=()
DESCENDANT_TASK_KINDS=()
DESCENDANT_TASK_HOMES=()
DESCENDANT_TREEHOUSE_LOCK_PATHS=()
teardown_release_locks() {
  local status=$? i
  if declare -F teardown_release_herdr_locks >/dev/null 2>&1; then
    teardown_release_herdr_locks || true
  fi
  for ((i=${#DESCENDANT_LOCK_PATHS[@]} - 1; i >= 0; i--)); do
    fm_lock_release "${DESCENDANT_LOCK_PATHS[$i]}" || true
  done
  DESCENDANT_LOCK_PATHS=()
  if [ -n "${HANDOFF_WAKE_RETIRE_LOCK:-}" ]; then
    fm_lock_release "$HANDOFF_WAKE_RETIRE_LOCK" || true
    HANDOFF_WAKE_RETIRE_LOCK=
  fi
  if [ -n "${LOCAL_HANDOFF_LOCK:-}" ]; then
    fm_lock_release "$LOCAL_HANDOFF_LOCK" || true
    LOCAL_HANDOFF_LOCK=
  fi
  if [ -n "${LOCAL_REGISTRY_LOCK:-}" ]; then
    fm_lock_release "$LOCAL_REGISTRY_LOCK" || true
    LOCAL_REGISTRY_LOCK=
  fi
  if [ "$META_LOCK_HELD" = 1 ]; then
    fm_lock_release "$META_LOCK" || true
    META_LOCK_HELD=0
  fi
  if [ -n "${SM_LIVENESS_LOCK:-}" ]; then
    fm_lock_release "$SM_LIVENESS_LOCK" || true
    SM_LIVENESS_LOCK=
  fi
  if [ "$CONTROL_LOCK_HELD" = 1 ]; then
    fm_lock_release "$CONTROL_LOCK" || true
    CONTROL_LOCK_HELD=0
  fi
  if [ "$TREEHOUSE_PROJECT_LOCK_HELD" = 1 ]; then
    fm_lock_release "$TREEHOUSE_PROJECT_LOCK" || true
    TREEHOUSE_PROJECT_LOCK_HELD=0
  fi
  fm_lease_guard_release || true
  return "$status"
}
trap teardown_release_locks EXIT
fm_lock_try_acquire "$CONTROL_LOCK" || {
  echo "error: another lifecycle action is already running for task $ID; nothing was changed" >&2
  exit 1
}
CONTROL_LOCK_HELD=1
# Fail closed before any fleet mutation: a no-mistakes gate agent must never tear
# down a worktree (see bin/fm-gate-refuse-lib.sh).
fm_refuse_if_gate_agent
FM_LOCK_LOG_PREFIX=teardown

if [ "$KEEP_BRANCH" = 1 ] && [ ! -e "$META" ] && [ ! -L "$META" ]; then
  META_LOCK=$(fm_meta_lock_path "$META") || exit 1
  fm_lock_acquire_wait "$META_LOCK"
  META_LOCK_HELD=1
  if [ ! -e "$META" ] && [ ! -L "$META" ]; then
    KEEP_BRANCH_MARKER=$(fm_backlog_close_marker_path "$STATE" "$ID") || exit 1
    if [ -e "$KEEP_BRANCH_MARKER" ] || [ -L "$KEEP_BRANCH_MARKER" ]; then
      if ! fm_backlog_transition_applies "$CONFIG" "$DATA" ship; then
        echo "error: teardown refused: pending keep-branch park for $ID cannot be replayed (${FM_BACKLOG_TRANSITION_ERROR:-${FM_BACKLOG_TRANSITION_SKIP:-backlog transition unavailable}})" >&2
        exit 1
      fi
      if ! fm_backlog_close_marker_validate "$KEEP_BRANCH_MARKER" "$DATA" "$ID" "$STATE"; then
        echo "error: teardown refused: $FM_BACKLOG_TRANSITION_ERROR" >&2
        exit 1
      fi
      if [ "$FM_BACKLOG_CLOSE_VALIDATED_MODE" != park ]; then
        echo "error: teardown refused: $ID has a non-park pending backlog transition ($FM_BACKLOG_CLOSE_VALIDATED_MODE); finish that transition instead of --keep-branch" >&2
        exit 1
      fi
      KEEP_BRANCH_NAME=$FM_BACKLOG_CLOSE_VALIDATED_BRANCH
      if ! fm_backlog_close_marker_replay "$STATE" "$KEEP_BRANCH_MARKER" "$DATA"; then
        echo "error: $ID's pending backlog park could not be completed ($FM_BACKLOG_TRANSITION_ERROR); the pending record remains for retry" >&2
        exit 1
      fi
      fm_lock_release "$META_LOCK"
      META_LOCK_HELD=0
      if [ -d "$STATE" ]; then
        teardown_refresh_home_summary
      fi
      if [ "$KEEP_BRANCH_NAME" = "-" ]; then
        echo "teardown $ID complete (no branch needed; finished interrupted backlog park)"
      else
        echo "teardown $ID complete (kept branch $KEEP_BRANCH_NAME; finished interrupted backlog park)"
      fi
      exit 0
    fi
  fi
  fm_lock_release "$META_LOCK"
  META_LOCK_HELD=0
fi

fm_backlog_record_present "$META" "task record" "$STATE" || {
  echo "error: teardown refused: $FM_BACKLOG_TRANSITION_ERROR" >&2
  exit 1
}
META_LOCK=$(fm_meta_lock_path "$META") || exit 1
fm_lock_acquire_wait "$META_LOCK"
META_LOCK_HELD=1
fm_backlog_record_present "$META" "task record" "$STATE" || {
  echo "error: teardown refused after locking: $FM_BACKLOG_TRANSITION_ERROR" >&2
  exit 1
}
TEARDOWN_META_KIND=$(fm_meta_get "$META" kind)
[ -n "$TEARDOWN_META_KIND" ] || TEARDOWN_META_KIND=ship
if [ "$KEEP_BRANCH" = 1 ]; then
  case "$TEARDOWN_META_KIND" in
    ship|scout) ;;
    *)
      echo "REFUSED: --keep-branch applies only to ship or scout jobs (task $ID has kind $TEARDOWN_META_KIND); nothing was changed." >&2
      exit 1
      ;;
  esac
  if [ -n "$(fm_meta_get "$META" remote_host)" ]; then
    echo "REFUSED: --keep-branch does not apply to a remote task record ($ID); nothing was changed." >&2
    exit 1
  fi
fi
# Retiring a persistent secondmate is main's alone in both postures; the kind
# is read under the metadata lock (role partition: bin/fm-lease-lib.sh).
[ "$TEARDOWN_META_KIND" != secondmate ] || fm_lease_forbid_branch "secondmate retirement (fm-teardown)"
# A secondmate's endpoint-liveness episodes (bin/fm-secondmate-liveness-lib.sh)
# serialize on this lock; retirement holds it to the end so no probe or relaunch
# can act on the route mid-teardown, and its relaunch ledger and park marker are
# removed with the route instead of surviving for a reused id.
if [ "$TEARDOWN_META_KIND" = secondmate ]; then
  fm_lock_try_acquire "$STATE/.secondmate-liveness-$ID.lock" || {
    echo "error: a secondmate liveness check is in progress for $ID; nothing was changed - retry teardown" >&2
    exit 1
  }
  SM_LIVENESS_LOCK="$STATE/.secondmate-liveness-$ID.lock"
fi
TEARDOWN_CLEANUP_RECOVERY=$(fm_meta_get "$META" cleanup_recovery)
if [ "$KEEP_BRANCH" = 1 ] && [ "$TEARDOWN_CLEANUP_RECOVERY" = orca ]; then
  echo "REFUSED: --keep-branch does not apply to an Orca cleanup-recovery record ($ID); nothing was changed." >&2
  exit 1
fi
TEARDOWN_META_SPAWN_GEN=
TEARDOWN_LEGACY_PENDING=0
TEARDOWN_LEGACY_ACCEPTED=0
TEARDOWN_LEGACY_ENDPOINT=
TEARDOWN_LEGACY_RETAINED_STAMP=
TEARDOWN_LEGACY_PRESTAMP_SIZE=0
TEARDOWN_BACKLOG_APPLIES=0
TEARDOWN_BACKLOG_SKIP_REASON=
TEARDOWN_WINDOWLESS=0
TEARDOWN_WINDOWLESS_SHAPE=0
TEARDOWN_WINDOW_COUNT=$(LC_ALL=C grep -c '^window=' "$META" 2>/dev/null || true)
TEARDOWN_BACKEND_COUNT=$(LC_ALL=C grep -c '^backend=' "$META" 2>/dev/null || true)
case "$TEARDOWN_WINDOW_COUNT:$(fm_meta_get "$META" window)" in
  0:|1:)
    case "$TEARDOWN_BACKEND_COUNT:$(fm_meta_get "$META" backend)" in
      0:|1:tmux)
        TEARDOWN_FOREIGN_ENDPOINT_KEYS='^terminal='
        for TEARDOWN_FOREIGN_BACKEND in $FM_BACKEND_KNOWN; do
          [ "$TEARDOWN_FOREIGN_BACKEND" = tmux ] \
            || TEARDOWN_FOREIGN_ENDPOINT_KEYS="$TEARDOWN_FOREIGN_ENDPOINT_KEYS|^${TEARDOWN_FOREIGN_BACKEND}_"
        done
        if ! LC_ALL=C grep -Eq "$TEARDOWN_FOREIGN_ENDPOINT_KEYS" "$META" 2>/dev/null; then
          TEARDOWN_SHAPE_META=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-teardown-shape.XXXXXX") || exit 1
          { LC_ALL=C grep -v '^window=' "$META" || true; printf 'window=leftover:fm-%s\n' "$ID"; } \
            > "$TEARDOWN_SHAPE_META"
          if fm_backend_validate_task_endpoint "$TEARDOWN_SHAPE_META" "$ID" 2>/dev/null; then
            TEARDOWN_WINDOWLESS_SHAPE=1
          fi
          rm -f "$TEARDOWN_SHAPE_META"
        fi
        ;;
    esac
    ;;
esac
if [ "$TEARDOWN_CLEANUP_RECOVERY" != orca ]; then
  if fm_backlog_transition_applies "$CONFIG" "$DATA" "$TEARDOWN_META_KIND"; then
    TEARDOWN_BACKLOG_APPLIES=1
  else
    TEARDOWN_BACKLOG_GATE_STATUS=$?
    if [ "$TEARDOWN_BACKLOG_GATE_STATUS" -eq 2 ]; then
      echo "error: task $ID cannot be torn down because its backlog data directory is inaccessible: $DATA ($FM_BACKLOG_TRANSITION_ERROR)" >&2
      exit 1
    fi
    TEARDOWN_BACKLOG_SKIP_REASON=$FM_BACKLOG_TRANSITION_SKIP
  fi
fi
if [ "$TEARDOWN_BACKLOG_APPLIES" = 1 ]; then
  if ! fm_backlog_meta_spawn_gen "$META" "$STATE"; then
    TEARDOWN_LEGACY_GEN_COUNT=$(LC_ALL=C awk -F= '$1 == "spawn_gen" { count++ } END { print count + 0 }' "$META" 2>/dev/null || printf '0\n')
    if [ "$TEARDOWN_LEGACY_GEN_COUNT" = 0 ] && [ "$TEARDOWN_WINDOWLESS_SHAPE" = 1 ]; then
      # A tmux record with no window names no live endpoint, so there is no
      # incarnation for spawn_gen to identify and nothing for --legacy-record
      # to classify. Accept it as a missing-endpoint leftover, with or without
      # the flag; a still-present worktree still faces the ordinary landed-work
      # checks below.
      TEARDOWN_WINDOWLESS=1
      TEARDOWN_LEGACY_PENDING=1
    elif [ "$TEARDOWN_LEGACY_GEN_COUNT" = 0 ] && [ "$LEGACY_RECORD_GIVEN" = 1 ]; then
      # A record that predates the incarnation field: acceptance is gated later,
      # once the recorded endpoint is known, so its state can be confirmed dead
      # or agent-less before any cleanup decision is made.
      TEARDOWN_LEGACY_PENDING=1
    elif [ "$TEARDOWN_LEGACY_GEN_COUNT" = 0 ]; then
      echo "error: task $ID's record has no spawn_gen that identifies one exact incarnation ($FM_BACKLOG_TRANSITION_ERROR); refusing automatic teardown - relaunch the task to publish an unambiguous incarnation, then retry teardown, or pass --legacy-record once its recorded endpoint is confirmed dead or agent-less" >&2
      exit 1
    else
      echo "error: task $ID's record has an unreadable spawn_gen that identifies one exact incarnation ($FM_BACKLOG_TRANSITION_ERROR); refusing automatic teardown - fix the record, then retry teardown" >&2
      exit 1
    fi
  else
    case "$FM_BACKLOG_META_SPAWN_GEN" in
      legacy-*)
        # Only this teardown path mints a legacy- token; a launch publishes
        # s<epoch>.<pid>.<random>. So one still on a retained record is the
        # stamp an abandoned --legacy-record attempt could not roll back, not
        # an incarnation any spawn ever published. The record is still the
        # legacy record it was, and is treated as one: the dead-or-agent-less
        # endpoint gate runs again on the retry instead of being skipped by
        # the abandoned attempt's own stamp.
        if [ "$TEARDOWN_WINDOWLESS_SHAPE" = 1 ]; then
          TEARDOWN_WINDOWLESS=1
        elif [ "$LEGACY_RECORD_GIVEN" != 1 ]; then
          echo "error: task $ID's record carries the legacy incarnation stamp $FM_BACKLOG_META_SPAWN_GEN left by an abandoned --legacy-record teardown, not an incarnation published by a spawn; refusing automatic teardown - relaunch the task to publish an unambiguous incarnation, then retry teardown, or pass --legacy-record once its recorded endpoint is confirmed dead or agent-less" >&2
          exit 1
        fi
        TEARDOWN_LEGACY_PENDING=1
        TEARDOWN_LEGACY_RETAINED_STAMP=$FM_BACKLOG_META_SPAWN_GEN
        ;;
    esac
  fi
  [ "$TEARDOWN_LEGACY_PENDING" = 1 ] || TEARDOWN_META_SPAWN_GEN=$FM_BACKLOG_META_SPAWN_GEN
fi
# Cleanup never closes a captain call (see the header). Asked here, before any
# destructive step, so "cannot tell" can refuse while everything is intact.
# Under --keep-branch, an open captain decision refuses outright instead of
# switching to a retain transition, and the backlog item must exist and be open.
TEARDOWN_BACKLOG_TRANSITION=close
[ "$KEEP_BRANCH" != 1 ] || TEARDOWN_BACKLOG_TRANSITION=park
if [ "$TEARDOWN_BACKLOG_APPLIES" = 1 ]; then
  TEARDOWN_CAPTAIN_OPEN_STATUS=0
  TEARDOWN_CAPTAIN_OPEN_OUT=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
    FM_DATA_OVERRIDE="$DATA" FM_CONFIG_OVERRIDE="$CONFIG" \
    "$SCRIPT_DIR/fm-captain-hold.sh" open "$ID" 2>&1) || TEARDOWN_CAPTAIN_OPEN_STATUS=$?
  case "$TEARDOWN_CAPTAIN_OPEN_STATUS" in
    0)
      if [ "$KEEP_BRANCH" = 1 ]; then
        echo "REFUSED: task $ID has an open captain decision on its backlog item; answer or resolve it before retiring with --keep-branch. Nothing was changed." >&2
        exit 1
      fi
      TEARDOWN_BACKLOG_TRANSITION=retain
      ;;
    1) ;;
    *)
      echo "error: task $ID cannot be torn down because whether its backlog item is still held for the captain could not be read; fix that read and retry rather than risk closing a captain call with no recorded answer" >&2
      [ -z "$TEARDOWN_CAPTAIN_OPEN_OUT" ] || printf '%s\n' "$TEARDOWN_CAPTAIN_OPEN_OUT" >&2
      exit 1
      ;;
  esac
  if [ "$KEEP_BRANCH" = 1 ]; then
    if ! fm_backlog_row_probe "$DATA" "$ID"; then
      if [ "$FM_BACKLOG_ROW_RESULT" = not_found ]; then
        KEEP_BRANCH_CREATE_BACKLOG=1
      else
        echo "REFUSED: could not read backlog item $ID ($FM_BACKLOG_ROW_ERROR); nothing was changed." >&2
        exit 1
      fi
    else
      if [ "${FM_BACKLOG_ROW_STATE%% *}" = "done" ]; then
        echo "REFUSED: backlog item $ID is already Done; cannot park a closed item with --keep-branch. Nothing was changed." >&2
        exit 1
      fi
      if [ "$FM_BACKLOG_ROW_HOLD_KIND" = captain ]; then
        echo "REFUSED: task $ID has an open captain decision on its backlog item; answer or resolve it before retiring with --keep-branch. Nothing was changed." >&2
        exit 1
      fi
      if [ "$KEEP_BRANCH_UNTIL_GIVEN" != 1 ] && [ -n "$FM_BACKLOG_ROW_HOLD_UNTIL" ]; then
        KEEP_BRANCH_UNTIL=$FM_BACKLOG_ROW_HOLD_UNTIL
      fi
    fi
  fi
fi

REMOTE_HANDOFF_DIR_PRESENT=0
REMOTE_HANDOFF_DIR_REAL=
REMOTE_OUTBOX_PRESENT=0
PENDING_REPLIES_DIR_PRESENT=0
PENDING_REPLIES_DIR_REAL=
REMOTE_HANDOFF_LOCK=
REMOTE_REGISTRY_LOCK=
REMOTE_REPLY_LIFECYCLE_LOCK=
LOCAL_HANDOFF_LOCK=
LOCAL_REGISTRY_LOCK=
HANDOFF_WAKE_RETIRE_MARKER=
HANDOFF_WAKE_RETIRE_VALUE=
HANDOFF_WAKE_RETIRE_CORR=
HANDOFF_WAKE_RETIRE_LOCK=
HANDOFF_WAKE_RETIRE_STAGE=

handoff_wake_retire_validate() {
  local marker="$STATE/.backlog-handoff-$ID.wake-pending" value corr rec confirmation
  HANDOFF_WAKE_RETIRE_MARKER=
  HANDOFF_WAKE_RETIRE_VALUE=
  HANDOFF_WAKE_RETIRE_CORR=
  [ -e "$marker" ] || [ -L "$marker" ] || return 0
  [ -f "$marker" ] && [ ! -L "$marker" ] || {
    echo "REFUSED: receiver wake state for secondmate $ID is unsafe" >&2
    return 1
  }
  value=$(cat "$marker" 2>/dev/null || true)
  case "$value" in
    pending|confirmed) ;;
    prepared:*)
      corr=${value#prepared:}
      corr=${corr%%:*}
      printf '%s' "$value" | grep -Eq '^prepared:[a-f0-9]{16}:[a-f0-9]{16}$' || {
        echo "REFUSED: receiver wake state for secondmate $ID is invalid" >&2
        return 1
      }
      ;;
    pending:*|confirmed:*)
      corr=${value#*:}
      printf '%s' "$corr" | grep -Eq '^[a-f0-9]{16}$' || {
        echo "REFUSED: receiver wake state for secondmate $ID is invalid" >&2
        return 1
      }
      ;;
    *)
      echo "REFUSED: receiver wake state for secondmate $ID is invalid" >&2
      return 1
      ;;
  esac
  if [ -n "$corr" ]; then
    rec=$(fm_pending_reply_path "$STATE" "$corr")
    if [ -e "$rec" ] || [ -L "$rec" ]; then
      [ -f "$rec" ] && [ ! -L "$rec" ] \
        && [ "$(fm_pending_reply_get "$rec" task_id)" = "$ID" ] || {
        echo "REFUSED: receiver wake correlation for secondmate $ID is unsafe or belongs to another task" >&2
        return 1
      }
    fi
    confirmation=$(fm_pending_reply_delivery_confirmation_path "$STATE" "$corr")
    if [ -e "$confirmation" ] || [ -L "$confirmation" ]; then
      [ -f "$confirmation" ] && [ ! -L "$confirmation" ] || {
        echo "REFUSED: receiver wake delivery state for secondmate $ID is unsafe" >&2
        return 1
      }
    fi
    HANDOFF_WAKE_RETIRE_CORR=$corr
  fi
  HANDOFF_WAKE_RETIRE_MARKER=$marker
  HANDOFF_WAKE_RETIRE_VALUE=$value
}

handoff_wake_retire() {
  local marker=$HANDOFF_WAKE_RETIRE_MARKER corr=$HANDOFF_WAKE_RETIRE_CORR lock rec confirmation rc=0
  [ -n "$marker" ] || return 0
  [ -f "$marker" ] && [ ! -L "$marker" ] \
    && [ "$(cat "$marker" 2>/dev/null || true)" = "$HANDOFF_WAKE_RETIRE_VALUE" ] || return 1
  if [ -n "$corr" ]; then
    lock="$STATE/.pending-reply-$corr.lock"
    fm_lock_acquire_wait "$lock" || return 1
    rec=$(fm_pending_reply_path "$STATE" "$corr")
    confirmation=$(fm_pending_reply_delivery_confirmation_path "$STATE" "$corr")
    if { [ ! -e "$rec" ] && [ ! -L "$rec" ]; } \
      || { [ -f "$rec" ] && [ ! -L "$rec" ] \
        && [ "$(fm_pending_reply_get "$rec" task_id)" = "$ID" ]; }; then
      rm -f -- "$confirmation" "$rec" "$marker" || rc=$?
    else
      rc=1
    fi
    fm_lock_release "$lock"
    return "$rc"
  fi
  rm -f -- "$marker"
}

handoff_wake_retire_stage_restore() {
  local stage=$HANDOFF_WAKE_RETIRE_STAGE marker rec confirmation name destination
  [ -n "$stage" ] || return 0
  marker="$STATE/.backlog-handoff-$ID.wake-pending"
  rec=
  confirmation=
  if [ -n "$HANDOFF_WAKE_RETIRE_CORR" ]; then
    rec=$(fm_pending_reply_path "$STATE" "$HANDOFF_WAKE_RETIRE_CORR")
    confirmation=$(fm_pending_reply_delivery_confirmation_path "$STATE" "$HANDOFF_WAKE_RETIRE_CORR")
  fi
  for name in record confirmation marker; do
    [ -e "$stage/$name" ] || continue
    case "$name" in
      record) destination=$rec ;;
      confirmation) destination=$confirmation ;;
      marker) destination=$marker ;;
    esac
    [ -n "$destination" ] && [ ! -e "$destination" ] && [ ! -L "$destination" ] \
      && mv -- "$stage/$name" "$destination" || return 1
  done
  rm -f -- "$stage/corr" || return 1
  rmdir -- "$stage" || return 1
  if [ -n "$HANDOFF_WAKE_RETIRE_LOCK" ]; then
    fm_lock_release "$HANDOFF_WAKE_RETIRE_LOCK" || return 1
    HANDOFF_WAKE_RETIRE_LOCK=
  fi
  HANDOFF_WAKE_RETIRE_STAGE=
}

handoff_wake_retire_stage_commit() {
  local stage=$HANDOFF_WAKE_RETIRE_STAGE retired
  [ -n "$stage" ] || return 0
  retired="$stage.retired.$$"
  [ ! -e "$retired" ] && [ ! -L "$retired" ] || return 1
  mv -- "$stage" "$retired" || return 1
  HANDOFF_WAKE_RETIRE_STAGE=
  if [ -n "$HANDOFF_WAKE_RETIRE_LOCK" ]; then
    fm_lock_release "$HANDOFF_WAKE_RETIRE_LOCK" || return 1
    HANDOFF_WAKE_RETIRE_LOCK=
  fi
  rm -rf -- "$retired" || echo "warning: retired receiver wake state remains at $retired" >&2
}

handoff_wake_retire_stage_recover() {
  local home=$1 stage="$STATE/.backlog-handoff-$ID.wake-retiring" corr
  [ -e "$stage" ] || [ -L "$stage" ] || return 0
  [ -d "$stage" ] && [ ! -L "$stage" ] || {
    echo "REFUSED: receiver wake retirement state for secondmate $ID is unsafe" >&2
    return 1
  }
  if [ ! -e "$stage/corr" ] && [ ! -L "$stage/corr" ]; then
    rmdir -- "$stage" 2>/dev/null && return 0
    echo "REFUSED: receiver wake retirement state for secondmate $ID is incomplete" >&2
    return 1
  fi
  [ -f "$stage/corr" ] && [ ! -L "$stage/corr" ] || {
    echo "REFUSED: receiver wake retirement state for secondmate $ID is unsafe" >&2
    return 1
  }
  corr=$(cat "$stage/corr" 2>/dev/null || true)
  [ -z "$corr" ] || printf '%s' "$corr" | grep -Eq '^[a-f0-9]{16}$' || {
    echo "REFUSED: receiver wake retirement correlation for secondmate $ID is invalid" >&2
    return 1
  }
  local staged
  for staged in "$stage/marker" "$stage/record" "$stage/confirmation"; do
    [ ! -e "$staged" ] && [ ! -L "$staged" ] && continue
    [ -f "$staged" ] && [ ! -L "$staged" ] || {
      echo "REFUSED: receiver wake retirement state for secondmate $ID is unsafe" >&2
      return 1
    }
  done
  HANDOFF_WAKE_RETIRE_CORR=$corr
  HANDOFF_WAKE_RETIRE_STAGE=$stage
  if [ -n "$corr" ]; then
    HANDOFF_WAKE_RETIRE_LOCK="$STATE/.pending-reply-$corr.lock"
    fm_lock_acquire_wait "$HANDOFF_WAKE_RETIRE_LOCK" || return 1
  fi
  if [ -e "$home" ] || [ -L "$home" ]; then
    handoff_wake_retire_stage_restore
  else
    handoff_wake_retire_stage_commit
  fi
}

handoff_wake_retire_stage() {
  local stage="$STATE/.backlog-handoff-$ID.wake-retiring" marker=$HANDOFF_WAKE_RETIRE_MARKER
  local corr=$HANDOFF_WAKE_RETIRE_CORR rec confirmation
  [ -n "$marker" ] || return 0
  [ ! -e "$stage" ] && [ ! -L "$stage" ] || return 1
  (umask 077; mkdir -- "$stage") || return 1
  HANDOFF_WAKE_RETIRE_STAGE=$stage
  printf '%s\n' "$corr" > "$stage/corr" || { handoff_wake_retire_stage_restore || true; return 1; }
  if [ -n "$corr" ]; then
    HANDOFF_WAKE_RETIRE_LOCK="$STATE/.pending-reply-$corr.lock"
    fm_lock_acquire_wait "$HANDOFF_WAKE_RETIRE_LOCK" || {
      HANDOFF_WAKE_RETIRE_LOCK=
      handoff_wake_retire_stage_restore || true
      return 1
    }
    rec=$(fm_pending_reply_path "$STATE" "$corr")
    confirmation=$(fm_pending_reply_delivery_confirmation_path "$STATE" "$corr")
    if [ -e "$rec" ] && ! mv -- "$rec" "$stage/record"; then
      handoff_wake_retire_stage_restore || true
      return 1
    fi
    if [ -e "$confirmation" ] && ! mv -- "$confirmation" "$stage/confirmation"; then
      handoff_wake_retire_stage_restore || true
      return 1
    fi
  fi
  if ! mv -- "$marker" "$stage/marker"; then
    handoff_wake_retire_stage_restore || true
    return 1
  fi
}

remote_teardown_locks_release() {
  if [ -n "$REMOTE_REPLY_LIFECYCLE_LOCK" ]; then
    fm_lock_release "$REMOTE_REPLY_LIFECYCLE_LOCK"
    REMOTE_REPLY_LIFECYCLE_LOCK=
  fi
  if [ -n "$REMOTE_HANDOFF_LOCK" ]; then
    fm_lock_release "$REMOTE_HANDOFF_LOCK"
    REMOTE_HANDOFF_LOCK=
  fi
  if [ -n "$REMOTE_REGISTRY_LOCK" ]; then
    fm_lock_release "$REMOTE_REGISTRY_LOCK"
    REMOTE_REGISTRY_LOCK=
  fi
}

# Validate $STATE/pending-replies for local and remote secondmate retirement:
# refuse a symlinked directory, any non-regular entry, and any entry whose
# basename is not a 16-hex correlation id or whose corr_id disagrees with that
# basename; pin the realpath so later cleanup cannot follow a swapped link
# target or a crafted confirmation path.
pending_replies_recovery_validate() {
  local mode=${1:-initial} pending_dir real rec base corr
  pending_dir="$STATE/pending-replies"
  if [ -e "$pending_dir" ] || [ -L "$pending_dir" ]; then
    [ -d "$pending_dir" ] && [ ! -L "$pending_dir" ] \
      || { echo "REFUSED: pending-replies recovery directory is unsafe" >&2; return 1; }
    real=$(CDPATH='' cd -- "$pending_dir" 2>/dev/null && pwd -P) || return 1
    if [ "$mode" = initial ]; then
      PENDING_REPLIES_DIR_PRESENT=1
      PENDING_REPLIES_DIR_REAL=$real
    elif [ "$PENDING_REPLIES_DIR_PRESENT" -ne 1 ] || [ "$PENDING_REPLIES_DIR_REAL" != "$real" ]; then
      echo "REFUSED: pending-replies recovery directory changed during retirement" >&2
      return 1
    fi
    for rec in "$pending_dir"/*; do
      [ -e "$rec" ] || [ -L "$rec" ] || continue
      [ -f "$rec" ] && [ ! -L "$rec" ] \
        || { echo "REFUSED: pending-replies contains an unsafe recovery entry" >&2; return 1; }
      base=$(basename "$rec")
      printf '%s' "$base" | grep -Eq '^[a-f0-9]{16}$' \
        || { echo "REFUSED: pending-replies contains an unsafe recovery entry" >&2; return 1; }
      corr=$(fm_meta_get "$rec" corr_id)
      if [ -n "$corr" ]; then
        printf '%s' "$corr" | grep -Eq '^[a-f0-9]{16}$' \
          || { echo "REFUSED: pending-replies contains an unsafe recovery entry" >&2; return 1; }
        [ "$corr" = "$base" ] \
          || { echo "REFUSED: pending-replies contains an unsafe recovery entry" >&2; return 1; }
      fi
    done
  elif [ "$mode" != initial ] && [ "$PENDING_REPLIES_DIR_PRESENT" -ne 0 ]; then
    echo "REFUSED: pending-replies recovery directory changed during retirement" >&2
    return 1
  fi
}

remote_recovery_paths_validate() {
  local mode=${1:-initial} handoff_dir outbox real
  handoff_dir="$DATA/handoff"
  outbox="$handoff_dir/$ID.outbox.md"
  if [ -e "$handoff_dir" ] || [ -L "$handoff_dir" ]; then
    [ -d "$handoff_dir" ] && [ ! -L "$handoff_dir" ] \
      || { echo "REFUSED: remote handoff recovery directory is unsafe" >&2; return 1; }
    real=$(CDPATH='' cd -- "$handoff_dir" 2>/dev/null && pwd -P) || return 1
    if [ "$mode" = initial ]; then
      REMOTE_HANDOFF_DIR_PRESENT=1
      REMOTE_HANDOFF_DIR_REAL=$real
    elif [ "$REMOTE_HANDOFF_DIR_PRESENT" -ne 1 ] || [ "$REMOTE_HANDOFF_DIR_REAL" != "$real" ]; then
      echo "REFUSED: remote handoff recovery directory changed during retirement" >&2
      return 1
    fi
  elif [ "$mode" != initial ] && [ "$REMOTE_HANDOFF_DIR_PRESENT" -ne 0 ]; then
    echo "REFUSED: remote handoff recovery directory changed during retirement" >&2
    return 1
  fi
  if [ -e "$outbox" ] || [ -L "$outbox" ]; then
    [ -f "$outbox" ] && [ ! -L "$outbox" ] \
      || { echo "REFUSED: remote backlog outbox is unsafe" >&2; return 1; }
    if [ "$mode" = initial ]; then
      REMOTE_OUTBOX_PRESENT=1
    elif [ "$REMOTE_OUTBOX_PRESENT" -ne 1 ]; then
      echo "REFUSED: remote backlog outbox changed during retirement" >&2
      return 1
    fi
  elif [ "$mode" != initial ] && [ "$REMOTE_OUTBOX_PRESENT" -ne 0 ]; then
    echo "REFUSED: remote backlog outbox changed during retirement" >&2
    return 1
  fi
  pending_replies_recovery_validate "$mode" || return 1
}

# Remove every parent pending-reply record for $ID, plus its delivery
# confirmation when present. Shared by local and remote secondmate retirement
# after the home/route is safely gone.
pending_replies_cleanup_for_task() {
  local pending_dir=$1 expected_real=${2-} rec base corr task_id
  [ -d "$pending_dir" ] || return 0
  (
    CDPATH='' cd -- "$pending_dir" 2>/dev/null || exit 1
    if [ -n "$expected_real" ]; then
      [ "$(pwd -P)" = "$expected_real" ] || exit 1
    fi
    for rec in ./*; do
      [ -e "$rec" ] || [ -L "$rec" ] || continue
      [ -f "$rec" ] && [ ! -L "$rec" ] || exit 1
      task_id=$(fm_meta_get "$rec" task_id)
      [ "$task_id" = "$ID" ] || continue
      base=${rec#./}
      printf '%s' "$base" | grep -Eq '^[a-f0-9]{16}$' || exit 1
      corr=$(fm_meta_get "$rec" corr_id)
      [ -z "$corr" ] || [ "$corr" = "$base" ] || exit 1
      rm -f -- "./.delivery-confirmed-$base" "$rec" || exit 1
    done
  )
}

remote_pending_replies_cleanup() {
  [ "$PENDING_REPLIES_DIR_PRESENT" -eq 1 ] || return 0
  pending_replies_cleanup_for_task "$STATE/pending-replies" "$PENDING_REPLIES_DIR_REAL"
}

# Refuse non-forced secondmate retirement while any parent pending-reply for
# this id is still unresolved (local and remote share the gate).
secondmate_unresolved_pending_replies_refuse() {
  local rec task_id phase
  [ -d "$STATE/pending-replies" ] || return 0
  for rec in "$STATE/pending-replies"/*; do
    [ -f "$rec" ] || continue
    task_id=$(fm_meta_get "$rec" task_id)
    [ "$task_id" = "$ID" ] || continue
    phase=$(fm_meta_get "$rec" phase)
    [ "$phase" = resolved ] || {
      echo "REFUSED: secondmate $ID still has an unresolved routed reply" >&2
      return 1
    }
  done
  return 0
}

remote_outbox_cleanup() {
  [ "$REMOTE_OUTBOX_PRESENT" -eq 1 ] || return 0
  (
    CDPATH='' cd -- "$DATA/handoff" 2>/dev/null || exit 1
    [ "$(pwd -P)" = "$REMOTE_HANDOFF_DIR_REAL" ] || exit 1
    [ -f "$ID.outbox.md" ] && [ ! -L "$ID.outbox.md" ] || exit 1
    rm -f -- "$ID.outbox.md"
  )
}

remote_secondmate_teardown() {
  local remote_host remote_root remote_home kind route_host route_root route_home out rc tmp
  remote_host=$(fm_meta_get "$META" remote_host)
  [ -n "$remote_host" ] || return 3
  kind=$(fm_meta_get "$META" kind)
  [ "$kind" = secondmate ] || { echo "REFUSED: remote placement metadata is valid only for a secondmate" >&2; return 1; }
  remote_root=$(fm_meta_get "$META" remote_root)
  remote_home=$(fm_meta_get "$META" home)
  [ -n "$remote_root" ] && [ -n "$remote_home" ] || { echo "REFUSED: remote secondmate metadata is incomplete" >&2; return 1; }
  secondmate_registry_line_for_id "$SECONDMATE_REG" "$ID" || { echo "REFUSED: remote secondmate route is missing or ambiguous" >&2; return 1; }
  [ "$SECONDMATE_REGISTRY_REMOTE" -eq 1 ] || { echo "REFUSED: secondmate registry route is not remote" >&2; return 1; }
  route_host=$SECONDMATE_REGISTRY_HOST
  route_root=$SECONDMATE_REGISTRY_ROOT
  route_home=$SECONDMATE_REGISTRY_HOME
  [ "$route_host" = "$remote_host" ] && [ "$route_root" = "$remote_root" ] && [ "$route_home" = "$remote_home" ] \
    || { echo "REFUSED: remote secondmate metadata does not match its registry route" >&2; return 1; }
  handoff_wake_retire_validate || return 1
  remote_recovery_paths_validate initial || return 1
  if [ "$FORCE" != --force ] && [ "$REMOTE_OUTBOX_PRESENT" -eq 1 ]; then
    echo "REFUSED: remote secondmate $ID still has a pending backlog outbox; deliver it or explicitly discard with --force" >&2
    return 1
  fi
  if [ "$FORCE" != --force ]; then
    secondmate_unresolved_pending_replies_refuse || return 1
  fi
  "$SCRIPT_DIR/fm-procevent-remote-reply.sh" retire-quiesce-locked "$ID" "$FORCE" >/dev/null 2>&1 || {
    echo "REFUSED: remote secondmate $ID still has an unhandled captured reply" >&2
    return 1
  }
  "$FM_ROOT/bin/fm-guard.sh" || true
  if [ "$FORCE" = --force ]; then
    if out=$("$SCRIPT_DIR/fm-on.sh" "$ID" fm-remote-secondmate-control.sh retire "$ID" --force < /dev/null 2>&1); then rc=0; else rc=$?; fi
  else
    if out=$("$SCRIPT_DIR/fm-on.sh" "$ID" fm-remote-secondmate-control.sh retire "$ID" < /dev/null 2>&1); then rc=0; else rc=$?; fi
  fi
  if [ "$rc" -ne 0 ] && [ "$rc" -ne "$TEARDOWN_LOST_SLOT_EXIT" ]; then
    [ -z "$out" ] || printf '%s\n' "$out" >&2
    if [ "$rc" -eq 255 ]; then
      echo "error: remote retirement completion is unknown; preserving the route and local records for same-host reconciliation" >&2
    elif ! "$SCRIPT_DIR/fm-procevent-remote-reply.sh" arm-locked "$ID" >/dev/null 2>&1; then
      echo "error: remote retirement failed and the reply source could not be re-armed" >&2
    fi
    return "$rc"
  fi
  if [ "$rc" -eq "$TEARDOWN_LOST_SLOT_EXIT" ]; then
    printf '%s\n' "$out" | grep -E '^(warning: treehouse return left pool slot |  )' >&2 || true
  fi
  teardown_export_records "$STATE" "$ID" || return 1
  remote_recovery_paths_validate recheck || {
    echo "error: remote home retired but local recovery paths changed; preserving the local route for retry" >&2
    return 1
  }
  "$SCRIPT_DIR/fm-procevent-remote-reply.sh" retire-finalize-locked "$ID" "$FORCE" >/dev/null 2>&1 || {
    echo "error: remote home retired but reply-source cleanup is incomplete; preserving the local route for retry" >&2
    return 1
  }
  if [ "$FORCE" = --force ]; then
    remote_outbox_cleanup || { echo "error: remote outbox cleanup failed; preserving the local route for retry" >&2; return 1; }
  fi
  remote_pending_replies_cleanup \
    || { echo "error: remote pending-reply cleanup failed; preserving the local route for retry" >&2; return 1; }
  handoff_wake_retire \
    || { echo "error: remote receiver wake cleanup failed; preserving the local route for retry" >&2; return 1; }
  tmp="$SECONDMATE_REG.tmp.$$"
  grep -vE "^- $ID( |$)" "$SECONDMATE_REG" > "$tmp" || true
  mv -f -- "$tmp" "$SECONDMATE_REG"
  [ ! -e "$CONFIG/fleet-ledger" ] || FM_HOME=$FM_HOME FM_STATE_OVERRIDE=$STATE FM_CONFIG_OVERRIDE=$CONFIG "$SCRIPT_DIR/fm-fleet-ledger.sh" cleaned_up "$ID" || true
  teardown_retire_status "$STATE" "$ID" || return 1
  fm_backlog_atomic_transition remove "$STATE/$ID.meta" "task record" "$STATE" || return 1
  rm -f -- "$STATE/$ID.turn-ended" "$STATE/$ID.progress" \
    "$(fm_wake_signal_seen_path "$STATE" "$STATE/$ID.turn-ended")" \
    "$STATE/.secondmate-relaunch-$ID" "$STATE/.secondmate-relaunch-bound-$ID"
  printf 'teardown %s complete (remote %s:%s)\n' "$ID" "$remote_host" "$remote_home"
  return "$rc"
}

remote_secondmate_teardown_locked() {
  local rc
  [ -n "$(fm_meta_get "$META" remote_host)" ] || return 3
  REMOTE_REGISTRY_LOCK=$(secondmate_registry_lock_path "$STATE")
  fm_lock_acquire_wait "$REMOTE_REGISTRY_LOCK" || return 1
  REMOTE_HANDOFF_LOCK="$STATE/.backlog-handoff-$ID.lock"
  fm_lock_acquire_wait "$REMOTE_HANDOFF_LOCK" || {
    remote_teardown_locks_release
    return 1
  }
  REMOTE_REPLY_LIFECYCLE_LOCK=$(secondmate_reply_lifecycle_lock_path "$STATE" "$ID")
  fm_lock_acquire_wait "$REMOTE_REPLY_LIFECYCLE_LOCK" || {
    remote_teardown_locks_release
    return 1
  }
  if remote_secondmate_teardown; then rc=0; else rc=$?; fi
  remote_teardown_locks_release
  return "$rc"
}

if remote_secondmate_teardown_locked; then
  remote_teardown_rc=0
else
  remote_teardown_rc=$?
fi
if [ "$remote_teardown_rc" -eq 0 ] || [ "$remote_teardown_rc" -eq "$TEARDOWN_LOST_SLOT_EXIT" ]; then
  teardown_refresh_home_summary
  exit "$remote_teardown_rc"
fi
[ "$remote_teardown_rc" -eq 3 ] || exit "$remote_teardown_rc"

# This is the first cleanup authorization check. It is metadata-only and must
# complete before fm-guard, a backend command, file removal, branch deletion,
# worktree return, registry change, or process termination can run.
# A windowless record names no endpoint: the shared validator would refuse it
# (and must keep refusing it for control/kill callers), so teardown skips the
# validator rather than probing or closing an ambient current window.
WT=$(fm_meta_get "$META" worktree)
PROJ=$(fm_meta_get "$META" project)
T_ORCA=
if [ "$TEARDOWN_WINDOWLESS" = 1 ]; then
  BACKEND=tmux
  T=
else
  fm_backend_validate_task_endpoint "$META" "$ID" || exit 1
  BACKEND=$FM_BACKEND_VALIDATED_BACKEND
  T=$FM_BACKEND_VALIDATED_TARGET
  [ "$BACKEND" != orca ] || T_ORCA=$T
fi
# The recorded backend, including every sibling its adapter sources, has to
# be readable before the first destructive step. --force does not override
# this. A forced descendant is proved in validate_firstmate_home_children_removal.
teardown_require_backend_prerequisites "$BACKEND" "$ID" || exit 1
# The T3 capability and identity gate must pass before local teardown mutation,
# even under --force.
if [ "$BACKEND" = t3code ]; then
  fm_backend_runtime_check t3code || exit 1
  [ "$TEARDOWN_META_KIND" != secondmate ] || t3code_secondmate_lsof_check "$ID" "$(fm_meta_get "$META" home)" || exit 1
fi
if [ "${FM_TEARDOWN_GUARD_DONE:-0}" != 1 ]; then
  "$FM_ROOT/bin/fm-guard.sh" || true
fi
HOME_PATH=$(grep '^home=' "$META" | cut -d= -f2- || true)
PR_URL=$(grep '^pr=' "$META" | tail -1 | cut -d= -f2- || true)
# tasktmp is recorded by fm-spawn for tasks that set up a per-task temp root
# (/tmp/fm-<id>/); absent for tasks spawned before that change, so tolerate empty.
TASK_TMP=$(grep '^tasktmp=' "$META" | cut -d= -f2- || true)
BUSY_GEN=$(fm_meta_get "$META" busy_gen)
if [ -z "$BUSY_GEN" ]; then
  BUSY_GEN=$(cat "$STATE/$ID.busy-gen" 2>/dev/null || true)
fi
ORCA_WORKTREE_ID=$(fm_meta_get "$META" orca_worktree_id)
ORCA_PATH_MATCH_VERIFIED=0
CLEANUP_RECOVERY=$TEARDOWN_CLEANUP_RECOVERY

KIND=$TEARDOWN_META_KIND
TEARDOWN_POOL_SLOT_LOST=0
EXPECTED_TREEHOUSE_PROJECT_LOCK=
if [ "$KIND" != secondmate ] && [ "$BACKEND" != orca ] \
   && fm_treehouse_pool_slot "$PROJ" "$WT"; then
  EXPECTED_TREEHOUSE_PROJECT_LOCK=$(fm_treehouse_project_lock_path "$PROJ") || {
    echo "REFUSED: cannot resolve the shared Treehouse project lock for ${PROJ:-<missing>}; nothing was changed" >&2
    exit 1
  }
  if [ "$TREEHOUSE_PROJECT_LOCK_HELD" != 1 ] \
     || [ "$TREEHOUSE_PROJECT_LOCK" != "$EXPECTED_TREEHOUSE_PROJECT_LOCK" ]; then
    echo "REFUSED: task $ID's Treehouse project identity changed while teardown acquired its locks; nothing was changed" >&2
    exit 1
  fi
elif [ "$TREEHOUSE_SLOT_LOCK_REQUIRED" = 1 ]; then
  echo "REFUSED: task $ID stopped naming a live Treehouse slot while teardown acquired its locks; nothing was changed" >&2
  exit 1
fi
MODE=$(grep '^mode=' "$META" | cut -d= -f2- || true)
[ -n "$MODE" ] || MODE=no-mistakes
BASE_BRANCH=$(grep '^base_branch=' "$META" | cut -d= -f2- || true)

# A record accepted as a legacy incarnation (no spawn_gen, and either
# --legacy-record given or the record is windowless) may be torn down only
# when its recorded endpoint is confidently gone or agent-less. Windowless
# leftovers name no endpoint and are treated as missing. For a recorded
# window, only the recovery-grade classifier's dead and missing license
# that, and every ambiguous, unreadable, or unverified endpoint state refuses
# while the record is still intact. Acceptance resolves the incarnation token
# here; the record itself is stamped only once every landed-work refusal has
# passed, immediately before the close marker binds to it, so any refusal
# leaves the record byte-identical.
if [ "$TEARDOWN_LEGACY_PENDING" = 1 ]; then
  if [ "$TEARDOWN_WINDOWLESS" = 1 ]; then
    TEARDOWN_LEGACY_ENDPOINT=missing
  else
    TEARDOWN_LEGACY_ENDPOINT=$(fm_backend_agent_state "$BACKEND" "$T")
    case "$TEARDOWN_LEGACY_ENDPOINT" in
      dead|missing) ;;
      *)
        echo "REFUSED: task $ID's record predates spawn_gen and its recorded endpoint reads '$TEARDOWN_LEGACY_ENDPOINT', not confidently dead or agent-less; --legacy-record teardown is refused while an agent may still be bound to it. Nothing was changed." >&2
        echo "Reconcile the endpoint first (bin/fm-crew-state.sh $ID), or relaunch the task to publish an unambiguous incarnation, then retry teardown." >&2
        exit 1
        ;;
    esac
  fi
  if [ -n "$TEARDOWN_LEGACY_RETAINED_STAMP" ]; then
    TEARDOWN_META_SPAWN_GEN=$TEARDOWN_LEGACY_RETAINED_STAMP
  else
    TEARDOWN_META_SPAWN_GEN="legacy-$(date -u +%Y%m%dT%H%M%SZ)-$$"
  fi
  TEARDOWN_LEGACY_ACCEPTED=1
fi

PUBLIC_FOLLOWUP_HOME=$FM_HOME
PUBLIC_FOLLOWUP_STATE=$STATE
PUBLIC_FOLLOWUP_WORK_HOME=main
PUBLIC_FOLLOWUP_PARENT_UNRESOLVED=0
PUBLIC_FOLLOWUP_PARENT_RELAY_ACTIVE=0
PUBLIC_FOLLOWUP_RELAY_ACTIVE=0
public_followup_canonical_home() {
  local home=$1
  case "$home" in /*) ;; *) return 1 ;; esac
  CDPATH='' cd -- "$home" 2>/dev/null && pwd -P
}
public_followup_resolve_primary_home() {
  local parent=$1 child=$2 id=$3 parent_meta registry meta_home
  fm_pf_home_id_valid "secondmate:$id" || return 1
  parent=$(public_followup_canonical_home "$parent") || return 1
  child=$(public_followup_canonical_home "$child") || return 1
  [ "$parent" != "$child" ] || return 1
  parent_meta="$parent/state/$id.meta"
  [ -f "$parent_meta" ] && [ ! -L "$parent_meta" ] || return 1
  [ "$(fm_meta_get "$parent_meta" kind)" = secondmate ] || return 1
  meta_home=$(fm_meta_get "$parent_meta" home)
  meta_home=$(CDPATH='' cd -- "$meta_home" 2>/dev/null && pwd -P) || return 1
  [ "$meta_home" = "$child" ] || return 1
  registry="$parent/data/secondmates.md"
  secondmate_registry_validate_bindings "$registry" secondmate_registry_path_key "$id" "$child" || return 1
  printf '%s\n' "$parent"
}
if [ -f "$FM_HOME/$SUB_HOME_MARKER" ]; then
  SECOND_MATE_ID=$(sed -n '1p' "$FM_HOME/$SUB_HOME_MARKER")
  # The durable parent record (written once at seeding, next to the identity
  # marker) names this home's route to its parent: "local" when they share a
  # filesystem, "remote" when the parent lives on another machine. Absent for
  # a home seeded before this record existed, which preserves today's exact
  # env-var-only behavior for that legacy home rather than guessing its route.
  PARENT_ROUTE_FILE="$FM_HOME/$SUB_HOME_PARENT_MARKER"
  PARENT_ROUTE_RECORD=absent
  PARENT_ROUTE=
  PARENT_ROUTE_HOME=
  if [ -e "$PARENT_ROUTE_FILE" ] || [ -L "$PARENT_ROUTE_FILE" ]; then
    PARENT_ROUTE_RECORD=invalid
    if fm_secondmate_parent_record_parse "$PARENT_ROUTE_FILE"; then
      PARENT_ROUTE=$FM_SECONDMATE_PARENT_ROUTE
      PARENT_ROUTE_HOME=$FM_SECONDMATE_PARENT_HOME
      PARENT_ROUTE_RECORD=valid
    fi
  fi
  if [ "$PARENT_ROUTE_RECORD" = invalid ]; then
    PUBLIC_FOLLOWUP_PARENT_UNRESOLVED=1
  elif [ "$PARENT_ROUTE" = remote ]; then
    # The entire promised-public-reply subsystem is same-filesystem by
    # construction (bin/fm-public-followup-emit.sh header): a parent recorded
    # on another machine can never hold a delegated promise for this child, so
    # the delegated-parent path is out of scope and never refuses cleanup on
    # its own. A token committed directly to THIS home's own .env is still a
    # real, same-filesystem signal, so it is still checked - but read only
    # from the file, never from the process environment, so an unrelated
    # export in the remote host's own login shell cannot trigger it the way
    # fm_pf_relay_active's environment-wins rule would.
    if [ -f "$FM_HOME/.env" ]; then
      HOME_ENV_TOKEN=$(fmx_env_get FMX_PAIRING_TOKEN "$FM_HOME/.env")
      [ -z "$HOME_ENV_TOKEN" ] || PUBLIC_FOLLOWUP_PARENT_RELAY_ACTIVE=1
    fi
    if [ "$PUBLIC_FOLLOWUP_PARENT_RELAY_ACTIVE" = 1 ]; then
      PUBLIC_FOLLOWUP_PARENT_UNRESOLVED=1
    else
      PUBLIC_FOLLOWUP_HOME=
      PUBLIC_FOLLOWUP_STATE=
    fi
  elif [ "$PARENT_ROUTE" = local ]; then
    PUBLIC_FOLLOWUP_PARENT_UNRESOLVED=1
    PRIMARY_HOME_CANDIDATE=${FM_PUBLIC_FOLLOWUP_PRIMARY_HOME:-$PARENT_ROUTE_HOME}
    PARENT_BINDINGS_MATCH=1
    if [ -n "${FM_PUBLIC_FOLLOWUP_PRIMARY_HOME:-}" ]; then
      LIVE_PARENT_HOME=$(public_followup_canonical_home \
        "$FM_PUBLIC_FOLLOWUP_PRIMARY_HOME") || PARENT_BINDINGS_MATCH=0
      DURABLE_PARENT_HOME=$(public_followup_canonical_home \
        "$PARENT_ROUTE_HOME") || PARENT_BINDINGS_MATCH=0
      if [ "$PARENT_BINDINGS_MATCH" = 1 ] \
        && [ "$LIVE_PARENT_HOME" != "$DURABLE_PARENT_HOME" ]; then
        PARENT_BINDINGS_MATCH=0
      fi
    fi
    if [ "$PARENT_BINDINGS_MATCH" = 1 ] \
      && fm_pf_home_id_valid "secondmate:$SECOND_MATE_ID"; then
      PUBLIC_FOLLOWUP_WORK_HOME="secondmate:$SECOND_MATE_ID"
      if PUBLIC_FOLLOWUP_HOME=$(public_followup_resolve_primary_home \
          "$PRIMARY_HOME_CANDIDATE" "$FM_HOME" "$SECOND_MATE_ID"); then
        PUBLIC_FOLLOWUP_STATE="$PUBLIC_FOLLOWUP_HOME/state"
        PUBLIC_FOLLOWUP_PARENT_UNRESOLVED=0
        if [ "$FORCE" != "--force" ] \
          && fm_pf_relay_active "$PUBLIC_FOLLOWUP_HOME"; then
          PUBLIC_FOLLOWUP_RELAY_ACTIVE=1
        fi
      else
        PUBLIC_FOLLOWUP_HOME=
        PUBLIC_FOLLOWUP_STATE=
      fi
    fi
  else
    # A home seeded before the durable record existed retains the legacy
    # launch-time binding behavior unchanged.
    PRIMARY_HOME_CANDIDATE=${FM_PUBLIC_FOLLOWUP_PRIMARY_HOME:-}
    if [ -n "$PRIMARY_HOME_CANDIDATE" ]; then
      if fm_pf_relay_active "$PRIMARY_HOME_CANDIDATE"; then
        PUBLIC_FOLLOWUP_PARENT_RELAY_ACTIVE=1
      fi
    elif fm_pf_relay_active "$FM_HOME"; then
      PUBLIC_FOLLOWUP_PARENT_RELAY_ACTIVE=1
    fi
    if [ "$PUBLIC_FOLLOWUP_PARENT_RELAY_ACTIVE" = 1 ]; then
      PUBLIC_FOLLOWUP_PARENT_UNRESOLVED=1
      if fm_pf_home_id_valid "secondmate:$SECOND_MATE_ID"; then
        PUBLIC_FOLLOWUP_WORK_HOME="secondmate:$SECOND_MATE_ID"
        if PUBLIC_FOLLOWUP_HOME=$(public_followup_resolve_primary_home \
            "$PRIMARY_HOME_CANDIDATE" "$FM_HOME" "$SECOND_MATE_ID"); then
          PUBLIC_FOLLOWUP_STATE="$PUBLIC_FOLLOWUP_HOME/state"
          PUBLIC_FOLLOWUP_PARENT_UNRESOLVED=0
          if [ "$FORCE" != "--force" ] \
            && fm_pf_relay_active "$PUBLIC_FOLLOWUP_HOME"; then
            PUBLIC_FOLLOWUP_RELAY_ACTIVE=1
          fi
        else
          PUBLIC_FOLLOWUP_HOME=
          PUBLIC_FOLLOWUP_STATE=
        fi
      fi
    else
      PUBLIC_FOLLOWUP_HOME=
      PUBLIC_FOLLOWUP_STATE=
    fi
  fi
elif [ "$KIND" = secondmate ]; then
  PUBLIC_FOLLOWUP_WORK_HOME="secondmate:$ID"
  if [ "$FORCE" != "--force" ] && fm_pf_relay_active "$FM_HOME"; then
    PUBLIC_FOLLOWUP_RELAY_ACTIVE=1
  fi
elif [ "$FORCE" != "--force" ] && fm_pf_relay_active "$FM_HOME"; then
  PUBLIC_FOLLOWUP_RELAY_ACTIVE=1
fi

default_branch() {
  local ref branch
  ref=$(git -C "$PROJ" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null || true)
  if [ -n "$ref" ]; then
    echo "${ref#origin/}"
    return 0
  fi
  for branch in main master; do
    if git -C "$PROJ" show-ref --verify --quiet "refs/heads/$branch"; then
      echo "$branch"
      return 0
    fi
  done
  return 1
}

meta_value() {
  local meta=$1 key=$2
  fm_meta_get "$meta" "$key"
}

# Remove only Polytoken's firstmate-generated worktree wiring, as named by
# fm_control_harness_wiring_paths. Its tracked hook and facet layers belong to
# the project. Other harnesses retain their existing worktree-return cleanup.
remove_harness_worktree_wiring() {  # <worktree>
  local wt=$1 path
  [ "$(meta_value "$META" harness)" = polytoken ] || return 0
  while IFS= read -r path; do
    case "$path" in "$wt"/*) ;; *) continue ;; esac
    git -C "$wt" ls-files --error-unmatch -- "$path" >/dev/null 2>&1 && continue
    rm -f "$path"
  done <<EOF
$(fm_control_harness_wiring_paths "$(meta_value "$META" harness)" "$wt" "$STATE" "$ID")
EOF
}

require_orca_worktree_id() {
  local meta=$1 id
  id=$(meta_value "$meta" orca_worktree_id)
  if [ -z "$id" ]; then
    echo "error: missing orca_worktree_id in $meta; cannot remove Orca worktree" >&2
    return 1
  fi
  printf '%s\n' "$id"
}

require_orca_terminal() {
  local meta=$1 terminal
  terminal=$(meta_value "$meta" terminal)
  if [ -z "$terminal" ]; then
    echo "error: missing terminal in $meta; cannot close Orca terminal" >&2
    return 1
  fi
  printf '%s\n' "$terminal"
}

if [ "$BACKEND" = orca ] && [ "$KIND" != secondmate ]; then
  ORCA_WORKTREE_ID=$(require_orca_worktree_id "$META") || exit 1
  T_ORCA=$(meta_value "$META" terminal)
  [ -z "$T_ORCA" ] || T=$T_ORCA
fi

# Where a harness's firstmate-owned global turn-end registry entry lives is
# owned by bin/fm-control-lib.sh, so teardown and the control plane's relaunch
# retire the same artifact rather than each carrying its own copy of the path.
remove_grok_turnend_auth() {
  local state_dir=$1 id=$2 token_path token='' path
  token_path=$(fm_control_harness_turnend_token_path grok "$state_dir" "$id") || return 1
  if [ -n "$token_path" ] && [ -f "$token_path" ]; then
    IFS= read -r token < "$token_path" || [ -n "$token" ] || return 1
  fi
  path=$(fm_control_harness_turnend_auth_path grok "$token") || return 1
  [ -n "$path" ] || return 0
  rm -f -- "$path"
}

remove_kimi_turnend_auth() {
  local state_dir=$1 id=$2 token_path token='' path
  token_path=$(fm_control_harness_turnend_token_path kimi "$state_dir" "$id") || return 1
  if [ -n "$token_path" ] && [ -f "$token_path" ]; then
    IFS= read -r token < "$token_path" || [ -n "$token" ] || return 1
  fi
  path=$(fm_control_harness_turnend_auth_path kimi "$token") || return 1
  [ -n "$path" ] || return 0
  rm -f -- "$path"
}

retire_busy_state() {
  local state_dir=$1 id=$2 gen=${3:-}
  # A remote secondmate's host-local route record lives inside the home that
  # teardown has already removed, taking its busy records with it.
  [ -d "$state_dir" ] || return 0
  if [ -n "$gen" ]; then
    "$SCRIPT_DIR/fm-busy-event.sh" retire "$state_dir" "$id" --gen "$gen"
  elif [ -f "$state_dir/$id.busy-gen" ]; then
    "$SCRIPT_DIR/fm-busy-event.sh" retire "$state_dir" "$id" --current-gen
  fi
}

validate_pr_poll_cleanup() {
  local state_dir=$1 id=$2 state_device artifact has_artifact=0
  fm_task_id_path_safe "$id" || return 0
  for artifact in "$state_dir/$id.check.sh" "$state_dir/$id.pr-poll" \
    "$state_dir/$id.pr-poll-registration" "$state_dir/$id.pr-poll-retirement" \
    "$state_dir/$id.pr-poll-merge-notified" "$state_dir/$id.pr-poll-degraded" \
    "$state_dir/$id.pr-poll-train" "$state_dir/$id.merge-authority" "$state_dir/$id.check-trust"; do
    [ -e "$artifact" ] || [ -L "$artifact" ] || continue
    has_artifact=1
  done
  [ "$has_artifact" -eq 1 ] || return 0
  [ -d "$state_dir" ] && [ ! -L "$state_dir" ] || return 1
  state_device=$(fm_pr_file_device "$state_dir") || return 1
  for artifact in "$state_dir/$id.check.sh" "$state_dir/$id.pr-poll" \
    "$state_dir/$id.pr-poll-registration" "$state_dir/$id.pr-poll-retirement" \
    "$state_dir/$id.pr-poll-merge-notified" "$state_dir/$id.pr-poll-degraded" \
    "$state_dir/$id.pr-poll-train" "$state_dir/$id.merge-authority" "$state_dir/$id.check-trust"; do
    [ -e "$artifact" ] || [ -L "$artifact" ] || continue
    if [ ! -f "$artifact" ] || [ -L "$artifact" ] \
      || [ "$(fm_pr_file_device "$artifact")" != "$state_device" ] \
      || [ "$(fm_pr_file_link_count "$artifact")" != 1 ] \
      || { [ "$artifact" = "$state_dir/$id.merge-authority" ] \
        && [ "$(fm_pr_file_mode "$artifact")" != 600 ]; }; then
      echo "REFUSED: unsafe task PR-check artifact; preserving task state." >&2
      return 1
    fi
  done
  if [ -e "$state_dir/$id.pr-poll-retirement" ] \
    || [ -L "$state_dir/$id.pr-poll-retirement" ]; then
    fm_pr_poll_retirement_state_valid "$state_dir" "$id" || {
      echo "REFUSED: invalid PR-poll retirement receipt; preserving task state." >&2
      return 1
    }
  fi
}

remove_pr_poll_artifacts() {
  local state_dir=$1 id=$2
  validate_pr_poll_cleanup "$state_dir" "$id" || return 1
  fm_pr_poll_retirement_recover_one "$state_dir" "$id" "$SCRIPT_DIR/fm-pr-poll.sh" || return 1
  fm_pr_poll_merge_notified_remove "$state_dir" "$id" || return 1
  fm_pr_poll_degraded_remove "$state_dir" "$id" || return 1
  rm -f "$state_dir/$id.check.sh" "$state_dir/$id.pr-poll" \
    "$state_dir/$id.pr-poll-registration" "$state_dir/$id.pr-poll-retirement" \
    "$state_dir/$id.merge-authority" "$state_dir/$id.check-trust" || return 1
}

pr_number_from_target() {
  local target=$1 n
  case "$target" in
    '' ) return 1 ;;
    *"/pull/"*)
      n=${target##*/pull/}
      n=${n%%[!0-9]*}
      ;;
    *"/pulls/"*)  # Forgejo addresses pulls as /pulls/<n> and serves refs/pull/<n>/head.
      n=${target##*/pulls/}
      n=${n%%[!0-9]*}
      ;;
    [0-9]*)
      n=${target%%[!0-9]*}
      ;;
    *) return 1 ;;
  esac
  [ -n "$n" ] || return 1
  printf '%s' "$n"
}

# GitLab serves a merge request's head as refs/merge-requests/<n>/head; GitHub
# and Forgejo serve a pull request's as refs/pull/<n>/head.
ensure_commit_object() {
  local target=$1 commit=$2 n ref
  git -C "$WT" cat-file -e "$commit^{commit}" 2>/dev/null && return 0
  case "$target" in
    *"/-/merge_requests/"*)
      n=${target##*/-/merge_requests/}
      n=${n%%[!0-9]*}
      [ -n "$n" ] || return 1
      ref="refs/merge-requests/$n/head"
      ;;
    *)
      n=$(pr_number_from_target "$target") || return 1
      ref="refs/pull/$n/head"
      ;;
  esac
  git -C "$WT" remote get-url origin >/dev/null 2>&1 || return 1
  git -C "$WT" fetch --quiet origin "$ref" >/dev/null 2>&1 || return 1
  git -C "$WT" cat-file -e "$commit^{commit}" 2>/dev/null
}

patch_id_for_commit() {
  local commit=$1
  # Indentation can change semantics. Unsupported --verbatim yields no id,
  # so callers fall back to the content check or refuse, never ignore whitespace.
  git -C "$WT" show --pretty=medium --no-ext-diff "$commit" 2>/dev/null \
    | git patch-id --verbatim 2>/dev/null \
    | awk 'NR == 1 { print $1 }'
}

unpushed_patches_are_in_pr_head() {
  local pr_head=$1 current base pr_patch_ids commit patch_id unpushed
  current=$(git -C "$WT" rev-parse --verify HEAD 2>/dev/null) || return 1
  base=$(git -C "$WT" merge-base "$current" "$pr_head" 2>/dev/null) || return 1
  pr_patch_ids=$(
    git -C "$WT" log --format=%H "$base..$pr_head" -- 2>/dev/null \
      | while IFS= read -r commit; do
          patch_id_for_commit "$commit"
        done \
      | sed '/^$/d' \
      | sort -u
  ) || return 1
  [ -n "$pr_patch_ids" ] || return 1
  unpushed=$(git -C "$WT" log --format=%H HEAD --not --exclude='no-mistakes/*' --remotes -- 2>/dev/null) || return 1
  [ -n "$unpushed" ] || return 1
  while IFS= read -r commit; do
    [ -n "$commit" ] || continue
    patch_id=$(patch_id_for_commit "$commit") || return 1
    [ -n "$patch_id" ] || return 1
    printf '%s\n' "$pr_patch_ids" | grep -qxF "$patch_id" || return 1
  done <<EOF
$unpushed
EOF
}

# Is the worktree's PR merged for local work contained in that PR? Resolves the
# PR from the recorded pr= URL first, then from the branch name, and asks the
# forge for both the PR state and head: a recorded Forgejo URL is read through
# tea (fm_pr_forgejo_read_record), a recorded GitLab merge request through glab
# (fm_pr_gitlab_read_record, whose head is the MR's own head rather than the
# squash or merge-train commit main received) when gitlab_mr_landing_opted_in,
# and everything else through GitHub. Returns
# non-zero when the PR is not merged, the current work is not contained in the
# PR head, no PR is found, or any forge read error occurs - the caller then
# falls back to the content check.
# The GitLab merged-MR read is opt-in with the park-on-review flags
# (bin/fm-park.sh, docs/configuration.md "Park on review"); without either a
# GitLab MR goes through the GitHub read like any other target.
gitlab_mr_landing_opted_in() {
  [ -e "$CONFIG/park-on-review" ] || [ -e "$CONFIG/auto-land" ]
}

PR_MERGE_VERIFIED=0
pr_is_merged() {
  local branch=$1 target view state remainder head resolved_url current landed=0
  if [ -n "$PR_URL" ]; then
    target=$PR_URL
  else
    target=$(fm_pr_number_from_branch "$WT" "$branch") || return 1
  fi
  [ -n "$target" ] || return 1
  if fm_pr_url_parse "$target" && [ "$FM_PR_PROVIDER" = forgejo ]; then
    fm_pr_forgejo_read_record "$FM_PR_HOST" "$FM_PR_PATH" "$FM_PR_NUMBER" || return 1
    [ "$FM_PR_RECORD_MERGED" = true ] || return 1
    head=$FM_PR_RECORD_HEAD
    fm_pr_head_valid "$head" || return 1
    resolved_url=$FM_PR_URL
  elif gitlab_mr_landing_opted_in && fm_pr_url_parse "$target" && [ "$FM_PR_PROVIDER" = gitlab ]; then
    fm_pr_gitlab_read_record "$FM_PR_HOST" "$FM_PR_PATH" "$FM_PR_NUMBER" || return 1
    [ "$FM_PR_RECORD_MERGED" = true ] || return 1
    head=$FM_PR_RECORD_HEAD
    fm_pr_head_valid "$head" || return 1
    resolved_url=$FM_PR_URL
  else
    view=$(cd "$WT" && gh pr view "$target" --json state,headRefOid,url -q '.state + "\t" + .headRefOid + "\t" + .url' 2>/dev/null) || return 1
    state=${view%%$'\t'*}
    remainder=${view#*$'\t'}
    [ "$state" != "$view" ] || return 1
    head=${remainder%%$'\t'*}
    resolved_url=${remainder#*$'\t'}
    [ "$head" != "$remainder" ] || return 1
    case "$state" in
      MERGED|merged) ;;
      *) return 1 ;;
    esac
  fi
  [ -n "$head" ] || return 1
  ensure_commit_object "$target" "$head" || return 1
  current=$(git -C "$WT" rev-parse --verify HEAD 2>/dev/null) || return 1
  if git -C "$WT" merge-base --is-ancestor "$current" "$head" 2>/dev/null; then
    landed=1
  elif unpushed_patches_are_in_pr_head "$head"; then
    landed=1
  fi
  [ "$landed" = 1 ] || return 1
  if [ -z "$PR_URL" ]; then
    [ -n "$resolved_url" ] || return 1
    PR_URL=$resolved_url
  fi
  PR_MERGE_VERIFIED=1
  return 0
}

# Is the branch's content already present in the up-to-date default branch? Fetches
# first, then 3-way merges the default branch with HEAD: when HEAD introduces nothing
# the default branch does not already contain (e.g. its change landed via squash) the
# merged tree equals the default branch's tree. This isolates branch-only changes, so
# unrelated commits the default branch gained past the merge-base do not count as
# "added". Returns non-zero when inconclusive (no default ref, a merge conflict,
# or a Git error), so the caller refuses rather than guesses.
# CONTENT_LANDED_PROOF_ERROR names a merge-tree option or execution failure
# separately from a conflict or differing tree.
content_in_default() {
  local name=${BASE_BRANCH:-} ref default_tree merged_tree merge_status
  CONTENT_LANDED_PROOF_ERROR=
  [ -n "$name" ] || name=$(default_branch) || return 1
  if git -C "$WT" remote get-url origin >/dev/null 2>&1; then
    git -C "$WT" fetch --quiet origin "+refs/heads/$name:refs/remotes/origin/$name" >/dev/null 2>&1 || return 1
    ref="refs/remotes/origin/$name"
  elif git -C "$WT" rev-parse --quiet --verify "refs/heads/$name" >/dev/null 2>&1; then
    ref="refs/heads/$name"
  else
    return 1
  fi
  default_tree=$(git -C "$WT" rev-parse --quiet --verify "$ref^{tree}" 2>/dev/null) || return 1
  [ -n "$default_tree" ] || return 1
  merged_tree=$(git -C "$WT" merge-tree --write-tree "$ref" HEAD 2>/dev/null) || {
    merge_status=$?
    case "$merge_status" in
      1) ;; # Git completed the merge and found conflicts.
      129) CONTENT_LANDED_PROOF_ERROR='git merge-tree --write-tree was rejected (Git 2.38 or newer required)' ;;
      *) CONTENT_LANDED_PROOF_ERROR="git merge-tree --write-tree failed (Git exit $merge_status)" ;;
    esac
    return 1
  }
  merged_tree=$(printf '%s\n' "$merged_tree" | head -1)
  [ "$merged_tree" = "$default_tree" ]
}

# Scalar directly under the top-level `run:` block in `axi status` TOON $1.
nm_run_block_field() {  # <toon-output> <key>
  local s
  s=$(printf '%s\n' "$1" | awk -v key="$2" '
    /^[^[:space:]]/ { in_run = ($0 ~ /^run:[[:space:]]*$/); next }
    in_run && $0 ~ ("^  " key ":[[:space:]]*") {
      sub(("^  " key ":[[:space:]]*"), "")
      print
      exit
    }')
  fm_nm_strip_quotes "$s"
}

# Top-level scalar in `axi status` TOON $1.
nm_top_level_field() {  # <toon-output> <key>
  local s
  s=$(printf '%s\n' "$1" | awk -v key="$2" '
    $0 ~ ("^" key ":[[:space:]]*") {
      sub(("^" key ":[[:space:]]*"), "")
      print
      exit
    }')
  fm_nm_strip_quotes "$s"
}

# Validated-PR landed-work proof (see script header): for a clean PR-based ship
# with a recorded pr=, run the normal `no-mistakes axi sync` first (its refusal
# is not an error) and then accept the copy as landed without --force only when:
#   1. The copy is clean and HEAD is exactly the completed validation run's
#      `submitted_head`.
#   2. That run's `pushed_head` is exactly the head of the task's recorded PR.
#   3. The forge reports that PR merged.
# Never resets, checks out, or pushes anything to make a copy fit. Sets
# VALIDATED_PR_REFUSAL_REASON naming which condition failed when returning 1.
VALIDATED_PR_REFUSAL_REASON=
NM_SYNC_ATTEMPTED_HEAD=
NM_SYNC_LAST_OUT=
validated_pr_is_landed() {  # <branch>
  local sym_branch local_head new_head timeout_secs sync_out status_out sync_block
  local dirty_after post_sync_unpushed
  local run_id run_branch run_status run_outcome sync_run_id sync_status sync_local_branch
  local submitted_head pushed_head pr_state pr_head view remainder
  VALIDATED_PR_REFUSAL_REASON=
  [ "$KIND" = ship ] || return 1
  [ "$MODE" != local-only ] || return 1
  [ -n "$PR_URL" ] || return 1

  sym_branch=$(git -C "$WT" symbolic-ref --quiet --short HEAD 2>/dev/null || true)
  if [ -z "$sym_branch" ]; then
    VALIDATED_PR_REFUSAL_REASON="worktree HEAD is detached, not on a branch with a completed validation run"
    return 1
  fi
  local_head=$(git -C "$WT" rev-parse --verify --quiet 'HEAD^{commit}' 2>/dev/null || true)
  if ! fm_pr_head_valid "$local_head"; then
    VALIDATED_PR_REFUSAL_REASON="cannot read a valid local HEAD commit in $WT"
    return 1
  fi
  if ! command -v no-mistakes >/dev/null 2>&1; then
    VALIDATED_PR_REFUSAL_REASON="no-mistakes CLI is unavailable; cannot read the task's validation run record"
    return 1
  fi
  timeout_secs=${NM_TEARDOWN_TIMEOUT:-10}

  # Run normal `no-mistakes axi sync` before the 3-condition check; its refusal
  # is not an error. If it succeeds and brings HEAD onto a remote (or into the
  # merged PR), re-check cleanliness and reachability first.
  sync_out=
  if [ "${NM_SYNC_ATTEMPTED_HEAD:-}" != "$local_head" ]; then
    NM_SYNC_ATTEMPTED_HEAD=$local_head
    sync_out=$(fm_nm_run_bounded "$WT" "$timeout_secs" axi sync 2>&1) || true
    NM_SYNC_LAST_OUT=$sync_out
    dirty_after=$(git -C "$WT" status --porcelain --untracked-files=all 2>/dev/null \
      | grep -vE '^(\?\? (\.claude/|\.fm-(grok|kimi)-turnend$)|.. (\.claude/settings\.local\.json|\.opencode/plugins/fm-(turn-end|busy-state)\.js)$)' \
      || true)
    if [ -n "$dirty_after" ]; then
      VALIDATED_PR_REFUSAL_REASON="worktree became dirty after no-mistakes axi sync"
      return 1
    fi
    if post_sync_unpushed=$(git -C "$WT" log --oneline HEAD --not --exclude='no-mistakes/*' --remotes -- 2>/dev/null) \
       && [ -z "$post_sync_unpushed" ]; then
      return 0
    fi
    new_head=$(git -C "$WT" rev-parse --verify --quiet 'HEAD^{commit}' 2>/dev/null || true)
    if ! fm_pr_head_valid "$new_head"; then
      VALIDATED_PR_REFUSAL_REASON="cannot read a valid local HEAD commit in $WT after no-mistakes axi sync"
      return 1
    fi
    if [ "$new_head" != "$local_head" ]; then
      local_head=$new_head
      pr_is_merged "$sym_branch" && return 0
    fi
  else
    sync_out=${NM_SYNC_LAST_OUT:-}
  fi

  if ! status_out=$(fm_nm_run_bounded "$WT" "$timeout_secs" axi status 2>&1); then
    VALIDATED_PR_REFUSAL_REASON="the task's validation run record is unreadable (no-mistakes axi status failed)"
    return 1
  fi
  if ! printf '%s\n' "$status_out" | grep -Eq '^run:[[:space:]]*$'; then
    VALIDATED_PR_REFUSAL_REASON="the task's validation run record is missing or unreadable for branch $sym_branch"
    return 1
  fi
  if printf '%s\n' "$status_out" | grep -Eq '^branch_sync:[[:space:]]*$'; then
    sync_block=$status_out
  elif printf '%s\n' "$sync_out" | grep -Eq '^branch_sync:[[:space:]]*$'; then
    sync_block=$sync_out
  else
    VALIDATED_PR_REFUSAL_REASON="the task's validation run record is missing or unreadable (no branch_sync metadata)"
    return 1
  fi

  run_id=$(nm_run_block_field "$status_out" id)
  run_branch=$(nm_run_block_field "$status_out" branch)
  run_status=$(nm_run_block_field "$status_out" status)
  run_outcome=$(nm_top_level_field "$status_out" outcome)
  sync_run_id=$(fm_nm_branch_sync_nested "$sync_block" pipeline run)
  sync_status=$(fm_nm_branch_sync_nested "$sync_block" pipeline status)
  sync_local_branch=$(fm_nm_branch_sync_nested "$sync_block" local branch)
  submitted_head=$(fm_nm_branch_sync_nested "$sync_block" pipeline submitted_head)
  pushed_head=$(fm_nm_branch_sync_nested "$sync_block" pipeline pushed_head)

  if [ -z "$run_id" ]; then
    VALIDATED_PR_REFUSAL_REASON="the task's validation run record is unreadable (missing run id)"
    return 1
  fi
  if [ -n "$sync_run_id" ] && [ "$sync_run_id" != "$run_id" ]; then
    VALIDATED_PR_REFUSAL_REASON="validation run mismatch (status run $run_id does not match branch_sync run $sync_run_id)"
    return 1
  fi
  if [ -z "$run_branch" ] || [ "$run_branch" != "$sym_branch" ]; then
    VALIDATED_PR_REFUSAL_REASON="validation run $run_id belongs to branch '${run_branch:-<missing>}', not '$sym_branch'"
    return 1
  fi
  if [ -n "$sync_local_branch" ] && [ "$sync_local_branch" != "$sym_branch" ]; then
    VALIDATED_PR_REFUSAL_REASON="validation sync record belongs to branch '$sync_local_branch', not '$sym_branch'"
    return 1
  fi
  if fm_nm_run_is_active "$status_out" || fm_nm_run_is_parked "$status_out"; then
    VALIDATED_PR_REFUSAL_REASON="validation run $run_id did not complete (status: ${run_status:-unknown})"
    return 1
  fi
  if [ "$run_status" != completed ]; then
    VALIDATED_PR_REFUSAL_REASON="validation run $run_id did not complete (status: ${run_status:-<missing>})"
    return 1
  fi
  if [ -n "$sync_status" ] && [ "$sync_status" != completed ]; then
    VALIDATED_PR_REFUSAL_REASON="validation run $run_id did not complete (branch_sync status: $sync_status)"
    return 1
  fi
  if [ -n "$run_outcome" ]; then
    case "$run_outcome" in
      passed|passed-with-skips|passed-with-override|checks-passed) ;;
      *)
        VALIDATED_PR_REFUSAL_REASON="validation run $run_id did not complete with a passing outcome (outcome: $run_outcome)"
        return 1
        ;;
    esac
  fi

  if ! fm_pr_head_valid "$submitted_head"; then
    VALIDATED_PR_REFUSAL_REASON="validation run $run_id record is missing or has an invalid submitted_head"
    return 1
  fi
  if [ "$local_head" != "$submitted_head" ]; then
    if git -C "$WT" merge-base --is-ancestor "$submitted_head" "$local_head" 2>/dev/null; then
      VALIDATED_PR_REFUSAL_REASON="worktree HEAD ($local_head) has later local commits beyond validation run $run_id's submitted_head ($submitted_head)"
    else
      VALIDATED_PR_REFUSAL_REASON="worktree HEAD ($local_head) does not match validation run $run_id's submitted_head ($submitted_head)"
    fi
    return 1
  fi

  if ! fm_pr_head_valid "$pushed_head"; then
    VALIDATED_PR_REFUSAL_REASON="validation run $run_id record is missing or has an invalid pushed_head"
    return 1
  fi

  pr_state=
  pr_head=
  if fm_pr_url_parse "$PR_URL" && [ "$FM_PR_PROVIDER" = forgejo ]; then
    if ! fm_pr_forgejo_read_record "$FM_PR_HOST" "$FM_PR_PATH" "$FM_PR_NUMBER"; then
      VALIDATED_PR_REFUSAL_REASON="failed to read recorded PR $PR_URL from forge"
      return 1
    fi
    if [ "$FM_PR_RECORD_MERGED" != true ]; then
      VALIDATED_PR_REFUSAL_REASON="forge reports recorded PR $PR_URL is not merged (state: ${FM_PR_RECORD_STATE:-unknown})"
      return 1
    fi
    pr_head=$FM_PR_RECORD_HEAD
  elif fm_pr_url_parse "$PR_URL" && [ "$FM_PR_PROVIDER" = gitlab ]; then
    if ! gitlab_mr_landing_opted_in; then
      VALIDATED_PR_REFUSAL_REASON="failed to read recorded PR $PR_URL from forge (GitLab merge-request landing is not opted in)"
      return 1
    fi
    if ! fm_pr_gitlab_read_record "$FM_PR_HOST" "$FM_PR_PATH" "$FM_PR_NUMBER"; then
      VALIDATED_PR_REFUSAL_REASON="failed to read recorded PR $PR_URL from forge"
      return 1
    fi
    if [ "$FM_PR_RECORD_MERGED" != true ]; then
      VALIDATED_PR_REFUSAL_REASON="forge reports recorded PR $PR_URL is not merged (state: ${FM_PR_RECORD_STATE:-unknown})"
      return 1
    fi
    pr_head=$FM_PR_RECORD_HEAD
  else
    if ! view=$(cd "$WT" && gh pr view "$PR_URL" --json state,headRefOid,url -q '.state + "\t" + .headRefOid + "\t" + .url' 2>/dev/null) \
       || [ -z "$view" ]; then
      VALIDATED_PR_REFUSAL_REASON="failed to read recorded PR $PR_URL from forge"
      return 1
    fi
    pr_state=${view%%$'\t'*}
    remainder=${view#*$'\t'}
    if [ "$pr_state" = "$view" ]; then
      VALIDATED_PR_REFUSAL_REASON="failed to parse recorded PR $PR_URL from forge"
      return 1
    fi
    pr_head=${remainder%%$'\t'*}
    if [ "$pr_head" = "$remainder" ]; then
      VALIDATED_PR_REFUSAL_REASON="failed to parse head commit for recorded PR $PR_URL from forge"
      return 1
    fi
    case "$pr_state" in
      MERGED|merged) ;;
      *)
        VALIDATED_PR_REFUSAL_REASON="forge reports recorded PR $PR_URL is not merged (state: $pr_state)"
        return 1
        ;;
    esac
  fi
  if ! fm_pr_head_valid "$pr_head"; then
    VALIDATED_PR_REFUSAL_REASON="failed to read a valid head commit for recorded PR $PR_URL from forge"
    return 1
  fi
  if [ "$pushed_head" != "$pr_head" ]; then
    VALIDATED_PR_REFUSAL_REASON="validation run $run_id's pushed_head ($pushed_head) does not match recorded PR $PR_URL head ($pr_head)"
    return 1
  fi
  PR_MERGE_VERIFIED=1
  return 0
}

# Has the worktree's committed work actually LANDED, though its commits are not
# reachable from any remote-tracking branch? True when a merged PR proves the
# current local work is contained in the PR head, OR the content is already in the
# default branch (fallback, which also covers the no-PR and gh-error paths), OR
# (for a PR-based ship with a recorded pr=) normal `no-mistakes axi sync` followed
# by the exact completed-validation-run / pushed-head / merged-PR proof passes.
# False when none of those proofs establish that the work landed.
work_is_landed() {
  local branch=$1
  VALIDATED_PR_REFUSAL_REASON=
  pr_is_merged "$branch" && return 0
  content_in_default && return 0
  validated_pr_is_landed "$branch"
}

# Merge-chain guard (see header): what does the recorded pr= say? Returns 0 when
# this task's merge-notification marker (bin/fm-pr-lib.sh, published by
# bin/fm-merge-outcome-lib.sh only after a confirmed merge) names exactly the
# recorded PR, or one fresh forge read reports it merged. Returns 1 when a forge
# read positively reports it not merged. Returns 2 when the forge cannot be read
# (no CLI, no network, or a GitLab merge request without
# gitlab_mr_landing_opted_in, as for the landed-work proof). Sets
# RECORDED_PR_FORGE_STATE to the state the forge reported.
RECORDED_PR_FORGE_STATE=
recorded_pr_merge_verified() {
  local view
  RECORDED_PR_FORGE_STATE=unreadable
  fm_pr_poll_merge_already_notified "$STATE" "$ID" \
    "$FM_PR_PROVIDER" "$FM_PR_HOST" "$FM_PR_PATH" "$FM_PR_NUMBER" && return 0
  case "$FM_PR_PROVIDER" in
    github)
      view=$(gh pr view "$FM_PR_URL" --json state,headRefOid,url -q '.state + "\t" + .headRefOid + "\t" + .url' 2>/dev/null) || return 2
      [ -n "$view" ] || return 2
      RECORDED_PR_FORGE_STATE=${view%%$'\t'*}
      case "$RECORDED_PR_FORGE_STATE" in
        MERGED|merged) return 0 ;;
      esac
      return 1
      ;;
    gitlab)
      gitlab_mr_landing_opted_in || return 2
      fm_pr_gitlab_read_record "$FM_PR_HOST" "$FM_PR_PATH" "$FM_PR_NUMBER" || return 2
      ;;
    forgejo)
      fm_pr_forgejo_read_record "$FM_PR_HOST" "$FM_PR_PATH" "$FM_PR_NUMBER" || return 2
      ;;
    *) return 2 ;;
  esac
  RECORDED_PR_FORGE_STATE=${FM_PR_RECORD_STATE:-unreadable}
  [ "$FM_PR_RECORD_MERGED" = true ] && return 0
  return 1
}

# Refuses cleanup of a PR-based ship whose recorded PR the forge positively
# reports as not merged. Applies only without --force, to a ship (not a scout or
# secondmate) outside local-only mode whose pr= parses as a pull or merge request
# bin/fm-pr-merge.sh can merge (GitHub, GitLab, Forgejo), and only while the
# worktree still exists: a retry after an earlier attempt removed it has already
# passed this guard, and removed the merge marker. An unreadable forge leaves the
# decision to the landed-work proof.
require_recorded_pr_merged() {
  local verified=0
  [ "$FORCE" != "--force" ] || return 0
  [ "$KEEP_BRANCH" != 1 ] || return 0
  case "$KIND" in
    scout|secondmate) return 0 ;;
  esac
  [ "$MODE" != local-only ] || return 0
  [ -n "$PR_URL" ] || return 0
  [ -d "$WT" ] || return 0
  fm_pr_url_parse "$PR_URL" || return 0
  case "$FM_PR_PROVIDER" in
    github|gitlab|forgejo) ;;
    *) return 0 ;;
  esac
  recorded_pr_merge_verified || verified=$?
  [ "$verified" -ne 0 ] || PR_MERGE_VERIFIED=1
  [ "$verified" -eq 1 ] || return 0
  echo "REFUSED: task $ID's recorded PR $PR_URL is not verified merged (forge state: $RECORDED_PR_FORGE_STATE); a pushed branch alone is not landed work for a PR-based ship." >&2
  echo "If bin/fm-pr-merge.sh ran just before this cleanup, its refusal may have been masked by a pipe or ';' chain: run it on its own and act on its exit status." >&2
  echo "Land the PR and retry once the forge reports it merged, or get the captain's explicit OK to discard, then --force." >&2
  return 1
}

# --keep-branch retires only a finished or paused job whose work is unmerged,
# never one still awaiting PR review or whose recorded PR is already merged.
# Refuses, changing nothing, while the recorded PR is open, merged, or
# unreadable, and while a review watch or review park ($ID.pr-poll,
# $ID.check.sh, $ID.review-park, review= in the task record) still exists. A
# recorded PR the forge confirms closed without merging is exempt from the
# watch-file refusal, so leftover watch files do not block its retirement.
# An interrupted retirement whose copy is already released skips the guard.
require_no_pending_review_for_keep_branch() {
  local verified=0 closed=0
  if [ "$KEEP_BRANCH_RESUME" = 1 ] && [ "$KEEP_BRANCH_RESUME_COPY_RELEASED" = 1 ]; then
    return 0
  fi
  if [ "$MODE" != local-only ] && [ -n "$PR_URL" ] && fm_pr_url_parse "$PR_URL"; then
    case "$FM_PR_PROVIDER" in
      github|gitlab|forgejo)
        recorded_pr_merge_verified || verified=$?
        if [ "$verified" -eq 0 ]; then
          echo "REFUSED: task $ID's recorded PR $PR_URL is already merged; clean it up with ordinary teardown (bin/fm-teardown.sh $ID) instead of --keep-branch. Nothing was changed." >&2
          return 1
        fi
        if [ "$verified" -eq 2 ]; then
          echo "REFUSED: cannot read the forge state of task $ID's recorded PR $PR_URL; settle its review before retiring with --keep-branch. Nothing was changed." >&2
          return 1
        fi
        if [ "$verified" -eq 1 ]; then
          case "$RECORDED_PR_FORGE_STATE" in
            CLOSED|closed) closed=1 ;;
            *)
              echo "REFUSED: task $ID's recorded PR $PR_URL is still awaiting review (forge state: $RECORDED_PR_FORGE_STATE); land or close it before retiring with --keep-branch. Nothing was changed." >&2
              return 1
              ;;
          esac
        fi
        ;;
    esac
  fi
  [ "$closed" != 1 ] || return 0
  if [ -e "$STATE/$ID.pr-poll" ] || [ -L "$STATE/$ID.pr-poll" ] \
     || [ -e "$STATE/$ID.check.sh" ] || [ -L "$STATE/$ID.check.sh" ] \
     || [ -e "$STATE/$ID.review-park" ] || [ -L "$STATE/$ID.review-park" ] \
     || [ -n "$(fm_meta_get "$META" review)" ]; then
    echo "REFUSED: task $ID still has an active review watch or review park; settle its review before retiring with --keep-branch. Nothing was changed." >&2
    return 1
  fi
}

# The completion links this teardown already holds locally. A retained scout
# keeps its report as the held deliverable, while a force-closed scout is
# recorded as discarded with no report. A local-only ship lands on its local
# base branch (the recorded completion note keeps its fixed "local main" token),
# and every other ship carries the PR recorded on its own record.
BACKLOG_DONE_ARGS=()
backlog_done_args() {
  local data_relative
  BACKLOG_DONE_ARGS=()
  case "$KIND" in
    scout)
      if [ "$BACKLOG_TRANSITION" = park ]; then
        :
      elif [ "$BACKLOG_TRANSITION" = retain ]; then
        if [ -f "$DATA/$ID/report.md" ]; then
          data_relative=$(fm_backlog_data_relative "$DATA") || return 1
          BACKLOG_DONE_ARGS=(--report "$data_relative/$ID/report.md")
        fi
      elif [ "$FORCE" = "--force" ]; then
        BACKLOG_DONE_ARGS=(--note "discarded")
      else
        data_relative=$(fm_backlog_data_relative "$DATA") || return 1
        BACKLOG_DONE_ARGS=(--report "$data_relative/$ID/report.md")
      fi
      ;;
    *)
      if [ "$BACKLOG_TRANSITION" = park ]; then
        if [ -n "$PR_URL" ]; then
          BACKLOG_DONE_ARGS=(--pr "$PR_URL")
        fi
      elif [ "$MODE" = local-only ]; then
        BACKLOG_DONE_ARGS=(--note "local main")
      elif [ -n "$PR_URL" ]; then
        BACKLOG_DONE_ARGS=(--pr "$PR_URL")
      fi
      ;;
  esac
}

# Closing the backlog item is this script's own last act on the record, not a
# printed instruction for a later turn (bin/fm-backlog-transition-lib.sh owns the
# invariant). This prints what already happened, so the follow-up wording stays
# only where a human still owes the edit.
backlog_refresh_reminder() {
  local backlog_display root backend=markdown
  [ "$KIND" = secondmate ] && return 0
  [ "$CLEANUP_RECOVERY" = orca ] && return 0
  if root=$(fm_backlog_root "$DATA"); then
    backend=$(fm_tasks_axi_backend "$root") || return 2
  fi
  if [ "$backend" != markdown ]; then
    backlog_display="this home's configured tasks-axi backend (data directory $DATA)"
  elif backlog_display=$(fm_backlog_file "$DATA"); then
    :
  else
    backlog_display="${DATA%/}/backlog.md"
  fi
  if [ "$BACKLOG_CLOSED" = 1 ] && [ "$BACKLOG_TRANSITION" = retain ]; then
    printf '%s\n' "Backlog: $ID stays open in $backlog_display, still held for the captain with its deliverable recorded. Relay the question and close it only with bin/fm-captain-hold.sh answer."
  elif [ "$BACKLOG_CLOSED" = 1 ] && [ "$BACKLOG_TRANSITION" = park ]; then
    if [ "$KEEP_BRANCH_NAME" = "-" ]; then
      printf '%s\n' "Backlog: $ID is parked in $backlog_display (no branch needed)."
    else
      printf '%s\n' "Backlog: $ID is parked in $backlog_display (kept branch $KEEP_BRANCH_NAME)."
    fi
  elif [ "$BACKLOG_CLOSED" = 1 ]; then
    printf '%s\n' "Backlog: $ID is closed in $backlog_display. Run bin/fm-tasks-axi.sh ready for dependency-cleared candidates, check date gates, and dispatch only work whose blockers are gone and date is due."
  elif [ "$KEEP_BRANCH" = 1 ]; then
    if [ "$KEEP_BRANCH_NAME" = "-" ]; then
      printf '%s\n' "Backlog: $ID retired cleanly with no branch needed ($BACKLOG_SKIP_REASON). Reopen and park $ID in $backlog_display with its reason."
    else
      printf '%s\n' "Backlog: $ID kept branch $KEEP_BRANCH_NAME ($BACKLOG_SKIP_REASON). Reopen and park $ID in $backlog_display with its reason."
    fi
  else
    printf '%s\n' "Backlog: $ID just finished ($BACKLOG_SKIP_REASON). Update $backlog_display - move $ID to Done, keep Done to the 10 most recent, then re-scan Queued and dispatch only work whose blockers are gone and date is due."
  fi
}

path_is_ancestor_of() {
  local ancestor=$1 path=$2
  [ -n "$ancestor" ] || return 1
  [ -n "$path" ] || return 1
  [ "$ancestor" != "$path" ] || return 1
  case "$path" in
    "$ancestor"/*) return 0 ;;
  esac
  return 1
}

removal_target_abs_path() {
  local target=$1
  if [ -d "$target" ]; then
    cd "$target" && pwd -P
  else
    cd "$(dirname "$target")" && printf '%s/%s\n' "$(pwd -P)" "$(basename "$target")"
  fi
}

worktree_registered_for_project() {
  local project=$1 target=$2 abs_target listed line listed_abs
  [ -n "$project" ] || return 1
  [ -d "$project" ] || return 1
  git -C "$project" rev-parse --git-dir >/dev/null 2>&1 || return 1
  abs_target=$(removal_target_abs_path "$target")
  listed=$(git -C "$project" -c core.quotePath=false worktree list --porcelain 2>/dev/null) || return 1
  while IFS= read -r line; do
    case "$line" in
      worktree\ *)
        listed_abs=$(removal_target_abs_path "${line#worktree }" 2>/dev/null || true)
        [ "$listed_abs" = "$abs_target" ] && return 0
        ;;
    esac
  done <<EOF
$listed
EOF
  return 1
}

inspectable_git_worktree() {
  local target=$1 top
  [ -n "$target" ] || return 1
  [ -d "$target" ] || return 1
  top=$(git -C "$target" rev-parse --show-toplevel 2>/dev/null) || return 1
  [ -n "$top" ] || return 1
  [ -d "$top" ] || return 1
  git -C "$top" rev-parse --git-dir >/dev/null 2>&1
}

canonical_existing_dir() {
  local target=$1
  [ -n "$target" ] || return 1
  [ -d "$target" ] || return 1
  ( cd "$target" && pwd -P )
}

retry_wait_secs_is_valid() {
  [[ "$1" =~ ^([0-9]+([.][0-9]*)?|[.][0-9]+)$ ]]
}

STALE_WORKTREE_LOCK_AGE_SECS=${FM_STALE_WORKTREE_LOCK_AGE_SECS:-30}
# Bounded patience window for transient index.lock after killing a crew process.
# New knobs are preferred; FM_STALE_WORKTREE_LOCK_RETRY_WAIT_SECS remains an alias
# for the per-attempt wait so existing tests and operators keep working.
TREEHOUSE_RETURN_LOCK_RETRIES=${FM_TREEHOUSE_RETURN_LOCK_RETRIES:-3}
TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS=${FM_TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS:-${FM_STALE_WORKTREE_LOCK_RETRY_WAIT_SECS:-1}}
if ! retry_wait_secs_is_valid "$TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS"; then
  echo "teardown: invalid treehouse return lock retry wait '$TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS'; using 1s" >&2
  TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS=1
fi
# Compatibility alias used by the safety-check wait path and older call sites.
STALE_WORKTREE_LOCK_RETRY_WAIT_SECS=$TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS
TEARDOWN_TREEHOUSE_LOCK_REFUSED=2
TEARDOWN_WORKTREE_SAFETY_LOCK_BLOCKED=3
TEARDOWN_PROCEVENT_RESTORE_FAILED=4

# True when treehouse/git stderr shows the transient index.lock "File exists" race.
# Other return failures must not enter the retry path.
treehouse_return_is_index_lock_error() {
  local text=$1
  printf '%s\n' "$text" | grep -Eq "Unable to create ['\"].*index\\.lock['\"]: File exists"
}

# Absolute path to the git index lock for a worktree/repo dir, or empty when it
# cannot be resolved (dir missing or not a git worktree at all).
worktree_git_lock_path() {
  local dir=$1 lock abs_dir
  [ -n "$dir" ] && [ -d "$dir" ] || return 1
  lock=$(git -C "$dir" rev-parse --git-path index.lock 2>/dev/null) || return 1
  [ -n "$lock" ] || return 1
  case "$lock" in
    /*) printf '%s\n' "$lock" ;;
    *)
      abs_dir=$(canonical_existing_dir "$dir") || return 1
      printf '%s/%s\n' "$abs_dir" "$lock"
      ;;
  esac
}

# The lock-staleness proof (lsof holder check, mtime age, fail-safe defaults)
# is owned by bin/fm-lock-lib.sh's fm_lock_is_provably_stale, sourced above.
# Teardown passes the worktree dir as the companion directory and its own
# STALE_WORKTREE_LOCK_AGE_SECS threshold.

worktree_safety_blocked_by_lock() {
  local reason=$1 lock
  lock=$(worktree_git_lock_path "$WT") || lock=""
  [ -n "$lock" ] && [ -e "$lock" ] || return 1
  echo "teardown: cannot inspect worktree $WT for $reason while git lock $lock is present; checking whether the lock is stale" >&2
  return 0
}

cleanup_stale_lock_for_safety_check() {
  local dir=$1 lock
  lock=$(worktree_git_lock_path "$dir") || lock=""
  [ -n "$lock" ] && [ -e "$lock" ] || return 0

  echo "teardown: worktree safety check blocked by git lock $lock; waiting ${STALE_WORKTREE_LOCK_RETRY_WAIT_SECS}s and retrying (owning process may be exiting)" >&2
  sleep "$STALE_WORKTREE_LOCK_RETRY_WAIT_SECS"

  if [ ! -e "$lock" ]; then
    echo "teardown: worktree safety check lock cleared on its own; retrying safety checks" >&2
    return 0
  fi

  if fm_lock_is_provably_stale "$lock" "$dir" "$STALE_WORKTREE_LOCK_AGE_SECS"; then
    rm -f "$lock"
    echo "teardown: removed provably-stale git lock $lock (age >= ${STALE_WORKTREE_LOCK_AGE_SECS}s, no live holder) and retrying worktree safety checks" >&2
    return 0
  fi

  echo "teardown: worktree safety check blocked by git lock $lock that is not provably stale (may belong to a live process); leaving it in place" >&2
  return "$TEARDOWN_TREEHOUSE_LOCK_REFUSED"
}

# Return a worktree/home via `treehouse return --force`, tolerating a transient or
# stale git index.lock left by a killed crew process. See the script header.
teardown_treehouse_return() {
  local dir=$1 cd_dir=$2 label=$3 post_cleanup_check=${4:-}
  local out lock attempt=0 max_retries lock_desc

  scrub_local_credentials "$dir"
  # Capture stdout+stderr so non-lock failures stay visible and lock failures can
  # be matched by signature even when the lock file is already gone mid-check.
  if out=$( ( cd "$cd_dir" && treehouse return --force "$dir" ) 2>&1 ); then
    [ -n "$out" ] && printf '%s\n' "$out"
    return 0
  fi
  [ -n "$out" ] && printf '%s\n' "$out" >&2

  if ! treehouse_return_is_index_lock_error "$out"; then
    return 1
  fi

  lock=$(worktree_git_lock_path "$dir") || lock=""
  if [ -n "$lock" ]; then
    lock_desc=$lock
  else
    lock_desc="index.lock"
  fi

  max_retries=$TREEHOUSE_RETURN_LOCK_RETRIES
  case "$max_retries" in ''|*[!0-9]*) max_retries=3 ;; esac

  while [ "$attempt" -lt "$max_retries" ]; do
    attempt=$(( attempt + 1 ))
    echo "teardown: $label return failed with transient git lock ($lock_desc); waiting ${TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS}s and retrying ($attempt/${max_retries})" >&2
    sleep "$TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS"

    if out=$( ( cd "$cd_dir" && treehouse return --force "$dir" ) 2>&1 ); then
      [ -n "$out" ] && printf '%s\n' "$out"
      echo "teardown: $label return succeeded on retry; lock cleared on its own" >&2
      return 0
    fi
    [ -n "$out" ] && printf '%s\n' "$out" >&2

    if ! treehouse_return_is_index_lock_error "$out"; then
      echo "teardown: $label return failed with a non-lock error after retry; aborting" >&2
      return 1
    fi
  done

  # Refresh lock path after the patience window; it may have appeared, moved, or
  # cleared while we waited.
  lock=$(worktree_git_lock_path "$dir") || lock=""
  if [ -n "$lock" ] && [ -e "$lock" ]; then
    lock_desc=$lock
    if fm_lock_is_provably_stale "$lock" "$dir" "$STALE_WORKTREE_LOCK_AGE_SECS"; then
      rm -f "$lock"
      echo "teardown: removed provably-stale git lock $lock (age >= ${STALE_WORKTREE_LOCK_AGE_SECS}s, no live holder) and retrying $label return" >&2
      if [ -n "$post_cleanup_check" ]; then
        if ! "$post_cleanup_check"; then
          echo "teardown: $label return aborted after stale-lock cleanup because safety checks failed" >&2
          return 1
        fi
      fi
      if out=$( ( cd "$cd_dir" && treehouse return --force "$dir" ) 2>&1 ); then
        [ -n "$out" ] && printf '%s\n' "$out"
        echo "teardown: $label return succeeded after stale-lock cleanup" >&2
        return 0
      fi
      [ -n "$out" ] && printf '%s\n' "$out" >&2
      echo "teardown: $label return still failing after stale-lock cleanup" >&2
      return 1
    fi

    echo "teardown: $label return failed: git lock $lock_desc persisted across ${max_retries} retries (waiting ${TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS}s each) and is not provably stale (may belong to a live process); leaving it in place" >&2
    return "$TEARDOWN_TREEHOUSE_LOCK_REFUSED"
  fi

  echo "teardown: $label return failed: git index.lock signature persisted across ${max_retries} retries (waiting ${TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS}s each) even after the lock file disappeared" >&2
  return 1
}

report_worktree_dirt() {
  # Use the same porcelain snapshot and exemptions as the refusal predicate.
  printf '%s\n' "$1" | awk '
    /^\?\? / { if (++untracked <= 10) paths = paths "  " substr($0, 4) "\n"; next }
    NF { tracked = 1 }
    END {
      if (tracked) print "uncommitted changes present (includes tracked edits)"
      else print "uncommitted changes present (untracked-only leftovers)"
      if (untracked) {
        print "untracked paths (up to 10):"
        printf "%s", paths
        if (untracked > 10) print "  ... additional untracked paths omitted"
      }
    }
  ' >&2
}

# Scratch and --force copies are scrubbed before Treehouse return. See the
# script header for why `git clean -fd` is not enough and why a dirty return
# is not reported as clean.
teardown_scrub_scratch_copy() {
  local wt=$1
  # A non-git path has no nested repository this clean can remove.
  git -C "$wt" rev-parse --is-inside-work-tree >/dev/null 2>&1 || return 0
  git -C "$wt" clean -ffdq || {
    echo "error: could not clean scratch in worktree $wt before returning it; teardown aborted" >&2
    return 1
  }
}

# Callers run this only for a copy that was a Treehouse pool slot before the
# return; a return removes any other copy, and the pool cannot lose it.
teardown_note_dirty_return() {
  local wt=$1 residue_rc=0 residue slot_dir slot_label
  if git -C "$wt" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    residue=$(git -C "$wt" status --porcelain --untracked-files=all) || residue_rc=$?
    [ "$residue_rc" -ne 0 ] || [ -n "$residue" ] || return 0
  else
    residue_rc=1
  fi
  TEARDOWN_POOL_SLOT_LOST=1
  slot_dir=$(canonical_existing_dir "$wt") || slot_dir=$wt
  slot_label=$(basename "$(dirname "$slot_dir")")
  [ "$residue_rc" -eq 0 ] || residue="cannot verify: the copy is missing or not a readable git worktree after return"
  echo "warning: treehouse return left pool slot $slot_label ($wt) dirty or unverified; the pool lost this slot. Remaining paths:" >&2
  printf '%s\n' "$residue" | sed 's/^/  /' >&2
}

# Local credential files a crewmate writes are untracked or gitignored, so neither a
# branch reset nor treehouse's return removes them - they survive into the pooled
# worktree and are handed to whatever task lands in that slot next. Scrub them.
#
# Deliberately narrow. Only untracked/ignored paths are touched, never tracked ones,
# and vendor directories are skipped: they are large, and a fixture .npmrc inside a
# dependency is not a live credential. The cost of missing a file is a leaked secret,
# so the pattern list should grow when a new ecosystem's credential file shows up.
scrub_local_credentials() {
  local wt=$1 rel removed=0
  [ -d "$wt" ] || return 0
  git -C "$wt" rev-parse --git-dir >/dev/null 2>&1 || return 0

  # With no exclude option, --others lists untracked and ignored files alike.
  while IFS= read -r rel; do
    [ -n "$rel" ] || continue
    case "$rel" in
      node_modules/*|*/node_modules/*|.git/*|*/.git/*) continue ;;
      target/*|*/target/*|dist/*|*/dist/*|build/*|*/build/*) continue ;;
      .venv/*|*/.venv/*|vendor/*|*/vendor/*) continue ;;
    esac
    case "${rel##*/}" in
      .env|*.env|.npmrc|.pypirc|.netrc|.git-credentials|credentials|\
      settings.xml|nuget.config|NuGet.Config|*.pem|*.key)
        rm -f "$wt/$rel" 2>/dev/null || continue
        removed=$((removed + 1))
        echo "  scrubbed local credential: $rel"
        ;;
    esac
  done <<EOF
$(git -C "$wt" ls-files --others 2>/dev/null)
EOF

  [ "$removed" -gt 0 ] && echo "scrubbed $removed local credential file(s) before returning the worktree"
  return 0
}

# Reclaim a returned pool slot's disk: `treehouse return` resets tracked state
# but leaves every git-ignored build artifact (node_modules, .next, dist,
# Electron builds) behind, so pools only ever grow across finished tasks. Runs
# only after a successful return of a slot this task actually held
# ($wt_pool_slot = 1 at the call site), never on a slot that was not a
# Treehouse pool slot to begin with. `treehouse destroy` is safe by default -
# it removes only a merged, clean, idle, unleased worktree and otherwise skips
# with a nonzero exit - so no extra landed-work check is needed here; a skip or
# failure is a warning, not a teardown failure, because the slot already made
# it back to the pool. Off by default: opt in home-wide with the
# config/reclaim-pool-slots presence flag (see docs/configuration.md "Pool
# slot reclaim"). Unconfigured teardown never destroys anything here.
teardown_destroy_pool_slot() {  # <dir> <cd_dir> <label>
  local dir=$1 cd_dir=$2 label=$3 out
  [ -e "$CONFIG/reclaim-pool-slots" ] || return 0
  command -v treehouse >/dev/null 2>&1 || return 0
  if out=$( ( cd "$cd_dir" && treehouse destroy "$dir" --yes ) 2>&1 ); then
    [ -n "$out" ] && printf '%s\n' "$out"
    return 0
  fi
  echo "warning: treehouse destroy left pool slot for $label ($dir) in the pool; slot not removed:" >&2
  [ -n "$out" ] && printf '%s\n' "$out" | sed 's/^/  /' >&2
  return 0
}

# A worker may have pushed from another checkout, so tracking refs that do not
# show the work prove nothing until they are refreshed. Runs at most once per
# teardown, through bin/fm-dod-lib.sh's fm_dod_refresh_remote_refs, which owns
# the bounded, no-prune fetch and skips the no-mistakes gate. A failed fetch
# only leaves the last-known refs in place, so the unchanged checks below still
# refuse work those refs do not show; FM_DOD_REFRESH_FAILED names it for the
# refusal.
REMOTE_REFS_REFRESHED=0
refresh_remote_refs() {
  [ "$REMOTE_REFS_REFRESHED" = 0 ] || return 0
  REMOTE_REFS_REFRESHED=1
  FM_DOD_REFRESH_FAILED=
  fm_dod_refresh_remote_refs "$WT" 30
}

report_remote_refresh_failure() {
  [ "$REMOTE_REFS_REFRESHED" = 1 ] && [ -n "$FM_DOD_REFRESH_FAILED" ] || return 0
  echo "Could not refresh remote: $FM_DOD_REFRESH_FAILED. This verdict used the last-known refs, so the work may be there; retry once the remote is reachable." >&2
}

# Sets the caller's $dirty from a fresh status read, or refuses when the copy
# cannot be inspected.
read_worktree_dirt() {
  local dirty_raw
  if ! dirty_raw=$(git -C "$WT" status --porcelain --untracked-files=all 2>/dev/null); then
    if worktree_safety_blocked_by_lock "uncommitted changes"; then
      return "$TEARDOWN_WORKTREE_SAFETY_LOCK_BLOCKED"
    fi
    echo "REFUSED: cannot inspect worktree $WT for uncommitted changes." >&2
    echo "Restore the git index state, or get the captain's explicit OK to discard, then --force." >&2
    return 1
  fi
  # Firstmate's own hook files are never the task's work, at any status (see header).
  dirty=$(printf '%s\n' "$dirty_raw" \
    | grep -vE '^(\?\? (\.claude/|\.fm-(grok|kimi)-turnend$)|.. (\.claude/settings\.local\.json|\.opencode/plugins/fm-(turn-end|busy-state)\.js)$)' \
    || true)
}

validate_worktree_teardown_safety() {
  local dirty unpushed_raw unpushed DEFAULT unmerged_raw unmerged branch
  [ -d "$WT" ] || return 0
  [ "$FORCE" != "--force" ] || return 0
  case "$KIND" in
    secondmate|scout) return 0 ;;
  esac

  read_worktree_dirt || return

  if ! unpushed_raw=$(git -C "$WT" log --oneline HEAD --not --exclude='no-mistakes/*' --remotes -- 2>/dev/null); then
    if worktree_safety_blocked_by_lock "commits not on a remote"; then
      return "$TEARDOWN_WORKTREE_SAFETY_LOCK_BLOCKED"
    fi
    echo "REFUSED: cannot inspect worktree $WT for commits not on a remote." >&2
    echo "Restore the git index state, or get the captain's explicit OK to discard, then --force." >&2
    return 1
  fi
  # Dirty work refuses either way, so only a clean copy is worth the network.
  if [ -n "$unpushed_raw" ] && [ -z "$dirty" ] && [ "$REMOTE_REFS_REFRESHED" = 0 ]; then
    refresh_remote_refs
    # The task's processes are still running, so edits may have arrived during
    # the wait; the refusals below act on this fresh read.
    read_worktree_dirt || return
    if ! unpushed_raw=$(git -C "$WT" log --oneline HEAD --not --exclude='no-mistakes/*' --remotes -- 2>/dev/null); then
      if worktree_safety_blocked_by_lock "commits not on a remote"; then
        return "$TEARDOWN_WORKTREE_SAFETY_LOCK_BLOCKED"
      fi
      echo "REFUSED: cannot inspect worktree $WT for commits not on a remote." >&2
      echo "Restore the git index state, or get the captain's explicit OK to discard, then --force." >&2
      return 1
    fi
  fi
  unpushed=$(printf '%s\n' "$unpushed_raw" | head -5)

  if [ -n "$unpushed" ] && [ "$MODE" = local-only ]; then
    # A recorded base branch is the branch the landing fast-forwarded, so the
    # landed test reads it and never consults the clone's origin/HEAD record.
    if [ -n "$BASE_BRANCH" ]; then
      git -C "$PROJ" show-ref --verify --quiet "refs/heads/$BASE_BRANCH" || {
        echo "REFUSED: task $ID recorded base branch '$BASE_BRANCH', but $PROJ has no local branch of that name to judge its work landed against." >&2
        echo "Restore that branch, or get the captain's explicit OK to discard, then --force." >&2
        return 1
      }
      DEFAULT=$BASE_BRANCH
    else
      DEFAULT=$(default_branch) || { echo "REFUSED: cannot determine default branch for $PROJ; expected origin/HEAD, main, or master." >&2; return 1; }
    fi
    if ! unmerged_raw=$(git -C "$WT" log --oneline HEAD --not "refs/heads/$DEFAULT" -- 2>/dev/null); then
      if worktree_safety_blocked_by_lock "commits not on $DEFAULT"; then
        return "$TEARDOWN_WORKTREE_SAFETY_LOCK_BLOCKED"
      fi
      echo "REFUSED: cannot inspect worktree $WT for commits not on $DEFAULT." >&2
      echo "Restore the git index state, or get the captain's explicit OK to discard, then --force." >&2
      return 1
    fi
    unmerged=$(printf '%s\n' "$unmerged_raw" | head -5)
    if [ -n "$dirty" ] || [ -n "$unmerged" ]; then
      echo "REFUSED: local-only worktree $WT has work not yet merged into $DEFAULT and not on any remote." >&2
      [ -n "$dirty" ] && report_worktree_dirt "$dirty"
      [ -n "$unmerged" ] && printf 'commits not yet on %s:\n%s\n' "$DEFAULT" "$unmerged" >&2
      report_remote_refresh_failure
      echo "Merge the branch into local $DEFAULT first (bin/fm-merge-local.sh after the captain approves), push to a fork/remote, retire while keeping the branch (bin/fm-teardown.sh $ID --keep-branch --reason \"<why>\"), or get the captain's explicit OK to discard, then --force." >&2
      return 1
    fi
  elif [ -n "$dirty" ]; then
    echo "REFUSED: worktree $WT has uncommitted changes." >&2
    report_worktree_dirt "$dirty"
    echo "Commit them (or get the captain's explicit OK to discard, then --force)." >&2
    return 1
  elif [ -n "$unpushed" ]; then
    branch=${TEARDOWN_WORKTREE_BRANCH_FOR_SAFETY:-}
    if [ -z "$branch" ]; then
      branch=$(git -C "$WT" rev-parse --abbrev-ref HEAD 2>/dev/null || echo HEAD)
      TEARDOWN_WORKTREE_BRANCH_FOR_SAFETY=$branch
    fi
    if ! work_is_landed "$branch"; then
      if [ -n "${CONTENT_LANDED_PROOF_ERROR:-}" ]; then
        echo "REFUSED: content-landed proof unavailable for worktree $WT: $CONTENT_LANDED_PROOF_ERROR." >&2
        echo "Restore or upgrade Git and retry the content check." >&2
      else
        echo "REFUSED: worktree $WT has work not on any remote and not landed." >&2
      fi
      [ -z "${VALIDATED_PR_REFUSAL_REASON:-}" ] || printf 'validated-PR landed check: %s\n' "$VALIDATED_PR_REFUSAL_REASON" >&2
      printf 'unpushed commits:\n%s\n' "$unpushed" >&2
      report_remote_refresh_failure
      echo "Push the branch, land its PR, retire while keeping the branch (bin/fm-teardown.sh $ID --keep-branch --reason \"<why>\"), or get the captain's explicit OK to discard, then --force." >&2
      return 1
    fi
  fi
}

# Portable canonical path to a git repository's common directory.
git_common_dir_abs() {  # <git-dir-or-worktree>
  local dir=$1 common
  [ -n "$dir" ] && [ -d "$dir" ] || return 1
  common=$(git -C "$dir" rev-parse --git-common-dir 2>/dev/null) || return 1
  [ -n "$common" ] || return 1
  case "$common" in
    /*) ( CDPATH='' cd -- "$common" 2>/dev/null && pwd -P ) ;;
    *) ( CDPATH='' cd -- "$dir/$common" 2>/dev/null && pwd -P ) ;;
  esac
}

# Prove that <branch> exists as a local branch in $PROJ, that $PROJ's git
# common directory survives removing $WT, and that every commit reachable from
# <head-sha> is reachable from refs/heads/<branch> in $PROJ.
keep_branch_survives_in_proj() {  # <branch> <head-sha>
  local branch=$1 head_sha=$2 proj_common wt_abs unreached
  [ -n "$branch" ] && [ -n "$head_sha" ] || return 1
  if [ -z "$PROJ" ] || [ ! -d "$PROJ" ] || ! git -C "$PROJ" rev-parse --git-dir >/dev/null 2>&1; then
    echo "REFUSED: project repository ${PROJ:-<missing>} is not an inspectable git repository; cannot prove branch '$branch' survives removal of $WT. Nothing was changed." >&2
    return 1
  fi
  proj_common=$(git_common_dir_abs "$PROJ") || {
    echo "REFUSED: cannot resolve git common directory for project $PROJ; nothing was changed." >&2
    return 1
  }
  if [ -n "$WT" ] && [ -d "$WT" ]; then
    wt_abs=$(canonical_existing_dir "$WT") || {
      echo "REFUSED: cannot resolve worktree directory $WT; nothing was changed." >&2
      return 1
    }
    if [ "$proj_common" = "$wt_abs" ] || path_is_ancestor_of "$wt_abs" "$proj_common"; then
      echo "REFUSED: branch '$branch' lives inside worktree $WT ($proj_common) and would not survive removal of that copy. Nothing was changed." >&2
      return 1
    fi
  fi
  if ! git -C "$PROJ" show-ref --verify --quiet "refs/heads/$branch" 2>/dev/null; then
    echo "REFUSED: branch '$branch' is not retained in surviving repository $PROJ; removing $WT would lose unmerged work. Nothing was changed." >&2
    return 1
  fi
  if ! git -C "$PROJ" cat-file -e "${head_sha}^{commit}" 2>/dev/null; then
    echo "REFUSED: commit $head_sha from $WT is not present in surviving repository $PROJ; removing $WT would lose commits. Nothing was changed." >&2
    return 1
  fi
  if ! git -C "$PROJ" merge-base --is-ancestor "$head_sha" "refs/heads/$branch" 2>/dev/null; then
    echo "REFUSED: commit $head_sha from $WT is not reachable from retained branch 'refs/heads/$branch' in $PROJ; removing $WT would lose commits. Nothing was changed." >&2
    return 1
  fi
  unreached=$(git -C "$PROJ" rev-list --count "$head_sha" --not "refs/heads/$branch" 2>/dev/null) || {
    echo "REFUSED: could not verify commit reachability from 'refs/heads/$branch' in $PROJ; nothing was changed." >&2
    return 1
  }
  if [ "$unreached" != 0 ]; then
    echo "REFUSED: $unreached commit(s) from $WT are not reachable from retained branch 'refs/heads/$branch' in $PROJ; nothing was changed." >&2
    return 1
  fi
  return 0
}

keep_branch_resume_file() {
  printf '%s/%s.keep-branch-resume\n' "$STATE" "$ID"
}

keep_branch_load_resume_state() {
  local marker resume_file expected_gen=${TEARDOWN_META_SPAWN_GEN:-}
  local r_gen='' r_branch='' r_head='' r_released='' line
  [ -n "$expected_gen" ] || expected_gen=$(fm_meta_get "$META" spawn_gen)
  KEEP_BRANCH_RESUME=0
  KEEP_BRANCH_RESUME_BRANCH=
  KEEP_BRANCH_RESUME_HEAD=
  KEEP_BRANCH_RESUME_COPY_RELEASED=0
  if [ "$TEARDOWN_BACKLOG_APPLIES" = 1 ]; then
    marker=$(fm_backlog_close_marker_path "$STATE" "$ID") || return 1
    if [ -e "$marker" ] || [ -L "$marker" ]; then
      if ! fm_backlog_close_marker_validate "$marker" "$DATA" "$ID" "$STATE"; then
        echo "REFUSED: $ID has an invalid pending backlog record at $marker ($FM_BACKLOG_TRANSITION_ERROR); repair it before retrying --keep-branch. Nothing was changed." >&2
        return 1
      fi
      if [ "$FM_BACKLOG_CLOSE_VALIDATED_SPAWN_GEN" = "$expected_gen" ]; then
        if [ "$FM_BACKLOG_CLOSE_VALIDATED_MODE" != park ]; then
          echo "REFUSED: $ID already has a pending $FM_BACKLOG_CLOSE_VALIDATED_MODE transition for this incarnation; finish that transition instead of --keep-branch. Nothing was changed." >&2
          return 1
        fi
        KEEP_BRANCH_RESUME=1
        KEEP_BRANCH_RESUME_BRANCH=$FM_BACKLOG_CLOSE_VALIDATED_BRANCH
        KEEP_BRANCH_RESUME_HEAD=$FM_BACKLOG_CLOSE_VALIDATED_HEAD
        KEEP_BRANCH_RESUME_COPY_RELEASED=$FM_BACKLOG_CLOSE_VALIDATED_COPY_RELEASED
      fi
    fi
    return 0
  fi
  resume_file=$(keep_branch_resume_file)
  if [ -e "$resume_file" ] || [ -L "$resume_file" ]; then
    if [ ! -f "$resume_file" ] || [ -L "$resume_file" ]; then
      echo "REFUSED: unsafe keep-branch resume record at $resume_file; nothing was changed." >&2
      return 1
    fi
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in
        spawn_gen=*) r_gen=${line#spawn_gen=} ;;
        branch=*) r_branch=${line#branch=} ;;
        head=*) r_head=${line#head=} ;;
        copy_released=*) r_released=${line#copy_released=} ;;
      esac
    done < "$resume_file"
    if [ -n "$r_branch" ] && [ -n "$r_head" ] \
       && [ "$r_gen" = "$expected_gen" ] \
       && { [ "$r_released" = 0 ] || [ "$r_released" = 1 ]; }; then
      KEEP_BRANCH_RESUME=1
      KEEP_BRANCH_RESUME_BRANCH=$r_branch
      KEEP_BRANCH_RESUME_HEAD=$r_head
      KEEP_BRANCH_RESUME_COPY_RELEASED=$r_released
    fi
  fi
}

keep_branch_write_resume_state() {  # <copy-released:0|1>
  local released=$1 resume_file tmp gen=${TEARDOWN_META_SPAWN_GEN:-}
  [ -n "$gen" ] || gen=$(fm_meta_get "$META" spawn_gen)
  resume_file=$(keep_branch_resume_file)
  tmp="$STATE/.$ID.keep-branch-resume.${BASHPID:-$$}"
  {
    printf 'spawn_gen=%s\n' "$gen"
    printf 'branch=%s\n' "$KEEP_BRANCH_NAME"
    printf 'head=%s\n' "$KEEP_BRANCH_HEAD"
    printf 'copy_released=%s\n' "$released"
  } > "$tmp" || { rm -f -- "$tmp"; return 1; }
  fm_backlog_atomic_transition publish "$tmp" "$resume_file" "keep-branch resume record" "$STATE" \
    || { rm -f -- "$tmp"; return 1; }
}

require_no_open_decision_for_keep_branch() {
  local status_file="$STATE/$ID.status" open_decisions
  if [ -L "$status_file" ]; then
    echo "REFUSED: task $ID has an unsafe symlink status file at $status_file; nothing was changed." >&2
    return 1
  fi
  [ -f "$status_file" ] || return 0
  if [ ! -r "$status_file" ]; then
    echo "REFUSED: task $ID's status file at $status_file is unreadable; cannot verify there is no open decision. Nothing was changed." >&2
    return 1
  fi
  open_decisions=$(status_open_decisions "$status_file" "$KIND")
  if [ -n "$open_decisions" ]; then
    echo "REFUSED: task $ID still has an open decision or blocker in $status_file; resolve it before retiring with --keep-branch. Nothing was changed." >&2
    printf '%s\n' "$open_decisions" >&2
    return 1
  fi
  return 0
}

# Returns 0 when <wt>'s <head-sha> has commits not already preserved on any
# non-no-mistakes remote-tracking ref or on $PROJ's local base/default branch.
# Fails safe (returns 0 = has commits of its own) if git cannot prove zero.
copy_has_own_commits() {  # <wt> <head-sha>
  local wt=$1 head_sha=$2 base_ref count
  local -a not_refs=(--exclude='no-mistakes/*' --remotes)
  if [ -n "$BASE_BRANCH" ] && [ -n "$PROJ" ] && [ -d "$PROJ" ] \
     && git -C "$PROJ" show-ref --verify --quiet "refs/heads/$BASE_BRANCH" 2>/dev/null; then
    not_refs+=("refs/heads/$BASE_BRANCH")
  elif [ -n "$PROJ" ] && [ -d "$PROJ" ] \
       && base_ref=$(default_branch 2>/dev/null) && [ -n "$base_ref" ] \
       && git -C "$PROJ" show-ref --verify --quiet "refs/heads/$base_ref" 2>/dev/null; then
    not_refs+=("refs/heads/$base_ref")
  fi
  count=$(git -C "$wt" rev-list --count "$head_sha" --not "${not_refs[@]}" 2>/dev/null) || return 0
  case "$count" in
    ''|*[!0-9]*) return 0 ;;
  esac
  [ "$count" -gt 0 ]
}

# Plan saving detached-HEAD commit <head-sha> onto a collision-free named kept
# branch in surviving repository $PROJ. Refuses without modifying anything if
# $PROJ cannot retain <head-sha> (for example, a standalone clone whose commit
# does not exist in $PROJ). Sets PLAN_DETACHED_BRANCH and
# PLAN_DETACHED_NEEDS_CREATE (0 if an existing branch already contains it, 1 to
# create it after all refusals pass).
PLAN_DETACHED_BRANCH=
PLAN_DETACHED_NEEDS_CREATE=0
keep_branch_plan_detached_save() {  # <head-sha>
  local head_sha=$1 proj_common wt_abs cand base_cand n
  PLAN_DETACHED_BRANCH=
  PLAN_DETACHED_NEEDS_CREATE=0
  if [ -z "$PROJ" ] || [ ! -d "$PROJ" ] || ! git -C "$PROJ" rev-parse --git-dir >/dev/null 2>&1; then
    echo "REFUSED: project repository ${PROJ:-<missing>} is not an inspectable git repository; cannot save detached HEAD $head_sha from $WT. Nothing was changed." >&2
    return 1
  fi
  proj_common=$(git_common_dir_abs "$PROJ") || {
    echo "REFUSED: cannot resolve git common directory for project $PROJ; nothing was changed." >&2
    return 1
  }
  if [ -n "$WT" ] && [ -d "$WT" ]; then
    wt_abs=$(canonical_existing_dir "$WT") || {
      echo "REFUSED: cannot resolve worktree directory $WT; nothing was changed." >&2
      return 1
    }
    if [ "$proj_common" = "$wt_abs" ] || path_is_ancestor_of "$wt_abs" "$proj_common"; then
      echo "REFUSED: detached HEAD $head_sha lives inside worktree $WT ($proj_common) and would not survive removal of that copy. Nothing was changed." >&2
      return 1
    fi
  fi
  if ! git -C "$PROJ" cat-file -e "${head_sha}^{commit}" 2>/dev/null; then
    echo "REFUSED: detached HEAD commit $head_sha from $WT is not present in surviving repository $PROJ; removing $WT would lose commits. Nothing was changed." >&2
    return 1
  fi
  cand=$(fm_meta_get "$META" branch)
  if [ -z "$cand" ] || ! git check-ref-format --branch "$cand" >/dev/null 2>&1; then
    cand="fm/$ID"
  fi
  if ! git -C "$PROJ" show-ref --verify --quiet "refs/heads/$cand" 2>/dev/null; then
    PLAN_DETACHED_BRANCH=$cand
    PLAN_DETACHED_NEEDS_CREATE=1
    return 0
  fi
  if git -C "$PROJ" merge-base --is-ancestor "$head_sha" "refs/heads/$cand" 2>/dev/null; then
    PLAN_DETACHED_BRANCH=$cand
    PLAN_DETACHED_NEEDS_CREATE=0
    return 0
  fi
  base_cand="fm/$ID-detached-${head_sha:0:8}"
  cand=$base_cand
  n=2
  while git -C "$PROJ" show-ref --verify --quiet "refs/heads/$cand" 2>/dev/null; do
    if git -C "$PROJ" merge-base --is-ancestor "$head_sha" "refs/heads/$cand" 2>/dev/null; then
      PLAN_DETACHED_BRANCH=$cand
      PLAN_DETACHED_NEEDS_CREATE=0
      return 0
    fi
    cand="${base_cand}-${n}"
    n=$((n + 1))
  done
  PLAN_DETACHED_BRANCH=$cand
  PLAN_DETACHED_NEEDS_CREATE=1
  return 0
}

# Create (when absent) and mark a named kept branch in $PROJ, then prove
# <head-sha> is reachable from it.
keep_branch_ensure_saved_in_proj() {  # <branch> <head-sha> <needs-create:0|1>
  local branch=$1 head_sha=$2 needs_create=${3:-0}
  if [ "$needs_create" = 1 ] \
     && ! git -C "$PROJ" show-ref --verify --quiet "refs/heads/$branch" 2>/dev/null; then
    git -C "$PROJ" branch "$branch" "$head_sha" >/dev/null 2>&1 || {
      echo "error: could not create kept branch $branch at $head_sha in $PROJ; nothing was changed" >&2
      return 1
    }
  fi
  keep_branch_survives_in_proj "$branch" "$head_sha" || return 1
  git -C "$PROJ" config "branch.$branch.firstmate-keep" true || {
    echo "error: could not mark retained branch $branch in $PROJ; nothing was changed" >&2
    return 1
  }
}

# Ordinary non-forced scout cleanup protection: if a scout worktree carries
# commits of its own (on a detached HEAD or a named branch), plan preserving
# them on a named kept branch in $PROJ before returning the copy.
scout_plan_commit_preservation() {
  local head_sha full_ref branch
  SCOUT_SAVED_BRANCH=
  SCOUT_SAVED_HEAD=
  SCOUT_SAVED_NEEDS_CREATE=0
  [ "$KIND" = scout ] && [ "$FORCE" != "--force" ] && [ "$KEEP_BRANCH" != 1 ] || return 0
  teardown_owns_worktree && [ -d "$WT" ] || return 0
  inspectable_git_worktree "$WT" || return 0
  head_sha=$(git -C "$WT" rev-parse --verify --quiet 'HEAD^{commit}' 2>/dev/null || true)
  [ -n "$head_sha" ] || return 0
  copy_has_own_commits "$WT" "$head_sha" || return 0
  full_ref=$(git -C "$WT" symbolic-ref --quiet HEAD 2>/dev/null || true)
  if [ -z "$full_ref" ]; then
    keep_branch_plan_detached_save "$head_sha" || return 1
    SCOUT_SAVED_BRANCH=$PLAN_DETACHED_BRANCH
    SCOUT_SAVED_HEAD=$head_sha
    SCOUT_SAVED_NEEDS_CREATE=$PLAN_DETACHED_NEEDS_CREATE
    return 0
  fi
  case "$full_ref" in
    refs/heads/*)
      branch=${full_ref#refs/heads/}
      keep_branch_survives_in_proj "$branch" "$head_sha" || return 1
      SCOUT_SAVED_BRANCH=$branch
      SCOUT_SAVED_HEAD=$head_sha
      SCOUT_SAVED_NEEDS_CREATE=0
      ;;
    *)
      keep_branch_plan_detached_save "$head_sha" || return 1
      SCOUT_SAVED_BRANCH=$PLAN_DETACHED_BRANCH
      SCOUT_SAVED_HEAD=$head_sha
      SCOUT_SAVED_NEEDS_CREATE=$PLAN_DETACHED_NEEDS_CREATE
      ;;
  esac
}

require_no_live_worker_for_keep_branch() {
  local agent_state panes panes_rc pane_cmd
  if [ "$TEARDOWN_WINDOWLESS" = 1 ] || [ -z "$T" ]; then
    return 0
  fi
  if [ "$BACKEND" = tmux ]; then
    case "$T" in
      %*)
        panes_rc=0
        panes=$(LC_ALL=C tmux list-panes -a -F '#{pane_id}' 2>&1) || panes_rc=$?
        if [ "$panes_rc" -ne 0 ]; then
          case "$panes" in
            *"can't find session:"*|*"no server running on "*|*"error connecting to "*" (No such file or directory)"|*"error connecting to "*" (Connection refused)")
              return 0
              ;;
            *)
              echo "REFUSED: task $ID's tmux pane $T could not be inspected (tmux list-panes failed); reconcile the endpoint first, then retry --keep-branch. Nothing was changed." >&2
              return 1
              ;;
          esac
        fi
        if ! printf '%s\n' "$panes" | grep -Fqx -- "$T"; then
          return 0
        fi
        pane_cmd=$(tmux display-message -p -t "$T" '#{pane_current_command}' 2>/dev/null || true)
        if [ -n "$pane_cmd" ] && [ "$(fm_agent_process_classify_name "$pane_cmd")" = shell ]; then
          return 0
        fi
        echo "REFUSED: task $ID still has a live worker at tmux pane $T; stop the worker first (bin/fm-control.sh $ID exit), then retry --keep-branch. Nothing was changed." >&2
        return 1
        ;;
    esac
  fi
  agent_state=$(fm_backend_agent_state "$BACKEND" "$T")
  case "$agent_state" in
    dead|missing) return 0 ;;
    alive)
      echo "REFUSED: task $ID still has a live worker at $BACKEND endpoint $T; stop the worker first (bin/fm-control.sh $ID exit) once finished, then retry --keep-branch. Nothing was changed." >&2
      return 1
      ;;
    unverified)
      if fm_backend_target_exists "$BACKEND" "$T" "fm-$ID" >/dev/null 2>&1; then
        echo "REFUSED: task $ID's $BACKEND endpoint $T is still present and cannot be proved agent-less; stop or close the worker first, then retry --keep-branch. Nothing was changed." >&2
        return 1
      fi
      return 0
      ;;
    *)
      echo "REFUSED: task $ID's $BACKEND endpoint $T reads '$agent_state' and cannot be proved to have no live worker; reconcile the endpoint first (bin/fm-crew-state.sh $ID), then retry --keep-branch. Nothing was changed." >&2
      return 1
      ;;
  esac
}

validate_keep_branch_worktree_safety() {
  local dirty head_sha full_ref branch
  KEEP_BRANCH_NEEDS_CREATE=0
  if [ "$KEEP_BRANCH_RESUME" = 1 ] \
     && { [ "$KEEP_BRANCH_RESUME_COPY_RELEASED" = 1 ] \
          || [ ! -d "$WT" ] \
          || ! teardown_owns_worktree; }; then
    if [ "$KEEP_BRANCH_RESUME_BRANCH" != "-" ]; then
      keep_branch_survives_in_proj "$KEEP_BRANCH_RESUME_BRANCH" "$KEEP_BRANCH_RESUME_HEAD" || return 1
    fi
    KEEP_BRANCH_NAME=$KEEP_BRANCH_RESUME_BRANCH
    KEEP_BRANCH_HEAD=$KEEP_BRANCH_RESUME_HEAD
    KEEP_BRANCH_SKIP_WORKTREE_RETURN=1
    return 0
  fi
  if ! teardown_owns_worktree; then
    echo "REFUSED: task $ID's recorded worktree $WT was reassigned to another task and no prior keep-branch record proves its branch survived; nothing was changed." >&2
    return 1
  fi
  if ! inspectable_git_worktree "$WT"; then
    echo "REFUSED: worktree ${WT:-<missing>} is missing or not an inspectable git worktree; cannot prove a retained branch for --keep-branch. Nothing was changed." >&2
    return 1
  fi
  read_worktree_dirt || return
  if [ -n "$dirty" ]; then
    echo "REFUSED: worktree $WT has uncommitted or untracked work; --keep-branch never forces, stashes, or discards." >&2
    report_worktree_dirt "$dirty"
    echo "Commit or remove those changes yourself, then retry --keep-branch. Nothing was changed." >&2
    return 1
  fi
  head_sha=$(git -C "$WT" rev-parse --verify --quiet 'HEAD^{commit}' 2>/dev/null || true)
  if [ -z "$head_sha" ]; then
    echo "REFUSED: worktree $WT has no valid HEAD commit; nothing was changed." >&2
    return 1
  fi
  full_ref=$(git -C "$WT" symbolic-ref --quiet HEAD 2>/dev/null || true)
  if [ -z "$full_ref" ]; then
    if [ "$KEEP_BRANCH_RESUME" = 1 ] \
       && [ "$KEEP_BRANCH_RESUME_BRANCH" != "-" ] \
       && [ "$head_sha" = "$KEEP_BRANCH_RESUME_HEAD" ]; then
      branch=$KEEP_BRANCH_RESUME_BRANCH
    elif copy_has_own_commits "$WT" "$head_sha"; then
      keep_branch_plan_detached_save "$head_sha" || return 1
      KEEP_BRANCH_NAME=$PLAN_DETACHED_BRANCH
      KEEP_BRANCH_HEAD=$head_sha
      KEEP_BRANCH_NEEDS_CREATE=$PLAN_DETACHED_NEEDS_CREATE
      return 0
    else
      # Clean copy with no commits of its own (for example, a scout paused
      # before a report exists or a ship paused before making a commit).
      KEEP_BRANCH_NAME="-"
      KEEP_BRANCH_HEAD="-"
      KEEP_BRANCH_NEEDS_CREATE=0
      return 0
    fi
  else
    case "$full_ref" in
      refs/heads/*) branch=${full_ref#refs/heads/} ;;
      *)
        if copy_has_own_commits "$WT" "$head_sha"; then
          keep_branch_plan_detached_save "$head_sha" || return 1
          KEEP_BRANCH_NAME=$PLAN_DETACHED_BRANCH
          KEEP_BRANCH_HEAD=$head_sha
          KEEP_BRANCH_NEEDS_CREATE=$PLAN_DETACHED_NEEDS_CREATE
          return 0
        fi
        KEEP_BRANCH_NAME="-"
        KEEP_BRANCH_HEAD="-"
        KEEP_BRANCH_NEEDS_CREATE=0
        return 0
        ;;
    esac
  fi
  keep_branch_survives_in_proj "$branch" "$head_sha" || return 1
  KEEP_BRANCH_NAME=$branch
  KEEP_BRANCH_HEAD=$head_sha
  return 0
}

validate_keep_branch_post_lock_safety() {
  local dirty head_sha
  read_worktree_dirt || return
  if [ -n "$dirty" ]; then
    echo "REFUSED: worktree $WT gained uncommitted or untracked work after lock cleanup; nothing was changed." >&2
    report_worktree_dirt "$dirty"
    return 1
  fi
  head_sha=$(git -C "$WT" rev-parse --verify --quiet 'HEAD^{commit}' 2>/dev/null || true)
  [ -n "$head_sha" ] || return 1
  if [ "$KEEP_BRANCH_NAME" = "-" ]; then
    if copy_has_own_commits "$WT" "$head_sha"; then
      return 1
    fi
    return 0
  fi
  keep_branch_survives_in_proj "$KEEP_BRANCH_NAME" "$head_sha"
}

require_no_running_validation_for_keep_branch() {
  local check_branch overview sel sel_rest sel_id sel_status run_out run_branch run_id run_head ledger ledger_st
  [ "$KIND" = ship ] || return 0
  [ "$KEEP_BRANCH_SKIP_WORKTREE_RETURN" != 1 ] || return 0
  [ -d "$WT" ] || return 0
  check_branch=$KEEP_BRANCH_NAME
  if [ -z "$check_branch" ] || [ "$check_branch" = "-" ]; then
    check_branch=$(fm_meta_get "$META" branch)
    [ -n "$check_branch" ] || check_branch="fm/$ID"
  fi
  command -v no-mistakes >/dev/null 2>&1 || return 0
  overview=$(fm_nm_run "$WT" "$NM_TEARDOWN_TIMEOUT" axi)
  sel=$(fm_nm_select_run "$check_branch" "$overview" "$WT" "$NM_TEARDOWN_TIMEOUT")
  case "$sel" in
    selected\|*)
      sel_rest=${sel#selected|}
      sel_id=${sel_rest%%|*}
      sel_rest=${sel_rest#*|}
      sel_status=${sel_rest%%|*}
      case "$sel_status" in
        running|pending)
          run_out=$(fm_nm_run "$WT" "$NM_TEARDOWN_TIMEOUT" axi status --run "$sel_id")
          if [ -z "$run_out" ]; then
            echo "REFUSED: task $ID has active no-mistakes validation run $sel_id ($sel_status) on branch $check_branch whose status could not be read; let validation finish before retiring with --keep-branch. Nothing was changed." >&2
            return 1
          fi
          if fm_nm_run_is_active "$run_out"; then
            if fm_nm_run_is_parked "$run_out"; then
              echo "REFUSED: task $ID has no-mistakes validation run $sel_id parked at a gate on branch $check_branch; settle the validation gate before retiring with --keep-branch. Nothing was changed." >&2
            else
              echo "REFUSED: task $ID has a running no-mistakes validation ($sel_id) on branch $check_branch; let validation finish before retiring with --keep-branch. Nothing was changed." >&2
            fi
            return 1
          fi
          ;;
      esac
      return 0
      ;;
    unknown\|*)
      echo "REFUSED: cannot confirm no running validation for task $ID on branch $check_branch (${sel#unknown|}); reconcile validation state before retiring with --keep-branch. Nothing was changed." >&2
      return 1
      ;;
    absent)
      return 0
      ;;
  esac
  # Fallback when the installed CLI or fixture has no `axi` overview table.
  run_out=$(fm_nm_run "$WT" "$NM_TEARDOWN_TIMEOUT" axi status)
  if [ -n "$run_out" ]; then
    run_branch=$(fm_nm_strip_quotes "$(fm_nm_field "$run_out" branch)")
    run_id=$(fm_nm_strip_quotes "$(fm_nm_field "$run_out" id)")
    run_head=$(fm_nm_strip_quotes "$(fm_nm_field "$run_out" head)")
    if [ "$run_branch" = "$check_branch" ] && fm_nm_run_is_active "$run_out"; then
      if fm_nm_run_is_executing "$run_out" || fm_nm_run_is_pipeline_owned_active "$run_out"; then
        echo "REFUSED: task $ID has a running no-mistakes validation (${run_id:-unknown}) on branch $check_branch; let validation finish before retiring with --keep-branch. Nothing was changed." >&2
        return 1
      fi
      if fm_nm_run_is_parked "$run_out"; then
        if fm_nm_head_matches_worktree "$WT" "$run_head"; then
          echo "REFUSED: task $ID has no-mistakes validation (${run_id:-unknown}) parked at a gate on branch $check_branch; settle the validation gate before retiring with --keep-branch. Nothing was changed." >&2
          return 1
        fi
        if [ -n "$run_head" ] && [ -z "$(fm_nm_resolve_commit "$WT" "$run_head")" ]; then
          ledger=$(fm_nm_run "$WT" "$NM_TEARDOWN_TIMEOUT" runs --limit "$NM_TEARDOWN_RUNS_LIMIT")
          if [ "$(fm_nm_runs_status_for_worktree "$WT" "$check_branch" "$ledger" "$run_head")" = running ]; then
            echo "REFUSED: task $ID has no-mistakes validation (${run_id:-unknown}) parked at a gate on branch $check_branch; settle the validation gate before retiring with --keep-branch. Nothing was changed." >&2
            return 1
          fi
        fi
      fi
    fi
  fi
  ledger=$(fm_nm_run "$WT" "$NM_TEARDOWN_TIMEOUT" runs --limit "$NM_TEARDOWN_RUNS_LIMIT")
  ledger_st=$(fm_nm_runs_status_for_worktree "$WT" "$check_branch" "$ledger")
  case "$ledger_st" in
    running|pending)
      echo "REFUSED: task $ID has a running no-mistakes validation ($ledger_st) on branch $check_branch; let validation finish before retiring with --keep-branch. Nothing was changed." >&2
      return 1
      ;;
  esac
  return 0
}

# Fix 1 (see script header): does the active-or-most-recent no-mistakes run in
# worktree $1 belong to THIS task, and is it parked at a gate awaiting an agent
# that is about to be removed? Prints nothing; returns 0 only on a genuine
# match so the caller knows it is safe to abort - never a guess. Identity
# binds through the strict object-local head rule, with bin/fm-nm-run-lib.sh's
# shared ledger-anchored continuation rule as the only recognition for a head
# this copy cannot resolve at all.
NM_TEARDOWN_TIMEOUT=${FM_TEARDOWN_NM_TIMEOUT:-10}
case "$NM_TEARDOWN_TIMEOUT" in ''|*[!0-9]*) NM_TEARDOWN_TIMEOUT=10 ;; esac
# How many of the most recent `no-mistakes runs` rows the parked-run
# continuation proof may scan, mirroring bin/fm-crew-state.sh's limit posture
# (generous: rows of other branches interleave freely in the real ledger).
NM_TEARDOWN_RUNS_LIMIT=${FM_TEARDOWN_NM_RUNS_LIMIT:-200}
case "$NM_TEARDOWN_RUNS_LIMIT" in ''|*[!0-9]*) NM_TEARDOWN_RUNS_LIMIT=200 ;; esac
TASK_RUN_ID=
task_status_is_own_parked_run() {  # <worktree> <axi-status-output>
  local wt=$1 out=$2 branch run_id run_branch run_head status outcome awaiting has_gate ledger
  TASK_RUN_ID=
  branch=$(git -C "$wt" symbolic-ref --quiet --short HEAD 2>/dev/null) || return 1
  [ -n "$branch" ] || return 1
  [ -n "$out" ] || return 1
  run_id=$(fm_nm_strip_quotes "$(fm_nm_field "$out" id)")
  [ -n "$run_id" ] || return 1
  run_branch=$(fm_nm_strip_quotes "$(fm_nm_field "$out" branch)")
  [ -n "$run_branch" ] && [ "$run_branch" = "$branch" ] || return 1
  run_head=$(fm_nm_strip_quotes "$(fm_nm_field "$out" head)")
  outcome=$(fm_nm_strip_quotes "$(fm_nm_field "$out" outcome)")
  [ -z "$outcome" ] || return 1
  status=$(fm_nm_strip_quotes "$(fm_nm_field "$out" status)")
  [ -n "$status" ] || return 1
  case "$status" in
    completed|failed|cancelled|passed|checks-passed|running|fixing|ci) return 1 ;;
  esac
  if ! fm_nm_head_matches_worktree "$wt" "$run_head"; then
    # The strict object-local rule rejected this run head. That rejection is
    # final when the head object resolves in this copy (diverged or rewritten
    # tips are genuine mismatches), but when the object is absent entirely -
    # the pipeline committed its fix round in its own repo and this copy
    # never fetched it - the ONE shared runs-ledger rule in
    # bin/fm-nm-run-lib.sh owns the only remaining recognition, and it prints
    # nothing for any ledger shape it cannot prove, so the run stays
    # untouched unless the ledger proves this exact continuation. Cleanup
    # consumes only an explicitly active (`running`) proved word: a terminal
    # newest row is finished history, never this parked run's abort
    # authorization (the read path classifies the same owner's answer; the
    # abort here must never fire for a run that already ended).
    [ -n "$run_head" ] || return 1
    [ -z "$(fm_nm_resolve_commit "$wt" "$run_head")" ] || return 1
    ledger=$(fm_nm_run "$wt" "$NM_TEARDOWN_TIMEOUT" runs --limit "$NM_TEARDOWN_RUNS_LIMIT")
    [ "$(fm_nm_runs_status_for_worktree "$wt" "$branch" "$ledger" "$run_head")" = running ] || return 1
  fi
  awaiting=$(printf '%s\n' "$out" | grep -E '^[[:space:]]*awaiting_agent:' | head -1 || true)
  has_gate=$(printf '%s\n' "$out" | grep -Eq '^[[:space:]]*gate:[[:space:]]*' && echo 1 || echo 0)
  case "$status" in
    awaiting_approval|fix_review) TASK_RUN_ID=$run_id; return 0 ;;
  esac
  if [ -n "$awaiting" ] || [ "$has_gate" = 1 ]; then
    TASK_RUN_ID=$run_id
    return 0
  fi
  return 1
}

task_run_is_own_parked_run() {  # <worktree>
  local wt=$1 out
  # Accepted best-effort residual: query failures stay fail-open because making
  # no-mistakes availability a prerequisite would block ship tasks with no run.
  out=$(fm_nm_run "$wt" "$NM_TEARDOWN_TIMEOUT" axi status)
  task_status_is_own_parked_run "$wt" "$out"
}

task_status_is_terminal_run() {  # <axi-status-output> <run-id>
  local out=$1 expected_id=$2 run_id outcome
  run_id=$(fm_nm_strip_quotes "$(fm_nm_field "$out" id)")
  [ "$run_id" = "$expected_id" ] || return 1
  outcome=$(fm_nm_strip_quotes "$(fm_nm_field "$out" outcome)")
  case "$outcome" in
    cancelled|failed|passed|checks-passed|passed-with-override|passed-with-skips) return 0 ;;
  esac
  return 1
}

task_status_is_run_not_found() {  # <status-error> <run-id>
  local actual expected
  actual=$(fm_nm_trim "$1")
  expected=$(printf 'error: "run \\"%s\\" not found"' "$2")
  [ "$actual" = "$expected" ]
}

# Abort THIS task's own parked no-mistakes run before the worker that would
# have answered its gate is removed, so no run is left orphaned holding a
# fleet slot. Only KIND=ship drives a no-mistakes validation of its own
# worktree (scouts and secondmates never do, mirroring bin/fm-crew-state.sh);
# a run not attributed to this exact branch+head is left completely alone.
conclude_task_no_mistakes_run() {  # <worktree>
  local wt=$1 out run_id
  [ "$KIND" = ship ] || return 0
  [ -d "$wt" ] || return 0
  command -v no-mistakes >/dev/null 2>&1 || return 0
  task_run_is_own_parked_run "$wt" || return 0
  run_id=$TASK_RUN_ID
  echo "teardown: no-mistakes run for $ID is parked at a gate; aborting before the worker is removed" >&2
  # Accepted best-effort residual: abort supports run-id targeting but no atomic
  # live-state condition; fully closing the resume race needs upstream compare-and-cancel.
  fm_nm_run_checked "$wt" "$NM_TEARDOWN_TIMEOUT" axi abort --run "$run_id" >/dev/null 2>&1 || true
  if out=$(fm_nm_run_bounded "$wt" "$NM_TEARDOWN_TIMEOUT" axi status --run "$run_id" 2>&1); then
    task_status_is_terminal_run "$out" "$run_id" && return 0
  elif task_status_is_run_not_found "$out" "$run_id"; then
    return 0
  fi
  echo "REFUSED: no-mistakes run for $ID is still parked after axi abort; confirm it stopped (no-mistakes axi status) or abort it manually (no-mistakes axi abort --run <id>) before retrying teardown." >&2
  return 1
}

proc_cwd_scan_available() {
  local proc_root=${FM_PROC_ROOT_OVERRIDE:-/proc}
  if [ -n "${FM_PROC_ROOT_OVERRIDE:-}" ]; then
    [ -d "$proc_root" ]
    return
  fi
  [ "$(uname -s 2>/dev/null || true)" = Linux ]
}

# Linux `/proc/<pid>/cwd` scan: reads each symlink directly via readlink(2)
# without statting the target path (so a slow or hung network share cannot
# stall cleanup). Skips exited processes (ENOENT/ESRCH) and permission-denied
# links (EACCES/EPERM, whatever their owner, matching lsof), matches a trailing
# " (deleted)" kernel suffix, excludes both $$ and perl's own pid, and fails
# closed on any other readlink error, opendir/readdir/closedir failure, or an
# unreadable cwd for this script itself (reporting the pid and error on stderr).
pids_with_cwd_under_proc() {  # <canonical-dir>
  local dir=$1 proc_root require_self=1
  proc_root=${FM_PROC_ROOT_OVERRIDE:-/proc}
  [ -z "${FM_PROC_ROOT_OVERRIDE:-}" ] || require_self=0
  perl -MPOSIX=ENOENT,EACCES,EPERM,ESRCH -e '
    use strict;
    use warnings;
    my ($proc_root, $dir, $self_pid, $require_self) = @ARGV;
    if ($require_self) {
      if (!defined(readlink("$proc_root/$self_pid/cwd"))) {
        print STDERR "pid $self_pid: readlink $proc_root/$self_pid/cwd: $!\n";
        exit 1;
      }
    }
    opendir(my $dh, $proc_root) or do {
      print STDERR "opendir $proc_root: $!\n";
      exit 1;
    };
    my $prefix = ($dir eq "/") ? "/" : "$dir/";
    while (1) {
      $! = 0;
      my $pid = readdir($dh);
      if (!defined $pid) {
        if ($!) {
          print STDERR "readdir $proc_root: $!\n";
          exit 1;
        }
        last;
      }
      next unless $pid =~ /\A[0-9]+\z/;
      next if $pid == $self_pid || $pid == $$;
      my $cwd_link = "$proc_root/$pid/cwd";
      my $target = readlink($cwd_link);
      if (!defined $target) {
        my $err = 0 + $!;
        next if $err == ENOENT || $err == ESRCH || $err == EACCES || $err == EPERM;
        print STDERR "pid $pid: readlink $cwd_link: $!\n";
        exit 1;
      }
      my $clean = $target;
      $clean =~ s/ \(deleted\)\z//;
      if ($target eq $dir || index($target, $prefix) == 0 || $clean eq $dir || index($clean, $prefix) == 0) {
        print "$pid\n";
      }
    }
    closedir($dh) or do {
      print STDERR "closedir $proc_root: $!\n";
      exit 1;
    };
  ' -- "$proc_root" "$dir" "$$" "$require_self"
}

# Fix 2 (see script header): pids of every process whose CURRENT WORKING
# DIRECTORY is exactly $1 or under it. On Linux reads `/proc/<pid>/cwd` links
# without statting their target paths; on other systems runs one bounded
# system-wide `lsof -a -d cwd` scan (never the recursive +D file-tree walk,
# which lsof itself documents as slow). Never $$ (this script's own pid). Empty
# output when nothing matches; failure means the scan could not establish a
# safe result.
pids_with_cwd_under() {  # <dir>
  local dir=$1 out pid path line
  [ -n "$dir" ] && [ -d "$dir" ] || return 0
  dir=$(cd "$dir" && pwd -P) || return 1
  if proc_cwd_scan_available; then
    pids_with_cwd_under_proc "$dir" || return $?
    return 0
  fi
  out=$(lsof -a -d cwd -Fpn 2>/dev/null) || return 1
  [ -n "$out" ] || return 0
  pid=
  while IFS= read -r line; do
    case "$line" in
      p*)
        pid=${line#p}
        case "$pid" in ''|*[!0-9]*) return 1 ;; esac
        ;;
      fcwd) [ -n "$pid" ] || return 1 ;;
      n*)
        [ -n "$pid" ] || return 1
        path=${line#n}
        case "$path" in
          "$dir"|"$dir"/*)
            [ -n "$pid" ] && [ "$pid" != "$$" ] && printf '%s\n' "$pid"
            ;;
        esac
        ;;
      '') ;;
      *) return 1 ;;
    esac
  done <<EOF
$out
EOF
}

task_process_identity() {  # <pid>
  local pid=$1 proc_root stat_line starttime value
  local -a stat_fields
  proc_root=${FM_PROC_ROOT_OVERRIDE:-/proc}
  if [ -r "$proc_root/$pid/stat" ]; then
    stat_line=$(cat "$proc_root/$pid/stat" 2>/dev/null) || return 1
    read -r -a stat_fields <<< "${stat_line##*)}"
    [ "${#stat_fields[@]}" -ge 20 ] || return 1
    starttime=${stat_fields[19]}
    case "$starttime" in ''|*[!0-9]*) return 1 ;; esac
    printf 'starttime=%s\n' "$starttime"
    return 0
  fi
  value=$(LC_ALL=C ps -p "$pid" -o lstart= 2>/dev/null) || return 1
  value=$(fm_nm_trim "$value")
  [ -n "$value" ] || return 1
  case "$value" in *$'\n'*|*$'\r'*) return 1 ;; esac
  printf 'lstart=%s\n' "$value"
}

task_process_identity_matches() {  # <pid> <identity>
  local current
  current=$(task_process_identity "$1") || return 1
  [ "$current" = "$2" ]
}

task_pid_list_contains() {  # <pid-list> <pid>
  printf '%s\n' "$1" | grep -Fxq "$2"
}

task_pids_under_roots() {  # <dir>...
  TASK_PIDS=
  TASK_PIDS_FAILED_DIR=
  TASK_PIDS_FAILED_REASON=
  local dir dir_pids pids="" err_file reason
  err_file=$(mktemp "${TMPDIR:-/tmp}/fm-teardown-scan-err.XXXXXX") || return 1
  for dir in "$@"; do
    [ -n "$dir" ] || continue
    : > "$err_file"
    if ! dir_pids=$(pids_with_cwd_under "$dir" 2>"$err_file"); then
      TASK_PIDS_FAILED_DIR=$dir
      reason=$(tr '\r\n' '  ' < "$err_file" | sed 's/^ *//; s/ *$//')
      rm -f -- "$err_file"
      TASK_PIDS_FAILED_REASON=$reason
      return 1
    fi
    pids="$pids
$dir_pids"
  done
  rm -f -- "$err_file"
  TASK_PIDS=$(printf '%s\n' "$pids" | grep -E '^[0-9]+$' | sort -un || true)
}

reap_scan_failed_detail() {  # <scan-tool>
  if [ -n "${TASK_PIDS_FAILED_REASON:-}" ]; then
    printf '%s failed: %s' "$1" "$TASK_PIDS_FAILED_REASON"
  else
    printf '%s failed' "$1"
  fi
}

reap_task_backend_process_group() {  # <label>
  local label=$1 leader leader_start pgid current_pgid own_pgid
  if [ "$BACKEND" != tmux ]; then
    echo "warning: lsof is unavailable; cannot resolve a process-group fallback for $BACKEND task $ID" >&2
    return 0
  fi
  leader=$(tmux display-message -p -t "$T" '#{pane_pid}' 2>/dev/null) || leader=""
  case "$leader" in ''|*[!0-9]*)
    echo "warning: lsof is unavailable; cannot resolve the tmux pane process group for $ID" >&2
    return 0
    ;;
  esac
  leader_start=$(task_process_identity "$leader") || {
    echo "warning: lsof is unavailable; cannot identify the tmux pane process group for $ID" >&2
    return 0
  }
  pgid=$(ps -o pgid= -p "$leader" 2>/dev/null) || pgid=""
  pgid=$(printf '%s' "$pgid" | tr -d '[:space:]')
  case "$pgid" in ''|*[!0-9]*|0|1)
    echo "warning: lsof is unavailable; cannot resolve the tmux pane process group for $ID" >&2
    return 0
    ;;
  esac
  own_pgid=$(ps -o pgid= -p "$$" 2>/dev/null) || own_pgid=""
  own_pgid=$(printf '%s' "$own_pgid" | tr -d '[:space:]')
  if [ "$pgid" = "$own_pgid" ]; then
    echo "warning: lsof is unavailable; refusing to signal teardown's own process group for $ID" >&2
    return 0
  fi
  task_process_identity_matches "$leader" "$leader_start" || return 0
  current_pgid=$(ps -o pgid= -p "$leader" 2>/dev/null) || current_pgid=""
  current_pgid=$(printf '%s' "$current_pgid" | tr -d '[:space:]')
  [ "$current_pgid" = "$pgid" ] || return 0
  echo "teardown: reaping leaked $label process group for $ID: $pgid" >&2
  kill -TERM -- "-$pgid" 2>/dev/null || true
  sleep 1
  if task_process_identity_matches "$leader" "$leader_start" \
     && [ "$(ps -o pgid= -p "$leader" 2>/dev/null | tr -d '[:space:]')" = "$pgid" ] \
     && kill -0 -- "-$pgid" 2>/dev/null; then
    echo "teardown: force-killing leaked $label process group for $ID: $pgid" >&2
    kill -KILL -- "-$pgid" 2>/dev/null || true
  fi
}

# Reap every process rooted (by cwd) under this task's own worktree or tasktmp
# - both unique per task and never shared - before either is removed. TERM
# first, then KILL after a short grace period for anything still alive; a
# process that exits on its own between the two passes is simply absent from
# the recheck. Outside the Linux /proc scan, a missing lsof uses the backend
# process-group fallback; a scan error refuses before destructive teardown.
reap_task_worktree_processes() {  # <label> <dir>...
  local label=$1 scan_tool='lsof' pids pid identity current_pids i pass=1 max_passes=3
  local -a tracked_pids tracked_identities remaining_pids remaining_identities
  shift
  if proc_cwd_scan_available; then
    scan_tool='/proc cwd scan'
  elif ! command -v lsof >/dev/null 2>&1; then
    reap_task_backend_process_group "$label"
    return 0
  fi
  while [ "$pass" -le "$max_passes" ]; do
    if ! task_pids_under_roots "$@"; then
      echo "REFUSED: cannot determine leaked processes under ${TASK_PIDS_FAILED_DIR:-<missing>} for $ID ($(reap_scan_failed_detail "$scan_tool")); preserving the worktree/tasktmp for manual inspection or retry." >&2
      return 1
    fi
    pids=$TASK_PIDS
    [ -n "$pids" ] || return 0
    tracked_pids=()
    tracked_identities=()
    while IFS= read -r pid; do
      [ -n "$pid" ] || continue
      if ! identity=$(task_process_identity "$pid"); then
        if ! task_pids_under_roots "$@"; then
          echo "REFUSED: cannot determine leaked processes under ${TASK_PIDS_FAILED_DIR:-<missing>} for $ID ($(reap_scan_failed_detail "$scan_tool")); preserving the worktree/tasktmp for manual inspection or retry." >&2
          return 1
        fi
        if task_pid_list_contains "$TASK_PIDS" "$pid"; then
          echo "REFUSED: cannot verify leaked process $pid identity for $ID; preserving the worktree/tasktmp for manual inspection or retry." >&2
          return 1
        fi
        continue
      fi
      tracked_pids+=("$pid")
      tracked_identities+=("$identity")
    done <<EOF
$pids
EOF
    if [ "${#tracked_pids[@]}" -eq 0 ]; then
      pass=$((pass + 1))
      continue
    fi
    if ! task_pids_under_roots "$@"; then
      echo "REFUSED: cannot determine leaked processes under ${TASK_PIDS_FAILED_DIR:-<missing>} for $ID ($(reap_scan_failed_detail "$scan_tool")); preserving the worktree/tasktmp for manual inspection or retry." >&2
      return 1
    fi
    current_pids=$TASK_PIDS
    echo "teardown: reaping leaked $label process(es) for $ID: $(printf '%s' "$pids" | tr '\n' ' ')" >&2
    for i in "${!tracked_pids[@]}"; do
      pid=${tracked_pids[$i]}
      identity=${tracked_identities[$i]}
      if task_pid_list_contains "$current_pids" "$pid" \
         && task_process_identity_matches "$pid" "$identity"; then
        kill -TERM "$pid" 2>/dev/null || true
      fi
    done
    sleep 1
    if ! task_pids_under_roots "$@"; then
      echo "REFUSED: cannot determine leaked processes under ${TASK_PIDS_FAILED_DIR:-<missing>} for $ID ($(reap_scan_failed_detail "$scan_tool")); preserving the worktree/tasktmp for manual inspection or retry." >&2
      return 1
    fi
    current_pids=$TASK_PIDS
    remaining_pids=()
    remaining_identities=()
    for i in "${!tracked_pids[@]}"; do
      pid=${tracked_pids[$i]}
      identity=${tracked_identities[$i]}
      if task_pid_list_contains "$current_pids" "$pid" \
         && task_process_identity_matches "$pid" "$identity"; then
        remaining_pids+=("$pid")
        remaining_identities+=("$identity")
      fi
    done
    if [ "${#remaining_pids[@]}" -gt 0 ]; then
      echo "teardown: force-killing leaked $label process(es) for $ID: ${remaining_pids[*]}" >&2
      if ! task_pids_under_roots "$@"; then
        echo "REFUSED: cannot determine leaked processes under ${TASK_PIDS_FAILED_DIR:-<missing>} for $ID ($(reap_scan_failed_detail "$scan_tool")); preserving the worktree/tasktmp for manual inspection or retry." >&2
        return 1
      fi
      current_pids=$TASK_PIDS
      for i in "${!remaining_pids[@]}"; do
        pid=${remaining_pids[$i]}
        identity=${remaining_identities[$i]}
        if task_pid_list_contains "$current_pids" "$pid" \
           && task_process_identity_matches "$pid" "$identity"; then
          kill -KILL "$pid" 2>/dev/null || true
        fi
      done
    fi
    pass=$((pass + 1))
  done
  if ! task_pids_under_roots "$@"; then
    echo "REFUSED: cannot determine leaked processes under ${TASK_PIDS_FAILED_DIR:-<missing>} for $ID ($(reap_scan_failed_detail "$scan_tool")); preserving the worktree/tasktmp for manual inspection or retry." >&2
    return 1
  fi
  [ -z "$TASK_PIDS" ] && return 0
  echo "REFUSED: leaked $label processes for $ID remain after $max_passes reap attempts; preserving the worktree/tasktmp for manual inspection or retry." >&2
  return 1
}

require_orca_worktree_path_match() {
  local worktree_id=$1 inspected=$2 resolved inspected_abs resolved_abs
  resolved=$(fm_backend_worktree_path orca "$worktree_id") || {
    echo "REFUSED: cannot resolve Orca worktree id $worktree_id to a path; preserving metadata." >&2
    return 1
  }
  inspected_abs=$(canonical_existing_dir "$inspected") || {
    echo "REFUSED: cannot canonicalize inspected worktree ${inspected:-<missing>}; preserving metadata." >&2
    return 1
  }
  resolved_abs=$(canonical_existing_dir "$resolved") || {
    echo "REFUSED: Orca worktree id $worktree_id resolved to uninspectable path ${resolved:-<missing>}; preserving metadata." >&2
    return 1
  }
  if [ "$resolved_abs" != "$inspected_abs" ]; then
    echo "REFUSED: Orca worktree id $worktree_id resolves to $resolved_abs, not inspected worktree $inspected_abs." >&2
    echo "Cannot verify dirty or unlanded work for the worktree Orca would remove; preserving metadata." >&2
    return 1
  fi
}

require_orca_worktree_path_match_if_present() {
  local worktree_id=$1 inspected=$2
  [ -n "$inspected" ] && [ -e "$inspected" ] || return 0
  require_orca_worktree_path_match "$worktree_id" "$inspected"
}

# The task's own live slot, canonicalized, or empty when this record has no slot
# to release (a secondmate home, a record with no worktree=, or a path that is
# already gone). Every slot-ownership check below is scoped to that value, so a
# record with nothing live to return skips them rather than refusing.
teardown_live_slot_path() {
  [ "$KIND" != secondmate ] || return 1
  fm_treehouse_pool_slot "$PROJ" "$WT" || return 1
  canonical_existing_dir "$WT"
}

# Every local Firstmate state directory whose records can name a pool slot this
# task's slot might also be; bin/fm-wake-lib.sh's fm_local_firstmate_state_dirs
# owns the walk and what it refuses.
collect_local_firstmate_states() {
  fm_local_firstmate_state_dirs "$1" || {
    echo "REFUSED: $FM_LOCAL_FIRSTMATE_ERROR; nothing was changed" >&2
    return 1
  }
  TREEHOUSE_OWNER_STATES=("${FM_LOCAL_FIRSTMATE_STATES[@]}")
}

require_exclusive_worktree_slot_record() {
  local record_meta=$1 record_id=$2 record_state=$3 worktree=$4
  local slot state_dir other other_id field other_path other_slot
  slot=$(canonical_existing_dir "$worktree") || return 0
  # A slot whose owner claim names another task was reassigned, so this record's
  # teardown is records-only and touches nothing under it; another record naming
  # the slot is then no hazard, and refusing would strand this stale record and
  # block the claimant's own teardown behind it.
  fm_treehouse_slot_owner_state "$slot" "$record_id"
  [ "$FM_TREEHOUSE_SLOT_OWNER" != other ] || return 0
  collect_local_firstmate_states "$record_state" || return 1
  for state_dir in "${TREEHOUSE_OWNER_STATES[@]}"; do
    for other in "$state_dir"/*.meta; do
      [ -f "$other" ] && [ ! -L "$other" ] || continue
      # Identity, not spelling: the same record reached through a differently
      # resolved state dir (e.g. a symlinked $FM_HOME) is still this record. A
      # differently named hardlink is another task's record, so the name must
      # match too.
      [ "${other##*/}" = "${record_meta##*/}" ] && [ "$other" -ef "$record_meta" ] && continue
      other_id=$(basename "$other" .meta)
      for field in worktree home; do
        other_path=$(fm_meta_get "$other" "$field")
        [ -n "$other_path" ] || continue
        other_slot=$(canonical_existing_dir "$other_path") || continue
        [ "$other_slot" = "$slot" ] || continue
        echo "REFUSED: task $record_id's recorded worktree $slot is also task $other_id's recorded $field." >&2
        echo "Returning that pool slot would kill $other_id's processes and reset its copy, so nothing was changed - not even with --force." >&2
        echo "Reconcile whichever record is wrong (bin/fm-crew-state.sh $record_id; bin/fm-crew-state.sh $other_id), then re-run teardown." >&2
        return 1
      done
    done
  done
}

require_exclusive_task_worktree_slot() {
  local slot
  slot=$(teardown_live_slot_path) || return 0
  require_exclusive_worktree_slot_record "$META" "$ID" "$STATE" "$slot"
}

# Positive slot ownership, read from the claim the task that took the slot wrote
# into the slot itself (bin/fm-wake-lib.sh owns the claim and its states).
#
# For a slot this task still claims, or one with no claim, the record scan above
# proves that no OTHER task record names it. It cannot prove that THIS record is
# not the stale one, because the task that took the slot next may leave no record
# this scan can reach: its own worker may have exited and its record been cleaned
# up, or it may belong to a home this machine does not register. The claim closes that gap from the other side - it names the
# task that actually took the slot, and it is written under the same project lock
# that allocates it - so a claim naming another task is proof the slot was
# reassigned after this record was written.
#
# A claim naming another task does not refuse: it means the slot is no longer
# this task's, so the record's own cleanup proceeds and every slot step is
# skipped (see the script header for why refusing would strand the record and
# why skipping discards nothing). Returns TEARDOWN_SLOT_REASSIGNED_RC for that
# state so each caller gates its slot steps on one determination; the claimant
# stays in FM_TREEHOUSE_SLOT_OWNER_ID and FM_TREEHOUSE_SLOT_OWNER_HOME.
#
# An absent claim proceeds as the slot's owner: a slot taken before claims
# existed, or already returned to the pool, carries none, and refusing those
# would strand every task in flight across the change for no evidence at all.
# Those keep exactly the record-scan protection they had before.
TEARDOWN_SLOT_REASSIGNED_RC=3
require_owned_worktree_slot_record() {  # <task-id> <worktree>
  local record_id=$1 worktree=$2 marker
  fm_treehouse_slot_owner_state "$worktree" "$record_id"
  case "$FM_TREEHOUSE_SLOT_OWNER" in
    mine|absent) return 0 ;;
    other)
      echo "warning: task $record_id's recorded worktree $worktree was reassigned to task $FM_TREEHOUSE_SLOT_OWNER_ID${FM_TREEHOUSE_SLOT_OWNER_HOME:+ (home $FM_TREEHOUSE_SLOT_OWNER_HOME)}, which claimed that pool slot after this record was written; that slot is no longer $record_id's, so its processes, copy, and claim are left untouched and only $record_id's own cleanup runs." >&2
      return "$TEARDOWN_SLOT_REASSIGNED_RC"
      ;;
  esac
  marker=$(fm_treehouse_slot_owner_marker "$worktree" 2>/dev/null) || marker="beside $worktree"
  echo "REFUSED: task $record_id's recorded worktree $worktree carries a slot-owner claim that cannot be read, so the slot cannot be proved to still be this task's; nothing was changed - not even with --force." >&2
  echo "Inspect or repair the claim file at $marker (task= and home= lines), then re-run teardown." >&2
  return 1
}

# The one ownership determination for this task's recorded slot. Every later
# step that would read or touch $WT consults teardown_owns_worktree, so a
# reassigned slot is skipped consistently rather than by each step's own guess.
TEARDOWN_SLOT_REASSIGNED=0
TEARDOWN_SLOT_REASSIGNED_TO=
TEARDOWN_SLOT_REASSIGNED_HOME=
require_owned_task_worktree_slot() {
  local slot rc=0
  slot=$(teardown_live_slot_path) || return 0
  require_owned_worktree_slot_record "$ID" "$slot" || rc=$?
  case "$rc" in
    0) return 0 ;;
    "$TEARDOWN_SLOT_REASSIGNED_RC")
      TEARDOWN_SLOT_REASSIGNED=1
      TEARDOWN_SLOT_REASSIGNED_TO=$FM_TREEHOUSE_SLOT_OWNER_ID
      TEARDOWN_SLOT_REASSIGNED_HOME=$FM_TREEHOUSE_SLOT_OWNER_HOME
      return 0
      ;;
  esac
  return 1
}

teardown_owns_worktree() {
  [ "$TEARDOWN_SLOT_REASSIGNED" != 1 ]
}

firstmate_home_has_treehouse_slot() {
  local home=$1
  worktree_registered_for_project "$FM_ROOT" "$home"
}

validate_removal_target() {
  local target=$1 label=$2 abs_target abs_home abs_root
  [ -n "$target" ] || return 0
  [ -e "$target" ] || return 0
  abs_target=$(removal_target_abs_path "$target")
  if abs_home=$(cd "$FM_HOME" 2>/dev/null && pwd -P); then
    :
  else
    abs_home=
  fi
  abs_root=$(cd "$FM_ROOT" && pwd -P)
  case "$abs_target" in
    ''|/) echo "REFUSED: unsafe $label removal target $target" >&2; return 1 ;;
  esac
  if [ -n "$abs_home" ] && [ "$abs_target" = "$abs_home" ]; then
    echo "REFUSED: unsafe $label removal target $target is the active firstmate home" >&2
    return 1
  fi
  if [ "$abs_target" = "$abs_root" ]; then
    echo "REFUSED: unsafe $label removal target $target is the firstmate repo" >&2
    return 1
  fi
  if [ -n "$abs_home" ] && path_is_ancestor_of "$abs_target" "$abs_home"; then
    echo "REFUSED: unsafe $label removal target $target is an ancestor of the active firstmate home" >&2
    return 1
  fi
  if path_is_ancestor_of "$abs_target" "$abs_root"; then
    echo "REFUSED: unsafe $label removal target $target is an ancestor of the firstmate repo" >&2
    return 1
  fi
  if [ -n "$abs_home" ] && path_is_ancestor_of "$abs_home" "$abs_target"; then
    echo "REFUSED: unsafe $label removal target $target is inside the active firstmate home" >&2
    return 1
  fi
  if path_is_ancestor_of "$abs_root" "$abs_target"; then
    echo "REFUSED: unsafe $label removal target $target is inside the firstmate repo" >&2
    return 1
  fi
  printf '%s\n' "$abs_target"
}

registered_descendant_home_for_removal() {
  local reg=$1 target=$2 line id registered_home registered_abs
  [ -f "$reg" ] || return 1
  if ! secondmate_registry_validate_bindings "$reg" secondmate_registry_path_key; then
    echo "REFUSED: $SECONDMATE_REGISTRY_ERROR" >&2
    return 2
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      "- "*)
        secondmate_registry_parse_line "$line" || {
          echo "REFUSED: malformed secondmate registry entry: $line" >&2
          return 2
        }
        id=$SECONDMATE_REGISTRY_ID
        registered_home=$SECONDMATE_REGISTRY_HOME
        registered_abs=$(removal_target_abs_path "$registered_home" 2>/dev/null || true)
        [ -n "$registered_abs" ] || continue
        [ "$registered_abs" = "$target" ] && continue
        if path_is_ancestor_of "$target" "$registered_abs"; then
          printf '%s\t%s\n' "$id" "$registered_abs"
          return 0
        fi
        ;;
    esac
  done < "$reg"
  return 1
}

validate_firstmate_operational_dirs_for_removal() {
  local home=$1 label=$2 name dir abs_home abs_dir
  abs_home=$(removal_target_abs_path "$home")
  for name in data state config projects; do
    dir="$home/$name"
    [ -e "$dir" ] || [ -L "$dir" ] || continue
    if [ -L "$dir" ] && [ ! -e "$dir" ]; then
      echo "REFUSED: unsafe $label $name directory $dir resolves outside the secondmate home" >&2
      return 1
    fi
    if [ -d "$dir" ]; then
      abs_dir=$(cd "$dir" && pwd -P)
    elif [ -e "$dir" ]; then
      echo "REFUSED: unsafe $label $name path $dir is not a directory" >&2
      return 1
    else
      abs_dir=
    fi
    if [ -z "$abs_dir" ] || ! path_is_ancestor_of "$abs_home" "$abs_dir"; then
      echo "REFUSED: unsafe $label $name directory $dir resolves outside the secondmate home" >&2
      return 1
    fi
  done
}

validate_child_worktree_for_removal() {
  local target=$1 project=$2 abs_target abs_home abs_root
  [ -n "$target" ] || return 0
  [ -e "$target" ] || return 0
  abs_target=$(validate_removal_target "$target" "child worktree") || return 1
  if abs_home=$(cd "$FM_HOME" 2>/dev/null && pwd -P); then
    if path_is_ancestor_of "$abs_home" "$abs_target"; then
      echo "REFUSED: unsafe child worktree removal target $target is inside the active firstmate home" >&2
      return 1
    fi
  fi
  abs_root=$(cd "$FM_ROOT" && pwd -P)
  if path_is_ancestor_of "$abs_root" "$abs_target"; then
    echo "REFUSED: unsafe child worktree removal target $target is inside the firstmate repo" >&2
    return 1
  fi
  if ! worktree_registered_for_project "$project" "$target"; then
    echo "REFUSED: unsafe child worktree removal target $target is not a git worktree for ${project:-the recorded project}" >&2
    return 1
  fi
  printf '%s\n' "$abs_target"
}

safe_rm_rf() {
  local target=$1 label=$2
  validate_removal_target "$target" "$label" >/dev/null || return 1
  rm -rf -- "$target"
}

# Drop the per-home Treehouse pool root for a secondmate whose home is already
# gone. The path must be the one fm_treehouse_spawn_root printed: an absolute
# directory sitting directly under an fm-secondmate/ parent. Child task slots
# are returned before this runs; this only removes that leftover root.
remove_secondmate_treehouse_pool() {  # <pool-root>
  local pool=$1 parent
  [ -n "$pool" ] || return 0
  case "$pool" in
    /*) ;;
    *) return 0 ;;
  esac
  [ -d "$pool" ] && [ ! -L "$pool" ] || return 0
  parent=$(dirname "$pool")
  [ "$(basename "$parent")" = fm-secondmate ] || return 0
  [ -d "$parent" ] && [ ! -L "$parent" ] || return 0
  rm -rf -- "$pool"
}

safe_rm_rf_child_worktree() {
  local target=$1 project=$2
  validate_child_worktree_for_removal "$target" "$project" >/dev/null || return 1
  rm -rf -- "$target"
}

validate_firstmate_home_for_removal() {
  local home=$1 label=$2 expected_id=${3:-} abs_home_path marker_id conflict child_id child_home
  [ -n "$home" ] || return 0
  [ -e "$home" ] || return 0
  abs_home_path=$(validate_removal_target "$home" "$label") || return 1
  if [ ! -f "$abs_home_path/$SUB_HOME_MARKER" ]; then
    echo "REFUSED: unsafe $label removal target $home is not a seeded secondmate home" >&2
    return 1
  fi
  if [ -n "$expected_id" ]; then
    marker_id=$(cat "$abs_home_path/$SUB_HOME_MARKER" 2>/dev/null || true)
    if [ "$marker_id" != "$expected_id" ]; then
      echo "REFUSED: unsafe $label removal target $home is marked for secondmate ${marker_id:-unknown}, expected $expected_id" >&2
      return 1
    fi
    if [ -e "$SECONDMATE_REG" ] || [ -L "$SECONDMATE_REG" ]; then
      if ! secondmate_registry_validate_bindings "$SECONDMATE_REG" secondmate_registry_path_key "$expected_id" "$abs_home_path"; then
        case "$SECONDMATE_REGISTRY_ERROR" in
          overlapping\ secondmate\ home\ assignment:*)
            echo "REFUSED: unsafe $label removal target $home contains registered secondmate home; $SECONDMATE_REGISTRY_ERROR" >&2
            ;;
          *) echo "REFUSED: $SECONDMATE_REGISTRY_ERROR" >&2 ;;
        esac
        return 1
      fi
    fi
  fi
  validate_firstmate_operational_dirs_for_removal "$abs_home_path" "$label" || return 1
  conflict=
  if conflict=$(registered_descendant_home_for_removal "$SECONDMATE_REG" "$abs_home_path"); then
    :
  else
    conflict_rc=$?
    [ "$conflict_rc" -eq 1 ] || return 1
  fi
  if [ -z "$conflict" ]; then
    if conflict=$(registered_descendant_home_for_removal "$abs_home_path/data/secondmates.md" "$abs_home_path"); then
      :
    else
      conflict_rc=$?
      [ "$conflict_rc" -eq 1 ] || return 1
    fi
  fi
  if [ -n "$conflict" ]; then
    IFS=$'\t' read -r child_id child_home <<EOF
$conflict
EOF
    echo "REFUSED: unsafe $label removal target $home contains registered secondmate home $child_home for $child_id" >&2
    return 1
  fi
  printf '%s\n' "$abs_home_path"
}

# t3code_secondmate_home_shutdown_barrier: T3 detaches a provider session as a
# separate effect after its thread's archive reads back, so the secondmate's
# Claude or Codex process, and anything it started, can still be running in
# the home after the proven archive. Worker teardown's worktree reaper never
# runs for a secondmate, so the same structural reaper runs here, over the
# home, before it is returned or removed; without lsof nothing can prove the
# home is quiet, and the home and its records are kept.
t3code_secondmate_home_shutdown_barrier() {  # <home> <task-id>
  t3code_secondmate_lsof_check "$2" "$1" || return 1
  reap_task_worktree_processes "secondmate home" "$1"
}

remove_firstmate_home() {  # <home> <label> <task-id> <backend>
  local home=$1 label=$2 expected_id=${3:-} backend=${4:-} abs_home_path process_event_backup pool_root
  [ -n "$home" ] || return 0
  [ -e "$home" ] || return 0
  abs_home_path=$(validate_firstmate_home_for_removal "$home" "$label" "$expected_id") || return 1
  [ -n "$abs_home_path" ] || return 0
  pool_root=$(fm_treehouse_spawn_root "$abs_home_path") || pool_root=
  # A T3 secondmate's home carries the environment its spawn wrote there.
  # Remove it after home validation and before returning its pooled Git index.
  if [ "$backend" = t3code ]; then
    { fm_backend_source t3code && fm_backend_t3code_home_env_cleanup "$abs_home_path"; } || return 1
  fi
  process_event_backup=$(snapshot_firstmate_home_process_events "$abs_home_path" "$label") || return 1
  if ! cleanup_firstmate_home_process_events "$abs_home_path" "$label"; then
    restore_firstmate_home_process_events "$abs_home_path" "$label" "$process_event_backup" || return $?
    return 1
  fi
  if [ "$backend" = t3code ] \
    && ! t3code_secondmate_home_shutdown_barrier "$abs_home_path" "$expected_id"; then
    restore_firstmate_home_process_events "$abs_home_path" "$label" "$process_event_backup" || return $?
    return 1
  fi
  # Read-only strip dirs sit at state/<id>.git-hooks, and a remote secondmate's
  # own one under state/parent-route/, so search the whole state tree.
  find "$abs_home_path/state" -type d -name '*.git-hooks' -exec chmod u+w {} + 2>/dev/null || true
  if firstmate_home_has_treehouse_slot "$abs_home_path"; then
    command -v treehouse >/dev/null 2>&1 || {
      echo "error: treehouse command not found; cannot return $label $abs_home_path" >&2
      restore_firstmate_home_process_events "$abs_home_path" "$label" "$process_event_backup" || return $?
      return 1
    }
    teardown_treehouse_return "$abs_home_path" "$FM_ROOT" "$label" || {
      echo "error: treehouse return failed for $label $abs_home_path; lease may still be held" >&2
      restore_firstmate_home_process_events "$abs_home_path" "$label" "$process_event_backup" || return $?
      return 1
    }
    [ -z "$process_event_backup" ] || rm -rf -- "$process_event_backup"
    remove_secondmate_treehouse_pool "$pool_root"
    return 0
  fi
  if safe_rm_rf "$abs_home_path" "$label"; then
    [ -z "$process_event_backup" ] || rm -rf -- "$process_event_backup"
    remove_secondmate_treehouse_pool "$pool_root"
    return 0
  fi
  restore_firstmate_home_process_events "$abs_home_path" "$label" "$process_event_backup" || return $?
  return 1
}

firstmate_home_has_process_events() {
  local home=$1 path owner claim_root
  for path in "$home/state/procevent"/*.source "$home/state/procevent"/*.runner; do
    if [ -e "$path" ] || [ -L "$path" ]; then
      return 0
    fi
  done
  claim_root=${FM_PROCEVENT_CLAIM_ROOT:-${XDG_STATE_HOME:-$HOME/.local/state}/firstmate/procevent-claims}
  for path in "$claim_root"/*.claim; do
    [ -f "$path" ] && [ ! -L "$path" ] || continue
    IFS= read -r owner < "$path" 2>/dev/null || continue
    [ "$owner" = "$home" ] && return 0
  done
  return 1
}

snapshot_firstmate_home_process_events() {
  local home=$1 label=$2 backup path
  if ! firstmate_home_has_process_events "$home"; then
    printf '\n'
    return 0
  fi
  backup=$(umask 077; mktemp -d "${home%/*}/.fm-procevent-restore.XXXXXX") || {
    echo "REFUSED: cannot stage recoverable process-event state for $label $home" >&2
    return 1
  }
  for path in "$home/state/procevent"/*.source; do
    [ -e "$path" ] || continue
    if [ ! -f "$path" ] || [ -L "$path" ] || ! cp -p -- "$path" "$backup/"; then
      rm -rf -- "$backup"
      echo "REFUSED: cannot preserve process-event registrations for $label $home" >&2
      return 1
    fi
  done
  printf '%s\n' "$backup"
}

restore_firstmate_home_process_events() {
  local home=$1 label=$2 backup=$3 reg source tmp runner
  [ -n "$backup" ] || return 0
  [ -d "$backup" ] && [ ! -L "$backup" ] || {
    echo "error: process-event restoration failed for $label $home; recovery backup is unavailable at $backup" >&2
    return "$TEARDOWN_PROCEVENT_RESTORE_FAILED"
  }
  reg="$home/state/procevent"
  (umask 077; mkdir -p "$reg") || {
    echo "error: process-event restoration failed for $label $home; recover registrations from $backup" >&2
    return "$TEARDOWN_PROCEVENT_RESTORE_FAILED"
  }
  [ -d "$reg" ] && [ ! -L "$reg" ] || {
    echo "error: process-event restoration failed for $label $home; recover registrations from $backup" >&2
    return "$TEARDOWN_PROCEVENT_RESTORE_FAILED"
  }
  for source in "$backup"/*.source; do
    [ -e "$source" ] || continue
    [ -f "$source" ] && [ ! -L "$source" ] || {
      echo "error: process-event restoration failed for $label $home; recover registrations from $backup" >&2
      return "$TEARDOWN_PROCEVENT_RESTORE_FAILED"
    }
    tmp=$(umask 077; mktemp "$reg/.restore.XXXXXX") || {
      echo "error: process-event restoration failed for $label $home; recover registrations from $backup" >&2
      return "$TEARDOWN_PROCEVENT_RESTORE_FAILED"
    }
    if ! cp -- "$source" "$tmp" || ! chmod 0600 "$tmp" || ! mv -f -- "$tmp" "$reg/${source##*/}"; then
      rm -f -- "$tmp"
      echo "error: process-event restoration failed for $label $home; recover registrations from $backup" >&2
      return "$TEARDOWN_PROCEVENT_RESTORE_FAILED"
    fi
  done
  runner="$home/bin/fm-procevent.sh"
  if [ ! -f "$runner" ] || [ -L "$runner" ] || [ ! -x "$runner" ]; then
    runner="$SCRIPT_DIR/fm-procevent.sh"
  fi
  if ! FM_HOME="$home" FM_ROOT_OVERRIDE="$FM_ROOT" FM_STATE_OVERRIDE="$home/state" "$runner" reconcile >/dev/null; then
    echo "error: process-event restoration could not rearm $label $home; active waits may remain retired; recover registrations from $backup" >&2
    return "$TEARDOWN_PROCEVENT_RESTORE_FAILED"
  fi
  rm -rf -- "$backup"
}

cleanup_firstmate_home_process_events() {
  local home=$1 label=$2 runner="$1/bin/fm-procevent.sh"
  firstmate_home_has_process_events "$home" || return 0
  if [ ! -f "$runner" ] || [ -L "$runner" ] || [ ! -x "$runner" ]; then
    echo "REFUSED: $label $home has process-event state but no sweep-capable bin/fm-procevent.sh; restore the home script and rerun teardown" >&2
    return 1
  fi
  if ! FM_HOME="$home" FM_ROOT_OVERRIDE="$home" FM_STATE_OVERRIDE="$home/state" "$runner" sweep-home; then
    echo "REFUSED: process-event cleanup is incomplete for $label $home; preserving the home, lease, and retirement records for retry" >&2
    return 1
  fi
  if firstmate_home_has_process_events "$home"; then
    echo "REFUSED: process-event state remains for $label $home after its bounded sweep; preserving the home, lease, and retirement records for retry" >&2
    return 1
  fi
}

preflight_firstmate_home_process_events() {
  local home=$1 label=$2 runner="$1/bin/fm-procevent.sh"
  firstmate_home_has_process_events "$home" || return 0
  if [ ! -f "$runner" ] || [ -L "$runner" ] || [ ! -x "$runner" ]; then
    echo "REFUSED: $label $home has process-event state but no sweep-capable bin/fm-procevent.sh; restore the home script and rerun teardown" >&2
    return 1
  fi
  if ! FM_HOME="$home" FM_ROOT_OVERRIDE="$home" FM_STATE_OVERRIDE="$home/state" "$runner" sweep-home --preflight >/dev/null; then
    echo "REFUSED: process-event cleanup cannot safely proceed for $label $home; preserving the home, lease, and retirement records for retry" >&2
    return 1
  fi
}

preflight_firstmate_home_process_event_tree() {
  local home=$1 label=$2 sub_state child_meta child_kind child_home child_wt child_id
  sub_state="$home/state"
  if [ -d "$sub_state" ]; then
    for child_meta in "$sub_state"/*.meta; do
      [ -e "$child_meta" ] || continue
      child_kind=$(meta_value "$child_meta" kind)
      [ "$child_kind" = secondmate ] || continue
      child_id=$(basename "$child_meta" .meta)
      child_wt=$(meta_value "$child_meta" worktree)
      child_home=$(meta_value "$child_meta" home)
      [ -n "$child_home" ] || child_home=$child_wt
      preflight_firstmate_home_process_event_tree "$child_home" "child firstmate home for $child_id" || return 1
    done
  fi
  preflight_firstmate_home_process_events "$home" "$label"
}

collect_descendant_task_locks() {
  local home=$1 sub_state child_meta child_id child_kind child_wt child_home task_set_lock
  local -a child_ids
  sub_state="$home/state"
  if [ -L "$sub_state" ]; then
    echo "REFUSED: secondmate home $home has a symbolic-link state path at $sub_state; forced teardown changed nothing" >&2
    return 1
  fi
  if [ -e "$sub_state" ] && [ ! -d "$sub_state" ]; then
    echo "REFUSED: secondmate home $home has a non-directory state path at $sub_state; forced teardown changed nothing" >&2
    return 1
  fi
  if ! mkdir -p -- "$sub_state"; then
    echo "REFUSED: secondmate home $home state directory could not be established at $sub_state; forced teardown changed nothing" >&2
    return 1
  fi
  if [ -L "$sub_state" ] || [ ! -d "$sub_state" ]; then
    echo "REFUSED: secondmate home $home state path is not a safe directory at $sub_state; forced teardown changed nothing" >&2
    return 1
  fi
  # Freeze this home's task SET before reading it. Everything below locks the
  # tasks that exist right now, but the later cleanup re-enumerates, so without
  # this a fresh spawn could publish a record into the gap and be mutated
  # without ever having been lifecycle-locked (bin/fm-wake-lib.sh's
  # fm_task_set_lock_path owns why). Taken per home, parent before child, and
  # held until this teardown exits.
  task_set_lock=$(fm_task_set_lock_path "$sub_state") || {
    echo "REFUSED: secondmate home $home has an invalid task-set lock path; forced teardown changed nothing" >&2
    return 1
  }
  if ! fm_lock_try_acquire "$task_set_lock"; then
    echo "REFUSED: secondmate home $home is publishing a task right now (task-set lock is held); forced teardown changed nothing" >&2
    return 1
  fi
  if ! fm_lock_set_role "$task_set_lock" forced-teardown; then
    fm_lock_release "$task_set_lock" || true
    echo "REFUSED: secondmate home $home could not record its task-set lock holder; forced teardown changed nothing" >&2
    return 1
  fi
  DESCENDANT_LOCK_PATHS+=("$task_set_lock")
  child_ids=()
  for child_meta in "$sub_state"/*.meta; do
    [ -e "$child_meta" ] || continue
    child_ids+=("$(basename "$child_meta" .meta)")
  done
  [ "${#child_ids[@]}" -gt 0 ] || return 0
  while IFS= read -r child_id; do
    child_meta="$sub_state/$child_id.meta"
    child_kind=$(meta_value "$child_meta" kind)
    [ -n "$child_kind" ] || child_kind=ship
    child_home=
    if [ "$child_kind" = secondmate ]; then
      child_wt=$(meta_value "$child_meta" worktree)
      child_home=$(meta_value "$child_meta" home)
      [ -n "$child_home" ] || child_home=$child_wt
    fi
    DESCENDANT_TASK_STATES+=("$sub_state")
    DESCENDANT_TASK_IDS+=("$child_id")
    DESCENDANT_TASK_KINDS+=("$child_kind")
    DESCENDANT_TASK_HOMES+=("$child_home")
    [ "$child_kind" != secondmate ] \
      || collect_descendant_task_locks "$child_home" \
      || return 1
  done < <(printf '%s\n' "${child_ids[@]}" | LC_ALL=C sort)
}

preflight_descendant_task_locks() {
  local home=$1 i state task_id meta control_lock meta_lock kind child_wt child_home
  DESCENDANT_TASK_STATES=()
  DESCENDANT_TASK_IDS=()
  DESCENDANT_TASK_KINDS=()
  DESCENDANT_TASK_HOMES=()
  DESCENDANT_TREEHOUSE_LOCK_PATHS=()
  collect_descendant_task_locks "$home" || return 1
  # Acquisition order, which every other holder of these locks must match so
  # they cannot cycle: each home's task-set lock first (parent home before child
  # home, during collection above), then per-task locks in that same
  # parent-before-child preorder, sorted by id within each home, each control
  # lock before its matching metadata lock. No child lock holder ever reaches
  # back for a parent lock. bin/fm-spawn.sh takes the same task-set lock before
  # its own per-task locks when it publishes a fresh record.
  for ((i=0; i < ${#DESCENDANT_TASK_IDS[@]}; i++)); do
    state=${DESCENDANT_TASK_STATES[$i]}
    task_id=${DESCENDANT_TASK_IDS[$i]}
    meta="$state/$task_id.meta"
    control_lock="$state/.control-$task_id.lock"
    meta_lock=$(fm_meta_lock_path "$meta") || {
      echo "REFUSED: descendant task $task_id has an invalid metadata lock path; forced teardown changed nothing" >&2
      return 1
    }
    if ! fm_lock_try_acquire "$control_lock"; then
      echo "REFUSED: descendant task $task_id has a lifecycle action in flight (control lock is held); forced teardown changed nothing" >&2
      return 1
    fi
    DESCENDANT_LOCK_PATHS+=("$control_lock")
    if ! fm_lock_try_acquire "$meta_lock"; then
      echo "REFUSED: descendant task $task_id has a metadata update in flight (metadata lock is held); forced teardown changed nothing" >&2
      return 1
    fi
    DESCENDANT_LOCK_PATHS+=("$meta_lock")
    [ -f "$meta" ] || {
      echo "REFUSED: descendant task $task_id changed while forced teardown acquired its locks; forced teardown changed nothing" >&2
      return 1
    }
    kind=$(meta_value "$meta" kind)
    [ -n "$kind" ] || kind=ship
    [ "$kind" = "${DESCENDANT_TASK_KINDS[$i]}" ] || {
      echo "REFUSED: descendant task $task_id changed kind while forced teardown acquired its locks; forced teardown changed nothing" >&2
      return 1
    }
    if [ "$kind" = secondmate ]; then
      child_wt=$(meta_value "$meta" worktree)
      child_home=$(meta_value "$meta" home)
      [ -n "$child_home" ] || child_home=$child_wt
      [ "$child_home" = "${DESCENDANT_TASK_HOMES[$i]}" ] || {
        echo "REFUSED: descendant task $task_id changed home while forced teardown acquired its locks; forced teardown changed nothing" >&2
        return 1
      }
    fi
  done
}

preflight_descendant_treehouse_slots() {
  local i state task_id meta kind backend target worktree project lock_path held owner_rc
  for ((i=0; i < ${#DESCENDANT_TASK_IDS[@]}; i++)); do
    state=${DESCENDANT_TASK_STATES[$i]}
    task_id=${DESCENDANT_TASK_IDS[$i]}
    meta="$state/$task_id.meta"
    kind=$(meta_value "$meta" kind)
    [ -n "$kind" ] || kind=ship
    backend=$(fm_backend_of_meta "$meta")
    worktree=$(meta_value "$meta" worktree)
    project=$(meta_value "$meta" project)
    if [ "$kind" = secondmate ] || [ "$backend" = orca ]; then
      continue
    fi
    if ! fm_treehouse_pool_slot "$project" "$worktree"; then
      continue
    fi
    lock_path=$(fm_treehouse_project_lock_path "$project") || {
      echo "REFUSED: cannot resolve the shared Treehouse project lock for child $task_id; forced teardown changed nothing" >&2
      return 1
    }
    held=0
    [ "$TREEHOUSE_PROJECT_LOCK_HELD" != 1 ] || [ "$TREEHOUSE_PROJECT_LOCK" != "$lock_path" ] || held=1
    for target in "${DESCENDANT_TREEHOUSE_LOCK_PATHS[@]+"${DESCENDANT_TREEHOUSE_LOCK_PATHS[@]}"}"; do
      [ "$target" != "$lock_path" ] || held=1
    done
    if [ "$held" = 0 ]; then
      fm_lock_try_acquire "$lock_path" || {
        echo "REFUSED: another Treehouse slot allocation or return is in progress for child $task_id; forced teardown changed nothing" >&2
        return 1
      }
      DESCENDANT_TREEHOUSE_LOCK_PATHS+=("$lock_path")
      DESCENDANT_LOCK_PATHS+=("$lock_path")
    fi
  done
  for ((i=0; i < ${#DESCENDANT_TASK_IDS[@]}; i++)); do
    state=${DESCENDANT_TASK_STATES[$i]}
    task_id=${DESCENDANT_TASK_IDS[$i]}
    meta="$state/$task_id.meta"
    kind=$(meta_value "$meta" kind)
    [ -n "$kind" ] || kind=ship
    backend=$(fm_backend_of_meta "$meta")
    worktree=$(meta_value "$meta" worktree)
    project=$(meta_value "$meta" project)
    if [ "$kind" = secondmate ] || [ "$backend" = orca ]; then
      continue
    fi
    if ! fm_treehouse_pool_slot "$project" "$worktree"; then
      continue
    fi
    fm_backend_validate_task_endpoint "$meta" "$task_id" || return 1
    require_exclusive_worktree_slot_record "$meta" "$task_id" "$state" "$worktree" || return 1
    owner_rc=0
    require_owned_worktree_slot_record "$task_id" "$worktree" || owner_rc=$?
    case "$owner_rc" in
      0|"$TEARDOWN_SLOT_REASSIGNED_RC") ;;
      *) return 1 ;;
    esac
  done
}

validate_firstmate_home_children_removal() {
  local home=$1 sub_state child_meta child_id child_wt child_proj child_kind child_home child_backend child_orca_worktree_id
  sub_state="$home/state"
  [ -d "$sub_state" ] || return 0
  for child_meta in "$sub_state"/*.meta; do
    [ -e "$child_meta" ] || continue
    child_id=$(basename "$child_meta" .meta)
    fm_backend_validate_task_endpoint "$child_meta" "$child_id" || return 1
    validate_pr_poll_cleanup "$sub_state" "$child_id" || return 1
    child_wt=$(meta_value "$child_meta" worktree)
    child_kind=$(meta_value "$child_meta" kind)
    [ -n "$child_kind" ] || child_kind=ship
    child_backend=$(fm_backend_of_meta "$child_meta")
    teardown_require_backend_prerequisites "$child_backend" "$child_id" || return 1
    if [ "$child_kind" = secondmate ]; then
      child_home=$(meta_value "$child_meta" home)
      [ -n "$child_home" ] || child_home=$child_wt
      [ "$child_backend" != t3code ] || t3code_secondmate_lsof_check "$child_id" "$child_home" || return 1
      validate_firstmate_home_for_removal "$child_home" "child firstmate home" "$child_id" >/dev/null || return 1
      validate_firstmate_home_children_removal "$child_home" || return 1
    elif [ "$child_backend" = orca ]; then
      child_orca_worktree_id=$(require_orca_worktree_id "$child_meta") || return 1
      if [ -n "$child_wt" ] && [ -e "$child_wt" ]; then
        child_proj=$(meta_value "$child_meta" project)
        validate_child_worktree_for_removal "$child_wt" "$child_proj" >/dev/null || return 1
        require_orca_worktree_path_match "$child_orca_worktree_id" "$child_wt" || return 1
      fi
    elif [ -n "$child_wt" ] && [ -e "$child_wt" ]; then
      child_proj=$(meta_value "$child_meta" project)
      validate_child_worktree_for_removal "$child_wt" "$child_proj" >/dev/null || return 1
    fi
  done
}

TEARDOWN_HERDR_LOCK_RECORDS=
teardown_release_herdr_locks() {
  local lock_session lock_path
  [ -n "$TEARDOWN_HERDR_LOCK_RECORDS" ] || return 0
  while IFS=$'\t' read -r lock_session lock_path; do
    [ -n "$lock_path" ] || continue
    fm_lock_release "$lock_path" || true
  done <<FMEOF
$TEARDOWN_HERDR_LOCK_RECORDS
FMEOF
  TEARDOWN_HERDR_LOCK_RECORDS=
}

teardown_herdr_session_lock_held() {  # <session>
  local session=$1 lock_session lock_path
  [ -n "$TEARDOWN_HERDR_LOCK_RECORDS" ] || return 1
  while IFS=$'\t' read -r lock_session lock_path; do
    [ "$lock_session" != "$session" ] || return 0
  done <<FMEOF
$TEARDOWN_HERDR_LOCK_RECORDS
FMEOF
  return 1
}

teardown_herdr_require_prerequisites() {  # <task-id>
  local task_id=$1 prerequisite
  teardown_require_backend_prerequisites herdr "$task_id" || return 1
  for prerequisite in \
    fm_backend_herdr_parse_target \
    fm_backend_herdr_pane_presence_state \
    fm_backend_herdr_workspace_presence_state \
    fm_backend_herdr_endpoint_confirmed_gone \
    fm_backend_herdr_explicit_close_pane_confirmed \
    fm_backend_herdr_presentation_session_lock_path; do
    if ! declare -F "$prerequisite" >/dev/null 2>&1; then
      echo "error: herdr teardown prerequisites are unavailable for $task_id; nothing was changed - restore the adapter and rerun teardown" >&2
      return 1
    fi
  done
  if ! declare -F fm_lock_try_acquire >/dev/null 2>&1; then
    # shellcheck source=/dev/null
    . "$SCRIPT_DIR/fm-wake-lib.sh"
  fi
  if ! declare -F fm_lock_try_acquire >/dev/null 2>&1 \
    || ! declare -F fm_lock_release >/dev/null 2>&1; then
    echo "error: herdr teardown lock machinery is unavailable for $task_id; nothing was changed - restore the lock support and rerun teardown" >&2
    return 1
  fi
}

teardown_herdr_preflight_target() {  # <target> <task-id>
  local target=$1 task_id=$2 session pane presence lock_path verified_lock_path lock_session held_path attempt
  teardown_herdr_require_prerequisites "$task_id" || return 1
  if ! fm_backend_herdr_parse_target "$target"; then
    echo "error: herdr endpoint $target for $task_id could not be parsed exactly; nothing was changed - repair the endpoint metadata and rerun teardown" >&2
    return 1
  fi
  session=$FM_BACKEND_HERDR_SESSION
  pane=$FM_BACKEND_HERDR_PANE
  presence=$(fm_backend_herdr_pane_presence_state "$session" "$pane")
  case "$presence" in
    dead|present) ;;
    *)
      echo "error: herdr endpoint $target for $task_id has ambiguous structured presence; nothing was changed - restore reliable endpoint inspection and rerun teardown" >&2
      return 1
      ;;
  esac
  if ! lock_path=$(fm_backend_herdr_presentation_session_lock_path "$session"); then
    echo "error: herdr session presentation lock could not be resolved for $task_id; nothing was changed - rerun teardown once the session is reachable and unambiguous" >&2
    return 1
  fi
  if [ -n "$TEARDOWN_HERDR_LOCK_RECORDS" ]; then
    while IFS=$'\t' read -r lock_session held_path; do
      if [ "$lock_session" = "$session" ]; then
        if [ "$held_path" != "$lock_path" ]; then
          echo "error: herdr session presentation lock changed during preflight for $task_id; nothing was changed - rerun teardown once session identity is stable" >&2
          return 1
        fi
        return 0
      fi
    done <<FMEOF
$TEARDOWN_HERDR_LOCK_RECORDS
FMEOF
  fi
  attempt=0
  while [ "$attempt" -lt 50 ]; do
    if fm_lock_try_acquire "$lock_path"; then
      if ! verified_lock_path=$(fm_backend_herdr_presentation_session_lock_path "$session") \
        || [ "$verified_lock_path" != "$lock_path" ]; then
        fm_lock_release "$lock_path" || true
        echo "error: herdr session presentation lock changed during preflight for $task_id; nothing was changed - rerun teardown once session identity is stable" >&2
        return 1
      fi
      if [ -n "$TEARDOWN_HERDR_LOCK_RECORDS" ]; then
        TEARDOWN_HERDR_LOCK_RECORDS="$TEARDOWN_HERDR_LOCK_RECORDS
$session	$lock_path"
      else
        TEARDOWN_HERDR_LOCK_RECORDS="$session	$lock_path"
      fi
      return 0
    fi
    sleep 0.1
    attempt=$((attempt + 1))
  done
  echo "error: herdr session presentation lock is contended for $task_id; nothing was changed - rerun teardown once the contention clears" >&2
  return 1
}

preflight_firstmate_home_herdr_children() {  # <home>
  local home=$1 sub_state child_meta child_id child_backend child_target child_kind child_home child_wt
  sub_state="$home/state"
  [ -d "$sub_state" ] || return 0
  for child_meta in "$sub_state"/*.meta; do
    [ -e "$child_meta" ] || continue
    child_id=$(basename "$child_meta" .meta)
    fm_backend_validate_task_endpoint "$child_meta" "$child_id" || return 1
    child_backend=$FM_BACKEND_VALIDATED_BACKEND
    child_target=$FM_BACKEND_VALIDATED_TARGET
    if [ "$child_backend" = herdr ]; then
      teardown_herdr_preflight_target "$child_target" "$child_id" || return 1
    fi
    child_kind=$(meta_value "$child_meta" kind)
    [ -n "$child_kind" ] || child_kind=ship
    if [ "$child_kind" = secondmate ]; then
      child_wt=$(meta_value "$child_meta" worktree)
      child_home=$(meta_value "$child_meta" home)
      [ -n "$child_home" ] || child_home=$child_wt
      preflight_firstmate_home_herdr_children "$child_home" || return 1
    fi
  done
}

# endpoint_close_refusal: the one report for an endpoint close that could not
# do its job, wherever a close is attempted, and the one decision about what
# that costs. Reporting such a close as a completed cleanup does not merely
# leave a stray session behind, it STRANDS one: the durable metadata removed
# below is the only record of which endpoint belongs to this task, so nothing
# is left on disk naming what survived. The default is therefore to stop
# without removing the task's records, exactly as the Herdr confirmed-gone
# gates already do for the same hazard. What each backend can actually prove
# about its own close is bin/fm-backend.sh's fm_backend_kill contract.
#
# Returns 0 when the caller must continue anyway and 1 when it must stop.
# The late close can set <honors-force> to 1 because any worktree return has
# already run and the remaining cleanup can proceed without the endpoint.
# There, --force authorizes discarding this task's records deliberately.
# It is 0 everywhere else. The Orca site refuses under --force too, because
# the step immediately after it removes the Orca worktree through the same CLI
# whose absence is the only thing that arm ever reports, so a forced continue
# would die there having removed nothing while this message claimed otherwise.
# The T3 site refuses under --force because stop and archive must succeed before
# its worktree or home can be released (see the native cleanup site below).
# Kept hc terminals have their own close before the worktree reaper because
# the core can restore their shells in the leased copy.
# The two forced secondmate child sites refuse because that path is only ever
# reached under --force, so honoring force would delete the refusal rather
# than override it, and would contradict the adjacent Herdr child gate that
# stops forced cleanup for this same hazard.
#
# A pending-close marker can cause the next session start to remove retained
# records. The message says so rather than promising a retention teardown does
# not own.
endpoint_close_refusal() {  # <subject> <backend> <target> <honors-force>
  local subject=$1 backend=$2 target=$3 honors_force=$4
  echo "error: the $backend endpoint $target for $subject could not be closed, so it may still be live." >&2
  if [ "$honors_force" = 1 ] && [ "$FORCE" = "--force" ]; then
    echo "error: --force authorizes continuing past a close that failed, so this cleanup proceeds toward removing the task's records; reconcile $target yourself, because nothing here can still be relied on to name it." >&2
    return 0
  fi
  echo "error: stopping this cleanup without removing the task's records, so the record naming $target is still here to reconcile from." >&2
  echo "error: if a pending backlog close is already recorded for this task, this retention is not durable across a session start. Startup can replay the pending close and remove the retained record. Reconcile the surviving endpoint before then." >&2
  if [ "$honors_force" = 1 ]; then
    echo "error: rerun teardown once the close can succeed, or rerun with --force to discard this task's records deliberately." >&2
  fi
  return 1
}

cleanup_firstmate_home_children() {
  local home=$1 archive_parent=${2:-$ID} sub_state child_meta child_id child_t child_wt child_proj child_kind child_home child_rex_home child_backend child_orca_worktree_id child_return_rc child_busy_gen child_owner_rc child_pool_slot
  sub_state="$home/state"
  [ -d "$sub_state" ] || return 0
  for child_meta in "$sub_state"/*.meta; do
    [ -e "$child_meta" ] || continue
    child_id=$(basename "$child_meta" .meta)
    child_wt=$(meta_value "$child_meta" worktree)
    child_proj=$(meta_value "$child_meta" project)
    child_kind=$(meta_value "$child_meta" kind)
    [ -n "$child_kind" ] || child_kind=ship
    child_backend=$(fm_backend_of_meta "$child_meta")
    if [ "$child_backend" = orca ]; then
      child_t=$(meta_value "$child_meta" terminal)
    else
      child_t=$(fm_backend_target_of_meta "$child_meta")
    fi
    if [ "$child_backend" = orca ] && [ "$child_kind" != secondmate ]; then
      child_orca_worktree_id=$(require_orca_worktree_id "$child_meta") || return 1
      if [ -n "$child_wt" ] && [ -e "$child_wt" ]; then
        validate_child_worktree_for_removal "$child_wt" "$child_proj" >/dev/null || return 1
      fi
    fi
    if [ -n "$child_t" ]; then
      if [ "$child_backend" = herdr ]; then
        fm_backend_herdr_parse_target "$child_t" || return 1
        if ! teardown_herdr_session_lock_held "$FM_BACKEND_HERDR_SESSION"; then
          echo "error: herdr session presentation lock is not held for child $child_id; retaining that child's durable identity records and stopping forced cleanup" >&2
          return 1
        fi
        fm_backend_herdr_kill_serialized "$FM_BACKEND_HERDR_SESSION" "$FM_BACKEND_HERDR_PANE" 2>/dev/null || true
        if ! fm_backend_herdr_endpoint_confirmed_gone "$child_t"; then
          echo "error: herdr pane $child_t for child $child_id is not confirmed gone; retaining that child's durable identity records and stopping forced cleanup" >&2
          return 1
        fi
      elif [ "$child_backend" = zellij ]; then
        # Zellij titles are scoped by the owning home tag, so forced secondmate
        # cleanup must verify child tabs as that child home, not the parent.
        ( unset FM_ROOT_OVERRIDE; FM_HOME=$home FM_ROOT=$home fm_backend_kill "$child_backend" "$child_t" "$(meta_value "$child_meta" zellij_tab_id)" "fm-$child_id" ) \
          || { endpoint_close_refusal "child $child_id" "$child_backend" "$child_t" 0; return 1; }
      elif [ "$child_backend" = rex ]; then
        child_rex_home=$home
        if [ "$child_kind" = secondmate ]; then
          child_rex_home=$(meta_value "$child_meta" home)
          [ -n "$child_rex_home" ] || child_rex_home=$child_wt
        fi
        ( unset FM_ROOT_OVERRIDE; FM_HOME="$child_rex_home" FM_ROOT="$child_rex_home" STATE="$child_rex_home/state" \
          fm_backend_kill "$child_backend" "$child_t" "" "fm-$child_id" ) \
          || { endpoint_close_refusal "child $child_id" "$child_backend" "$child_t" 0; return 1; }
      else
        fm_backend_kill "$child_backend" "$child_t" "$(meta_value "$child_meta" zellij_tab_id)" "fm-$child_id" \
          || { endpoint_close_refusal "child $child_id" "$child_backend" "$child_t" 0; return 1; }
      fi
    fi
    teardown_export_records "$sub_state" "$child_id" || return 1
    if [ "$child_kind" = secondmate ]; then
      child_home=$(meta_value "$child_meta" home)
      [ -n "$child_home" ] || child_home=$child_wt
      if [ -n "$child_home" ] && [ -d "$child_home" ]; then
        cleanup_firstmate_home_children "$child_home" "$archive_parent/children/$child_id" || return $?
        remove_firstmate_home "$child_home" "child firstmate home" "$child_id" "$child_backend" || return $?
      fi
    elif [ "$child_backend" = orca ]; then
      if [ -n "$child_wt" ] && [ -d "$child_wt" ]; then
        validate_child_worktree_for_removal "$child_wt" "$child_proj" >/dev/null || return 1
        rm -f "$child_wt/.claude/settings.local.json" "$child_wt/.opencode/plugins/fm-turn-end.js" \
          "$child_wt/.opencode/plugins/fm-busy-state.js" \
          "$child_wt/.fm-grok-turnend" "$child_wt/.fm-kimi-turnend"
      fi
      fm_backend_remove_worktree "$child_backend" "$child_orca_worktree_id" || return 1
    elif [ -n "$child_wt" ] && [ -d "$child_wt" ]; then
      # The same ownership determination as the parent's own slot: a child
      # slot reassigned to another task is not this child's to kill, reset,
      # or return, so only its records are cleaned up. The preflight above
      # already named the reassignment on stderr under the same lock.
      child_owner_rc=0
      if fm_treehouse_pool_slot "$child_proj" "$child_wt"; then
        require_owned_worktree_slot_record "$child_id" "$child_wt" 2>/dev/null || child_owner_rc=$?
      fi
      if [ "$child_owner_rc" -eq "$TEARDOWN_SLOT_REASSIGNED_RC" ]; then
        :
      elif [ "$child_owner_rc" -ne 0 ]; then
        require_owned_worktree_slot_record "$child_id" "$child_wt" || return 1
      else
        validate_child_worktree_for_removal "$child_wt" "$child_proj" >/dev/null || return 1
        rm -f "$child_wt/.claude/settings.local.json" "$child_wt/.opencode/plugins/fm-turn-end.js" \
          "$child_wt/.opencode/plugins/fm-busy-state.js" \
          "$child_wt/.fm-grok-turnend" "$child_wt/.fm-kimi-turnend"
        if [ "$child_backend" = t3code ]; then
          "$SCRIPT_DIR/fm-t3code-codex-env.sh" cleanup "$child_wt" || return 1
          git -C "$child_wt" ls-files --error-unmatch CLAUDE.local.md >/dev/null 2>&1 \
            || rm -f "$child_wt/CLAUDE.local.md"
        fi
        if [ -n "$child_proj" ] && [ -d "$child_proj" ] && command -v treehouse >/dev/null 2>&1; then
          teardown_scrub_scratch_copy "$child_wt" || return 1
          child_pool_slot=0
          fm_treehouse_pool_slot "$child_proj" "$child_wt" && child_pool_slot=1
          if teardown_treehouse_return "$child_wt" "$child_proj" "child worktree"; then
            [ "$child_pool_slot" = 0 ] || teardown_note_dirty_return "$child_wt"
            fm_treehouse_slot_owner_release "$child_wt" "$child_id"
          else
            child_return_rc=$?
            if [ "$child_return_rc" -eq "$TEARDOWN_TREEHOUSE_LOCK_REFUSED" ]; then
              return "$child_return_rc"
            fi
            safe_rm_rf_child_worktree "$child_wt" "$child_proj"
          fi
        else
          safe_rm_rf_child_worktree "$child_wt" "$child_proj"
        fi
      fi
    fi
    remove_grok_turnend_auth "$sub_state" "$child_id" || return 1
    remove_kimi_turnend_auth "$sub_state" "$child_id" || return 1
    remove_pr_poll_artifacts "$sub_state" "$child_id" || return 1
    child_busy_gen=$(meta_value "$child_meta" busy_gen)
    if [ -z "$child_busy_gen" ]; then
      child_busy_gen=$(cat "$sub_state/$child_id.busy-gen" 2>/dev/null || true)
    fi
    retire_busy_state "$sub_state" "$child_id" "$child_busy_gen" || return 1
    teardown_retire_status "$sub_state" "$child_id" "$archive_parent/children/$child_id" || return 1
    fm_wake_queue_prune_task "$sub_state" "$child_id" "$child_t" 2>/dev/null || true
    if [ "$child_kind" != secondmate ]; then
      fm_local_run_log_record "$home" "$sub_state" "$child_id" teardown \
        discarded "$(meta_value "$child_meta" pr)" || true
    fi
    fm_backlog_atomic_transition remove "$sub_state/$child_id.meta" "task record" "$sub_state" || return 1
    rm -f "$sub_state/$child_id.turn-ended" "$sub_state/$child_id.progress" \
      "$(fm_wake_signal_seen_path "$sub_state" "$sub_state/$child_id.turn-ended")" \
      "$sub_state/$child_id.pi-ext.ts" "$sub_state/$child_id.omp-ext.ts" \
      "$sub_state/$child_id.grok-turnend-token" "$sub_state/$child_id.kimi-turnend-token" \
      "$sub_state/$child_id.muse-session" "$sub_state/$child_id.muse-session-current" \
      "$sub_state/$child_id.cursor-session" "$sub_state/$child_id.reconcile-nudged" \
      "$sub_state/$child_id.claude-settings.json" "$sub_state/$child_id.devin-config.json" \
      "$sub_state/$child_id.abacusai-settings.json" \
      "$sub_state/$child_id.polytoken-busy.sh" \
      "$sub_state/.$child_id.branch-outcome-index"
    rm -rf "$sub_state/$child_id.kiro-home"
    chmod u+w "$sub_state/$child_id.git-hooks" 2>/dev/null || true
    rm -rf "$sub_state/$child_id.git-hooks" "$sub_state/$child_id.push-guard" \
      "$sub_state/$child_id.cortex-plugin" "$sub_state/$child_id.hermes-hooks" \
      "$sub_state/$child_id.polytoken-config" \
      "$sub_state/$child_id.polytoken-sessions" \
      "$sub_state/$child_id.polytoken-sessions-v1"
  done
}

remove_secondmate_registry_entry() {
  local id=$1 tmp lock rc=0 acquired=0
  [ -f "$SECONDMATE_REG" ] || return 0
  lock=$(secondmate_registry_lock_path "$STATE")
  if [ "$LOCAL_REGISTRY_LOCK" != "$lock" ]; then
    fm_lock_acquire_wait "$lock" || return 1
    acquired=1
  fi
  tmp="$SECONDMATE_REG.tmp.$$"
  grep -vE "^- $id( |$)" "$SECONDMATE_REG" > "$tmp" || true
  mv "$tmp" "$SECONDMATE_REG" || rc=$?
  [ "$acquired" -eq 0 ] || fm_lock_release "$lock"
  return "$rc"
}

require_exclusive_task_worktree_slot || exit 1
require_owned_task_worktree_slot || exit 1

validate_pr_poll_cleanup "$STATE" "$ID" || exit 1

if [ "$KIND" = secondmate ]; then
  LOCAL_REGISTRY_LOCK=$(secondmate_registry_lock_path "$STATE")
  fm_lock_acquire_wait "$LOCAL_REGISTRY_LOCK" || exit 1
  LOCAL_HANDOFF_LOCK="$STATE/.backlog-handoff-$ID.lock"
  fm_lock_acquire_wait "$LOCAL_HANDOFF_LOCK" || exit 1
  [ -n "$HOME_PATH" ] || HOME_PATH=$WT
  handoff_wake_retire_stage_recover "$HOME_PATH" || exit 1
  handoff_wake_retire_validate || exit 1
  pending_replies_recovery_validate initial || exit 1
  validate_firstmate_home_for_removal "$HOME_PATH" "secondmate home" "$ID" >/dev/null || exit 1
  if [ "$FORCE" = "--force" ]; then
    validate_firstmate_home_children_removal "$HOME_PATH" || exit 1
    preflight_descendant_task_locks "$HOME_PATH" || exit 1
    validate_firstmate_home_children_removal "$HOME_PATH" || exit 1
    preflight_descendant_treehouse_slots || exit 1
    if [ "$BACKEND" = herdr ]; then
      teardown_herdr_preflight_target "$T" "$ID" || exit 1
    fi
    preflight_firstmate_home_herdr_children "$HOME_PATH" || exit 1
  fi
fi

if [ "$KIND" = secondmate ] && [ "$FORCE" != "--force" ]; then
  SUB_STATE="$HOME_PATH/state"
  if [ -d "$SUB_STATE" ]; then
    for child_meta in "$SUB_STATE"/*.meta; do
      [ -e "$child_meta" ] || continue
      echo "REFUSED: secondmate $ID still has in-flight work in $SUB_STATE." >&2
      echo "Found $(basename "$child_meta"). Let that home finish or explicitly discard with --force." >&2
      exit 1
    done
  fi
  secondmate_unresolved_pending_replies_refuse || exit 1
fi

if [ "$KIND" = secondmate ]; then
  preflight_firstmate_home_process_event_tree "$HOME_PATH" "secondmate home" || exit 1
fi

if [ "$KIND" = secondmate ] && [ "$FORCE" = "--force" ]; then
  cleanup_firstmate_home_children "$HOME_PATH" || exit $?
fi

if [ "$KIND" = scout ] && [ "$FORCE" != "--force" ] && [ "$KEEP_BRANCH" != 1 ]; then
  REPORT="$DATA/$ID/report.md"
  if [ ! -f "$REPORT" ]; then
    echo "REFUSED: scout task $ID has no report at $REPORT." >&2
    echo "The report is the work product. Have the crewmate write it, or use --force after explicit discard approval." >&2
    exit 1
  fi
  if ! FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" \
      FM_CONFIG_OVERRIDE="$CONFIG" "$SCRIPT_DIR/fm-captain-hold.sh" verify "$ID" >/dev/null; then
    echo "REFUSED: scout task $ID has not passed the captain-call completion gate." >&2
    echo "Inventory its report and any visual review through bin/fm-captain-hold.sh before teardown." >&2
    exit 1
  fi
fi

require_recorded_pr_merged || exit 1

# A public commitment is not kept until its final reply lands in the ORIGINAL
# thread, and this cleanup removes the task records that make the promise
# reconcilable. Refuse while this home still owes a public reply for exactly this
# work. Both gates live in bin/fm-public-followup-lib.sh, so a home that never
# opted into the myfirstmate relay runs one [ -f ] test and nothing else here.
if [ "$FORCE" != "--force" ] && [ "$PUBLIC_FOLLOWUP_PARENT_UNRESOLVED" = 1 ]; then
  echo "REFUSED: cannot resolve the primary home for marked secondmate $SECOND_MATE_ID; refusing cleanup without its durable parent binding." >&2
  exit 1
fi
if [ "$FORCE" != "--force" ] \
  && [ -n "$PUBLIC_FOLLOWUP_STATE" ] \
  && [ "$PUBLIC_FOLLOWUP_RELAY_ACTIVE" = 1 ] \
  && fm_pf_has_registrations "$PUBLIC_FOLLOWUP_STATE"; then
  if ! PUBLIC_FOLLOWUP_BLOCKING=$(FM_HOME="$PUBLIC_FOLLOWUP_HOME" FM_STATE_OVERRIDE="$PUBLIC_FOLLOWUP_STATE" \
      "$SCRIPT_DIR/fm-public-followup.sh" guard-work "$PUBLIC_FOLLOWUP_WORK_HOME" "$ID" 2>/dev/null); then
    echo "REFUSED: task $ID still owes a public reply through the myfirstmate relay." >&2
    printf '%s\n' "$PUBLIC_FOLLOWUP_BLOCKING" >&2
    echo "Deliver it with bin/fm-public-followup.sh deliver <obligation-id>, waive it with bin/fm-tasks-axi.sh public-followup waive, or use --force after explicit discard approval." >&2
    exit 1
  fi
fi

# Non-blocking: a delivered public loop is not a teardown refusal (guard-work
# already passed), but tearing down a ship whose PR merged while a loop is still
# open with nothing owed is the moment the drop is detectable.
if [ "$KIND" = ship ] && [ -n "$PR_URL" ] \
    && [ -n "$PUBLIC_FOLLOWUP_STATE" ] \
    && [ "${PUBLIC_FOLLOWUP_RELAY_ACTIVE:-0}" = 1 ] \
    && fm_pf_has_delivered_open_loops "$PUBLIC_FOLLOWUP_STATE"; then
  echo "warning: an open public loop with nothing owed is still recorded in the consent-holding home while cleaning up ship task $ID. Hand it on with bin/fm-public-followup.sh rechain or close it with retire --reason." >&2
fi

# Non-blocking: the legacy Relay link is not guarded as a refusal.
X_REQUEST=$(grep '^x_request=' "$META" 2>/dev/null | tail -1 | cut -d= -f2- || true)
if [ -n "$X_REQUEST" ]; then
  echo "warning: task $ID still carries an unreconciled Relay request link ($X_REQUEST) on its task record." >&2
fi

if [ "$KEEP_BRANCH" = 1 ]; then
  keep_branch_load_resume_state || exit 1
  require_no_pending_review_for_keep_branch || exit 1
  require_no_open_decision_for_keep_branch || exit 1
  require_no_live_worker_for_keep_branch || exit 1
fi

if [ "$BACKEND" = orca ] && [ "$KIND" != scout ] && [ "$KIND" != secondmate ] && [ "$FORCE" != "--force" ]; then
  if [ "$KEEP_BRANCH" = 1 ] && [ "$KEEP_BRANCH_RESUME" = 1 ] \
     && { [ "$KEEP_BRANCH_RESUME_COPY_RELEASED" = 1 ] || [ ! -d "$WT" ]; }; then
    :
  else
    if ! inspectable_git_worktree "$WT"; then
      echo "REFUSED: Orca ship task $ID has no inspectable git worktree at ${WT:-<missing>}." >&2
      echo "Cannot verify dirty or unlanded work; restore the worktree path or get explicit OK to discard, then --force." >&2
      exit 1
    fi
    require_orca_worktree_path_match "$ORCA_WORKTREE_ID" "$WT" || exit 1
    ORCA_PATH_MATCH_VERIFIED=1
  fi
fi

if [ "$KEEP_BRANCH" = 1 ]; then
  if validate_keep_branch_worktree_safety; then
    :
  else
    safety_rc=$?
    if [ "$safety_rc" -eq "$TEARDOWN_WORKTREE_SAFETY_LOCK_BLOCKED" ]; then
      cleanup_stale_lock_for_safety_check "$WT" || exit 1
      validate_keep_branch_worktree_safety || exit 1
    else
      exit 1
    fi
  fi
  require_no_running_validation_for_keep_branch || exit 1
elif teardown_owns_worktree && [ -d "$WT" ] && [ "$FORCE" != "--force" ]; then
  if [ "$KIND" = scout ]; then
    scout_plan_commit_preservation || exit 1
  elif validate_worktree_teardown_safety; then
    :
  else
    safety_rc=$?
    if [ "$safety_rc" -eq "$TEARDOWN_WORKTREE_SAFETY_LOCK_BLOCKED" ]; then
      cleanup_stale_lock_for_safety_check "$WT" || exit 1
      validate_worktree_teardown_safety || exit 1
    else
      exit 1
    fi
  fi
fi

# A Herdr close may reposition shared workspace order, so the whole
# destructive sequence below (pane close, worktree return, record removal)
# runs under the named-session presentation lock, acquired BEFORE anything is
# returned or erased: a contended lock refuses here while the isolated copy,
# every durable record, and the endpoint are all still intact for a plain
# rerun. An unresolvable lock path (for example an unreachable server) also
# refuses before any destructive step.
TEARDOWN_HERDR_SESSION=
TEARDOWN_HERDR_PANE=
if [ "$BACKEND" = herdr ]; then
  teardown_herdr_preflight_target "$T" "$ID" || exit 1
  fm_backend_herdr_parse_target "$T" || exit 1
  TEARDOWN_HERDR_SESSION=$FM_BACKEND_HERDR_SESSION
  TEARDOWN_HERDR_PANE=$FM_BACKEND_HERDR_PANE
fi

BACKLOG_CLOSED=0
BACKLOG_TRANSITION=$TEARDOWN_BACKLOG_TRANSITION
KEEP_BRANCH_PARK_EXTRA_ARGS=()
if [ "$KEEP_BRANCH" = 1 ]; then
  if [ "$KEEP_BRANCH_CREATE_BACKLOG" = 1 ]; then
    KEEP_BRANCH_PARK_EXTRA_ARGS+=(--create-kind "$KIND")
    if [ -n "$PROJ" ]; then
      KEEP_BRANCH_CREATE_REPO=$(basename "${PROJ%/}")
      case "$KEEP_BRANCH_CREATE_REPO" in
        ''|.|..|-*|*/*|*[[:space:]]*) KEEP_BRANCH_CREATE_REPO= ;;
        *) KEEP_BRANCH_PARK_EXTRA_ARGS+=(--create-repo "$KEEP_BRANCH_CREATE_REPO") ;;
      esac
    fi
  fi
  [ -z "$KEEP_BRANCH_UNTIL" ] || KEEP_BRANCH_PARK_EXTRA_ARGS+=(--until "$KEEP_BRANCH_UNTIL")
  if [ "$TEARDOWN_BACKLOG_APPLIES" = 1 ]; then
    KEEP_BRANCH_RESUME_NOTE="$(fm_backlog_data_relative "$DATA" 2>/dev/null || printf 'data')/$ID/resume.md"
    KEEP_BRANCH_PARK_EXTRA_ARGS+=(--resume-note "$KEEP_BRANCH_RESUME_NOTE")
  fi
fi
BACKLOG_TRANSITION_FLAGS=()
case "$BACKLOG_TRANSITION" in
  retain) BACKLOG_TRANSITION_FLAGS=(--retain) ;;
  park) BACKLOG_TRANSITION_FLAGS=(--park "$KEEP_BRANCH_NAME" "$KEEP_BRANCH_HEAD" "$KEEP_BRANCH_STORED_REASON" "$KEEP_BRANCH_SKIP_WORKTREE_RETURN" "${KEEP_BRANCH_PARK_EXTRA_ARGS[@]+"${KEEP_BRANCH_PARK_EXTRA_ARGS[@]}"}") ;;
esac
BACKLOG_SKIP_REASON=
if [ "$TEARDOWN_BACKLOG_APPLIES" = 1 ]; then
  backlog_done_args || {
    echo "error: the pending backlog $BACKLOG_TRANSITION for $ID is not replayable; refusing destructive teardown" >&2
    exit 1
  }
fi

# The initial landed/discard-work checks above have passed (or --force skipped
# them). Fix 1 and Fix 2 (see script header) run here, unconditionally on
# --force, and before branch deletion or worktree return - a still-parked run or a
# leaked process can own live work in this exact worktree. Not for
# kind=secondmate: a secondmate home's own runtime lifecycle is owned by the
# dedicated process-event and firstmate-home removal machinery further below,
# not by task-worktree cleanup. Under --keep-branch, any active or gate-parked
# validation has already caused a refusal above and is never aborted here.
if [ "$KIND" != secondmate ] && [ "$KEEP_BRANCH" != 1 ] && teardown_owns_worktree; then
  conclude_task_no_mistakes_run "$WT"
fi

# A Herdr pane's top-level shell lives in its leased copy, so the reap and the
# Treehouse return below would end it and Herdr would remove the pane outside
# the locked, focus-preserving close. Herdr therefore closes its exact pane here,
# before anything ends processes in the copy.
HERDR_PRESENTATION_JOURNAL="$STATE/$ID.herdr-presentation"
# teardown_herdr_journal_orphaned: true when the task's own journal names
# nothing the session-start sweep could still close - a version 1 attempt whose
# token-bearing projected workspace is confirmed gone, or a version 2 binding of
# exactly the recorded pane this teardown proves gone. Unreadable, malformed, or
# otherwise-bound journals, and a version 1 workspace still present or
# unreadable, are not orphans.
teardown_herdr_journal_orphaned() {
  fm_backend_source herdr || return 1
  fm_backend_herdr_projection_journal_snapshot "$HERDR_PRESENTATION_JOURNAL" "$ID" || return 1
  if [ "$FM_BACKEND_HERDR_JOURNAL_VERSION" = 1 ]; then
    fm_backend_herdr_projection_token_workspace_gone \
      "$TEARDOWN_HERDR_SESSION" "$HERDR_PRESENTATION_JOURNAL" "$ID"
  else
    [ "$FM_BACKEND_HERDR_JOURNAL_SESSION:$FM_BACKEND_HERDR_JOURNAL_PANE_ID" = "$T" ]
  fi
}
HERDR_PRESENTATION_RETIRE_CANDIDATE=0
HERDR_PRESENTATION_SESSION=
HERDR_PRESENTATION_PANE=
if [ "$BACKEND" = herdr ] \
   && { [ -e "$HERDR_PRESENTATION_JOURNAL" ] || [ -L "$HERDR_PRESENTATION_JOURNAL" ]; }; then
  fm_backend_source herdr || true
  HERDR_PRESENTATION_SESSION=$(meta_value "$META" herdr_session)
  HERDR_PRESENTATION_WORKSPACE=$(meta_value "$META" herdr_workspace_id)
  HERDR_PRESENTATION_PANE=$(meta_value "$META" herdr_pane_id)
  if [ -n "$HERDR_PRESENTATION_SESSION" ] \
     && [ -n "$HERDR_PRESENTATION_WORKSPACE" ] \
     && [ -n "$HERDR_PRESENTATION_PANE" ] \
     && [ "$T" = "$HERDR_PRESENTATION_SESSION:$HERDR_PRESENTATION_PANE" ] \
     && fm_backend_herdr_projection_endpoint_matches_journal \
       "$HERDR_PRESENTATION_SESSION" "$HERDR_PRESENTATION_WORKSPACE" \
       "$HERDR_PRESENTATION_JOURNAL" "$ID"; then
    HERDR_PRESENTATION_RETIRE_CANDIDATE=1
  fi
fi

if [ "$HERDR_PRESENTATION_RETIRE_CANDIDATE" = 1 ]; then
  # The presentation lock was acquired above, before any destructive step; a
  # contended lock already refused this teardown while everything was intact.
  if teardown_herdr_session_lock_held "$HERDR_PRESENTATION_SESSION"; then
    # stderr is deliberately NOT discarded here. This is the highest-frequency
    # projected-close call site, and the helper's only stderr output is a real
    # warning - unverifiable workspace.move support, a refused focus-unsafe
    # close, an unconfirmed repositioned-workspace removal, or a failed exact
    # restore.
    # Swallowing them left a wrong active workspace with no operator-visible
    # signal at all. The close stays non-fatal exactly as before: the presence
    # gate below is what decides whether any durable record may be removed.
    fm_backend_herdr_projection_close_pane_focus_preserving \
      "$HERDR_PRESENTATION_SESSION" "$HERDR_PRESENTATION_PANE" || true
  else
    echo "warning: herdr presentation focus lock unavailable; refusing a concurrent focus-unsafe pane close" >&2
  fi
elif [ "$BACKEND" = herdr ]; then
  if teardown_herdr_session_lock_held "$TEARDOWN_HERDR_SESSION"; then
    fm_backend_herdr_kill_serialized "$TEARDOWN_HERDR_SESSION" "$TEARDOWN_HERDR_PANE" 2>/dev/null || true
  else
    echo "warning: herdr session presentation lock path is unavailable; skipping the pane close rather than closing unlocked" >&2
  fi
fi

if [ "$HERDR_PRESENTATION_RETIRE_CANDIDATE" = 1 ]; then
  if [ "$(fm_backend_herdr_pane_agent_state "$HERDR_PRESENTATION_SESSION" "$HERDR_PRESENTATION_PANE")" = dead ]; then
    rm -f "$HERDR_PRESENTATION_JOURNAL"
  else
    echo "warning: exact herdr task-pane close could not be confirmed for $ID; retaining the presentation journal and attempting no workspace cleanup" >&2
  fi
elif [ "$BACKEND" = herdr ] \
     && { [ -e "$HERDR_PRESENTATION_JOURNAL" ] || [ -L "$HERDR_PRESENTATION_JOURNAL" ]; }; then
  echo "warning: herdr presentation journal for $ID was not retired by its close; no workspace cleanup was attempted" >&2
fi
# A refused or skipped Herdr close must stop before the reaper or Treehouse
# return can end the pane shell in the task copy. Confirm the exact pane is gone
# while the copy and every durable record are still intact.
if [ "$BACKEND" = herdr ]; then
  fm_backend_source herdr || true
  if ! declare -F fm_backend_herdr_endpoint_confirmed_gone >/dev/null 2>&1; then
    echo "error: herdr endpoint confirmation is unavailable for $ID; retaining every durable task record" >&2
    exit 1
  fi
  if ! fm_backend_herdr_endpoint_confirmed_gone "$T"; then
    echo "error: herdr pane $T for $ID is not confirmed gone after its close was refused, skipped, or failed; retaining every durable task record - rerun teardown once the close can run under the session lock" >&2
    exit 1
  fi
fi

# Close a kept hc terminal before reaping processes in its worktree or
# recording a pending backlog close. On refusal, the reaper must leave the
# terminal alone and the lease must stay held, even under --force.
# See tests/fm-teardown-endpoint-safety.test.sh for the mismatched-label case.
HC_KEEP_CLOSED=0
if [ "$BACKEND" = hc ] && [ "$TEARDOWN_WINDOWLESS" != 1 ] &&
   [ "$(meta_value "$META" hc_keep)" = 1 ]; then
  fm_backend_kill hc "$T" "" "fm-$ID" \
    || { endpoint_close_refusal "$ID" hc "$T" 0; exit 1; }
  HC_KEEP_CLOSED=1
fi

if [ "$KIND" != secondmate ] && [ "$KEEP_BRANCH_SKIP_WORKTREE_RETURN" != 1 ] && teardown_owns_worktree; then
  reap_task_worktree_processes worktree "$WT" "$TASK_TMP"
elif [ "$KIND" != secondmate ]; then
  reap_task_worktree_processes tasktmp "$TASK_TMP"
fi

# A worker can write after the first proof, including while its run is concluded
# or its processes exit. Inspect the stopped copy before dropping its branch or
# returning it on either backend path.
if [ "$KEEP_BRANCH" = 1 ]; then
  validate_keep_branch_worktree_safety || exit 1
  require_no_running_validation_for_keep_branch || exit 1
  if [ "$KEEP_BRANCH_NAME" != "-" ]; then
    keep_branch_ensure_saved_in_proj "$KEEP_BRANCH_NAME" "$KEEP_BRANCH_HEAD" "$KEEP_BRANCH_NEEDS_CREATE" || exit 1
  fi
  BACKLOG_TRANSITION_FLAGS=(--park "$KEEP_BRANCH_NAME" "$KEEP_BRANCH_HEAD" "$KEEP_BRANCH_STORED_REASON" "$KEEP_BRANCH_SKIP_WORKTREE_RETURN" "${KEEP_BRANCH_PARK_EXTRA_ARGS[@]+"${KEEP_BRANCH_PARK_EXTRA_ARGS[@]}"}")
elif teardown_owns_worktree && [ -d "$WT" ] && [ "$FORCE" != "--force" ]; then
  if [ "$KIND" = scout ]; then
    scout_plan_commit_preservation || exit 1
    if [ -n "$SCOUT_SAVED_BRANCH" ]; then
      keep_branch_ensure_saved_in_proj "$SCOUT_SAVED_BRANCH" "$SCOUT_SAVED_HEAD" "$SCOUT_SAVED_NEEDS_CREATE" || exit 1
    fi
  else
    validate_worktree_teardown_safety || exit 1
  fi
fi

if [ "$TEARDOWN_BACKLOG_APPLIES" = 1 ]; then
# Roll the accepted legacy incarnation's stamp back to the record's exact
# pre-stamp bytes. Uses perl - already in the teardown lifecycle's curated PATH
# (truncate is not, and is absent on stock macOS) - and verifies the restored
# size before reporting success, so a rollback that cannot be proven complete
# is reported as not rolled back.
teardown_legacy_stamp_rollback() {
  [ "$TEARDOWN_LEGACY_PRESTAMP_SIZE" -gt 0 ] 2>/dev/null || return 1
  perl -e 'truncate($ARGV[0], $ARGV[1]) or exit 1' -- \
    "$META" "$TEARDOWN_LEGACY_PRESTAMP_SIZE" || return 1
  [ "$(wc -c < "$META" | tr -d ' ')" = "$TEARDOWN_LEGACY_PRESTAMP_SIZE" ]
}

  # The accepted legacy incarnation is stamped under the meta lock already
  # held, right before the close marker binds to it: every refusal above leaves
  # the record byte-identical, and every later replay reads the same stamped
  # token the marker carries. A failed close-marker write rolls the stamp back
  # to the record's pre-stamp bytes, so a retried teardown re-runs the
  # dead-or-agent-less endpoint gate instead of sailing past it on a stamp the
  # abandoned attempt left behind.
  if [ "$TEARDOWN_LEGACY_ACCEPTED" = 1 ] && [ -z "$TEARDOWN_LEGACY_RETAINED_STAMP" ]; then
    TEARDOWN_LEGACY_PRESTAMP_SIZE=$(wc -c < "$META" | tr -d ' ')
    TEARDOWN_LEGACY_STAMP_FAILED=
    if [ -s "$META" ] && [ -n "$(tail -c 1 -- "$META" 2>/dev/null)" ]; then
      printf '\n' >> "$META" || TEARDOWN_LEGACY_STAMP_FAILED=newline
    fi
    if [ -z "$TEARDOWN_LEGACY_STAMP_FAILED" ]; then
      printf 'spawn_gen=%s\n' "$TEARDOWN_META_SPAWN_GEN" >> "$META" \
        || TEARDOWN_LEGACY_STAMP_FAILED=append
    fi
    if [ -z "$TEARDOWN_LEGACY_STAMP_FAILED" ] \
       && ! fm_backlog_meta_spawn_gen "$META" "$STATE"; then
      TEARDOWN_LEGACY_STAMP_FAILED=validate
    fi
    if [ -n "$TEARDOWN_LEGACY_STAMP_FAILED" ]; then
      teardown_legacy_stamp_rollback \
        || echo "error: the legacy incarnation stamp on $ID's record could not be rolled back; re-run teardown with --legacy-record after reconciling its endpoint" >&2
      if [ "$TEARDOWN_LEGACY_STAMP_FAILED" = validate ]; then
        echo "error: the stamped legacy incarnation does not validate for $ID ($FM_BACKLOG_TRANSITION_ERROR); refusing destructive teardown" >&2
      else
        echo "error: could not stamp the accepted legacy incarnation into task $ID's record; refusing destructive teardown" >&2
      fi
      exit 1
    fi
  fi
  BACKLOG_CLOSED=1
  META_SPAWN_GEN=$TEARDOWN_META_SPAWN_GEN
  if ! fm_backlog_close_marker_write "$STATE" "$ID" "$DATA" "$META_SPAWN_GEN" \
      "${BACKLOG_TRANSITION_FLAGS[@]+"${BACKLOG_TRANSITION_FLAGS[@]}"}" \
      "${BACKLOG_DONE_ARGS[@]+"${BACKLOG_DONE_ARGS[@]}"}"; then
    if [ "$TEARDOWN_LEGACY_ACCEPTED" = 1 ] && [ -z "$TEARDOWN_LEGACY_RETAINED_STAMP" ] \
       && teardown_legacy_stamp_rollback; then
      echo "error: the pending backlog $BACKLOG_TRANSITION for $ID could not be recorded ($FM_BACKLOG_TRANSITION_ERROR); the accepted legacy incarnation was rolled back, retaining every durable task record" >&2
    else
      echo "error: the pending backlog $BACKLOG_TRANSITION for $ID could not be recorded ($FM_BACKLOG_TRANSITION_ERROR); retaining every durable task record" >&2
      if [ "$TEARDOWN_LEGACY_ACCEPTED" = 1 ] && [ -z "$TEARDOWN_LEGACY_RETAINED_STAMP" ]; then
        echo "error: the legacy incarnation stamp on $ID's record could not be rolled back; re-run teardown with --legacy-record after reconciling its endpoint" >&2
      fi
    fi
    exit 1
  fi
else
  if [ "$KEEP_BRANCH" = 1 ]; then
    keep_branch_write_resume_state "$KEEP_BRANCH_SKIP_WORKTREE_RETURN" || {
      echo "error: could not record keep-branch resume state for $ID; retaining every durable task record" >&2
      exit 1
    }
  fi
  if [ "$CLEANUP_RECOVERY" = orca ]; then
    BACKLOG_SKIP_REASON="Orca cleanup recovery is not a launched backlog worker"
  else
    BACKLOG_SKIP_REASON=$TEARDOWN_BACKLOG_SKIP_REASON
  fi
fi

if [ "$KIND" = ship ] && teardown_owns_worktree && [ -e "$CONFIG/pipeline-spend" ]; then
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" FM_CONFIG_OVERRIDE="$CONFIG" \
    "$SCRIPT_DIR/fm-pipeline-spend.sh" record "$ID" >/dev/null \
    || echo "warning: could not record $ID's no-mistakes pipeline spend; cleanup continues" >&2
fi

# Fix 3 (see script header): sweep remote job workers abandoned by an already
# pruned code root. Best effort - a sweep failure never blocks this teardown.
"$SCRIPT_DIR/fm-remote-job-reap-orphans.sh" >&2 || true

# A t3code thread is stopped and archived BEFORE its slot goes back to the pool
# or, for a secondmate, before its home is removed: a live thread whose
# worktreePath disappears re-creates it on the next turn, so returning the slot
# first would hand T3 a path another task may take, and the archived transcript
# is the only record of a secondmate once its home is gone. The kill is
# idempotent (an archived or deleted thread is already the end state), so a
# re-run after a failed return converges; an unreachable server refuses rather
# than returning a slot a live thread still points at. The secondmate's fm-
# T3 project is deliberately left in place: project.delete refuses while the
# archived thread exists and would take that transcript with it under force.
if [ "$BACKEND" = t3code ]; then
  fm_backend_kill t3code "$T" || {
    echo "error: could not stop and archive T3 thread $T for $ID; start T3 Code (or archive the thread there) and re-run teardown" >&2
    endpoint_close_refusal "$ID" t3code "$T" 0 || exit 1
  }
fi
# Best-effort: drop the local task branch so the shared repo does not accumulate
# refs, except under --keep-branch where the proved branch is retained and HEAD
# is detached without deleting it.
if [ "$BACKEND" = orca ] && [ "$KIND" != secondmate ]; then
  if [ "$KEEP_BRANCH_SKIP_WORKTREE_RETURN" != 1 ]; then
    if [ "$ORCA_PATH_MATCH_VERIFIED" != 1 ]; then
      require_orca_worktree_path_match_if_present "$ORCA_WORKTREE_ID" "$WT" || exit 1
      ORCA_PATH_MATCH_VERIFIED=1
    fi
    if [ -d "$WT" ]; then
      branch=$(git -C "$WT" rev-parse --abbrev-ref HEAD 2>/dev/null || echo HEAD)
      if [ "$KEEP_BRANCH" = 1 ] || { [ -n "$SCOUT_SAVED_BRANCH" ] && [ "$branch" = "$SCOUT_SAVED_BRANCH" ]; }; then
        if [ "$branch" != "HEAD" ]; then
          git -C "$WT" checkout --detach -q 2>/dev/null || {
            echo "error: could not detach worktree $WT before removal; preserving branch ${KEEP_BRANCH_NAME:-$SCOUT_SAVED_BRANCH} and task records" >&2
            exit 1
          }
        fi
      elif [ "$branch" != "HEAD" ]; then
        if git -C "$WT" checkout --detach -q 2>/dev/null; then
          git -C "$WT" branch -D "$branch" >/dev/null 2>&1 || true
        fi
      fi
      rm -f "$WT/.claude/settings.local.json" "$WT/.opencode/plugins/fm-turn-end.js" \
        "$WT/.opencode/plugins/fm-busy-state.js" \
        "$WT/.fm-grok-turnend" "$WT/.fm-kimi-turnend"
      remove_harness_worktree_wiring "$WT"
    fi
  fi
  if [ -n "$T_ORCA" ]; then
    fm_backend_kill "$BACKEND" "$T" "$(meta_value "$META" zellij_tab_id)" "fm-$ID" \
      || { endpoint_close_refusal "$ID" "$BACKEND" "$T" 0; exit 1; }
  fi
  if [ "$KEEP_BRANCH_SKIP_WORKTREE_RETURN" != 1 ]; then
    fm_backend_remove_worktree "$BACKEND" "$ORCA_WORKTREE_ID"
    if [ "$KEEP_BRANCH" = 1 ]; then
      if [ "$KEEP_BRANCH_NAME" != "-" ]; then
        keep_branch_survives_in_proj "$KEEP_BRANCH_NAME" "$KEEP_BRANCH_HEAD" || {
          echo "error: retained branch $KEEP_BRANCH_NAME could not be re-verified in $PROJ after Orca worktree removal" >&2
          exit 1
        }
      fi
      if [ "$BACKLOG_CLOSED" = 1 ]; then
        BACKLOG_CLOSE_MARKER=$(fm_backlog_close_marker_path "$STATE" "$ID") || exit 1
        fm_backlog_close_marker_mark_copy_released "$STATE" "$BACKLOG_CLOSE_MARKER" \
          "$ID" "$DATA" "$META_SPAWN_GEN" "$KEEP_BRANCH_NAME" "$KEEP_BRANCH_HEAD" \
          "$KEEP_BRANCH_STORED_REASON" "${KEEP_BRANCH_PARK_EXTRA_ARGS[@]+"${KEEP_BRANCH_PARK_EXTRA_ARGS[@]}"}" \
          "${BACKLOG_DONE_ARGS[@]+"${BACKLOG_DONE_ARGS[@]}"}" || exit 1
      else
        keep_branch_write_resume_state 1 || exit 1
      fi
    elif [ -n "$SCOUT_SAVED_BRANCH" ]; then
      keep_branch_survives_in_proj "$SCOUT_SAVED_BRANCH" "$SCOUT_SAVED_HEAD" || {
        echo "error: saved scout branch $SCOUT_SAVED_BRANCH could not be re-verified in $PROJ after Orca worktree removal" >&2
        exit 1
      }
    fi
  fi
elif [ "$KIND" != secondmate ] && [ "$KEEP_BRANCH_SKIP_WORKTREE_RETURN" = 1 ]; then
  :
elif [ "$KIND" != secondmate ] && ! teardown_owns_worktree; then
  :
elif [ -d "$WT" ] && [ "$KIND" != secondmate ]; then
  branch=$(git -C "$WT" rev-parse --abbrev-ref HEAD 2>/dev/null || echo HEAD)
  if [ "$KEEP_BRANCH" = 1 ] || { [ -n "$SCOUT_SAVED_BRANCH" ] && [ "$branch" = "$SCOUT_SAVED_BRANCH" ]; }; then
    if [ "$branch" != "HEAD" ]; then
      git -C "$WT" checkout --detach -q 2>/dev/null || {
        echo "error: could not detach worktree $WT before return; preserving branch ${KEEP_BRANCH_NAME:-$SCOUT_SAVED_BRANCH} and task records" >&2
        exit 1
      }
    fi
  elif [ "$branch" != "HEAD" ]; then
    if git -C "$WT" checkout --detach -q 2>/dev/null; then
      git -C "$WT" branch -D "$branch" >/dev/null 2>&1 || true
    fi
  fi
  # Remove our hook and environment files so a reused pool worktree cannot fire
  # signals for a dead task or hand a t3code env block or channel statement to
  # its next holder.
  rm -f "$WT/.claude/settings.local.json" "$WT/.opencode/plugins/fm-turn-end.js" \
    "$WT/.opencode/plugins/fm-busy-state.js" \
    "$WT/.fm-grok-turnend" "$WT/.fm-kimi-turnend"
  remove_harness_worktree_wiring "$WT"
  if [ "$BACKEND" = t3code ]; then
    "$SCRIPT_DIR/fm-t3code-codex-env.sh" cleanup "$WT" || exit 1
    git -C "$WT" ls-files --error-unmatch CLAUDE.local.md >/dev/null 2>&1 || rm -f "$WT/CLAUDE.local.md"
  fi
  # Kills remaining processes in the worktree (including the agent), resets, returns
  # to pool. treehouse resolves the pool from the working directory, so run it from
  # the project. teardown_treehouse_return tolerates transient and stale git locks
  # left by a killed crew process; see the script header for retry and stale-lock proof.
  post_lock_cleanup_check=
  if [ "$KEEP_BRANCH" = 1 ]; then
    post_lock_cleanup_check=validate_keep_branch_post_lock_safety
  elif [ "$FORCE" != "--force" ] && [ "$KIND" != scout ] && [ "$KIND" != secondmate ]; then
    post_lock_cleanup_check=validate_worktree_teardown_safety
  fi
  if { [ "$KIND" = scout ] && [ "$KEEP_BRANCH" != 1 ]; } || [ "$FORCE" = "--force" ]; then
    teardown_scrub_scratch_copy "$WT" || exit 1
  fi
  wt_pool_slot=0
  fm_treehouse_pool_slot "$PROJ" "$WT" && wt_pool_slot=1
  teardown_treehouse_return "$WT" "$PROJ" "worktree" "$post_lock_cleanup_check" || {
    echo "error: treehouse return failed for worktree $WT; teardown aborted" >&2
    exit 1
  }
  if [ "$KEEP_BRANCH" = 1 ]; then
    if [ "$KEEP_BRANCH_NAME" != "-" ]; then
      keep_branch_survives_in_proj "$KEEP_BRANCH_NAME" "$KEEP_BRANCH_HEAD" || {
        echo "error: retained branch $KEEP_BRANCH_NAME could not be re-verified in $PROJ after worktree return" >&2
        exit 1
      }
    fi
    if [ "$BACKLOG_CLOSED" = 1 ]; then
      BACKLOG_CLOSE_MARKER=$(fm_backlog_close_marker_path "$STATE" "$ID") || exit 1
      fm_backlog_close_marker_mark_copy_released "$STATE" "$BACKLOG_CLOSE_MARKER" \
        "$ID" "$DATA" "$META_SPAWN_GEN" "$KEEP_BRANCH_NAME" "$KEEP_BRANCH_HEAD" \
        "$KEEP_BRANCH_STORED_REASON" "${KEEP_BRANCH_PARK_EXTRA_ARGS[@]+"${KEEP_BRANCH_PARK_EXTRA_ARGS[@]}"}" \
        "${BACKLOG_DONE_ARGS[@]+"${BACKLOG_DONE_ARGS[@]}"}" || exit 1
    else
      keep_branch_write_resume_state 1 || exit 1
    fi
  elif [ -n "$SCOUT_SAVED_BRANCH" ]; then
    keep_branch_survives_in_proj "$SCOUT_SAVED_BRANCH" "$SCOUT_SAVED_HEAD" || {
      echo "error: saved scout branch $SCOUT_SAVED_BRANCH could not be re-verified in $PROJ after worktree return" >&2
      exit 1
    }
  fi
  # The slot is back in the pool, so this task's claim on it is spent. Dropping
  # it here - and only after a return that succeeded - keeps a returned slot
  # unclaimed until its next holder claims it, and leaves the claim in place
  # whenever the return did not actually happen.
  fm_treehouse_slot_owner_release "$WT" "$ID"
  if [ "$wt_pool_slot" = 1 ]; then
    teardown_note_dirty_return "$WT"
    teardown_destroy_pool_slot "$WT" "$PROJ" "worktree"
  fi
fi

if [ "$BACKEND" = rex ] && [ "$KIND" = secondmate ] && [ "$TEARDOWN_WINDOWLESS" != 1 ]; then
  ( unset FM_ROOT_OVERRIDE; FM_HOME="$HOME_PATH" FM_ROOT="$HOME_PATH" STATE="$HOME_PATH/state" \
    fm_backend_kill "$BACKEND" "$T" "" "fm-$ID" ) \
    || endpoint_close_refusal "$ID" "$BACKEND" "$T" 1 || exit 1
elif [ "$BACKEND" != orca ] && [ "$BACKEND" != t3code ] && [ "$BACKEND" != herdr ] &&
     [ "$TEARDOWN_WINDOWLESS" != 1 ] && [ "$HC_KEEP_CLOSED" = 0 ]; then
  # Undo Firstmate's own opt-in Rex attention mark, progress, and tint first
  # (bin/fm-rex-marks.sh), so a pane the close cannot reach is not left showing
  # a stale request. A task with no cached record costs nothing.
  if [ "$BACKEND" = rex ] && { [ -e "$STATE/.rex-mark-$ID" ] || [ -e "$STATE/.rex-progress-$ID" ] || [ -e "$STATE/.rex-tint-$ID" ]; }; then
    FM_HOME=$FM_HOME FM_STATE_OVERRIDE=$STATE FM_CONFIG_OVERRIDE=$CONFIG "$SCRIPT_DIR/fm-rex-marks.sh" clear "$ID" >/dev/null 2>&1 || true
  fi
  fm_backend_kill "$BACKEND" "$T" "$(meta_value "$META" zellij_tab_id)" "fm-$ID" \
    || endpoint_close_refusal "$ID" "$BACKEND" "$T" 1 || exit 1
fi
if [ "$KIND" != secondmate ]; then
  if ! FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" \
      "$SCRIPT_DIR/fm-inactive-reconcile.sh" report "$ID"; then
    echo "error: $ID's final outcome has not reached the parent channel; retaining every durable task record so a rerun can retry the delivery" >&2
    exit 1
  fi
fi
teardown_export_records "$STATE" "$ID" || exit 1
if [ "$KIND" = secondmate ]; then
  [ -n "$HOME_PATH" ] || HOME_PATH=$WT
  handoff_wake_retire_stage \
    || { echo "error: receiver wake cleanup could not be staged; preserving the secondmate home and route" >&2; exit 1; }
  pending_replies_recovery_validate recheck \
    || { echo "error: local pending-reply recovery paths changed; preserving the secondmate home and route" >&2; exit 1; }
  if remove_firstmate_home "$HOME_PATH" "secondmate home" "$ID" "$BACKEND"; then
    :
  else
    rc=$?
    handoff_wake_retire_stage_restore \
      || echo "error: receiver wake restoration failed; recovery state remains at $HANDOFF_WAKE_RETIRE_STAGE" >&2
    exit "$rc"
  fi
  handoff_wake_retire_stage_commit \
    || { echo "error: receiver wake cleanup failed; preserving the secondmate route for retry" >&2; exit 1; }
  if [ "$PENDING_REPLIES_DIR_PRESENT" -eq 1 ]; then
    pending_replies_cleanup_for_task "$STATE/pending-replies" "$PENDING_REPLIES_DIR_REAL" \
      || { echo "error: local pending-reply cleanup failed; preserving the secondmate route for retry" >&2; exit 1; }
  fi
  remove_secondmate_registry_entry "$ID"
fi
remove_grok_turnend_auth "$STATE" "$ID" || exit 1
remove_kimi_turnend_auth "$STATE" "$ID" || exit 1
fm_backend_clear_transition "$BACKEND" "$STATE" "$T" || true
# Remove the per-task temp root (/tmp/fm-<id>/, incl. its gotmp/) recorded by spawn.
# Read before the state-file rm below; empty (pre-fix tasks without tasktmp=) is a no-op.
[ -n "$TASK_TMP" ] && rm -rf "$TASK_TMP"
# Retire only this Firstmate home's launch namespace. Its never-reused per-spawn
# files leave the equal task-id namespace of every other home untouched.
teardown_launch_home_token() {
  local home=$1 root hash
  root=$(cd "$home" 2>/dev/null && pwd -P) || root=$home
  if command -v shasum >/dev/null 2>&1; then
    hash=$(printf '%s' "$root" | shasum -a 256 | awk '{print $1}')
  elif command -v sha256sum >/dev/null 2>&1; then
    hash=$(printf '%s' "$root" | sha256sum | awk '{print $1}')
  else
    return 1
  fi
  case "$hash" in
    *[!0-9a-fA-F]*|'') return 1 ;;
  esac
  printf '%s' "$hash"
}
LAUNCH_HOME_TOKEN=$(teardown_launch_home_token "$FM_HOME") || LAUNCH_HOME_TOKEN=
if [ -n "$LAUNCH_HOME_TOKEN" ]; then
  rm -rf "/tmp/fm-$ID+$LAUNCH_HOME_TOKEN"
fi
remove_pr_poll_artifacts "$STATE" "$ID" || exit 1
retire_busy_state "$STATE" "$ID" "$BUSY_GEN" || exit 1
# Opt-in fleet activity ledger (docs/fleet-ledger.md), before the status log is
# retired so its last lines are captured; off costs one file test.
[ ! -e "$CONFIG/fleet-ledger" ] || FM_HOME=$FM_HOME FM_STATE_OVERRIDE=$STATE FM_CONFIG_OVERRIDE=$CONFIG "$SCRIPT_DIR/fm-fleet-ledger.sh" cleaned_up "$ID" || true
# Opt-in Quarterdeck (docs/quarterdeck.md): ask for a re-check of every
# open captain call this task originated; off costs one file test.
if [ -e "$CONFIG/quarterdeck" ] || [ -e "$CONFIG/attention-ledger" ]; then
  FM_HOME=$FM_HOME FM_STATE_OVERRIDE=$STATE FM_DATA_OVERRIDE=$DATA FM_CONFIG_OVERRIDE=$CONFIG "$SCRIPT_DIR/fm-quarterdeck.sh" siblings "$ID" || true
fi
TEARDOWN_LAST_STATUS_LINE=
if [ "$KEEP_BRANCH" = 1 ] && [ -f "$STATE/$ID.status" ] && [ ! -L "$STATE/$ID.status" ]; then
  TEARDOWN_LAST_STATUS_LINE=$(awk 'NF { line = $0 } END { print line }' "$STATE/$ID.status" 2>/dev/null || true)
fi
teardown_retire_status "$STATE" "$ID" "$ID" "$KEEP_BRANCH" || exit 1
if [ "$KEEP_BRANCH" = 1 ]; then
  teardown_write_resume_notes || {
    echo "error: could not write resume notes under $DATA/$ID/resume.md; retaining task record for retry" >&2
    exit 1
  }
fi
fm_wake_queue_prune_task "$STATE" "$ID" "$T" 2>/dev/null || true
rm -f "$STATE/$ID.turn-ended" "$STATE/$ID.progress" \
  "$(fm_wake_signal_seen_path "$STATE" "$STATE/$ID.turn-ended")" \
  "$STATE/$ID.pi-ext.ts" "$STATE/$ID.omp-ext.ts" "$STATE/$ID.grok-turnend-token" \
  "$STATE/$ID.kimi-turnend-token" "$STATE/$ID.muse-session" \
  "$STATE/$ID.muse-session-current" "$STATE/$ID.cursor-session" \
  "$STATE/$ID.control-relaunch" "$STATE/$ID.control-relaunch.meta-prior" \
  "$STATE/$ID.control-relaunch.brief-prior" "$STATE/$ID.control-relaunch.note" \
  "$STATE/$ID.relaunch-place" "$STATE/$ID.relaunch-place.tmp" \
  "$STATE/$ID.control-parked" "$STATE/$ID.reconcile-nudged" "$STATE/$ID.gemini-settings.json" \
  "$STATE/$ID.claude-settings.json" "$STATE/$ID.devin-config.json" \
  "$STATE/$ID.abacusai-settings.json" \
  "$STATE/$ID.polytoken-busy.sh" "$STATE/$ID.pr-register-refused" \
  "$STATE/$ID.idle-exit" "$STATE/.idle-exit-since-$ID" "$STATE/.idle-exit-woke-$ID" \
  "$STATE/$ID.review-park" "$STATE/.review-park-closed-$ID" \
  "$STATE/$ID.pr-register-timed-out" \
  "$STATE/.$ID.branch-outcome-index" "$STATE/.parked-gate-wake-$ID" "$STATE/.local-gate-wake-$ID" \
  "$STATE/.secondmate-relaunch-$ID" "$STATE/.secondmate-relaunch-bound-$ID" \
  "$STATE/$ID.keep-branch-resume" "$STATE/.auto-clear-refused-$ID"
# kiro's per-task home is a directory (its relocated KIRO_HOME holds the hook
# agent config, the trust setting, and this task's sessions), so it needs a
# recursive removal rather than the file rm above.
rm -rf "$STATE/$ID.kiro-home"
# The steering inbox (bin/fm-task-inbox-lib.sh) is runtime state for the
# retired endpoint; teardown only runs after landing is confirmed, so any
# leftover unhandled steer here is moot rather than unlanded work.
# state/<id>.git-hooks is the spawn-owned commit-msg strip directory, left
# read-only by its installer, and state/<id>.push-guard is a forge=external
# task's read-only push guard record (bin/fm-git-push-guard.sh).
chmod u+w "$STATE/$ID.git-hooks" 2>/dev/null || true
# A task's polytoken config dir and sessions roots are directory trees (the
# mirrored worker config and the versioned session tree the launch wrote
# beside its sessions root), so they are removed recursively with the inbox
# and the git-hooks dir rather than the flat file list above.
# state/<id>.cortex-plugin is the per-task Cortex Code plugin directory
# (bin/fm-cortex-plugin.sh) carrying the busy-state hooks.
# Record local-model (pi) worker runs under the task meta lock before the
# steering inbox and state/<id>.meta are deleted (bin/fm-local-run-log-lib.sh).
# Best effort: never blocks or fails cleanup.
if [ "$KIND" != secondmate ]; then
  if [ "$FORCE" = "--force" ]; then
    TEARDOWN_LOCAL_RUN_OUTCOME=discarded
  elif [ "$KEEP_BRANCH" = 1 ]; then
    TEARDOWN_LOCAL_RUN_OUTCOME=parked
  elif [ "$KIND" = scout ]; then
    TEARDOWN_LOCAL_RUN_OUTCOME=completed
  elif [ "${MODE:-}" = local-only ]; then
    TEARDOWN_LOCAL_RUN_OUTCOME=local-main
  elif [ "$PR_MERGE_VERIFIED" = 1 ]; then
    TEARDOWN_LOCAL_RUN_OUTCOME=merged
  else
    TEARDOWN_LOCAL_RUN_OUTCOME=landed
  fi
  fm_local_run_log_record "$FM_HOME" "$STATE" "$ID" teardown \
    "$TEARDOWN_LOCAL_RUN_OUTCOME" "${PR_URL:-}" || true
fi
rm -rf "$STATE/$ID.inbox" "$STATE/$ID.git-hooks" "$STATE/$ID.push-guard" \
  "$STATE/$ID.cortex-plugin" "$STATE/$ID.hermes-hooks" \
  "$STATE/$ID.polytoken-config" \
  "$STATE/$ID.polytoken-sessions" "$STATE/$ID.polytoken-sessions-v1"
# A presentation journal the close path left behind is orphaned once the
# recorded pane is proven gone (the Herdr gate above) unless it still names a
# live projected workspace - a version 2 binding of some other pane, or a
# version 1 attempt whose token-bearing workspace is still present - which the
# session-start sweep alone may judge (header).
if [ -e "$HERDR_PRESENTATION_JOURNAL" ] || [ -L "$HERDR_PRESENTATION_JOURNAL" ]; then
  if teardown_herdr_journal_orphaned; then
    rm -f "$HERDR_PRESENTATION_JOURNAL"
  else
    echo "warning: retaining herdr presentation journal for $ID; it still names a projected workspace the session-start sweep owns, not the closed endpoint" >&2
  fi
fi
# The record is gone, so the backlog must not still show this task in flight
# when teardown reports success. Still under this task's meta lock, so a steer
# racing the same id stays serialized exactly as it was before. A captain-held
# row takes the retain transition here instead of the close: same record, same
# ordering, the row returns to Queued with its deliverable recorded.
if [ "$BACKLOG_CLOSED" = 1 ]; then
  BACKLOG_CLOSE_MARKER=$(fm_backlog_close_marker_path "$STATE" "$ID") || exit 1
  if [ "$BACKLOG_TRANSITION" = park ]; then
    if ! fm_backlog_atomic_transition park "$STATE/$ID.meta" "$BACKLOG_CLOSE_MARKER" \
        "$DATA" "$ID" "$STATE" "$KEEP_BRANCH_NAME" "$KEEP_BRANCH_STORED_REASON" \
        "${KEEP_BRANCH_PARK_EXTRA_ARGS[@]+"${KEEP_BRANCH_PARK_EXTRA_ARGS[@]}"}" \
        "${BACKLOG_DONE_ARGS[@]+"${BACKLOG_DONE_ARGS[@]}"}"; then
      fm_lock_release "$META_LOCK"
      META_LOCK_HELD=0
      echo "error: $ID's endpoint and local copy are cleaned up (branch $KEEP_BRANCH_NAME kept), but its backlog item could not be parked atomically ($FM_BACKLOG_TRANSITION_ERROR); the pending park is recorded and rerunning --keep-branch or the next session start retries it" >&2
      exit 1
    fi
  elif ! fm_backlog_atomic_transition "$BACKLOG_TRANSITION" "$STATE/$ID.meta" "$BACKLOG_CLOSE_MARKER" \
      "$DATA" "$ID" "$STATE" "${BACKLOG_DONE_ARGS[@]+"${BACKLOG_DONE_ARGS[@]}"}"; then
    fm_lock_release "$META_LOCK"
    META_LOCK_HELD=0
    if [ "$BACKLOG_TRANSITION" = retain ]; then
      echo "error: $ID's endpoint and local copy are cleaned up, but its captain-held backlog item could not be returned to Queued atomically ($FM_BACKLOG_TRANSITION_ERROR); the pending retention is recorded and the next session start retries it" >&2
    else
      echo "error: $ID's endpoint and local copy are cleaned up, but its backlog item could not be closed atomically ($FM_BACKLOG_TRANSITION_ERROR); the pending close is recorded and the next session start retries it" >&2
    fi
    exit 1
  fi
elif [ "$KIND" = secondmate ] && [ ! -e "$STATE" ] && [ ! -L "$STATE" ]; then
  # A nested remote retirement can keep its route record inside the home being
  # removed. remove_firstmate_home above already performed that physical
  # deletion; do not turn its confirmed absence into a false cleanup failure.
  :
else
  if ! fm_backlog_atomic_transition remove "$STATE/$ID.meta" "task record" "$STATE"; then
    fm_lock_release "$META_LOCK"
    META_LOCK_HELD=0
    echo "error: $ID's endpoint and local copy are cleaned up, but its task record could not be removed ($FM_BACKLOG_TRANSITION_ERROR)" >&2
    exit 1
  fi
fi
fm_lock_release "$META_LOCK"
META_LOCK_HELD=0
if [ "$KIND" != scout ] && [ "$KIND" != secondmate ] && [ "$MODE" != local-only ]; then
  FM_GUARD_DONE=1 "$FM_ROOT/bin/fm-fleet-sync.sh" "$PROJ" || true
fi
# A secondmate retirement may remove the home containing an overridden control
# state directory. Do not let the side-band refresh recreate that retired home.
if [ -d "$STATE" ]; then
  teardown_refresh_home_summary
fi
if [ "$TEARDOWN_POOL_SLOT_LOST" = 1 ]; then
  echo "teardown $ID finished its cleanup and removed its task record, but a returned pool slot did not come back clean (see the warning above); clear those paths so the pool can reuse the slot" >&2
elif [ "$KEEP_BRANCH" = 1 ]; then
  if [ "$KEEP_BRANCH_NAME" = "-" ]; then
    echo "teardown $ID complete (no branch needed, window ${T:-none}, worktree $WT)"
  else
    echo "teardown $ID complete (kept branch $KEEP_BRANCH_NAME, window ${T:-none}, worktree $WT)"
  fi
elif [ -n "$SCOUT_SAVED_BRANCH" ]; then
  echo "teardown $ID complete (saved scout commits on kept branch $SCOUT_SAVED_BRANCH, window ${T:-none}, worktree $WT)"
elif [ "$TEARDOWN_LEGACY_ACCEPTED" = 1 ]; then
  echo "teardown $ID complete (window ${T:-none}, worktree $WT, legacy record accepted without spawn_gen: endpoint $TEARDOWN_LEGACY_ENDPOINT, incarnation $TEARDOWN_META_SPAWN_GEN)"
elif teardown_owns_worktree; then
  echo "teardown $ID complete (window ${T:-none}, worktree $WT)"
else
  echo "teardown $ID complete (window ${T:-none}; pool slot $WT left to task $TEARDOWN_SLOT_REASSIGNED_TO${TEARDOWN_SLOT_REASSIGNED_HOME:+ (home $TEARDOWN_SLOT_REASSIGNED_HOME)}, which it was reassigned to)"
fi
backlog_refresh_reminder
[ "$TEARDOWN_POOL_SLOT_LOST" = 0 ] || exit "$TEARDOWN_LOST_SLOT_EXIT"
