# rm-guard PreToolUse hook

This document is the authoritative human-readable contract for the rm-guard.
`bin/fm-rm-command-policy.mjs` is the single decision owner, and its header owns the exact refused and allowed shapes.
`bin/fm-rm-pretool-check.sh` is the transport, and its header owns the exit and output contract.

## Purpose

Claude Code stops at a permission prompt for an `rm` or `rmdir` whose path falls to the filesystem root when a variable in it is empty.
It does so even under `--dangerously-skip-permissions`, no permission rule can switch it off, and an unattended session waits at the prompt until Claude Code gives up on it.
The typical command is a session's own scratch cleanup, `rm $S/[12].md`.

The guard refuses that command before the prompt and hands back the form that runs without one, `"${S:?}"/[12].md`.
The rewrite is also the safer command: the shell stops with an error when the variable is empty.

The guard is not a sandbox and approves nothing.
A removal it does not recognize, and any syntax it cannot read, goes on to Claude Code's own check unchanged.

## Scope

The guard runs in every Claude Code session Firstmate starts.

- Supervisor sessions, primary and secondmate, load it from the tracked `.claude/settings.json`.
- Ship and scout workers load it from the `.claude/settings.local.json` that `bin/fm-spawn.sh` writes, because the tracked hooks stand down under `FM_TASK_ID` and most projects have none.

Other harnesses do not raise this prompt, so they have no registration.
The transport also ignores a payload from another host that loads Claude settings.

## Known gaps

Two shapes still reach Claude Code's prompt, because its reason for asking is not an empty variable that a rewrite could guard:

- a removal after a directory change it cannot follow, such as `cd $S && rm -f *`
- a value known only when a nested script runs, such as `bash -c 'rm -f "$1"/*' _ "$S"`

## Verification

`tests/fm-rm-pretool-check.test.sh` pins the decisions and the transport.
`tests/fm-permission-prompt-live-e2e.test.sh` proves the order against the installed Claude Code, without spending tokens.
[Permission prompts under bypass mode](verification/runtime-backends.md#permission-prompts-under-bypass-mode) holds the dated result.
