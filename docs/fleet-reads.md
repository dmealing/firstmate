# Fleet reads

`bin/fm-fleet-read.sh` gives outside tools a documented way to look inside a firstmate home without spending model tokens: a worker's recent screen, a task's validation steps and findings, the commits on its branch, its PR checks, its change digest, the home's gate runs and change digests over a window, its explicit queue order, and its estate hold status.
It complements the append-only [fleet activity ledger](fleet-ledger.md), which records what happened; these commands answer what a task looks like right now.
This page is their contract.

## Calling it

```sh
FM_HOME=/path/to/home bin/fm-fleet-read.sh screen <task> [--lines N]
FM_HOME=/path/to/home bin/fm-fleet-read.sh validation <task>
FM_HOME=/path/to/home bin/fm-fleet-read.sh commits <task> [--limit N]
FM_HOME=/path/to/home bin/fm-fleet-read.sh checks <task> [--max-age SECS]
FM_HOME=/path/to/home bin/fm-fleet-read.sh gate-runs [--days N | --since EPOCH]
FM_HOME=/path/to/home bin/fm-fleet-read.sh digest <task>
FM_HOME=/path/to/home bin/fm-fleet-read.sh digests [--days N | --since EPOCH]
FM_HOME=/path/to/home bin/fm-fleet-read.sh queue-order
FM_HOME=/path/to/home bin/fm-fleet-read.sh hold
```

`FM_HOME` must be set explicitly; there is no default home.
`<task>` is a task id with a `state/<task>.meta` record in that home; `digest` also accepts a cleaned-up task that has only its `data/<task>/` directory left.

Each command prints exactly one JSON object on one line.
Every object carries `schema` (`fm-fleet-read.<command>.v1`) and `generated` (Unix seconds); task commands also carry `task`.
When the home and task resolve but the source cannot answer, the object has `"available": false`, a `reason`, and usually a `detail`, and the exit status is still 0, so a reader handles one shape.
Exit status 1 means `FM_HOME` is unset or not a directory, the task id is unknown or unsafe, or `jq` or `python3` is missing; exit status 2 means bad usage.
Readers must ignore members they do not recognize.

## Read-only guarantee

No command writes to the home or to a task's local copy, starts or steers a worker, or sends keystrokes to any pane.
The one write anywhere is the `checks` cache, which lives outside every home (see below).
Run them as often as a dashboard needs; none of them reaches a model.

## Commands

### screen

The last `N` lines (1-200, default 40) of the worker's terminal, read through the task's runtime backend capture.

| Member            | Meaning                                         |
| ----------------- | ----------------------------------------------- |
| `backend`         | The runtime backend the capture used            |
| `lines_requested` | `N`                                             |
| `lines`           | The captured lines, oldest first                |
| `ansi_lines`      | Optional; the same captured lines with ANSI colour codes from the runtime's formatted capture (`herdr pane read --format ansi`, `tmux capture-pane -e`), omitted when the runtime cannot supply it or that capture fails |
| `text`            | The same plain lines joined with newlines       |

Reasons when unavailable: `remote` (a remote second mate, whose pane lives on another machine), `no-endpoint`, `capture-failed` (including a herdr server that is not running, which `screen` never starts).

### validation

The task's newest no-mistakes run on its branch, read from no-mistakes' local state database.

| Member                 | Meaning |
| ---------------------- | ------- |
| `run`                  | `id`, `branch`, `status` (`pending`, `running`, `completed`, `failed`, `cancelled`), `head_sha`, `base_sha`, `pr_url`, `error`, `created_at`, `updated_at` |
| `awaiting_step`        | The step waiting at an approval gate, or `null` |
| `runs_on_branch`       | How many runs the branch has had |
| `steps[]`              | In pipeline order: `name`, `order`, `status` (such as `pending`, `completed`, `failed`, `skipped`, `awaiting_approval`, `fix_review`), `exit_code`, `duration_ms`, `started_at`, `completed_at`, `error`, `skip_reason`, `finding_count`, `risk_level` (the level the step recorded, such as `low`, `medium`, or `high`, or `null`) |
| `findings[]`           | Every step's current findings: `step`, `id`, `severity` (`error`, `warning`, `info`), `file`, `line`, `description`, `action` |
| `findings_by_severity` | Count of findings per severity |

