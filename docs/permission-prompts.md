# Permission prompts

This document is the authoritative human-readable contract for how Firstmate settles a permission prompt that stops a Claude Code session.
`bin/fm-permission-hook.sh` answers the prompt, `bin/fm-permission.sh` lists and answers the waiting ones, and `bin/fm-permission-lib.sh` owns the records; their headers own the exact mechanics.

## Purpose

Claude Code asks before a few actions even under `--dangerously-skip-permissions`, such as a removal that could reach a system, home, or workspace folder, or a change to a protected file.
An unattended session then sits at the prompt.
[rm-guard](rm-guard.md) removes the most common cause before the prompt appears, and this hook settles the rest.

## The setting

`config/permission-prompts` holds one word for the whole fleet.
It is read each time a prompt appears, and a change also reaches a prompt that is already waiting for an answer.

| Value | What happens to a permission prompt |
| --- | --- |
| `decide` (default) | One fresh model conversation reads the action, its stated purpose, and what the session said just before, then allows it once or refuses it with a reason the session can act on. |
| `approve` | It is allowed at once, with no review. |
| `ask` | It waits for the captain, on the Waiting on you page or from the command. |

A decision that is late, unreadable, or fails is a refusal with a reason, so a `decide` session never waits on the captain.
A missing or damaged file means `decide`, so damage never approves.
The decision uses the model the [dispatcher](configuration.md) uses, can read files but run nothing, and always refuses a merge, a release, or spending money.
Merge, release, and spending rules are unchanged by any value: `approve` settles Claude Code's prompt and grants no other authority.

A question (`AskUserQuestion`, or approval of a plan) always waits for the captain, whatever the setting.

## Waiting for the captain

A prompt or question that has waited about 30 seconds gets one item on the page, when [Quarterdeck](quarterdeck.md) is on.
The item names the session, the action or question, the stated purpose, and when it was asked.
It is published under the Quarterdeck session `<home-id>.permissions` with the key `fm-permission:<home-id>:<prompt-id>`, so the answer listener for captain calls never takes it.
A home whose id [belongs to another home](quarterdeck.md#one-home-per-id) publishes no prompts; they wait in the session and for `bin/fm-permission.sh`.

`Approve` allows that prompt once and never "always".
Any other answer refuses it, and the words are passed to the session.
An `AskUserQuestion` form gets one card per question on the page, each with that question's options; a single question keeps the one key above, and each question of a several-question form gets `fm-permission:<home-id>:<prompt-id>:<n>`, counting from 1.
A question that allows several picks is published with `--several` when the installed page command declares that flag, and its answer is read from the card's structured picks rather than split on commas, ignoring an empty, unknown, duplicate, or malformed pick list.
The form is answered once, when every question has a valid answer.
When the installed page command lacks `--several`, a form containing a several-pick question falls back to one text-only card saying to answer it in the session; an approval of a plan (`ExitPlanMode`) always does the same.

The answer is given to the hook process holding exactly that prompt, and Claude Code applies it to that prompt only.
Nothing types into the session, so an answer cannot reach a different prompt.
Before using an answer the hook checks that the call still has no result; when it has one, nothing is sent and the item says so.

An item, or every card of a question form, closes when the prompt is answered anywhere, when Claude Code gives up on it, or when the session ends.
An action approved on the session's own screen closes its item when the action finishes.
The hook prints its decision first and then closes the item, and each page command is held to `FM_PERMISSION_CLI_TIMEOUT` seconds (default 20).
When the page does not take the close, the record stays, marked settled, no longer listed or answerable, and the next `bin/fm-permission.sh sweep` retries it.
Only the page command's declared flags are passed, so the older `attention-axi` shows the item without the context fields.

With the page off, a waiting prompt stays on the session's screen and `bin/fm-permission.sh` still answers a permission prompt or a single one-pick question.

## Records

Every finished prompt is one line in `state/permission-prompts/log.jsonl` with its text, session, answer, who answered, and why; the newest 2000 or so are kept.
`bin/fm-permission.sh log --fleet` reads them, newest first, with those of the local second mates.
A remote second mate's prompts are settled and recorded in its own home.

## Scope

- Supervisor sessions, primary and secondmate, load the hook from the tracked `.claude/settings.json`.
- Ship and scout workers load it from the `.claude/settings.local.json` that `bin/fm-spawn.sh` writes.
- A session reads its hooks when it starts, so one that was already running needs a restart.
- Agy runs with its own skip-permissions flag, which approves every tool call, and Pi has no permission system, so neither raises these prompts.
- The other harnesses have no registration here.

## Limits

- Claude Code refuses a dangerous removal by itself after two minutes at the prompt.
  With `ask`, `bin/fm-spawn.sh` turns that off for the sessions it launches; a session launched earlier, or started by hand, keeps the two minutes unless `CLAUDE_CODE_DISABLE_DANGEROUS_RM_TIMEOUT=1` was in its launch environment.
- Claude Code does not run this hook for its sandbox network prompts, and ignores an allow for a Monitor command.
- A T3 Code session has its own approval view, and this hook is not verified there.

## Verification

`tests/fm-permission.test.sh` pins the settings, the page item, the answers, and the records.
`tests/fm-permission-prompt-live-e2e.test.sh` proves them against the installed Claude Code, without spending tokens.
[Permission prompts under bypass mode](verification/runtime-backends.md#permission-prompts-under-bypass-mode) holds the dated result.
