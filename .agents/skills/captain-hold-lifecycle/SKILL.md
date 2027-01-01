---
name: captain-hold-lifecycle
description: >-
  Load before treating an investigation, scout report, structured review, or Lavish review as complete, before ending a visual review that exposed a captain decision, when recording or routing the captain's answer, and on any RECORD DIVERGENCE line the wake drain prints.
user-invocable: false
metadata:
  internal: true
---

# Captain-hold lifecycle

A decision is not a separate thing: it is simply a task waiting on the captain.
The one primitive is an ordinary backlog task held for the captain through `bin/fm-captain-hold.sh hold`; its identity is the task id, and that wrapper owns the deterministic mechanics this policy relies on.
The agent performs the semantic inventory because scripts must not infer captain calls from report prose, visual-review artifacts, terminal output, or chat.

## Policy

Every unresolved question that belongs to the captain and is discovered while producing, reading, presenting, or ending an investigation or visual review must be carried by a captain-held task in the authoritative backlog of the home that owns the originating work before that work or review may be treated as complete.
For a Lavish board-backed handoff, pass the reply through `bin/fm-procevent-lavish.sh arm --agent-reply-file` before appending the status; the adapter owns version-specific acceptance ordering.
Prefer holding the work item the question gates over minting a new row; create a new task only when no work item exists to hold.
The originating investigation or review is never its own inventory entry, so hold a separate task for the call and pass `--origin <origin-id>` so `complete` can check it.
One topic is one card: give every question of a review the same `--origin`, and never raise a second card about something already on one ([Topics](../../../docs/quarterdeck.md#topics)).
Pass `--unrelated` only for a question that has nothing to do with its origin's other questions, so it keeps a card of its own.
A reply to the whole card covers everything in it: make one decision for the topic, record that reply with `answer` (with `--source`) on any question of it that is still open, never ask such a question again on its own, and ask anything new on the same origin.
Put the question itself in `--reason`, with one held task per question so each keeps its own options and recommendation; never bundle several questions into one hold that only points at a report file.
For a question over about 300 characters, write the question on the first line, a blank line, then two to four short points (`hold` refuses a question over 300 characters with no line break).
When a review or task has several questions, run `hold` once per question with its own task id, at least two `--option` values, and `--recommend`.
Mark with `--needs-words <choice>` every option whose answer is worthless without the captain's own words, such as "Change something", "No, because" or "Other", so Quarterdeck opens a text field for it.
Register or re-hold through `bin/fm-captain-hold.sh hold`, which is idempotent per task id; when Quarterdeck is on, a new decision hold requires at least two `--option` values and `--recommend`, `--needs action` needs neither, and paused or queued work that asks nothing of the captain uses `bin/fm-captain-hold.sh pause`, never a captain hold.
A card that asks the captain to look (`--needs action`) says what becomes of the follow-up work it lists: `--goes-ahead "<job>"` for each job that goes ahead without a yes, an `--option` for each job that needs the yes, so it is a button, or `--no-follow-ups`.
Never let the captain acknowledge a list of fixes without one of these, because they cannot tell whether the fixes go ahead.
Anything that recommends, offers, gives two ways forward, or wants anything done is never an FYI (`bin/fm-quarterdeck.sh fyi`); hold it with `bin/fm-captain-hold.sh hold` instead.
An engineering choice settled by records or rules is decided and done, not posted, and words meant for another home go in the status report to it, never in a captain card.
Attach every local file under this home's `data/` that the reason, options, consequences, or recommendation name with `--document '<type>:<label>=<path>'`; a hold that names an unattached local file or any folder under `data/` is refused, because the captain cannot open a file name or folder.
With Quarterdeck on, a question asked in chat follows the same rule: hold it with at least two `--option` values and `--recommend`, then declare it with `bin/fm-turn-wait.sh on <task-id>` before the turn ends, or run `bin/fm-turn-wait.sh nothing` when the turn waits on nothing.
When the captain answers such a question in chat, record it with `answer` in that turn.
After inventorying the whole report and review surface, firstmate runs `bin/fm-captain-hold.sh complete` with every captain-held task id, or with `--none` when nothing waits on the captain.
A scout may attest its own empty inventory only through the narrow command exception in its generated brief's Definition of done.
For a non-empty inventory or a refused command, the scout reports to firstmate rather than writing metadata or backlog records.
A completed investigation and an ended visual review use this same owner and completion command; a visual tool, including Lavish, never owns a parallel completion policy.
Run the command in the originating work's authoritative `FM_HOME`; secondmate-owned work registers in that secondmate home's backlog, and a question already held anywhere is never re-registered as a second row.
Do not close a captain-held task merely because the originating investigation completed, its report was archived, its visual review ended, or its task was torn down.
Holding the work item the question gates is safe for exactly that reason: cleanup keeps such a row open with the finished work's deliverable recorded and returns it to the queue, so it still reads as the captain's own call.
Only `answer` with the captain's words, `supersede --by` pointing to a replacement question that receives the captain's answer, an evidence-backed `reconcile close`, or the declared PR settlement policy below may resolve it.

When [PR hold settlement](../../../docs/configuration.md#pr-hold-settlement-confighold-pr-settle) is enabled, declare a `pr-policy` only when its specified forge event answers the whole held question.
Use `close` only for a decision-only task, and `release` when the task still contains unfinished work.
A structured PR link alone never authorizes settlement.
The contribution observer records the event as evidence, not as a captain answer, and settles matching holds without a model turn.
An unmatched unmerged closure remains an open question and arrives as a contribution notification.
Read that fact before presenting the remaining choice, rather than asking whether to merge the closed PR.
The script's help owns policy registration, supported events, and retry mechanics.

When recording a captain answer, preserve what he actually said: `bin/fm-captain-hold.sh answer` writes his exact words into the task, names where they came from with `--source` (required while the call is open), and closes a question-shaped call, while `--release` frees a captain-gated work item to proceed.
With [questions in the Plan](../../../docs/quarterdeck.md#questions-in-the-plan), an answer without `--release` leaves the work it sits on open under a parked hold, so start it, change it, or close it yourself.
A merge approval uses that existing release path because approval permits the merge to proceed; cleanup closes the work only after it lands and records what shipped.
Closing a held row at merge approval instead records completion before landing, so the backlog claims completion before the work actually ships.
When the answer changes what a task must build, follow `AGENTS.md` section 7's mid-task ask rule to preserve the captain's words in the brief and steer the worker.
When the captain says "later", that is an answer too: move the date with `bin/fm-captain-hold.sh defer <id> --until <date>`, which changes only that date, so the item leaves the live Captain's Call and resurfaces on its date, instead of leaving a live-looking card or fabricating a closure.
"A keyed answer resolves its matching captain-held task" is one capability with one owner, `bin/fm-captain-hold.sh answers`, and every channel that carries a captain answer feeds it the same task id and answer; a channel never maps keys to tasks, records a decision, or resolves anything itself.
Chat already feeds it through `bin/fm-send.sh --resolve-key`, and a captured-answer source feeds it once bound with `bin/fm-captain-hold.sh bind <source-id>`; bind before arming the source, and key each structured question by the held task's id.
An unbound source and a key that names no captain-held task both simply feed nothing: the answer is still captured and firstmate is still woken, and closing falls back to the direct command above.
One answer value is reserved and closes nothing: `reconcile` means "go re-check reality", never "the captain answered", so the shared intake refuses it from every channel and creates nothing.
A bound captured source uses a separate seam: its adapter omits reconcile from keyed answers and emits the selected task id through `reconciles`, the generic runner feeds that into `reconcile-requests`, and the intake verifies the source binding and the local captain-held task before filing the durable board request.
A remote-secondmate card whose task is absent from the main backlog therefore remains announced but cannot create a main-home request; owner-aware request and mutation routing to the authoritative secondmate home is a separate follow-up.
That board-created request is yours to work off in the turn that receives it: `bin/fm-captain-hold.sh reconcile close <id> --evidence-file <path>` records the EVIDENCE and closes a moot call, while `reconcile note <id> --note-file <path>` annotates a genuinely active call and leaves it held.
`reconcile note` and bare `reconcile close` require that pending board-created request, while `reconcile close <id> --evidence-file <path> --by <supervisor>` also lets a supervisor start an evidence-backed reconcile directly under the supervisor's name (never `captain`).
When only the question is moot and its job goes on, add `--release`: the hold is lifted and the job stays where it is.
Whenever a supervisor closes a captain question (`reconcile close` or `bin/fm-quarterdeck.sh settle`), write what was decided as one short sentence the captain can read.
When the captain overrules a supervisor close on Quarterdeck, the listener restores the captain call with his words and wakes the owner to act on them; ask him again only when his words do not settle it.
An open captain card ends only by the captain's own recorded answer (with `--source`) or a recorded reconcile, PR settlement, or recorded `supersede` (itself a recorded reconcile under the acting supervisor); `bin/fm-tasks-axi.sh unhold|done|rm`, a `hold` there without `--kind captain` or with a different `--reason`, `bin/fm-send.sh --resolve-key`, and `bin/fm-backlog-handoff.sh` refuse while such a card is open.
Holding a task again while its earlier card is up with no recorded resolution, or changing `--reason` on a repeated `hold` against an open captain card, records a reconcile for the old question under the acting supervisor and closes the old card before the new one replaces it.
A normal captain answer also retires any pending request because the call is settled, including close, release, and idempotent replay paths.
A retirement failure makes the command fail without reversing the already-durable answer, close, or note, and `reconcile list` keeps the surviving request visible for retry.
`reconcile list` names every request still outstanding.
Never use `answer` for an evidence-only moot call: `answer` records what the captain said, while `reconcile close` records verified evidence.
A captain-held task closed outside this owner leaves no durable answer, so the completion gate keeps failing until `answer` records the decision the captain actually gave.
Resolved findings, recommendations that need no captain choice, and prose that merely sounds decision-like do not create held tasks.
Bearings reads the resulting structured state and must never compensate by scraping historical reports, visual-review artifacts, terminal output, chat, or other prose.

A captain call can be written down twice - as the keyed status decision the fold reads, and as the backlog task held for the captain - and those two records can disagree without either surface saying so.
`bin/fm-captain-hold.sh diverged` reports that contradiction and the wake drain prints it as `RECORD DIVERGENCE`; it closes nothing, because a captain call closed wrongly leaves review entirely, which is worse than the noise.
Read such a line as "these two records disagree", never as "the captain ruled and someone forgot to file it": a call can dissolve because its premise was false, or turn out to have been a question of fact rather than the captain's to answer.
Reconcile it with what actually happened - `answer` when the captain's own words exist to record, and a fresh `needs-decision` line re-opening the status decision when that resolution was not the captain's word.
The absence of a routed work item is not a divergence and the guard never requires one: when the decision IS the deliverable there is nothing to route.

## Operating sequence

1. Read the complete investigation result and complete the visual review before declaring either complete.
2. Inventory only genuine unresolved choices that require the captain, and find the task each one gates.
3. Firstmate holds that task - or creates one captain-held task for the review's open questions - with a concise reason carrying the question and options.
4. Attest the full inventory for that review pass under the caller authority in Policy above.
5. When the home enables [answer words](../../../docs/configuration.md#answer-words-confighold-answer-words), use this interview sequence.
   Register one keyed task before presenting the questions, feed each answer with that task id and its displayed option words, then verify that the task closed and retains its selected answer.
   Example for task `sample-start-state`, whose question shows the options `A: Off until checks pass.` and `B: On now.`, when the captain picks A:

   ```sh
   bin/fm-captain-hold.sh hold sample-start-state --title "Choose the start state" \
     --needs decision \
     --reason "Should the feature start enabled? A: Off until checks pass. B: On now."
   printf 'sample-start-state\tA\tOff until checks pass.\n' \
     | bin/fm-captain-hold.sh answers --source "captain interview"
   tasks-axi show sample-start-state --full
   ```

   The last command must print `state: done` and `Selected answer: Off until checks pass.`.
6. Relay the choices to the captain as decisions from Bearings' Captain's Call section, phrased in the captain-facing terms of `AGENTS.md` section 9; do not use the word hold in captain chat.
7. Resolve each call through `answer`, board-requested reconciliation, or the declared PR settlement policy above, and use `--until` when the captain defers it.
8. Confirm Bearings reflects the outcome: answered or reconciled-moot calls leave Captain's Call, released work resumes, active reconciliations remain held, and deferred calls sit in Charted Next with their date.

`bin/fm-captain-hold.sh --help` owns command syntax, close modes, legacy-identity compatibility, completion attestation, retry behavior, and close ordering.
`docs/captain-hold-lifecycle.md` records the mechanism and regression evidence without restating this policy.
