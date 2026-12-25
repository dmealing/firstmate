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
# The permission-prompt hook (docs/permission-prompts.md), against the same prompt
# with no rm-guard: each setting settles it, an answer reaches it with no key
# pressed, and a prompt settled on screen closes its record. The decision engine
# is a stub, so this says nothing about how good a real decision is.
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

# start_session <label> <settings-json> <command> [<step-json>]: start one session
# that is asked to run <command>, or to make the tool call in <step-json>, with S
# naming a scratch folder that holds 1.md, 2.md and keep.md.
start_session() {
  local lab=$TMP_ROOT/lab/$1
  mkdir -p "$lab/config" "$lab/home" "$lab/work/notes"
  touch "$lab/work/notes/1.md" "$lab/work/notes/2.md" "$lab/work/notes/keep.md" "$lab/results"
  printf '%s\n' "$2" >"$lab/settings.json"
  [ -z "${4:-}" ] || printf '%s\n' "$4" >"$lab/step.json"
  [ -n "${4:-}" ] || jq -n --arg command "$3" '{name: "Bash", input: {command: $command, description: "Remove two scratch notes"}}' >"$lab/step.json"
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

# hooked <label> <setting> [<decision>]: settings that register the prompt hook the
# way bin/fm-spawn.sh does, for a home of its own whose engine says <decision>.
hooked() {
  local lab=$TMP_ROOT/lab/$1
  mkdir -p "$lab/fm/state" "$lab/fm/config"
  printf '%s\n' "$2" >"$lab/fm/config/permission-prompts"
  jq -cn --arg result "${3:-}" '{type: "result", subtype: "success", is_error: false, result: $result}' >"$lab/fm/decision"
  printf '#!/bin/sh\ncat %s\n' "$lab/fm/decision" >"$lab/fm/engine"
  chmod +x "$lab/fm/engine"
  jq -cn --arg hook "FM_HOME='$lab/fm' FM_SUPERVISION_ENGINE_CLAUDE_BIN='$lab/fm/engine' FM_PERMISSION_PUBLISH_AFTER=0 QUARTERDECK_HOME='$lab/ledger' exec '$ROOT/bin/fm-permission-hook.sh' --task '$1'" \
    '{skipDangerousModePermissionPrompt: true, hooks: {PermissionRequest: [{hooks: [{type: "command", command: $hook, timeout: 86400}]}]}}'
}
permission() { FM_HOME="$TMP_ROOT/lab/$1/fm" "$ROOT/bin/fm-permission.sh" "${@:2}"; }
# waiting_id <label>: the id of the one prompt that session is stopped at.
waiting_id() {
  local id
  for _ in $(seq 1 300); do
    id=$(permission "$1" list | jq -r '.prompts[0].id // empty')
    [ -z "$id" ] || { printf '%s\n' "$id"; return 0; }
    sleep 0.1
  done
  screen "$1" >&2
  fail "claude $CLAUDE_VERSION showed no prompt to the hook for $1"
}
# expect_end <label> <notes left> <record>: the command ran or not, and how the
# prompt was recorded.
expect_end() {
  for _ in $(seq 1 300); do
    [ ! -s "$TMP_ROOT/lab/$1/results" ] || [ "$(permission "$1" log | jq '.entries | length')" = 0 ] || break
    sleep 0.1
  done
  RESULT=$(cat "$TMP_ROOT/lab/$1/results")
  [ -n "$RESULT" ] || { screen "$1" >&2; fail "claude $CLAUDE_VERSION never finished $1"; }
  [ "$(notes "$1")" = "$2" ] || fail "claude $CLAUDE_VERSION, $1: left $(notes "$1"); result: $RESULT"
  [ "$(permission "$1" log | jq -r '.entries[0] | "\(.answer) \(.by)"')" = "$3" ] \
    || fail "claude $CLAUDE_VERSION, $1: recorded $(permission "$1" log)"
  [ "$(permission "$1" list | jq '.prompts | length')" = 0 ] || fail "claude $CLAUDE_VERSION, $1: still listed as waiting"
}

QUESTION='{"name":"AskUserQuestion","input":{"questions":[{"question":"Which color?","header":"Color","multiSelect":false,
  "options":[{"label":"Blue","description":"b"},{"label":"Green","description":"g"}]}]}}'

start_session approve "$(hooked approve approve)" "$SHAPE"
start_session decide-allow "$(hooked decide-allow decide 'DECISION: allow - its own notes')" "$SHAPE"
start_session decide-refuse "$(hooked decide-refuse decide 'DECISION: refuse - name the folder')" "$SHAPE"
start_session ask-approve "$(hooked ask-approve ask)" "$SHAPE"
start_session ask-deny "$(hooked ask-deny ask)" "$SHAPE"
start_session screen-yes "$(hooked screen-yes ask)" "$SHAPE"
start_session screen-no "$(hooked screen-no ask)" "$SHAPE"
start_session question "$(hooked question approve)" '' "$QUESTION"

