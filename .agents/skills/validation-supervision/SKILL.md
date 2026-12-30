---
name: validation-supervision
description: Load when a ship starts or already has an active no-mistakes validation run, including a mid-run requirement change or finding, and before deciding or answering any ask-user finding.
user-invocable: false
metadata:
  internal: true
---

# Validation supervision

For a no-mistakes ship, trigger validation on the same worker after its implementation commit, using the harness invocation owned by `harness-adapters`.
When a worker skips the gate on `no-mistakes axi triage`'s `verdict: skip` and reports `done: PR <url> checks green` (`bin/fm-dod-lib.sh` owns the verdict contract), do not send that worker into `/no-mistakes` validation; merge authority and the green-checks rule apply unchanged.
The task worker that starts a no-mistakes run drives the pipeline and owns every `no-mistakes axi run` and `no-mistakes axi respond` call through the next gate or outcome.
Firstmate never invokes `no-mistakes axi respond` for a crew-owned run.
`bin/fm-dod-lib.sh` owns the worker's pre-start sequence: the `bin/fm-validation-admit.sh` machine-headroom wait, then the conflict check (base branch and branches in validation) immediately before the run, and the `nm-triage-stop` escalation in place of a self-granted `--triage-override`.
Answer an `nm-triage-stop` decision for that one run only: fold, serialize, or wait when the stop names a real conflict, and authorize `--triage-override` only by naming that branch, the rules it overrides, and the reason; an override never becomes a standing permission for a project, a period, or later runs, so each later stop is decided afresh.
`bin/fm-dod-lib.sh` owns the worker-side `--intent` contract, including the same intent file on a re-run, and the worker's review-loop and no-abort rules.
Never authorize an abort for a finding or an intent correction once review has started; the gate answers those with fix (every error and warning selected, a finding decided not to fix in `--ignore`), correct-intent, or approve, and the invalidating captain instruction below is the only abort.
Never land a PR whose body lists an open error-severity finding.
When a worker stops at the re-review with an error or an intent-conformance finding left, or because the tool refused approve, answer inside the same run: authorize one extra fix round (`no-mistakes axi respond --action fix --allow-extra-fix-round`, once per run, naming the finding ids, who authorized it, and the reason) or a corrected intent, never a second run for leftovers.
If an error is still open after that, the worker stops and says so.
Once validation starts, prefer routing new requirements to follow-up work rather than expanding the current task, unless a new requirement completely invalidates the work being validated; however, the smallest downstream changes needed to keep already accepted product or engineering behavior correct, add behavioral tests where an executable contract exists, or keep documentation accurate remain within the current task even when they touch files not named at intake, and corrections required to satisfy already accepted intent are not new requirements.

Only a current, explicit captain instruction that completely invalidates the work being validated keeps the task with the same worker instead of routing it to follow-up work or handing it to a replacement.
That worker cancels the active run through no-mistakes axi's supported abort command and confirms through axi status that the run has stopped before changing any code.
The worker then follows `branch_sync.next_action` from structured axi status: use axi sync's supported guarded recovery only when its code is `recover_custody`, and otherwise proceed only when structured status confirms that branch ownership is already returned and no recovery is required.
Custody recovery settles branch ownership, not content: the worker must replace the obsolete work from the correct pre-invalidation base rather than building on top of the recovered-but-obsolete head, keeping the obsolete run's own pipeline-fix commits out of what gets validated and shipped.
Apart from that single supported abort, do not hand-edit, commit, restart, or start a second validation run while the obsolete run still owns the branch.
Once ownership is settled, validate exactly once against that final head so no obsolete or intermediate head is ever treated as authoritative.

An ask-user finding returns as `needs-decision`; firstmate loads `ask-user-authority` and either decides or escalates per that skill.
Send the same worker one exact decision naming the decision key, step, action, affected finding IDs, instructions where needed, and exact response command, passing `--resolve-key` so the worker's open decision record closes at answer time.
Require the matching `resolved` event, forbid `--yes`, and require the worker to process every synchronous return until completion or a genuinely new escalation.
Resume fleet supervision immediately after the decision lands.

Judge validation by the resolved state line from [`bin/fm-crew-state.sh`](../../../bin/fm-crew-state.sh), whose header owns outcome mappings and CI-monitor/daemon exceptions, never by shell liveness, the last status event, or a raw run record.
Workers parked at approval or fix-review must follow the active gate help.
A worker hand-editing, committing, aborting, or restarting during an active validation run duplicates pipeline ownership outside the supersession sequence above; steer it back to the gate response flow.
The worker reports the PR when CI first becomes green rather than waiting for merge monitoring to finish.