The run is attributed by the task's registered project clone (`project=` in its record) and branch (`branch=`).
The state database is located from the task's local copy (`worktree=`), or the project clone when that copy is gone.
Reasons when unavailable: `no-branch`, `no-state` (no state database), `no-runs`, `state-unreadable`.

### commits

Commits on the task branch since its base, newest first, read from the task's local copy.

| Member      | Meaning |
| ----------- | ------- |
| `branch`    | The task branch, or `null` when its record names none |
| `base`      | The base ref compared against: the task's base branch when it has one, else the clone's default branch, choosing its remote-tracking or local ref by the rule `bin/fm-review-diff.sh`'s header owns, without fetching |
| `head`      | The ref read |
| `total`     | Commits in the range |
| `limit`     | `N` (1-500, default 50) |
| `truncated` | `true` when `total` exceeds `limit` |
| `commits[]` | `sha`, `author`, `authored_at`, `committed_at`, `subject` |

Reasons when unavailable: `no-worktree`, `no-base`, `git-failed`.

### checks

A summary of the checks on the task's recorded PR (`pr=` in its record), read with `gh-axi pr checks`.

| Member       | Meaning |
| ------------ | ------- |
| `pr`         | The PR's URL |
| `state`      | `passing`, `failing`, `pending`, `none` (no checks configured), or `unknown` |
| `total`      | Number of checks |
| `counts`     | Checks per conclusion, as gh-axi reports it (such as `pass`, `fail`, `pending`, `skip`) |
| `checks[]`   | `name`, `conclusion` |
| `fetched_at` | When the answer was read from the forge |
| `cached`     | `true` when it came from the cache |

An answer is reused for `--max-age` seconds (default 60; 0 always reads the forge and writes no cache).
The cache is one small file per PR under `FM_FLEET_READ_CACHE`, default `${XDG_CACHE_HOME:-~/.cache}/firstmate/fleet-read`, never inside a home.
Only GitHub PRs are read.
Reasons when unavailable: `no-pr`, `unsupported-pr`, `unsupported-forge`, `no-gh-axi`, `read-failed`.

### gate-runs

Every no-mistakes run on this home's project clones in a window: the last `--days N` days (default 7), or since `--since EPOCH`.

| Member      | Meaning |
| ----------- | ------- |
| `since`, `until` | The window, in Unix seconds |
| `count`     | Runs in the window |
| `by_status` | Runs per run status |
| `projects`  | This home's project clones known to no-mistakes |
| `runs[]`    | Newest first: `id`, `task`, `project`, `branch`, `status`, `pr_url`, `created_at`, `updated_at` |

