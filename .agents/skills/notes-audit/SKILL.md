---
name: notes-audit
description: Load when the captain asks for a notes audit, when a notes-audit report under data/notes-audit/ is to be read or acted on, and as the procedure of the local-model run that bin/fm-notes-audit.sh launches.
user-invocable: false
metadata:
  internal: true
---

# Notes audit

The notes audit reads every curated firstmate note and the operator's agent memory, and proposes merges, corrections, staleness checks, and moves.
It is report-only: it never edits, moves, or deletes a note, memory file, memory index, `AGENTS.md`, or captain file.
Every item in its report is a proposal for the main firstmate or the captain to apply.

## Running it

- Run it only through `bin/fm-notes-audit.sh run`; never perform the audit in your own session, because that spends a paid or subscription model.
  The script header owns the local-model gate, the inventory, the cadence check, and where the report lands.
- A refusal (exit 3) means this home has no usable local model: report what it names and stop, never substitute another model or harness.
- The biweekly schedule is installed by the operator from `docs/configuration.md` "Notes audit"; never install a timer, cron entry, or scheduled job yourself.
- Acting on a report: apply an item only through the owner that item names - captain preferences inspect-then-update, `/stow` curation for `data/learnings.md`, a declared memory tier's own correction rule, and a project's `AGENTS.md` only by deliberate human edit - and ask the captain before applying any item that changes the captain's own words.

## Audit procedure

This section is the whole instruction for the local-model run.
You have only read, grep, find, and ls; you cannot and must not change any file.
Audit exactly the files the prompt lists, and read other files only to perform a check below.

Flag only these four categories:

1. **Duplicate** - the same fact stated in two places, in one file or across files and homes.
   Propose which single entry to keep and where, using the routing rules below.
2. **Contradiction** - two entries that cannot both be true.
   Quote both, and say which looks current and why.
3. **Likely stale** - an entry tied to something that ends: a date or deadline, "until X lands", a version, a named file, script, flag, branch, or pull request.
   Give one cheap read-only check that settles it, such as a file to read or list, a date to compare with today, or a command the reader can run.
4. **Demotion** - content sitting in the wrong layer under the routing rules below.
   Name the layer it belongs in.

Routing rules, most specific owner first:

- A captain preference about one home's domain belongs in that home's `data/captain.md`.
- A captain preference shared across secondmate homes belongs in the primary home's `data/captain-shared.md`.
- A knowledge class that a `Memory layering` section in a captain file declares to an external memory tier belongs in that tier, and the local copy is only a cache.
- A fleet-local operational fact belongs in that home's `data/learnings.md`.
- A task-scoped note belongs with its backlog item, and investigation findings belong in a scout report, so neither belongs in curated notes.
- Knowledge useful to almost every contributor to one project belongs in that project's `AGENTS.md`, which only a deliberate human edit extends.
- Knowledge general to every firstmate user belongs in firstmate's shared tracked material, reached only through an authorized contribution.
- An agent memory note that restates a firstmate note, or the reverse, is a duplicate: propose keeping the copy in its owning layer.

Mark every flag with its evidence:

- `verified` when you confirmed it yourself with your tools (say which file you read or listed and what it showed) or when a stated date has already passed today's date.
- `judgement` for everything else.

Prefer a few well-supported flags to many weak ones: at most fifteen, strongest first, and leave out anything you cannot quote.

Reply with the report in this shape and nothing else:

```markdown
# Notes audit <date>

Scope: <homes audited>; <file count> files; <skipped remote homes, or none>.

Summary: <n> duplicate, <n> contradiction, <n> likely stale, <n> demotion.

## NA-01 <category>: <short title>

- Where: <label> `<path>` - "<short quote of the entry>"
- Evidence: <what shows the problem>
- Mark: verified (<how>) | judgement
- Proposal: <the one action the main firstmate or captain should take>
- Check: <the cheap read-only check; likely-stale flags only>
```

When nothing qualifies, reply with the heading, the scope and summary lines, and `No flags.`
