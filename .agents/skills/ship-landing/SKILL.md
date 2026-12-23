---
name: ship-landing
description: Load when a ship reports a PR or ready branch, when deciding or monitoring landing, and before task cleanup.
user-invocable: false
metadata:
  internal: true
---

# Ship landing

For PR-based ship tasks, the ready signal depends on mode: `no-mistakes` reports `done [at=<epoch>]: PR <url> checks green` after CI is green, while `direct-PR` reports `done [at=<epoch>]: PR <url>` after opening the PR, each only for a non-draft PR; a lane that deliberately holds a draft declares a wait instead, and `bin/fm-pr-check.sh` refuses to arm merge monitoring on a draft.
Run `bin/fm-pr-check.sh <id> <PR url>` with the URL copied from that ready signal or the resolved checks-green `fm-crew-state.sh` line - it records `pr=` and the forge's `pr_head=` when available in the task's meta and arms the watcher's merge poll, which also wakes the supervisor if the ready PR/MR later degrades (failing check, failed head pipeline, merge-train drop) so the worker can be steered to fix it.
For a PR into a repository the authenticated GitHub user does not own, it first refuses a live body that fails its foreign-repository guard, and for any public GitHub repository (including one the authenticated user owns) or one whose visibility cannot be established, it runs `bin/fm-public-privacy-check.sh` against the live PR title, comment-stripped body, and commit messages (the script headers own the rules); have the worker fix the text or unpublished commits, and pass `--body-reviewed` only after reading the live PR text and judging the refusal a false positive.
With `config/pr-register-scan` present, the watcher can record ready task PRs during its check sweep, including replacing a named PR; see [`docs/configuration.md`](../../../docs/configuration.md#pr-registration-scan-configpr-register-scan) for the full rule. Handle a `check: pr-register:` notification as you would the same result from a manual run.
`bin/fm-dod-lib.sh` owns the named-head gate on that ready signal: a ship `done:` whose named head exists only in the worker's disposable copy is not ready (`bin/fm-crew-state.sh` reports blocked, `bin/fm-pr-check.sh` refuses to register, and a secondmate does not publish that done upstream).
Of those readers only `bin/fm-pr-check.sh` fetches the copy's remotes before it decides, and a no-mistakes pipeline that pushes does so from its own clone, so a no-mistakes ready signal can read blocked until that registration has run: register it before steering.
A refusal that says it could not refresh a remote decided on the last-known refs, so retry it once that remote is reachable.
Otherwise that blocked reading is the gate working, not a stuck worker, so steer the worker on the commit the refusal names rather than waiting.
A `forge=external` task reports `done [at=<epoch>]: review <url> uploaded for review` instead: run `bin/fm-review-check.sh <id> <review url>` rather than `bin/fm-pr-check.sh`, which arms no merge watch, then always escalate the review URL to the captain whatever the yolo setting, because firstmate can neither observe nor perform its approval or merge.
A direct-PR worker pushes that commit to its PR branch, and a local-only worker commits it on its ship branch.
A no-mistakes worker re-validates it with /no-mistakes so the pipeline stays the one publisher, except on a public target or one whose visibility cannot be established: there the run skips `push`, and the worker recovers, checks, and pushes the validated result itself (`bin/fm-dod-lib.sh` owns that flow).
In no-mistakes mode the earlier `done [at=<epoch>]: {summary}` is the pipeline handoff and is not gated.
Tell the captain the PR's full `https://...` URL copied from the worker's ready line, the resolved checks-green crew-state line, or the task's `pr=` metadata, a concise outcome summary, and the no-mistakes risk level when applicable.
A captain instruction to merge is explicit authority; `yolo` is the only standing routine merge authority.
When the worker's change digest names tripped focus rules, say so in that summary.
On landing, read the `Found, not done` lines in the PR summary or `data/<id>/report.md`, and file each bug line as a task with its epic; bug fixes need no approval.
Mention or drop every other line, and never file an idea of your own; `AGENTS.md` section 10 owns what may be filed.
If `bin/fm-pr-merge.sh` or `bin/fm-merge-local.sh` refuses because the change digest is flagged or cannot be checked, hold the task for the captain through `bin/fm-captain-hold.sh hold <id>` with the reasons it printed, and merge only on the captain's explicit word, after recording the answer, with `--captain-merge` ([`docs/change-digest.md`](../../../docs/change-digest.md#focus-rules-and-the-merge-pause)).
For any custom `state/<id>.check.sh` you write yourself, keep it an ordinary single-link mode-`0700` file, print one line only when firstmate should wake, print nothing otherwise, finish before `FM_CHECK_TIMEOUT`, then bind its current bytes with `bin/fm-check-register.sh <id>` before the watcher may execute it.
Retire a custom check only through `bin/fm-check-unregister.sh <id>` (or `bin/fm-teardown.sh` for a spawned task); never hand-compose an `rm` with `$STATE`/`$ID`.

The watcher owns teardown of a merged lane whose merge poll is armed, including a PR merged through `bin/fm-pr-merge.sh`, when the lane is parked or its home has `config/auto-land` ([`docs/configuration.md`](../../../docs/configuration.md#park-on-review)). Otherwise, firstmate tears it down after landing is confirmed.
A lane parked on review (`bin/fm-park.sh`) has no agent and relaunches itself on review activity; `bin/fm-park.sh park <id>` parks one clean lane on request and `bin/fm-park.sh resume <id> --trigger <text>` relaunches one by hand.

Tear down any other ship task only after landing is confirmed, except for a finished or paused job whose unmerged work is only being kept.
For a finished or paused ship or scout job whose work is unmerged and only being kept - not awaiting PR review, validation, or an open captain question - stop any live worker first with `bin/fm-control.sh <id> exit` and retire the copy and card through `bin/fm-teardown.sh <id> --keep-branch --reason "<plain reason>"`.
That path saves any detached-HEAD commits onto a named kept branch (or accepts a clean copy with no commits of its own, including a paused scout before a report exists), keeps the branch, removes the local working copy and task record, preserves the last status log and resume notes under `data/<id>/` so a later start continues from that branch, and parks or creates the backlog item with its plain reason; it refuses on uncommitted or untracked work, an unretained standalone head, a live worker, a running validation, an open PR or merged PR, or an open captain decision, and is safe to rerun after an interruption.
In a home with `config/progress-sweep`, the watcher heartbeat runs this cleanup automatically for dead-session paused or finished jobs and retries refused merged cleanups once the merged proof holds, with no model call, queuing `check: auto-clear-refused <id>: <reason>` once if a refusal blocks cleanup; jobs still awaiting PR review, validation, or an open captain question stay on their existing paths.
Run `bin/fm-pr-merge.sh` on its own and act on its exit status before any cleanup; ordinary teardown refuses a PR-based ship whose recorded PR the forge reports as not merged (`bin/fm-teardown.sh` header).
A teardown refusal for uncommitted or unlanded work is a stop-and-investigate result, never an obstacle to bypass.
Never force teardown without explicit discard authority.
After successful teardown, record completion, retain only the configured recent Done history, and re-evaluate queued work whose blockers and time gates have cleared.

A secondmate is persistent and an empty queue is healthy.
Retire one only on an explicit captain or main-firstmate decision, after loading `secondmate-provisioning`; its home must contain no work under way, and forced discard still requires explicit captain authority.
