# Quarterdeck

Quarterdeck is an opt-in web page where the captain sees every open captain call from every firstmate home and answers it, instead of waiting for firstmate to ask in chat.
Firstmate publishes each captain-held task to Quarterdeck, carries the captain's answer back into the backlog through the same keyed intake every other channel uses, and keeps Quarterdeck's server running.
This page is the contract between firstmate and Quarterdeck.

## Turning it on and off

Create `config/quarterdeck` in a firstmate home to turn Quarterdeck on for that home, and delete it to turn it off.
The flag is local, gitignored, per home, and not inherited by second mate homes, so each home that should publish needs its own flag.
While the file is absent, each producer performs one file-existence test and nothing else.
A listener registered earlier sees that the file is gone and retires its own source without raising a notification.

The file may stay empty.
Optional `key=value` lines tune it; blank lines and `#` comments are ignored, and the last value of a key wins:

| Key | Default | Meaning |
| --- | --- | --- |
| `cli` | `firstmate-quarterdeck` | The Quarterdeck command, a name on `PATH`. |
| `web` | `firstmate-quarterdeck-web` | The Quarterdeck server command, a name on `PATH`. |
| `unit` | `firstmate-quarterdeck-web.service` | User service units to adopt or start, space-separated. |
| `port` | `4380` | The server's port. |
| `url` | `http://127.0.0.1:<port>/`, plus a separate remote link while Tailscale is up | The link firstmate prints first; setting it makes it the only link and drops the remote one. |
| `home-id` | the second mate identity, else `main` | This home's id in item keys and as the Quarterdeck session. |
| `label` | the home id | The plain name Quarterdeck shows for this home. |
| `repo` | none | The GitHub repository, `<owner>/<name>`, that [installs](#installing-a-new-version) come from. |
| `questions` | off | `plan` writes this home's questions, answers and holds straight to the Plan; see [Questions in the Plan](#questions-in-the-plan). |
| `auto-recheck-days` | off | File one re-check request per aged call at most every N days. Each newly filed request raises one `check: reconcile-request <id>` notification. |

## One home per id

On one Quarterdeck ledger, a home id belongs to one home.
The first home to publish or listen under an id claims it, with no setup step, in `<ledger directory>.homes/<home-id>`, a one-line file beside the ledger that holds the owner's path.
A different home using that id publishes nothing, including permission prompts, and starts no listener; it gets one error that names the owner, and the hold itself is still recorded.
Give such a home its own ledger with `QUARTERDECK_HOME`, or its own `home-id`.
A symbolic link to the owner is the same home, and a claim whose directory no longer exists is taken over by the next home to use the id.
If a home moved while its old directory still exists, delete that id's file and the home claims it again.

To test the hold scripts in a throwaway home, export `QUARTERDECK_HOME` as a temporary directory for every command of that home, so nothing it does can reach the live page.

## How firstmate talks to Quarterdeck

Firstmate uses only the Quarterdeck command's AXI interface: its `--json` output and exit codes.
It never reads or writes Quarterdeck's own files and never calls its HTTP API.
It reads the command's `add --help` and `resolve --help` once per run and passes only the flags the command declares, so the same firstmate works with today's Quarterdeck command and starts using action items, standard answers, snoozing, raised times, topics, and `--reason`/`--by`/`--decision` on `resolve` as soon as the command offers them.

## Items

The backlog owns every captain call; Quarterdeck is a view that `bin/fm-quarterdeck.sh sync` can rebuild at any time.
With `questions=plan` the Plan owns them instead; see [Questions in the Plan](#questions-in-the-plan).
There is one item per captain-held task, keyed `fm:<home-id>:<task-id>:<occurrence>:<stamp>`, where the occurrence is the same counter the hold tool uses for its parent-channel key and the stamp is the digits of the task's `Captain hold set:` time, or `0` without one.
A task held again, after an answer or after being unheld some other way, therefore gets a new key, which is how a re-opened call reappears.
A closed item comes back only through Overrule, which restores the card under its own key (see [the Overrule row](#answers-coming-back)).
The stamp names the call: an answer or park writes its resolution record before the task leaves the captain hold, so one that is interrupted raises the counter while the stamp stays, and the item keeps its key until the retry finishes it.

| Field | Source |
| --- | --- |
| session, label | The home id and label above. |
| kind | `action` when the hold was recorded with `--needs action` and the command offers that kind, else `question`. |
| title | The task title. |
| options | The hold's `--option` choices, without their consequences. |
| links | The task's `http(s)` links. |
| documents | The hold's `--document` pictures and files, when the command offers `--document`. |
| actions | `backlog`, `someday`, and `recheck`, when the command offers standard answers; `now`, `next`, `drop`, and `already_done` too when the `--action` line of its `add --help` names them. |
| snoozed until | A dated hold's `--until` date, when the command offers snoozing. |
| raised at | The hold's own recorded `Captain hold set:` timestamp (`--raised-at`), when the command offers it and the hold recorded one; omitted when unknown. |
| topic | The hold's explicit `--topic` (with `--topic-title` as the heading), else the task on `Captain hold origin:` with that task's title as the heading, when the command offers `--topic`; open questions with one topic show as one card. None without a topic or origin, or when held with `--unrelated`. A heading is never a task id: an origin with no title on the backlog keeps the heading last sent, else `Related questions`; see [Topics](#topics). |
| made row | Sent (`--made-row`) only when recording the hold is what added the backlog row, and only when the command offers it. Quarterdeck then treats the row as the question; without the mark the row stays a task. A row that was already there never gets it. |
| body | The question, then a context block, described below. |

The body leads with the hold reason and what becomes of the follow-up jobs of an action, then a `Context` block built only from structured task fields, so the captain can see what the question is about without asking:

- `Estate:` the home label and the task's project.
- `Task:` the task id and title.
- `Waiting since:` the hold date.
- `Task note:` the first other line of the task's current hold header, above any re-check note.
- `Options:` each option with its consequence, when the hold recorded one as `<choice> => <consequence>`.
- The recorded `Recommendation:` line.
- `Blocks:` each open task that lists this task as a dependency.
- The latest re-check date and note since the current hold was set.
- `Links:` the report path, PR URLs, review board URLs, and other links.

A call with none of the optional parts says `No more context recorded.` rather than inventing any.
The Quarterdeck command has no separate context field yet, so the block lives in the body; a structured `context` field that Quarterdeck shows on hover or click is the change wanted on the Quarterdeck side.

## Topics

One topic is one card: give every question of a review the same `--origin`, and never raise a second card about something already on one.
Each question stays its own item with its own key, options, and recommendation; only the page groups them, by the topic they carry.
The topic is the hold's explicit `--topic` with its `--topic-title`, else the origin's task id with that task's title; when the origin has no title on the backlog, the card keeps the heading last sent to any open question of that topic, else `Related questions`.
A question held without a topic or an origin, or held with `--unrelated`, gets its own card.
A page command without `--topic` cannot group, so there `hold` refuses a second open question from the same origin (exit 3, naming the first).
Repeat that hold with the fuller question, or pass `--separate-question` for a genuinely different one, which gets its own card.

A reply to the whole card is recorded as the same answer on every question of it that is still open, and each question closes with that answer.
The listener collects those answers into one capture, so firstmate is woken once and makes one decision for the topic.
A card-level reply covers everything in the topic: settle any question of it that is still open with that reply, and never ask it again on its own.
To ask again after such a reply, hold the new question on the same origin, so it comes back as one card.

`bin/fm-quarterdeck.sh sync` regroups what is already open: it republishes this home's open captain questions with their topics and keeps their age, answers, and drafts.
The supervision cycle does this by itself once the installed page command offers `--topic`; after an update, a home can run the command by hand to regroup at once, and repeating it changes nothing.

## Publishing and settling

`bin/fm-captain-hold.sh` calls `bin/fm-quarterdeck.sh` itself, so nothing depends on an agent remembering:

- `hold` publishes the item after the hold is recorded.
  With `config/quarterdeck` present, a new captain hold must declare what it asks before anything is written: a decision needs at least two `--option` values and `--recommend`, `--needs action` needs neither but says what becomes of its follow-up jobs (`--goes-ahead`, `--option`, or `--no-follow-ups`), and any local file under this home's `data/` named in the reason, options, consequences, or recommendation must be attached with `--document` (folders cannot be attached and are always refused).
  Put the question itself in `--reason`, and when there are several questions run `hold` once per question with its own task id, options, and recommendation, giving every question of one topic the same `--origin`.
  Repeating an already-open captain hold keeps working without those flags, and older undeclared captain holds stay on Quarterdeck; changing `--reason` on an open captain card records a replaced-question reconcile under the acting supervisor and closes the old card, while repeating the identical `--reason` adds no record.
  Paused or queued work that asks nothing of the captain uses `bin/fm-captain-hold.sh pause`, which holds it as `parked` and never raises a card.
- Every resolution that publishes a `resolved` parent line settles the item: an answer from any channel (recorded with its source), `park`, PR settlement, and a `reconcile close` (board-requested or supervisor-initiated with `--by <supervisor>`).
  An open captain card closes only as the [lifecycle policy](../.agents/skills/captain-hold-lifecycle/SKILL.md#policy) allows; the commands that refuse while it is open are listed in [captain-hold-lifecycle](captain-hold-lifecycle.md#answering-a-call-answer).
  Settling acknowledges an answered item first, then resolves it, passing `--reason`, `--by`, and `--decision` (what was decided, when recorded) when `resolve --help` declares them.
- `reconcile note` refreshes the item so the re-check shows, and replaces its result line with `still open (checked <date>): <note>`.

The supervision cycle runs `sync` about once a minute, detached from the cycle itself.
It first registers the answer listener when it is not registered.
It lists this home's Quarterdeck keys once, publishes every open captain call whose item changed or is missing from Quarterdeck, writes nothing for the others, and resolves an item of a task that is no longer an open captain call only when a resolution is recorded for that item's occurrence; when the hold tool cannot tell, it leaves the item alone.
An item with no recorded resolution, such as one whose task was closed or unheld outside the hold tool, stays up and raises one `check: card-unrecorded <id>` notification that says how to record one, unless the captain already replied on that card.
Holding a task with an older kept card again through `bin/fm-captain-hold.sh hold` first records a reconcile for the old question, naming its replacement and the acting supervisor, then closes the older card with that cause and publishes the new card, so only the new card stays open and an answer typed on the old card is never applied to the new question.
If that record cannot be written, the hold fails and the old card stays up.
A hold that would replace a question also fails, changing nothing, while the captain's answer on that task's card is not yet applied or the card status cannot be read.
An answer that arrives after that check keeps its card up until the listener has handled it.
A failure to reach Quarterdeck is reported and never changes the backlog; the next sync retries it.
Per-key records live under `state/quarterdeck/items/`; any legacy records under `state/attention/items/` are moved there automatically under lock.

`bin/fm-quarterdeck.sh fyi <id> <title>` is the only way to post an item of kind `info`, which has no answer buttons, keyed `fm-news:<home-id>:<id>`, and records its author in the fleet ledger when enabled.
`bin/fm-quarterdeck.sh news` (with or without `--asks-nothing`) is retired: it posts nothing, exits nonzero, and names both `bin/fm-quarterdeck.sh fyi` and `bin/fm-captain-hold.sh hold`.
If an item recommends, offers, gives two ways forward, or wants anything done, it is never `fyi`; hold it with `bin/fm-captain-hold.sh hold` instead.
An engineering choice the records or rules settle is decided and done, not posted, and words meant for another home go in the status report to it, never in a captain card.
`sync` leaves FYI items alone, and posting the same id again changes the item instead of adding one.

When a task is cleaned up, `bin/fm-teardown.sh` raises one `check: hold-sibling <id>` notification for each open captain call whose recorded origin is that task, so a call its finished work left behind is re-checked instead of lingering.

## Questions in the Plan

With `questions=plan` in `config/quarterdeck`, a home saves each captain question, answer and hold to Quarterdeck's work database, the Plan, in the command that records it, through `work-axi`.
Without the line nothing in this section happens, and a home without Quarterdeck never reads it.

- A question is saved with its options, their meanings, the recommendation and the task it is about, under the item key as its public key, so a repeat never makes a second one.
  It is about the held task, else its `--origin`; when the Plan knows neither, it goes under the estate's own Questions group.
  It is never saved as a task, except a row that is itself the question (`--kind captain`): the Plan's backlog copy makes that one a task, under the `Epic:` its row names.
- The captain's answer is saved in full, and a supervisor's close is saved as a withdrawal with its reason and decision.
  An answer already in the Plan stands.
  An answer to a card never approves a design, whatever it says, and never finishes work because an approval is on record.
  Only the captain's own press on the approval question approves, and Quarterdeck records that press itself.
  When an approval question of that work is still open, the command names it in one `plan-review` line and one `check: review-open <task>` notification.
- `pause`, `park` and `bin/fm-tasks-axi.sh hold` save the hold with what ends it: a day, or the captain's own words.
  `bin/fm-tasks-axi.sh unhold` lifts any of them.
  The Plan takes no pause on finished work: the command fails and names what to record instead, and nothing is kept to try again.
- Settling a question leaves the work it sits on open, under a hold of seven days, so nothing starts or closes until firstmate acts, and work nobody acted on is ready again by itself.
  Only a row that is itself the question (`--kind captain`), or that finished cleanup kept for the question alone, closes.
  The Plan's task for a row that is itself the question becomes research that is done once accepted, so it closes with its answer and asks for no documents; a question the Plan does not know yet is copied there only once its row is closed, so it is never approved work to write up; `bin/fm-tasks-axi.sh done` does the same for such a row that was released or never held.
  Backlog, Do it now, Next and `answer --release` are the captain's word to go on, so they still free the work.
  Who may answer or close a question does not change.
- The hold on the backlog row is still written, as the printout of the question, and the Plan refresh makes no second question from it.
  The hold commands still read that row to tell whether a call is open here, and `sync` uses it to refresh a card's text and to publish again after the switch is removed.

### While the Plan is away

The Plan is away when `work-axi` is missing, fails transiently, or takes over 5 seconds, or when the Plan does not know this home (`fleetHomes` in Quarterdeck's `config.json`).
When the Plan or Quarterdeck answers and refuses a question (exit code 2 or structured JSON `"refused": true`), it is not saved to `state/plan-waiting.jsonl`, leaves no hold behind, prints the reason, and exits non-zero.
Every other failure, including an exit 1 without that field, saves the question for later.
A question the Plan took and the page then refused is withdrawn from the Plan.
A waiting question that is refused when it is read back leaves the file together with its saved answer, snooze and withdrawal, each logged as `refused`.
Its hold is lifted and the task's text goes back to what it was, unless a newer question for the task decides the hold.
One `check: plan-refused <task>` notification names the key, the question, the reason, any answer the captain already gave, and what happened to the hold.
When a hold cannot be lifted, the command exits non-zero and names the task still held and the command that lifts it.
If that notification cannot be written, the line stays.
A saved record then goes into `state/plan-waiting.jsonl`, and a new question is reported as `actionable:` and as one `check: plan-waiting <id>` notification, so firstmate shows it to the captain at once.
`sync`, and every later write, reads the file back in order.
Each line is applied once by its key; a line the Plan does not take stays, and so does every later line with that key, so an answer never goes before its question.
Session-end records (`fm-plan-session-lib.sh`) use the same file when the Plan is away.
`state/plan-waiting.log.jsonl` has one line for every record written to the file and one for every record read back.
`bin/fm-plan-questions-lib.sh` owns both line formats.

### Switching a home on and back

1. Check that `work-axi home list` names the home.
2. Add the line `questions=plan` to its `config/quarterdeck`.
3. Run `bin/fm-quarterdeck.sh sync`, which saves the questions already open, under the keys they have.

To switch back, remove the line and run `sync` again.
Open questions keep their rows, keys and cards, and lines still in the waiting file are read back.
Work left open under a parked hold stays that way.

## Questions a turn ends on

A question asked only in chat is easy to miss, so in a flagged home the session says at the end of every turn what it waits on from the captain.
`bin/fm-turn-wait.sh on <task-id>` names the held calls, and `bin/fm-turn-wait.sh nothing` says there are none; the script header owns the exact rules.
A question is an ordinary captain call, so it has one item however often it is asked, and an answer from the page or from chat closes that item.
A named call must be complete: a decision needs at least two options and a recommendation, and an action needs neither.
Naming a call also starts the home listening for page answers, so a home with nothing else under way still hears the reply.
A session cannot move on while a call it named is still open, so an answer given in chat has to be recorded first.

Every supported harness checks this at its turn end and sends an undeclared turn back with instructions, at most twice in a row; [turn-end guard](turnend-guard.md#harness-integrations) lists the hooks.
Nothing reads the session's words to guess whether it asked something.
A flagged second mate home is asked the same way; an unflagged one keeps reporting its captain calls to its parent home.
When a session relays a question that a second mate's own page item already carries, it names `<second-mate>/<task-id>` instead of holding the question again.

## Answers coming back

Each flagged home binds and registers one process-event source, `quarterdeck-<home-id>`, run by `bin/fm-procevent-quarterdeck.sh`.
The listener keeps collecting through a long turn, even while the home's supervision cycle is down, for as long as the session that holds the home's lock is alive.
A listener that stopped anyway, for example because the computer slept, is started again when a turn ends, and answers given meanwhile are collected then.
For a captain call it reports only answers to keys this home published and still records, so each home feeds only its own backlog.
A notice the home posted with `fyi` belongs to no task, so what the captain does on one goes to firstmate instead: a reply, a snooze, or a re-check becomes one deduplicated inbox note (`bin/fm-inbox.sh`) that holds the captain's words and the notice's title and body, with no second process-event wake.
When the captain presses "This needs my answer", Quarterdeck delivers an ordinary answer with the structured field `action: "needs-answer"`; the listener acts on that field only, logs one `notice.missed` event in the fleet ledger with key, title, and author, runs a decision on that notice with `fyi` disallowed to hold a question with real options, and resolves the old notice once the new question is on the page, making repeated deliveries idempotent and quiet once recorded.
When that decision ends without asking, the live firstmate is handed the id to hold the question under, and the notice stays open until that question is on the page.
When the question cannot be held or the page does not take it, the notice stays open, the live firstmate is told why, and it is tried again.
Already done with no typed words asks for nothing, so the notice closes quietly with one journal line and hands no inbox note over.
Words typed with a notice's Already done or "This needs my answer" are handed over as an inbox note too.
For a reply, snooze, or re-check, the inbox note wakes the live session, or the dispatcher when it owns the wakes, and the notice then gets a result line and closes.
A reply that could not be handed over stays on the page and is tried again.
The table below is about captain calls.

| On Quarterdeck | What happens in the holding home |
| --- | --- |
| An option, typed text, or Done | A keyed answer through the intake, with the close mode recorded at publish time: `done` for a decision-only task, `release` for a work item held for the captain. |
| A question or a comment: words on a card Quarterdeck keeps open, or typed text on a to-do card that is not one of its choices | Not an answer: `fm-captain-hold.sh comment` records the words, the task stays held with its date, the same card stays up and is marked as owed an answer, and the owner is woken once to answer on it. |
| Backlog | A keyed answer with mode `release` and the text "Backlog: queue it; ask me only if it cannot proceed without a choice". |
| Do it now | A keyed answer with mode `release` and the text "Do it now: start it next, ahead of everything else queued", with backlog priority 0 and position 1 in `data/queue-order`, which firstmate's ready list and dispatch order put first after the Plan's ready tasks. |
| Next | A keyed answer with mode `release` and the text "Next: queue it at the top, ahead of other queued work", with backlog priority 1 and placed in `data/queue-order` right after any leading priority-0 work, ahead of other queued work. |
| Drop | A keyed answer with mode `done` and the text "Drop: close it; this will not be done", which closes the task as will not do, unless Drop is refused as described below. |
| Already done | A keyed answer with the text "Already done: close it as finished", which always closes the task as done, never as dropped and never as a release, whatever close mode was recorded. |
| Not sure I ever want this | `fm-captain-hold.sh park`. |
| Check if still open | A binding-verified re-check request; the item stays answerable. |
| Later | `fm-captain-hold.sh defer` moves only the hold date, so the reason, the hold's shape, its age, and any PR settlement policy stay; choosing the date already held is confirmed the same way. |
| Overrule (`reopen`) | `fm-captain-hold.sh reopen` restores the captain call on the task with the captain's words recorded as his, updates the reopened card in place, and wakes the owner to act on them (asking again only when they do not settle it). |
| Any answer this home does not know | Nothing is recorded: the task stays held, the result line says it was not applied, and it is not retried until the captain answers again. |

Words the captain types alongside Backlog, Do it now, Next, Drop, or Already done, other than Quarterdeck's own button text for that answer, are kept on the recorded answer as a trailing `Captain note:`.
Quarterdeck's own button text - the button labels, including the current "Next up" label, and the default texts it sends when the captain types nothing - is the page speaking and is never recorded as a captain note.
The listener sets that priority through `bin/fm-tasks-axi.sh update --priority` and updates `data/queue-order` ([queue order contract](configuration.md#queue-order-dataqueue-order)) only after the intake has recorded the release, so a refused, superseded, or skipped answer never leaves a priority or queue-order entry behind.
Recording the release retires the item, so a priority or queue-order update that could not be applied is not retried; the result line says so, and a `quarterdeck-priority` or `quarterdeck-queue-order` check wake names the task for firstmate to finish by hand.

Drop records the call as finished work, so it never closes work another task depends on or work that is still live.
It is refused while another open task is blocked by this one, while the task is in flight with a worker record, or while it has a pull request: a PR link on its backlog row, or a `pr=` in its task record.
A refused Drop leaves the task held and is not retried; the result line names the reason, for example "Another task depends on this (b-task); park it instead", and the captain can answer again.

An answer or snooze on an item whose task now carries a newer captain call is not applied, and the next sync retires that item.
Firstmate tells a comment from an answer by what Quarterdeck did with the card: a real answer or a pressed choice makes the card answered, and a question or a comment leaves it open.
On a to-do card that Quarterdeck marked answered, text that is none of the card's choices is a comment too; nothing is ever read from question marks or wording.
A commented card stays up and waits on the team, and no sync, note, restart, or changed task body makes a second card for the same question.
`bin/fm-quarterdeck.sh reply <task-id> "<answer>"` puts the team's answer on that same card, which then waits on the captain again while its question is open.
Until then the card carries no result line, so Quarterdeck does not show the comment as dealt with; a card Quarterdeck itself marked answered says "the team has your answer" until the reply replaces it.
A real answer or a pressed choice after a comment settles the card as usual.
When anyone but the captain closes or replaces a card whose comment has no answer, one `comment-unanswered` check wake says so.
A comment that is not on the task yet keeps its card up until the listener has recorded it, and one that could not be recorded is retried like a refused answer but writes no `not applied` line on an open card.
The captain sees another card for that task only when the team asks a new question, by holding it with a changed `--reason`.
Holding it with the same `--reason`, also after its date has passed, publishes nothing and says that the captain already answered.
A Later on a commented card is still applied.
A Later that is not applied yet keeps the captain's date on Quarterdeck while it waits for its retry, unless firstmate has since re-dated the hold itself.

The listener writes back onto the item twice, with no model turn, so Quarterdeck can show that an answer is in flight and what became of it:

1. **Received.** As soon as the listener holds an answer or a Later, it acknowledges the item through the Quarterdeck command's `ack`, which sets the item's `acknowledged` flag.
2. **Result.** When the home has acted, it writes one line saying so: closed, closed as already done, released, released to the backlog, released to start now, released to go next, dropped, parked, re-held until a date, re-checking, the team has your answer, or not applied with the reason.
   A command that offers a `result` subcommand takes the line there, as `--text <line>` where the command declares that flag - the current Quarterdeck command requires it and refuses a positional line - and positionally where it does not.
   A command with no `result` subcommand gets the line as the item body's final `Result: <line>` line through `add`, replacing any earlier one, which also works on a resolved item.
   Where the command declares `--status`, a `not applied` line is sent with `--status failed` and every other line with `--status done`.
   A result Quarterdeck does not take never fails the capture: the answer stays applied, and the failure is reported on stderr where the write is rerun, so a break in the command stays visible.

When Quarterdeck sends a response id with an answer or snooze, both writes name that response with `--response <id>` wherever the installed command declares the flag, and use the forms above otherwise.

An answer that closes the call retires its item.
An answer over the [recorded limit](captain-hold-lifecycle.md#answer-time-resolution) leaves the task held, says so on the result line, and is not retried until the captain answers again.
Any other answer or snooze that is refused keeps its `not applied` result on Quarterdeck and is retried after half an hour, or at once when the captain changes it; the listener keeps that retry on its own per-key record because the answer is already acknowledged.
A release is refused while the away-posture record exists, exactly as in every other channel, so such an answer waits on Quarterdeck until the captain is back; whether a Quarterdeck answer should count as attended is an open security decision, because the tailnet is Quarterdeck's only login.
While the home's session is open (or run by the dispatcher), a capture in which every press was fully applied and needs nobody - Backlog, Drop, Already done, structured Done (`action: "done"`), "Not sure I ever want this", Later snooze, notice Already done, or a `needs-answer` notice, each with no typed words - raises no wake, so no model starts and the supervisor sees the press at its next look.
When `config/fleet-ledger` is enabled, each such press leaves one `decision.made` journal line: an `attempts: 0` line from the listener, or for `needs-answer` the conversion decision's own record.
Typed words with any press (including unmarked "done"), an offered option, Do it now, Next, a re-check, Overrule (`reopen`), an orphan response, and any press the program refused or could not finish - such as a refused Drop on work a worker holds - still raise one deduplicated wake and start a model, as does any capture that mixes a quiet press with one of those.
`bin/fm-procevent-quarterdeck.sh` owns the exact structured-action and deduplication rules.

## Answers to a second mate whose session is closed

While a second mate sits idle, and after its session stops because it is idle, the main home's watcher keeps that home's listener running ([Idle session exit](configuration.md#idle-session-exit-configidle-exit)).
An answer is applied to the second mate's own records at once, and its wake is queued in that home with the captain's words.
Queueing that wake asks the main home to start the session right away, as does a note or a Plan button sent to that home; when that start is refused or fails, the main home's next check starts it.
This holds for every answer, comment, re-check, Overrule and Drop, also for the presses that start no model in an open home, because a stopped session has nobody to act on what they changed.
Only a Later snooze, and Already done on a notice with no typed words, leave the session stopped.
Each answer is applied and handed over once, including when the session comes back.
`bin/fm-procevent-quarterdeck.sh` owns the exact rules.

## The server

With the flag on, a full session start runs `bin/fm-quarterdeck.sh start` detached: it makes sure the server is up, then syncs, which registers the listener.
The digest's context section prints the Quarterdeck link.
Each supervision heartbeat checks the server again and restarts it if it died.

There is one server per machine, shared by every home:

1. An active user service named by `unit` is adopted.
2. An installed but stopped one is started.
3. A healthy listener on the port is reused.
4. Otherwise the server command starts detached under a machine-wide lock, so two homes never start two servers.
   It starts without the calling home's own settings, so it behaves the same whichever home starts it, and Quarterdeck's `config.json` must name the main home as `inboxHome`.

That server shows the default ledger.
A home whose `QUARTERDECK_HOME` names another ledger never uses the service units or port 4380, and needs its own `port` to be served.

## Installing a new version

`bin/fm-quarterdeck-install.sh <commit>` replaces the installed Quarterdeck with the build of one full commit id, and `--check` prints the verdict without changing anything.
Every home on the machine shares one work database, and installing a new version upgrades it, so the command refuses in two cases:

- **The database would be upgraded without the captain's answer.**
  Ask with the task id and option the command looks for, where `<N>` is the version its refusal names:

  ```sh
  bin/fm-captain-hold.sh hold quarterdeck-db-v<N> --title "Upgrade the work database" \
    --reason "May the next Quarterdeck install upgrade the shared work database?" \
    --option "Upgrade the work database to version <N>" --option "Not yet" \
    --recommend "Upgrade the work database to version <N>"
  ```

  Only that exact answer counts, recorded in the home that runs the install; an answer with added words does not.
- **A question about it is still open.**
  An open or snoozed question or action, on Quarterdeck or in this home's backlog, that links any pull request between the installed commit and the new one stops the install until the captain settles it.
  A question that mentions a pull request only in its words is not seen, so link the pull request on the task.

The command also refuses when it cannot read a version, an answer, a question, or a pull request list.
After the restart the command sends one test note through the page, and it reports a failure when the note does not reach the main home.
The test note wakes no home and is cleared at once.
A failure after the backup directory exists keeps the whole install log there as `install.log`, and the failure message names its path.

The first install through the command needs `--installed <commit>`, and so does the first one after an install made some other way, because the recorded commit lives inside the installed package.
`bin/fm-quarterdeck-install.sh --help` owns the steps, settings, and exit codes.
This command is the one part of firstmate that opens Quarterdeck's database and package directly.

## Limits

- Quarterdeck needs the markdown backlog backend, which is the default, because every publish reads the backlog through `bin/fm-fleet-snapshot.sh`; a home on another backend publishes nothing.
- The Quarterdeck command keeps a field that an update omits and offers no way to empty the link list, so a task that loses its last link keeps it on the item.
- The command's `wait`, action items, standard answers, and snoozing are used only once the command declares them; until then standard answers arrive as plain answers.
- The listener always polls the item list, because `wait` returns only unacknowledged responses and so never returns one that is waiting for a retry.
- Quarterdeck has no login of its own; anyone who can reach the server can answer.
- The hold tool records no date on a resolution, so the re-ask refusal shows the recorded answer and its mode but not when it was given.
