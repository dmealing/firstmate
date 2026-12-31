# Dispatcher

The dispatcher is an opt-in, always-on process with no model in it.
It gives each of a home's wakes to a script or to one fresh decision conversation, so the long primary conversation is no longer re-read for every event.
A home without `config/dispatcher` supervises exactly as it does today.

This page owns the design, its limits, and the switch-on, check, and switch-back steps.
The mechanics live in the script headers: [`bin/fm-dispatcher.sh`](../bin/fm-dispatcher.sh) for one pass and the service's exit codes, [`bin/fm-dispatcher-lib.sh`](../bin/fm-dispatcher-lib.sh) for the ownership rule and the records, [`bin/fm-decision.sh`](../bin/fm-decision.sh) for one event from decision to acknowledgement, [`bin/fm-followup.sh`](../bin/fm-followup.sh) for follow-ups, [`bin/fm-start-gate-lib.sh`](../bin/fm-start-gate-lib.sh) for the gate on worker starts, and [`bin/fm-catch-up.sh`](../bin/fm-catch-up.sh) for the catch-up.

## What happens to a wake

1. The watcher, which the dispatcher runs as its child, queues the wake as it does today.
2. The dispatcher groups the queued rows of one task into one event.
3. The router ([`bin/fm-router.sh`](../bin/fm-router.sh)) classes the event by fixed rules, and anything it does not know goes to a model.
4. The event is recorded, shown on [Quarterdeck](quarterdeck.md), or given to one fresh conversation.
   A `deploy-ready` event is given to [`bin/fm-deploy.sh`](../bin/fm-deploy.sh) instead, which decides whether merged work goes live by itself ([automatic deploys](configuration.md#automatic-deploys-configauto-deploy)); projects whose switch is off record their decision without queueing one, and the dispatcher publishes at most one daily approval card per day when ordinary releases wait for a yes.
5. The result is written to the journal, and only then is the wake acknowledged.
   An event that is only recorded has the router's own ledger record as its line.

A decision conversation reads four things: a prompt that is the same in every home, the home's state card, the event's own new status lines, and one task card with what the captain was last told about that task.
In a home that declares a [project capacity](configuration.md#project-capacity-configproject-capacity), the message also shows each project's limit and each worker tool limit, and who holds their places.
For a captain inbox note, the event also carries the note's full text.
The script publishes the decision's answer as the reply to that note and then acknowledges the note; the event is not finished until both are done.
A note that asks to check on a task is answered with its state, the reason it waits, whether it is still needed, and whether a live session is on it, and a missing reason is recorded with the task.
A line too long to show whole ends in a visible cut marker that names where to read the rest.
The conversation has a bound on its model calls; one that reaches it gets a single closing call to say what it did and what is left.

The journal is the `decision.made` record in the [fleet ledger](fleet-ledger.md).
An attempt that failed or was killed after it ran a command leaves its own line with verdict `interrupted`, so nothing it did goes unrecorded.
A status line its writer tagged for the captain is told by the script, whatever the conversation answered.
News for the captain goes to Quarterdeck, unless the reply to the captain's own note already says it, and news Quarterdeck did not accept is kept and sent again.

## Repeat looks

Most repeat looks at a task find nothing new, so a script takes those: a follow-up that came due, an idle item, a quiet worker, or a turn that ended without a report.
A look a model books keeps the facts it started from, and when it comes due the script compares them with what is recorded now.
For an agy worker the transcript fact is a bucket, not a time: `active` while the transcript grew within the stall limit (`FM_STALL_SECS`), `quiet` past it.
That fact is read only from agy's own progress record for a live worker; a worker whose endpoint is not alive, or whose record is unreadable or shows it stopped, waiting, or killed, is a model.
When all are the same it books the next look and writes one journal line with class `look`; when any differs, the event goes to a model as before.
A model still looks once a task has gone four hours without one, and booking again never moves that limit.
In doubt it is a model: a fact that cannot be read, no stored facts, no task, a wait for a state, an open question, blocker or failure, a second mate, or a promise to the captain.
A timed follow-up from a decision defaults to `unless: done` when it gives a valid time and a task and omits `unless`, and uses `must-run` when it must happen at its time; a live-session `add` with no `--unless` still runs at its time.
The script only books again: it closes, merges, and cancels nothing.
[`bin/fm-look.sh`](../bin/fm-look.sh) owns the facts and the comparison, and [`bin/fm-dispatcher.sh`](../bin/fm-dispatcher.sh) the setting for the limit.

## Who owns the wakes

The dispatcher owns the queue only while it is running, its heartbeat is fresh, the home is opted in, and no away or quiet record exists.
In every other state the ordinary supervision of the live session applies, with nobody having to tell the session.

- While the dispatcher owns the queue, the session's drain, watcher arm, turn-end check, and guard warnings step aside.
- Rows the session had already drained stay with it until it acknowledges them or the claim ages out.
- A decision holds its task's supervision lease, so the session and a decision never act on one task at the same time.
- After a dispatcher dies, a decision that is still running keeps its own rows and the session takes the rest.

## What a decision may do

A decision acts only through firstmate's commands and gains no authority from the dispatcher.
The merge, teardown, discard, and captain-hold rules that bind firstmate bind it, and it cannot waive a check, force, or discard.
A conversation declares whether its words for the captain ask anything, and a decision that does not say so is unusable.
An event with no usable decision after two tries is handed to the live session, never put to the captain as a question.
An alarm about a quiet or stopped worker that was stopped on purpose since the alarm was queued is settled with no conversation.
Mechanical false-alarm wakes - a `stale-peek` on a provably busy or cleanly done worker, a capacity-fill or `stuck-work-check` follow-up while active workers are already at capacity, and a redundant `done-review` with no new status bytes since a recent decision - are settled or deferred by script with no conversation (`bin/fm-dispatch-prefilter-lib.sh`).
A question becomes a captain hold with its options, never news, and one that could not be held is kept and tried again.
It cannot override a quota limit, run `bin/fm-update.sh`, or restart a live second mate (or schedule a follow-up to do either): the engine is started with quota-override, update, and second-mate restart/relaunch commands denied, and the prompt also bars `bin/fm-control.sh` `relaunch` or `exit` on a second mate, leaving updates to report and restarts to the captain's word in the live session.
A decision that merges a change also does that project's go-live step, such as install, restart, and check, and the journal says how.
When it does not say, the script records a follow-up for it.
Every worker start or relaunch by a decision passes the same home-local Claude Code hook on Bash that a live session's does, and a refusal leaves the job queued with the reason in the journal.
A cap that is only written in a preference file is not enforced: put it in [`config/project-capacity`](configuration.md#project-capacity-configproject-capacity).
Follow-ups with the same task and trigger become one, and one its task has overtaken is dropped without a decision.
A decision steers only the home or task its event concerns and never messages several homes; anything wider belongs in its summary or for the captain.
A failed check on the home's own pull request is dealt with in that decision: it reads the failed job's log, gives a fault of the change to the task's worker, and otherwise sees that a fix task exists and re-runs the failed jobs once.
While the captain is away or in quiet mode, the dispatcher stands down and today's supervision for that mode runs.

## The live session

The session gets no wakes, with one exception: an instruction a decision hands to it.
Such an instruction is kept in the session's own steering inbox and rings the session within about a minute, or when its hook next waits at a turn end.
It rings again while unread, on the steering inbox's own timing, and stops once the session acknowledges it; the same open instruction from a later decision does not ring again.
The ring comes from the Stop hook that waits beside the dispatcher, so it types nothing into the session, is held in away and quiet mode, and never becomes a wake for the dispatcher.
An instruction still unread after 60 minutes becomes news on Quarterdeck: one item for all instructions waiting then, not repeated for them (`bin/fm-dispatcher-lib.sh`).
A `--no-decision` note from the parent home still reaches it: once the note is overdue, the parent's watcher rings the session while it is idle (`bin/fm-task-inbox-lib.sh`).
When the captain types, a prompt hook adds a catch-up of at most 1,500 characters, which is under 500 tokens, listing the decisions made since the last one.
The session records a promise it makes to the captain with `bin/fm-followup.sh add` or `note` before its turn ends, so that later decisions see it.

## If the dispatcher dies

The service unit restarts it, and every restart continues from files: an event with a recorded outcome is finished without another conversation.
Five starts within ten minutes end the restarts and post an item on Quarterdeck.

A self-update restarts the service of every switched-on home on which the code or a setting changed, and starts one that is not running.
`bin/fm-dispatcher.sh restart-if-changed` does the same for one home by hand.
Queued events and running decisions survive that restart, and no live session is restarted.
The first update to a release with this step is run by the older release, so restart a running service once by hand after it.

The session's Stop hook waits beside a healthy dispatcher at no model cost.
When the dispatcher is lost, that hook posts an item and arms ordinary supervision, which wakes the session with the queued rows.
The hook can wait about eight hours; after that a detached lookout takes over, which can post the item but cannot wake an idle session or ring it for an instruction.
In that case, type anything in the session.

When three conversations in a row fail to answer, the dispatcher treats the engine as down, keeps the events queued, and tries one now and then.
`status` says so.
An event that has waited half an hour becomes an item on Quarterdeck, whatever holds it.
When a waiting task's lease is held, that item names the lease, and the event cannot start until the lease is released.

## Requirements

- A Claude primary, because the Stop and prompt hooks above are Claude's.
- `config/fleet-ledger`, which holds the journal.
- `config/quarterdeck`, with a Quarterdeck command that accepts `info` items.

The service refuses to start without either file.

## Switch on

Do this for one home at a time, from that home's directory, with `FM_HOME` set to it.

1. Create the two required files if they are absent, then opt in:

   ```sh
   touch "$FM_HOME/config/fleet-ledger"
   touch "$FM_HOME/config/quarterdeck"
   touch "$FM_HOME/config/dispatcher"
   ```

   [`configuration.md`](configuration.md#dispatcher-configdispatcher) describes what the file may hold.
2. Restart the home's primary session, so it runs the current hooks.
3. Install the service, with one unit name per home:

   ```sh
   bin/fm-dispatcher.sh unit > ~/.config/systemd/user/fm-dispatcher-<home>.service
   systemctl --user daemon-reload
   systemctl --user enable --now fm-dispatcher-<home>.service
   ```

   The unit records the current `PATH` and, when set, `CLAUDE_CONFIG_DIR`, so print it from a shell in which `claude` is logged in.
   User services stop at logout unless `loginctl enable-linger` is on.
   Without systemd, run `bin/fm-dispatcher.sh run` under any supervisor that does not restart it after exit 78.

A watcher the session had already armed may still deliver one last wake to the session.

## Check

- `bin/fm-dispatcher.sh status` prints who owns the wakes, the running decisions, and any news or questions still waiting, and exits 0 while the dispatcher owns them.
- `bin/fm-followup.sh list` prints the waiting follow-ups.
- `grep '"decision.made"' "$FM_HOME/state/fleet-ledger.jsonl" | tail` shows the latest decisions.
- `grep '"decision.made"' "$FM_HOME/state/fleet-ledger.jsonl" | grep -c '"class":"look"'` counts the looks a script booked again.
- `systemctl --user status fm-dispatcher-<home>.service` and `journalctl --user -u fm-dispatcher-<home>.service` show the service.

Expect a `decision.made` record within a few minutes of the next worker event, and no wake in the live session other than a ring for an instruction handed to it.

Before you stop or kill the dispatcher on purpose, run `bin/fm-dispatcher.sh planned-test <minutes>`, and `planned-test off` afterwards.
The notices it raises about itself in that time say "Planned test:" in their titles, so nobody mistakes them for a real failure.

## Switch back

1. Remove the opt-in:

   ```sh
   rm "$FM_HOME/config/dispatcher"
   ```

   The dispatcher queues every waiting follow-up as an ordinary wake, stops its watcher, and exits without being restarted.
   Rows that were not finished stay in the queue.
2. Disable the unit: `systemctl --user disable --now fm-dispatcher-<home>.service`.
3. Type anything in the live session.
   Its next turn end arms ordinary supervision, which presents the queued rows.
4. Confirm that `bin/fm-dispatcher.sh status` says it is off.

A decision that was already running finishes its own event.

## Limits

- Several homes share one machine-wide cap on concurrent decisions, and nothing shares it between machines.
- A home's decisions use the login the service was started with, and do not move to another account when that one runs out of quota.
- A decision cannot see the live session's conversation, only what was journaled or recorded as a hold, so a promise that was never recorded is unknown to it.
- A captain hold raises a wake on its date only while [`config/open-decision-reminders`](configuration.md#open-decision-reminders-configopen-decision-reminders) exists, and only from its recorded `--until` date; a deadline written only in the hold's text is not covered.
