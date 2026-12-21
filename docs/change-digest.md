# Change digest

A change digest is a short, structured summary of what a ship worker changed, grouped by the kind of change.
It answers at a glance whether a PR changed prompting, mechanics, metadata, or several of these, and how big, risky, and certain each part is.
A diff alone cannot say which change is a prompt fix and which is a mechanical fix, so the worker that built the change writes the digest from what it just built, with no extra model call.
Firstmate adds the facts it can measure itself, and a home's focus file can name red-flag rules that pause an autonomous merge for the captain.
This page owns what each member means.

## Where it lives

Two files sit under the home's `data/<task-id>/` directory:

| File | Written by | Holds |
| --- | --- | --- |
| `change-digest.json` | The ship worker, immediately before its ready report | The worker's own account of the change |
| `change-digest.provenance.json` | Firstmate only | The harness, model, and effort from the task's record, and line counts from the branch diff |

Every ship brief, in every delivery mode, tells the worker to write the digest; a promoted scout receives the same instruction.
`bin/fm-change-digest-lib.sh` renders that instruction, owns the generic default change types, and writes the provenance file.
Firstmate refreshes the provenance file each time it records the task's PR or external review, including just before a merge, and just before a local-only landing, so it outlives the task's record and local copy.
A measurement that finds no changed file never replaces a recorded one that has them.
Firstmate never takes the model, harness, effort, or line counts from the worker.

## The worker's digest

`change-digest.json` is one JSON object:

| Member | Meaning |
| --- | --- |
| `schema` | `fm-change-digest.v1` |
| `task` | The task id |
| `pr_url` | The PR, merge request, change, or review URL exactly as the forge printed it, or `null` when the change has none, such as a local-only branch |
| `forge` | The forge the URL belongs to, such as `github`, `gitea`, `gitlab`, `forgejo`, `gerrit`, `external`, or `none` |
| `summary` | Two lines that say what changed and why |
| `groups[]` | The changed files grouped by change type |
| `groups[].type` | One change type from the home's focus file, or from the default list without one |
| `groups[].why` | One line on why this part changed |
| `groups[].files` | Repository-relative paths in this group |
| `groups[].size` | `small`, `medium`, or `large` |
| `groups[].risk` | `low`, `medium`, or `high` |
| `groups[].confidence` | `low`, `medium`, or `high`: how sure the worker is that this part of the change is right |
| `absent_expected` | Change types the task would lead a reader to expect but the change does not contain, such as `prompt` for a task about model behavior |
| `flags[]` | Each red-flag rule the change trips: `rule`, the rule in its own words, and `reason`, one line on how the change trips it |

Readers must ignore members they do not recognize.

## The provenance file

`change-digest.provenance.json` is one JSON object with schema `fm-change-digest-provenance.v1`:

| Member | Meaning |
| --- | --- |
| `task` | The task id |
| `measured_at` | When firstmate measured it, in Unix seconds |
| `harness`, `model`, `effort` | From the task's record, or `null` when it names none |
| `branch`, `base`, `head` | The task branch, the base ref it was compared against, and the head commit measured |
| `lines` | `files`, `added`, and `removed` across the branch's committed diff, or `null` when the local copy could not be read |
| `files[]` | Per file: `path`, `added`, `removed`, and `binary` (a binary file counts no lines) |

## Focus rules and the merge pause

A home names its change types and red-flag rules in [`config/change-focus.md`](configuration.md#change-focus-configchange-focusmd).
The worker reads it when it writes the digest and records each rule the change trips in `flags[]`.

A digest with flags pauses an unattended merge: `bin/fm-pr-merge.sh` and, for local-only landing, `bin/fm-merge-local.sh` refuse to merge a task whose project merges under standing `yolo`, or any task while the away posture is active, and name each flag.
Firstmate then holds the task for the captain with the flag's reason instead of merging.
The captain can still merge it: on the captain's explicit word firstmate merges with `--captain-merge`, which is refused while the away posture is active.
With `yolo` off every merge is already the captain's call, so flags never refuse it.
A missing digest, or one whose `pr_url` names a different PR, never blocks a merge.
A `pr_url` that does not parse as a PR URL does not count as a different PR, and a local-only landing has no PR to compare.
A digest that exists but cannot be read pauses an unattended merge the same way, because its flags cannot be checked.
`fm_change_digest_gate` in `bin/fm-change-digest-lib.sh` owns the exact rule.

## Reading digests

Outside tools read digests through [`bin/fm-fleet-read.sh`](fleet-reads.md): `digest <task>` shows one, with line counts per group, and `digests` lists a home's recent digests.
Both are read-only and work for GitHub, Gitea, and other forges alike, because they report the URL as the worker gave it.
