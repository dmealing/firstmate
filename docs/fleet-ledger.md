# Fleet activity ledger

The fleet activity ledger is an opt-in, append-only file that outside tools can read to follow what a firstmate home is doing: which tasks were dispatched, what their workers reported, when a PR became ready for review, when their work merged, and when they were cleaned up.
It is the stable, documented hook for firstmate status; this page is its contract.
For what a task looks like right now - its screen, validation, commits, and PR checks - see [fleet reads](fleet-reads.md).

## Turning it on and off

Create the presence flag `config/fleet-ledger` in a firstmate home to turn the ledger on, and delete it to turn the ledger off.
The flag is local, gitignored, per home, and not inherited by second mate homes, so each home that should publish a ledger needs its own flag.
While the flag is absent, each producer performs one file-existence test and writes nothing to the ledger.
The session-id lookup that fills a task's `session_id=` and `session_account=` in its task record is not gated by this flag, but its `task.session` line is written only while the flag is present, so no lasting copy of the id is kept when the ledger is off.

## The file

The ledger is `state/fleet-ledger.jsonl` in that home, in JSON Lines format: one JSON object per line, each ending in a newline.
Records are only ever appended, in the order they are written.

Every record carries these members:

| Member  | Meaning                                                   |
| ------- | --------------------------------------------------------- |
| `v`     | Record format version, currently `1`                      |
| `ts`    | Unix time in seconds when the record was written          |
| `event` | One of the event names below                              |
| `task`  | The firstmate task id the record is about, or `null` when it is about no task |

Readers must ignore members and events they do not recognize, so later versions can add them without breaking existing readers.

## Events

| Event              | Extra members                                  | Written when |
| ------------------ | ---------------------------------------------- | ------------ |
| `task.dispatched`  | `kind`, `project`, `harness`, `model`          | A new worker or second mate is launched. A relaunch of an existing task is not recorded. |
| `task.session`     | `spawn_gen`, `started`, `relaunch`, `kind`, `project`, `harness`, `model`, `session_id`, `session_account` | A worker or local second mate starts or restarts, and again when a delayed session id is resolved afterwards. |
| `task.status`      | `state`, `key`, `text`                         | A complete, nonblank line in the task's status log is captured. |
| `task.pr_ready`    | `pr`                                           | Firstmate records the task's PR as ready for review. |
| `task.merged`      | `via` (`"pr"` or `"local"`), plus `pr` when `via` is `"pr"` | The task's PR merge is recorded, or its local-only branch landed. |
| `task.cleaned_up`  | none                                           | The task's worker and local copy were removed. |
| `router.verdict`   | `seq`, `kind`, `class`, `rule`, `actor`, `woke` | The model-free router classed a queued notification, before firstmate read it. |
| `decision.made`    | `event`, `woke`, `wakes`, `class`, `rule`, `attempts`, `verdict`, `summary`, `started`, and sometimes `kind`, `captain`, `go_live`, `hand_to_live`, and `refused` | The opt-in [dispatcher](dispatcher.md) finished handling one event. |
| `fyi.posted`       | `key`, `title`, `author`                       | An FYI notice was posted to Quarterdeck through `bin/fm-quarterdeck.sh fyi`. |
| `notice.missed`    | `key`, `title`, `author`                       | The captain marked a posted FYI notice as needing an answer (`action: "needs-answer"`). |

`task.dispatched` members: `kind` is `ship`, `scout`, or `secondmate`; `project` is the project directory name, or `null` for a remote second mate; `harness` names the agent tool; `model` is the requested model, or `null` for the tool's default.

