#!/usr/bin/env bash
# fm-start-gate-lib.sh - one start gate for live sessions and dispatcher decisions.
#
# WHY. A home may refuse a worker start or relaunch with its own Claude Code
# PreToolUse hook on Bash, in the home-local .claude/settings.local.json: a cap
# on sessions of one kind, for example. A live supervisor session's Bash tool
# runs that hook. A decision conversation does not: its engine turn runs with
# --safe-mode, which loads no hook (bin/fm-supervision-engine-lib.sh). So the
# scripts that start workers run the hook themselves when the actor is a decision
# (bin/fm-lease-lib.sh owns the actors). Every other actor returns at once.
#
# WHAT RUNS. Each command hook whose matcher covers Bash, from
# <code root>/.claude/settings.local.json and, when it is another directory,
# <home>/.claude/settings.local.json, with the input Claude Code gives it: the
# start as tool_input.command, that directory as cwd and CLAUDE_PROJECT_DIR. A
# home with no such file, or with disableAllHooks, has no start gate. User-wide
# and tracked settings are not read.
#
# VERDICT. Refused on exit 2 (reason on stderr), a `deny` or `ask` permission
# decision (nobody is there to ask), `decision: block`, or `continue: false`. A
# gate that cannot give a verdict refuses too: unreadable settings, a hook that
# fails or runs out of time, or a matching hook that is not a command.
#
# RACE SAFETY. A hook counts task records, so the check and the publication of
# the new record are one step under the machine-wide lane-admission lock in the
# local root home: the caller takes it with fm_start_gate_lock, checks, and
# releases it once the record is published. Two decisions cannot both take the
# last place.
#
# REFUSAL. The caller prints `deferred:` with the reason and exits 75 before it
# changes anything, so the job stays queued. fm_start_gate_note keeps the reason
# with the event, and bin/fm-decision.sh puts it in the journal as `refused`.
#
# Requires bin/fm-wake-lib.sh, bin/fm-lease-lib.sh and bin/fm-timeout-lib.sh to
# be sourced first. No side effects on source. set -u / set -e safe.

fm_start_gate_applies() { [ "$(fm_lease_actor 2>/dev/null)" = decision ]; }

# Take the machine-wide lane-admission lock and set FM_START_GATE_LOCK to it.
fm_start_gate_lock() {  # <home>
  local root
  root=$(fm_firstmate_root_home "$1") || return 1
  fm_lock_acquire_wait_max "$root/state/.lane-admission.lock" 120 || return 1
  # shellcheck disable=SC2034 # Read by the sourcing callers.
  FM_START_GATE_LOCK="$root/state/.lane-admission.lock"
}

# Check one start. Returns 1 with FM_START_GATE_REASON when it is refused.
fm_start_gate_check() {  # <code-root> <home> <script name> <args...>
  local root=$1 home=$2 name=$3 dir seen='' file hooks hook command arg
  shift 3
  FM_START_GATE_REASON=
  command="bin/$name"
  for arg in "$@"; do command="$command $(printf '%q' "$arg")"; done
  for dir in "$root" "$home"; do
    dir=$(CDPATH='' cd -- "$dir" 2>/dev/null && pwd -P) || continue
    [ "$dir" != "$seen" ] || continue
    seen=$dir file="$dir/.claude/settings.local.json"
    [ -e "$file" ] || [ -L "$file" ] || continue
    hooks=$(jq -ce 'if type != "object" then error("not an object") elif .disableAllHooks == true then [] else
      [.hooks.PreToolUse // [] | .[] | (.matcher // "") as $m
        | select($m == "" or $m == "*" or ("Bash" | test("^(" + $m + ")$"))) | .hooks // [] | .[]] end' "$file" 2>/dev/null) || {
      FM_START_GATE_REASON="this home's start gate settings ($file) cannot be read"
      return 1
    }
    while IFS= read -r hook; do
      fm_start_gate_hook "$dir" "$hook" "$command" || return 1
    done < <(jq -c '.[]' <<< "$hooks")
  done
}

fm_start_gate_hook() {  # <dir> <hook json> <command>
  local dir=$1 hook=$2 input errors out rc=0 run
  run=$(jq -r 'if .type == "command" then .command // "" else "" end' <<< "$hook")
  if [ -z "$run" ]; then
    FM_START_GATE_REASON="this home's start gate has a hook that only a live session can run"
    return 1
  fi
  input=$(jq -cn --arg command "$3" --arg cwd "$dir" \
    '{session_id: "decision", hook_event_name: "PreToolUse", tool_name: "Bash", tool_input: {command: $command}, cwd: $cwd}')
  errors=$(mktemp "${TMPDIR:-/tmp}/fm-start-gate.XXXXXX") || { FM_START_GATE_REASON="the start gate could not run"; return 1; }
  out=$(cd "$dir" && CLAUDE_PROJECT_DIR="$dir" fm_run_timed "$(jq -r '.timeout // 60 | if type == "number" and . >= 1 then floor else 60 end' <<< "$hook")" \
    bash -c "$run" <<< "$input" 2> "$errors") || rc=$?
  case "$rc" in
    0)
      FM_START_GATE_REASON=$(jq -r 'if type != "object" then empty
        elif .hookSpecificOutput.permissionDecision? | . == "deny" or . == "ask" then .hookSpecificOutput.permissionDecisionReason // "no reason given"
        elif .decision? == "block" then .reason // "no reason given"
        elif .continue? == false then .stopReason // "no reason given"
        else empty end' <<< "$out" 2>/dev/null) || FM_START_GATE_REASON=
      ;;
    2) FM_START_GATE_REASON=$(cat "$errors"); FM_START_GATE_REASON=${FM_START_GATE_REASON:-no reason given} ;;
    124) FM_START_GATE_REASON="this home's start gate did not answer in time" ;;
    *) FM_START_GATE_REASON="this home's start gate failed (exit $rc): $(tail -n 1 "$errors")" ;;
  esac
  rm -f "$errors"
  FM_START_GATE_REASON=$(printf '%s' "$FM_START_GATE_REASON" | tr '\n\t' '  ' | cut -c1-600)
  [ -z "$FM_START_GATE_REASON" ]
}

# Keep why a decision's start was refused with its event, for the journal.
fm_start_gate_note() {  # <task> <reason>
  fm_start_gate_applies && [ -n "${FM_DECISION_ROWS_FILE:-}" ] || return 0
  jq -cn --arg task "$1" --arg reason "$2" '{task: $task, reason: $reason[0:300]}' \
    >> "$(dirname "$FM_DECISION_ROWS_FILE")/refused" 2>/dev/null || true
}