A run belongs to the home when its repository is a clone under the home's `projects/` directory, so runs started by hand in those clones count too.
It reads one state database: the one `NM_HOME` names, else the one [`config/nm-home-resolver`](configuration.md#no-mistakes-home-resolver-confignm-home-resolver) answers for the home directory, else `~/.no-mistakes`.
On a home that runs one daemon per workspace, runs in the other databases are not listed.
`task` names a live task whose record has that branch, else a cleaned-up task whose run the opt-in `data/pipeline-spend.jsonl` ledger lists, else `null`.
Reasons when unavailable: `no-state`, `state-unreadable`.

### digest

One task's [change digest](change-digest.md), as its worker wrote it, with the provenance firstmate measured.

| Member              | Meaning |
| ------------------- | ------- |
| `digest`            | The worker's `change-digest.json`, verbatim |
| `schema_ok`         | `true` when the digest names the schema this firstmate knows |
| `flagged`           | `true` when the digest records at least one tripped focus rule, or its `flags` is not a list and so cannot be checked |
| `provenance`        | Firstmate's measured harness, model, effort, base, head, line counts, and per-file counts, or `null` |
| `provenance_source` | `live` when measured now from the task's record and local copy and that measurement lists at least one changed file, `recorded` when read from the provenance file because the live measurement lists none (including a cleaned-up task) and the file exists, `live` also when neither source lists a changed file and the task still has a record, or `null` when there is no task record and no recorded file |
| `group_lines[]`     | Per digest group: `type`, `files`, and the `added` and `removed` lines firstmate measured for those files, or `null` without provenance |
| `unlisted_files`    | Changed files firstmate measured that no group lists, or `null` without provenance |

Line counts cover the branch's committed diff against its base, by the same base rule `commits` uses.
Reasons when unavailable: `no-digest`, `digest-unreadable`.

### digests

Every change digest in this home written in a window: the last `--days N` days (default 30), or since `--since EPOCH`, by the digest file's modification time.

| Member      | Meaning |
| ----------- | ------- |
| `since`, `until` | The window, in Unix seconds |
| `count`     | Digests in the window |
| `flagged`   | How many of them record a tripped focus rule or have a `flags` that is not a list |
| `digests[]` | Newest first: `task`, `written_at`, `valid` (the digest names the schema this firstmate knows), `live` (the task still has a record), `pr_url`, `forge`, `summary`, `types`, `groups` (count), `flags` (count), `flagged`, `size` and `risk` (the largest across groups), `harness`, `model`, `effort`, `lines` |

A digest that is not a JSON object is listed with only `task`, `written_at`, and `valid` false.
`harness`, `model`, and `effort` come from the recorded provenance, else the task's live record; `lines` comes only from the recorded provenance.
Reasons when unavailable: `read-failed`.

### queue-order

The home's active explicit queue order from `data/queue-order`, filtered against this home's backlog so closed, running unheld in-flight, and vanished ids drop out silently ([queue order contract](configuration.md#queue-order-dataqueue-order)).

| Member    | Meaning |
| --------- | ------- |
| `present` | `true` when `data/queue-order` exists in this home, `false` when absent |
| `order[]` | Active queued and held task ids in explicit order (`[]` when absent or empty) |

Reasons when unavailable: `unreadable` (when `data/queue-order` is a symlink, non-regular file, or unreadable, or when the home's backlog cannot be read).

### hold

This home's [secondmate estate hold](configuration.md#secondmate-estate-hold-stateestate-holdjson) record (`state/estate-hold.json`) and the count of ship or scout workers still running in this home.

| Member | Meaning |
| --- | --- |
| `held` | `true` when `state/estate-hold.json` is present and valid, `false` when absent |
| `mode` | `"finish"` or `"stop"`, or `null` when not held |
| `actor` | Who set the hold, or `null` |
| `set_at` | UTC ISO-8601 time the hold was set, or `null` |
| `set_at_epoch` | Unix seconds when the hold was set, or `null` |
| `reason` | Optional hold reason, or `null` |
| `running` | Number of ship or scout workers currently running in this home |
| `running_workers` | Task ids of those running workers |
| `stopped_workers` | Task ids ended by `stop` mode on the active hold, or `[]` |
| `stopped_validations` | `{task, run_id}` validation runs aborted by `stop` mode on the active hold, or `[]` |

Reasons when unavailable: `hold-unreadable` (the record exists or is a symlink, and is unreadable or malformed).

## Limits

- `validation` and `gate-runs` read no-mistakes' own state database, which has no published schema; a no-mistakes release that changes it can make them report `state-unreadable` until this command follows.
- `validation` shows the newest run on the branch, which is the task's current run; earlier runs are counted but not detailed.
- `gate-runs` keeps only what no-mistakes keeps: a run it has pruned from its database is gone.
- `screen` returns what the terminal shows, including anything the worker printed, so give its readers the trust you give the worker's pane.

`bin/fm-fleet-read.sh`'s header owns the read-only mechanics of each command.
