---
name: tiered-research
description: >-
  Load before splitting a multi-source or token-heavy research ask into cheap gathering scouts and one strong-model synthesis scout, and when checking a gathering report before synthesis.
user-invocable: false
metadata:
  internal: true
---

# Tiered research

Use this pattern for multi-source, cross-project, or token-heavy research, audits, comparisons, and decision-support asks where collecting raw data inside a strong-reasoning model would spend unnecessary tokens.
Split the work into two stages over existing scout machinery: bounded gathering scouts on the cheapest fitting workers write fixed-format fact reports within a strict size cap, and one strong-model synthesis scout reads only those compact outputs, spot-checks load-bearing figures, analyzes trade-offs, and recommends.
Skip this pattern when existing reports or established evidence already answer the question, when the ask is a small single-source lookup, or when diagnosing a reported bug (use [`diagnostic-reasoning`](../diagnostic-reasoning/SKILL.md) instead).

## Existing machinery and dispatch

Do not build a new orchestrator, delegation wrapper, or custom verifier for tiered research.
Run every gathering pass and the final synthesis pass as an ordinary scout task:

1. File each slice with `bin/fm-tasks-axi.sh add --epic <research-task-id> --piece-of <research-task-id>`, a `--description`, and a `--criterion` as a working-log row under the one approved research task, naming that task in its note.
   A slice is a piece of that task, never new work of its own (`AGENTS.md` section 10).
2. Scaffold each brief with `bin/fm-brief.sh <task-id> [<repo-name>] --scout`.
3. Select each worker through the home's configured [crew dispatch profiles](../../../docs/configuration.md#crew-dispatch-profiles-configcrew-dispatchjson), using `bin/fm-dispatch-resolve.sh` when [typed dispatch resolution](../../../docs/configuration.md#typed-dispatch-resolution-env-fm_dispatch_provider-fm_dispatch_model) is enabled, [`quota-array-dispatch`](../quota-array-dispatch/SKILL.md) for profile arrays and declared accounts, and [`harness-adapters`](../harness-adapters/SKILL.md) for launch and effort rules (`AGENTS.md` section 4 owns the intake boundary).
4. Launch each scout with `bin/fm-spawn.sh <task-id> <project-dir> --scout` and the resolved profile flags.

Route each gathering slice to the cheapest configured worker profile that fits its work:

- A local model for bounded local-record reading, log counts, or structured file inventories.
- Gemini for broad multi-file collection, repository queries, or external web gathering.
- Sonnet or Opus when a gathering slice requires nuanced code reading or record interpretation.

Run independent gathering slices in parallel when project capacity and quota permit.
Reserve the home's strong-reasoning profile for the single synthesis scout, launched only after every required gathering scout finishes and passes the pre-synthesis check below.

## Stage 1: Gathering scout brief and fixed format

Keep each gathering slice focused on one coherent data surface (for example local fleet records, repository and CI history, or outside practice) so outputs do not overlap.
In the gathering scout's `## Firstmate spec`, write every path as an absolute path, because the scout's working directory is the target project's worktree (`data/<id>/` in this skill means that task's data directory under the active home).
State:

