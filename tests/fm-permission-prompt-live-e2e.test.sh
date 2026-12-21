#!/usr/bin/env bash
# shellcheck disable=SC2016 # the commands under test hold literal $S on purpose
# Token-free installed Claude Code guard for the permission prompts Claude Code
# raises even in bypass permissions mode.
#
# Each case runs the installed `claude` interactively, the way Firstmate launches
# it, in a private tmux server with a clean environment, a private config
# directory and a synthetic key. Its only endpoint is a local scripted model
# (tests/fixtures/fm-claude-scripted-model.py) that asks for one Bash command, so
# no real model is called and no login is needed. The removals name only scratch
# files this script made.
#
# rm-guard (docs/rm-guard.md): the unguarded command still raises the prompt, so
# the guard is still needed; the guard refuses it with no prompt; and the rewrite
# it hands back, like a literal path, runs with no prompt.
#
# Enabled by default wherever claude, tmux, jq, node and python3 are installed;
# FM_PERMISSION_PROMPT_LIVE=1 makes an absent tool a failure, and =0 skips.
set -eu

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

fm_live_gate default-on FM_PERMISSION_PROMPT_LIVE claude tmux jq node python3

TMP_ROOT=$(fm_test_tmproot fm-permission-live)
CLAUDE_VERSION=$(claude --version 2>/dev/null | head -n 1)
PROMPT_TEXT='Do you want to proceed'

stop_sessions() {
  local lab
  for lab in "$TMP_ROOT"/lab/*; do
    [ -d "$lab" ] || continue
    tmux -S "$lab/tmux.sock" kill-server 2>/dev/null || true
    [ ! -s "$lab/model.pid" ] || kill "$(cat "$lab/model.pid")" 2>/dev/null || true
  done
}
# lib.sh's own EXIT trap is fm_test_cleanup; this one replaces it, so it must run it too.
trap 'stop_sessions; fm_test_cleanup' EXIT

# start_session <label> <settings-json> <command>: start one session that is asked
# to run <command>, with S naming a scratch folder that holds 1.md, 2.md and keep.md.
start_session() {
  local lab=$TMP_ROOT/lab/$1
  mkdir -p "$lab/config" "$lab/home" "$lab/work/notes"
  touch "$lab/work/notes/1.md" "$lab/work/notes/2.md" "$lab/work/notes/keep.md" "$lab/results"
  printf '%s\n' "$2" >"$lab/settings.json"
  jq -n --arg command "$3" '{name: "Bash", input: {command: $command, description: "Remove two scratch notes"}}' >"$lab/step.json"
  jq -n --arg work "$lab/work" '{hasCompletedOnboarding: true, theme: "dark", bypassPermissionsModeAccepted: true,
    projects: {($work): {hasTrustDialogAccepted: true, hasCompletedProjectOnboarding: true}},
    customApiKeyResponses: {approved: ["k-ant-synthetic-only"], rejected: []}}' >"$lab/config/.claude.json"
  python3 -I "$ROOT/tests/fixtures/fm-claude-scripted-model.py" "$lab/port" "$lab/step.json" "$lab/results" &
  printf '%s\n' "$!" >"$lab/model.pid"
  for _ in $(seq 1 50); do
    [ -s "$lab/port" ] && break
    sleep 0.1
  done
  [ -s "$lab/port" ] || fail "the scripted model did not start for $1"
  tmux -S "$lab/tmux.sock" -f /dev/null new-session -d -x 180 -y 50 -c "$lab/work" \
    env -i PATH="$PATH" HOME="$lab/home" TERM=xterm-256color LANG=C.UTF-8 S="$lab/work/notes" \
    CLAUDE_CONFIG_DIR="$lab/config" ANTHROPIC_API_KEY=sk-ant-synthetic-only \
    ANTHROPIC_BASE_URL="http://127.0.0.1:$(cat "$lab/port")" \
    DISABLE_AUTOUPDATER=1 CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 \
    claude --dangerously-skip-permissions --settings "$lab/settings.json" "go"
}

screen() { tmux -S "$TMP_ROOT/lab/$1/tmux.sock" capture-pane -p 2>/dev/null || true; }

# settle <label>: wait for the session to prompt or finish the command, and set
# OUTCOME to `prompt` or `finished` and RESULT to the text the model got back.
settle() {
  local lab=$TMP_ROOT/lab/$1
  OUTCOME='' RESULT=''
  for _ in $(seq 1 300); do
    if [ -s "$lab/results" ]; then
      OUTCOME=finished
      RESULT=$(jq -r '.content | if type == "array" then map(.text // "") | join("\n") else . end' "$lab/results")
      return 0
    fi
    if screen "$1" | grep -qF "$PROMPT_TEXT"; then
      OUTCOME=prompt
      return 0
    fi
    sleep 0.1
  done
  screen "$1" >&2
  fail "claude $CLAUDE_VERSION neither prompted nor ran the command for $1"
}

notes() { find "$TMP_ROOT/lab/$1/work/notes" -type f -exec basename {} \; | sort | tr '\n' ' '; }

PLAIN='{"skipDangerousModePermissionPrompt":true}'
GUARDED=$(jq -cn --arg guard "'$ROOT/bin/fm-rm-pretool-check.sh'" '{skipDangerousModePermissionPrompt: true,
  hooks: {PreToolUse: [{matcher: "Bash", hooks: [{type: "command", command: $guard}]}]}}')
SHAPE='rm $S/[12].md'
REWRITE='"${S:?}"/[12].md'

start_session unguarded "$PLAIN" "$SHAPE"
start_session refused "$GUARDED" "$SHAPE"
start_session rewritten "$GUARDED" "rm $REWRITE"
start_session literal "$GUARDED" "rm $TMP_ROOT/lab/literal/work/notes/[12].md"

settle unguarded
[ "$OUTCOME" = prompt ] \
  || fail "claude $CLAUDE_VERSION no longer prompts for $SHAPE; docs/rm-guard.md needs a new look: $RESULT"
settle refused
[ "$OUTCOME" = finished ] || fail "claude $CLAUDE_VERSION prompted before the rm-guard refused $SHAPE"
assert_contains "$RESULT" "$REWRITE" "claude $CLAUDE_VERSION did not hand the rewrite back to the session"
[ "$(notes refused)" = '1.md 2.md keep.md ' ] || fail "a refused removal still removed files: $(notes refused)"
pass "Claude Code $CLAUDE_VERSION: the rm-guard refuses a possibly-empty-variable removal before the prompt"

for label in rewritten literal; do
  settle "$label"
  [ "$OUTCOME" = finished ] || fail "claude $CLAUDE_VERSION prompted for the $label removal"
  [ "$(notes "$label")" = 'keep.md ' ] || fail "the $label removal left: $(notes "$label"); result: $RESULT"
done
pass "Claude Code $CLAUDE_VERSION: the rewrite and a literal path run with no prompt"