expect_end approve 'keep.md ' 'allowed setting'
expect_end decide-allow 'keep.md ' 'allowed firstmate'
expect_end decide-refuse '1.md 2.md keep.md ' 'refused firstmate'
assert_contains "$RESULT" 'name the folder' "claude $CLAUDE_VERSION did not give the session the reason"
pass "Claude Code $CLAUDE_VERSION: the hook allows or refuses a removal that bypass mode still prompts for"

id=$(waiting_id ask-approve)
settle ask-approve
[ "$OUTCOME" = prompt ] || fail "claude $CLAUDE_VERSION did not keep the prompt up while the hook waited"
permission ask-approve approve "$id" >/dev/null || fail "approve did not answer the prompt"
expect_end ask-approve 'keep.md ' 'allowed captain'
id=$(waiting_id ask-deny)
permission ask-deny deny "$id" 'keep those notes' >/dev/null || fail "deny did not answer the prompt"
expect_end ask-deny '1.md 2.md keep.md ' 'refused captain'
assert_contains "$RESULT" 'keep those notes' "claude $CLAUDE_VERSION did not give the session the reason"
id=$(waiting_id question)
permission question answer "$id" Green >/dev/null || fail "answer did not answer the question"
expect_end question '1.md 2.md keep.md ' 'answered captain'
assert_contains "$RESULT" 'Green' "claude $CLAUDE_VERSION did not give the session the answer"
pass "Claude Code $CLAUDE_VERSION: approve, deny and answer reach the waiting prompt with no key pressed"

for choice in screen-yes:1 screen-no:2; do
  label=${choice%:*}
  waiting_id "$label" >/dev/null
  settle "$label"
  tmux -S "$TMP_ROOT/lab/$label/tmux.sock" send-keys "${choice#*:}"
done
expect_end screen-yes 'keep.md ' 'answered session'
for _ in $(seq 1 100); do
  [ "$(permission screen-no list | jq '.prompts | length')" != 0 ] || break
  sleep 0.1
done
[ "$(permission screen-no log | jq -r '.entries[0].by')" = session ] || fail "claude $CLAUDE_VERSION: a prompt refused on screen stayed open"
[ "$(notes screen-no)" = '1.md 2.md keep.md ' ] || fail "a removal refused on screen ran"
pass "Claude Code $CLAUDE_VERSION: a prompt answered on screen closes its record"

if command -v firstmate-quarterdeck >/dev/null 2>&1 \
  && firstmate-quarterdeck add --help 2>/dev/null | grep -q -- '--several'; then
  MIXED_SEVERAL='{"name":"AskUserQuestion","input":{"questions":[{"question":"Which color?","header":"Color","multiSelect":false,"options":[{"label":"Blue","description":"b"},{"label":"Green","description":"g"}]},{"question":"Which flavors?","header":"Flavors","multiSelect":true,"options":[{"label":"Alpha, beta","description":"ab"},{"label":"Gamma","description":"g"},{"label":"Delta","description":"d"}]}]}}'
  mixed_settings=$(hooked mixed-several approve)
  printf 'cli=firstmate-quarterdeck\nhome-id=live-several\nlabel=Live several\n' >"$TMP_ROOT/lab/mixed-several/fm/config/quarterdeck"
  start_session mixed-several "$mixed_settings" '' "$MIXED_SEVERAL"
  keys=()
  for _ in $(seq 1 300); do
    keys=()
    while IFS= read -r k; do [ -z "$k" ] || keys+=("$k"); done \
      < <(jq -r '.pageKeys[]?' "$TMP_ROOT"/lab/mixed-several/fm/state/permission-prompts/open/*/request.json 2>/dev/null || true)
    [ "${#keys[@]}" -eq 2 ] && break
    sleep 0.1
  done
  [ "${#keys[@]}" -eq 2 ] || { screen mixed-several >&2; fail "claude $CLAUDE_VERSION did not publish both cards for mixed-several"; }
  QUARTERDECK_HOME="$TMP_ROOT/lab/mixed-several/ledger" firstmate-quarterdeck answer "${keys[0]}" Green >/dev/null \
    || fail "firstmate-quarterdeck could not answer one-pick card"
  QUARTERDECK_HOME="$TMP_ROOT/lab/mixed-several/ledger" firstmate-quarterdeck answer "${keys[1]}" --pick 'Alpha, beta' --pick 'Delta' >/dev/null \
    || fail "firstmate-quarterdeck could not answer several-pick card"
  expect_end mixed-several '1.md 2.md keep.md ' 'answered captain'
  assert_contains "$RESULT" 'Your questions have been answered:' \
    "claude $CLAUDE_VERSION did not accept the multiSelect picks as exact option matches: $RESULT"
  assert_contains "$RESULT" 'Green' "claude $CLAUDE_VERSION did not receive the one-pick answer: $RESULT"
  assert_contains "$RESULT" '\"Alpha, beta\", Delta' \
    "claude $CLAUDE_VERSION did not receive the quoted comma-label picks: $RESULT"
  pass "Claude Code $CLAUDE_VERSION: a mixed one-pick and several-pick form answered on Quarterdeck carries on with exact picks"
fi
