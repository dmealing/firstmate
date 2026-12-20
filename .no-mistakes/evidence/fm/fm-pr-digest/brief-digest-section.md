# Change digest
Immediately before the `done:` line that reports your work ready for review - the PR, ready branch, published change, or uploaded review - write a change digest at `/mnt/scratch/fmdig-3063368/lab/data/npc-greet/change-digest.json`.
It is never required before a `done:` that only hands off to validation.
Write it from what you just built, with no extra model call or tool; it lives outside the worktree, so it never touches your branch.
Read `/mnt/scratch/fmdig-3063368/lab/config/change-focus.md` first if it exists: it is this home's list of change types with their definitions and its red-flag rules in plain words.
When it does not exist, use these default types and no red-flag rules:
- `prompt`: instructions or prompt text a model reads.
- `mechanics`: code that decides behavior - logic, control flow, engine or algorithm changes.
- `metadata/schema`: data shapes, schemas, migrations, or recorded metadata.
- `config`: configuration values, flags, and settings.
- `tests`: tests and test fixtures.
- `docs`: documentation read by people.
- `UI`: what a person sees or interacts with.
The digest is one JSON object of this shape:
```json
{"schema": "fm-change-digest.v1", "task": "npc-greet", "pr_url": "<full URL as the forge printed it, or null>", "forge": "<github, gitea, gitlab, forgejo, gerrit, external, or none>",
 "summary": ["<first line>", "<second line>"],
 "groups": [{"type": "<change type>", "why": "<one line>", "files": ["<repo-relative path>"], "size": "small|medium|large", "risk": "low|medium|high", "confidence": "low|medium|high"}],
 "absent_expected": ["<a change type the task would lead a reader to expect but the change does not contain>"],
 "flags": [{"rule": "<the red-flag rule, in its own words>", "reason": "<one line on how this change trips it>"}]}
```
Group the changed files by change type; put each changed file in the one group that best describes it.
`confidence` is how sure you are the group's change is right, not how sure you are of its description.
Check every red-flag rule against the whole change and record each one it trips in `flags`, or leave `flags` empty.
A flag pauses an autonomous merge until the captain decides, so never leave out a rule the change trips.
Do not record the model, harness, effort, or line counts: firstmate measures those itself.