- The exact questions and scope boundaries for the slice.
- The exact paths or commands authorized outside the scratch worktree, satisfying the scout brief's bounded-search rule.
- The deliverable directory `data/<gather-id>/` holding `report.md`, `facts.tsv`, any sibling `*.tsv` tables, and any saved helper scripts or extracts (`bin/fm-spawn.sh` already grants each scout access to its own `data/<id>/` directory and the code root's `.agents/skills/`).
  State that those companion files under `data/<gather-id>/` are part of the report deliverable so the scout writes nothing outside its scratch worktree except its status file and files inside `data/<gather-id>/`.
- A pointer to `<FM_ROOT>/.agents/skills/tiered-research/SKILL.md`, the absolute code-root path, so the scout follows this exact output format.

Every gathering scout must produce the following fixed format under `data/<gather-id>/`.
Every `source_command`, `file:line` reference, and sample `evidence` entry must still reproduce after the gathering scout is torn down, so none may name its worktree or scratch files.
Read project files from the project clone or a pinned revision, and save any needed helper script or extract under `data/<gather-id>/`, naming it by its path relative to that directory.

1. **15 KB prose cap on `report.md`.**
   Keep `data/<gather-id>/report.md` at or under 15,360 bytes (15 KB) of prose and inline summary tables.
   Put all bulk lists, raw breakdowns, and appendices into sibling TSV files beside `report.md`, and never restate the same totals in prose across several sections.
   Check the file size with `wc -c` before reporting done and trim or move detail into TSV files if it exceeds 15 KB.

2. **Facts file (`facts.tsv`).**
   Write `data/<gather-id>/facts.tsv` as a tab-separated file with one header row, one row per reported figure, and no embedded tabs or newlines inside cells, so the synthesis pass can read compact structured rows instead of scanning prose.
   Use these six exact columns:

   `id	figure	value	window	source_command	confidence`

   - `id`: short stable key (for example `F01`, `F02`) cited by `report.md` and the synthesis spot-check table.
   - `figure`: plain description of what was counted or measured.
   - `value`: exact number, rate, or range with its unit.
   - `window`: exact time range, snapshot date, or population scope.
   - `source_command`: exact read-only command, query, or file path and filter that reproduces the value.
   - `confidence`: strictly one of `measured` (complete count or query over primary records), `sampled` (extrapolated from a verified sample), or `heuristic` (keyword, regex, or approximate classification).

3. **Tables as sibling TSV files.**
   Write every table or list longer than five rows to a named TSV file beside `report.md` (for example `by-project.tsv` or `open-items.tsv`).
   Keep only the top rows (typically the top five, plus a total or remainder row when useful) and the TSV filename inline in `report.md`.
   Never inline multi-hundred-row appendices or long per-item tables when a few top rows carry the distribution.

4. **Settings inventory (when settings matter).**
   Whenever configuration flags, feature toggles, or per-home or per-project settings bear on the ask, include a compact table (or `settings.tsv` with key differences inline) showing each relevant optional setting across every in-scope location as `on`, `off`, its value, or `absent`.
   Omit this section only when settings are genuinely irrelevant to the research ask, and state that briefly.

5. **Settled rulings and constraints.**
   List every standing decision, policy, or captain preference that constrains the figures or open options as one line each, with its recorded date (when available) and where it is recorded (`file:line` or record reference).
   Putting constraints beside the figures keeps the synthesis pass from proposing silent reversals and makes any evidence-backed reversal explicit.

6. **Sample check for any count that drives a decision.**
   Before reporting an aggregate count that a recommendation or decision rests on - especially queue totals, status-tag counts, or heuristic classifications - verify a sample of 30 to 40 items against the underlying primary records.
   Record the per-item check in a sibling TSV (for example `sample-<topic>.tsv` with columns `item	recorded_label	verified_verdict	confidence	evidence`).
   Summarize the sampling method (such as random, stratified, or oldest-first), sample breakdown, and resulting corrected estimate or range in `report.md`.
   Never present an unchecked label count or keyword heuristic as ground truth.

7. **Gaps section.**
   State explicitly what was not measured, which sources, time windows, or populations were excluded, and why.
   Record missing timestamps, unlogged reasons, and unexamined surfaces so the synthesis pass never reads absence as zero.

8. **Outside sources table (when external research is included).**
   Record every external reference in a table with four fixed columns:

   `| claim | URL | verified (y/n) | date_read |`

   Mark `y` only when the scout fetched and verified the page content against the claim through the approved web or search tool, and mark `n` for search snippets, secondary citations, or unverified leads.

## Pre-synthesis check and input staging

Before spending strong-model tokens on synthesis, firstmate checks every gathering scout's output directly:

- Confirm `data/<gather-id>/report.md` exists and is at or under 15,360 bytes (`wc -c`).
- Confirm `data/<gather-id>/facts.tsv` exists with the six required columns, non-empty `source_command` values, and valid `confidence` labels (`measured`, `sampled`, `heuristic`).
- Confirm bulk tables live in sibling TSV files rather than inline walls, confirm any decision-driving aggregate count carries its 30-40 item sample check rather than an unchecked label or keyword total, and confirm every other applicable conditional section (settings inventory, settled rulings, gaps, outside sources) is present.

If a gathering output exceeds the size cap or omits required verification, steer or re-run that cheap gathering scout rather than asking the strong-model synthesis worker to repair missing groundwork.
Once a gathering scout passes this check and exposes no captain-owned calls of its own, let it close through [`captain-hold-lifecycle`](../captain-hold-lifecycle/SKILL.md) (`--none`) and tear it down through [`scout-completion`](../scout-completion/SKILL.md) after staging its outputs.

Before spawning the synthesis scout `<synth-id>`, copy each verified gathering scout's `report.md`, `facts.tsv`, sibling `*.tsv` files, and saved helper scripts or extracts into `data/<synth-id>/inputs/<gather-id>/`.
Staging copies inside `data/<synth-id>/` keeps every input inside the synthesis scout's own granted task data directory so harnesses that guard outside-directory reads never stall on permission prompts, and preserves an immutable snapshot of what the synthesis pass read.

## Stage 2: Strong-model synthesis scout

Dispatch one synthesis scout on the home's strong-reasoning profile using the same `bin/fm-brief.sh --scout` and `bin/fm-spawn.sh --scout` flow.
In its `## Firstmate spec`:

- Point it at `data/<synth-id>/inputs/` and list each staged gathering directory, against which relative helper and extract paths resolve.
- Instruct it to read only the compact gathering reports, `facts.tsv` files, and the specific TSV rows needed for its analysis, never re-running wholesale gathering passes.
- Name the exact read-only primary-source paths or tools authorized for spot-checking load-bearing figures.
- Require its report at `data/<synth-id>/report.md` to cover:
  1. **Spot-checks:** re-run the recorded `source_command` (or an independent read-only check against primary sources) for every figure the recommendations rest on, verify any unverified (`n`) outside URL that supports a recommendation, and report a concise table (`figure_id | gathered_value | spot_check_value | result`).
  2. **Not verified:** list any gathered figures, heuristics, or outside links taken without re-verification and note their limits.
  3. **Analysis and recommendations:** synthesize across slices, keep measured facts, sampled estimates (with ranges), and heuristics distinct, check every recommendation against the settled rulings list, and explicitly flag any proposal that reverses a standing ruling together with the evidence justifying it.
  4. **Action split:** separate changes ready under existing authority from decisions that require the captain's call, with a clear recommendation and options for each captain call.

## Completion and delivery

Before treating the synthesis scout as complete, follow [`captain-hold-lifecycle`](../captain-hold-lifecycle/SKILL.md) to register any genuine unresolved captain calls and [`scout-completion`](../scout-completion/SKILL.md) to record the report as the Done artifact.
Relay the plain-English findings, evidence, and decisions to the captain under `AGENTS.md` section 9.
A synthesis report and its recommendations are evidence, not authorization to change code; implementation still requires captain approval or existing lifecycle authority.
