#!/usr/bin/env bash
# shellcheck disable=SC2016 # the commands under test hold literal expansions on purpose
# Behavior tests for the rm-guard PreToolUse hook (docs/rm-guard.md): which
# removals it refuses, the exact rewrite it hands back, that the rewrite passes
# the guard itself, and the transport's payload and fail-open handling. Every
# expected verdict matches what Claude Code itself did with that command; the
# live half is tests/fm-permission-prompt-live-e2e.test.sh.
# No command under test is ever run: each is passed to the guard as text.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

GUARD=$ROOT/bin/fm-rm-pretool-check.sh
export S=/scratch/project/notes
unset NOPE Q T d q x 2>/dev/null || true

verdict() {  # <command> -> OUT, RC
  RC=0
  OUT=$("$GUARD" --command "$1" 2>&1) || RC=$?
}

refused() {  # <command> <operand of the rewrite>
  verdict "$1"
  [ "$RC" -eq 2 ] || fail "not refused: $1"
  assert_contains "$OUT" "[possibly-empty-variable-path]" "no reason code for: $1"
  assert_contains "$OUT" "$2" "wrong rewrite for: $1"
  verdict "rm -f $2"
  [ "$RC" -eq 0 ] || fail "the guard refuses its own rewrite $2: $OUT"
}

refused_without_rewrite() {  # <command>
  verdict "$1"
  [ "$RC" -eq 2 ] || fail "not refused: $1"
  assert_contains "$OUT" "literal path" "no way forward for: $1"
}

allowed() {  # <command>
  verdict "$1"
  [ "$RC" -eq 0 ] && [ -z "$OUT" ] || fail "refused: $1 ($OUT)"
}

test_refuses_root_level_shapes() {
  refused 'rm $S/[12].md' '"${S:?}"/[12].md'
  refused 'rm "$S"/[12].md' '"${S:?}"/[12].md'
  refused 'rm -f "$S/[12].md"' '"${S:?}/[12].md"'
  refused 'rm -rf $S/*' '"${S:?}"/*'
  refused 'rm -rf ${S}/*' '"${S:?}"/*'
  refused 'rm $S/?.md' '"${S:?}"/?.md'
  refused 'rm $S/{1,2}.md' '"${S:?}"/{1,2}.md'
  refused 'rm -rf $S/' '"${S:?}"/'
  refused 'rm -f ${S:-}/*' '"${S:?}"/*'
  refused 'rm -f ${S?}/*' '"${S:?}"/*'
  refused 'rm -f "${S:?}"/a $S/*' '"${S:?}"/*'
  refused 'rm -f -- $S/*' '"${S:?}"/*'
  refused_without_rewrite 'bash -c "rm -f $S/*"'
  pass "a removal that falls to the root when its variable is empty is refused with its rewrite"
}

test_refuses_inside_other_commands() {
  refused 'cp a b && rm -f $S/*' '"${S:?}"/*'
  refused '[ -n "$S" ] && rm -f $S/*' '"${S:?}"/*'
  refused 'for d in a b; do rm -f $d/*; done' '"${d:?}"/*'
  refused 'if true; then rm -f $S/*; fi' '"${S:?}"/*'
  refused '( rm -f $S/* )' '"${S:?}"/*'
  refused 'echo "$(rm -f $S/*)"' '"${S:?}"/*'
  refused "bash -c 'rm -f \$S/*'" '"${S:?}"/*'
  refused 'echo a | xargs rm -f $S/*' '"${S:?}"/*'
  refused 'find . -exec rm -f $S/* {} +' '"${S:?}"/*'
  refused 'T=$(mktemp -d); touch $T/1.md; rm $T/[12].md' '"${T:?}"/[12].md'
  refused 'rm -f $Q/*; Q=/a/b' '"${Q:?}"/*'
  refused 'Q=; rm -f $Q/*' '"${Q:?}"/*'
  pass "the refusal reaches lists, loops, groups, substitutions, scripts, and runners"
}

test_system_directory_needs_an_unset_variable() {
  refused 'rm -rf "$NOPE/usr"' '"${NOPE:?}/usr"'
  refused 'rm -f "$NOPE"/home/*' '"${NOPE:?}"/home/*'
  allowed 'rm -rf "$S/usr"'
  allowed 'rm -rf "$NOPE/build"'
  allowed 'T=$(mktemp -d); rm -rf "$T/tmp"'
  pass "a system directory name is refused only under a variable nothing has set"
}

test_allows_what_claude_code_runs() {
  local command
  while IFS= read -r command; do
    [ -z "$command" ] || allowed "$command"
  done <<'CASES'
rm /scratch/project/notes/[12].md
rm "${S:?}"/[12].md
rm -rf ${S:?}/*
rm -rf "${S:?missing}"/*
rm "$S/1.md"
rm -rf "$S/sub"
rm -f "$S"/sub/*.md
rm -f "$S"/x-*.md
rm -f /tmp/$S/*
S=/scratch/a; rm $S/[12].md
Q=/scratch/a && rm -f $Q/*
export Q=/scratch/a; rm -f $Q/*
find $S -name '*.md' -delete
echo 'rm $S/*'
git rm $S/*
ls $S/*
rm -f $S/* "unclosed
CASES
  allowed "$(printf 'cat <<%sE%s\nrm $S/*\nE' "'" "'")"
  pass "removals Claude Code runs without a prompt are left alone"
}

payload() { jq -cn --arg command "$1" '{hook_event_name: "PreToolUse", tool_name: "Bash", tool_input: {command: $command}}'; }

test_transport() {
  local out rc=0 bare
  out=$(payload 'rm $S/[12].md' | "$GUARD" 2>&1 >/dev/null) || rc=$?
  [ "$rc" -eq 2 ] || fail "a Claude payload with the refused shape exited $rc"
  assert_contains "$out" '"${S:?}"/[12].md' "the refusal does not give the rewrite"
  [ -z "$(payload 'rm $S/[12].md' | "$GUARD" 2>/dev/null)" ] || fail "a refusal wrote to stdout"

  payload 'rm "${S:?}"/[12].md' | "$GUARD" || fail "an allowed payload was refused"
  payload 'rm $S/[12].md' | jq -c '. + {cursor_version: "1"}' | "$GUARD" || fail "another host's payload was judged"
  printf '{"tool_input": rm $S/*' | "$GUARD" || fail "an unreadable payload did not fail open"
  printf '' | "$GUARD" || fail "an empty payload did not fail open"

  bare=$(fm_test_tmproot fm-rm-guard)
  mkdir -p "$bare/bin"
  cp "$GUARD" "$ROOT/bin/fm-hook-host-lib.sh" "$bare/bin/"
  "$bare/bin/fm-rm-pretool-check.sh" --command 'rm $S/*' || fail "a missing policy did not fail open"
  pass "the transport refuses with exit 2 on stderr and otherwise fails open"
}

test_refuses_root_level_shapes
test_refuses_inside_other_commands
test_system_directory_needs_an_unset_variable
test_allows_what_claude_code_runs
test_transport