`task.session` members: `spawn_gen` is the task record's start incarnation token; `started` is the start epoch in seconds parsed from `spawn_gen`, or `null` when unavailable; `relaunch` is `false` for a fresh start and `true` for a restart (each restart appends a new line while earlier lines stay); `kind`, `project`, `harness`, and `model` match `task.dispatched`; `session_id` is the tool's own session or conversation id (assigned at launch with `--session-id` for Claude and Pi when supported, resolved from the tool's session files by process and working folder for `agy` and fallback launches, or `"not known"` when the tool gives none or before delayed resolution completes); `session_account` is the safe account folder name (never an email address, key, or absolute home path), or `"not known"`.
When a delayed lookup resolves `session_id` after launch, a second `task.session` record is appended carrying the same `spawn_gen` and the resolved `session_id`.

`task.pr_ready` members: `pr` is the PR's full URL.
It is written each time firstmate records a PR for the task, so registering a replacement PR, or the same PR again, writes another record; recording the PR again as part of merging it writes none.

`task.status` members: `state` is the status line's leading word, such as `working`, `needs-decision`, `blocked`, `paused`, `done`, `failed`, or `resolved`, or `null` when the line has none.
`key` is the line's `[key=...]` decision key, or `null`.
`text` is the status line after its first colon, verbatim, capped at 2000 characters; if the line has no colon, it is the whole line.

`router.verdict` members: `seq` is the notification's queue sequence number; `kind` is `signal`, `stale`, `check`, or `heartbeat`; `class` is `record`, `script`, `show`, or `model`; `rule` names the rule that decided it; `actor` is `main` or `branch`, the supervisor about to read it; `woke` is when the notification was queued, in epoch seconds, or `null` when that is unknown.
`task` is the task the queue row names, or `null` when it names none. A stale row's key is a window target; it names the task whose metadata records that window, and `null` when no metadata does.
In a home without the dispatcher the router only logs: nothing it decides changes what firstmate does, so a reader compares each verdict with that task's later records to see what firstmate actually did.
`bin/fm-router.sh` owns the rule table, and each queue sequence is logged once.

`decision.made` members: `event` is the event's id, and a reader treats a second record with the same `event` as a repeat; `woke` is when its first notification was queued, in epoch seconds, and `wakes` lists its notifications as `<queued time>-<sequence number>`.
`class` and `rule` are the router's, and `attempts` counts the conversations started, `0` when none was needed.
`verdict` is `routine`, `captain`, `failed`, or `interrupted`; `captain` and `failed` mean the captain was told, and the `captain` member holds up to 600 characters of what was said.
`summary` is at most 200 characters, and `started` lists what the decision set going.
`go_live` says how a change the decision merged went live, and `refused` lists the worker starts a gate refused, each with `task` and `reason`.
`interrupted` marks an attempt that ended without a decision after it ran something: its `event` has a suffix of its own, it has no `wakes`, and the event's own record follows once it is decided.
A promise noted with `bin/fm-followup.sh note` is a `decision.made` record too, with class `note` and verdict `promise`.
A repeat look a script booked again without a conversation has class `look`, rule `facts-unchanged`, and verdict `routine`.
A Quarterdeck press applied without starting a model has class `script`, rule `quarterdeck-applied`, `attempts: 0`, and verdict `routine`.
An event the router only files writes no `decision.made`, because its `router.verdict` record already says so.

`fyi.posted` members: `key` is the notice's Quarterdeck key (`fm-news:<home-id>:<id>`), `title` is its title, and `author` is who posted it (`dispatcher` when the dispatcher posted it, or the home id).

`notice.missed` members: `key` and `title` identify the FYI notice the captain converted with `action: "needs-answer"`, and `author` is the recorded author from `fyi.posted` (or the home id when none was recorded).

Example:

```json
{"v":1,"ts":1790132857,"event":"task.dispatched","task":"fix-login","kind":"ship","project":"webapp","harness":"claude","model":null}
{"v":1,"ts":1790132857,"event":"task.session","task":"fix-login","spawn_gen":"s1790132857.42.100","started":1790132857,"relaunch":false,"kind":"ship","project":"webapp","harness":"claude","model":null,"session_id":"550e8400-e29b-41d4-a716-446655440000","session_account":".claude"}
{"v":1,"ts":1790132870,"event":"task.status","task":"fix-login","state":"working","key":null,"text":" bug reproduced"}
{"v":1,"ts":1790133400,"event":"task.status","task":"fix-login","state":"done","key":null,"text":" PR https://github.com/acme/webapp/pull/7 checks green"}
{"v":1,"ts":1790133410,"event":"task.pr_ready","task":"fix-login","pr":"https://github.com/acme/webapp/pull/7"}
{"v":1,"ts":1790133900,"event":"task.merged","task":"fix-login","via":"pr","pr":"https://github.com/acme/webapp/pull/7"}
{"v":1,"ts":1790133960,"event":"task.cleaned_up","task":"fix-login"}
```

## Limits

- A worker using the current status command in its instructions records its line immediately after appending it, while the ledger is enabled.
  The supervision monitor's regular poll is the backstop: it records any line the immediate write missed, and does not record again a line that write already recorded.
  These lines still trail the status log by up to one poll interval, or until the monitor next runs when none is running:
  - lines firstmate itself writes to a task's status log, such as a recorded answer, a failed launch, a relayed pending reply, or a second mate's report line;
  - lines from workers whose instructions predate this, or that append without running the instruction's full command;
  - lines a remote second mate reports, which reach this home through firstmate's relay;
  - lines written while the immediate record fails, for example when the ledger file cannot be written.
  Recording `task.pr_ready`, `task.merged`, or `task.cleaned_up` first records that task's pending status lines.
- Captured status lines are delivered at least once unless a write fails or a crash loses unflushed records: an interrupted capture can repeat records, so a reader that must not double-count should tolerate duplicates.
- A status record can appear just before its task's `task.dispatched` record when the worker writes a status line in the moment between its launch and that record.
- When a home turns the ledger on, status lines already in a live task's log are recorded on that task's next capture (which may be a worker status command, PR registration, merge, cleanup, or monitor poll); tasks dispatched or cleaned up while the flag was absent have no record of that.
- There is no sequence number and no gap detection.
- Writes are plain appends with no forced flush to disk, so a machine crash can lose the newest records.
- The file is never rotated and grows until truncated.
  To truncate it, stop reading, then empty it with `: > state/fleet-ledger.jsonl`; later records append to the empty file.
- The ledger copies status text verbatim from the home's `state/` directory and adds no scrubbing, so give its readers exactly the trust you give `state/`.

## Not included

These are possible follow-ups, deliberately left out of this version:

- primary-session start, away-mode, and quiet-mode events;
- whether a worker is currently working or idle, and when a turn ends; see the [runtime backend event sources](architecture.md#runtime-session-backends) for native activity observations;
- sequence numbers and gap detection;
- rotation and continuity across rotated files;
- backfill or replay of events from before the ledger was turned on;
- secret scrubbing beyond what status lines already contain, and privacy guarantees stronger than those of `state/`.

`bin/fm-fleet-ledger.sh`'s header owns the writer mechanics and lists every producer.
