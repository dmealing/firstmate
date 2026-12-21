#!/usr/bin/env bash
# Contract: the no-mistakes Test command runs only the existing test scripts a
# change touches, fails when one fails, and a pass starts no evidence agent.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v ruby >/dev/null 2>&1 \
  || fail "ruby is required to parse .no-mistakes.yaml for this contract"

nm_value() {  # <section> <key>
  ruby -ryaml -e 'puts YAML.load_file(ARGV[0]).fetch(ARGV[1]).fetch(ARGV[2]).inspect' \
    "$ROOT/.no-mistakes.yaml" "$1" "$2"
}

test_a_pass_starts_no_evidence_agent() {
  [ "$(nm_value test live_evidence)" = false ] || fail "test.live_evidence must be false"
  pass "a passing test command needs no evidence agent"
}

test_command_runs_only_touched_scripts() {
  local tmp repo cmd name rc
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-nm-test-contract.XXXXXX")
  repo="$tmp/repo"
  cmd=$(ruby -ryaml -e 'puts YAML.load_file(ARGV[0]).fetch("commands").fetch("test")' \
    "$ROOT/.no-mistakes.yaml") || fail "commands.test is not configured"
  mkdir -p "$repo/bin" "$repo/tests"
  cp "$ROOT/bin/fm-test-run.sh" "$ROOT/bin/fm-timeout-lib.sh" "$repo/bin/"
  cp "$ROOT/tests/git-config-helpers.sh" "$repo/tests/"
  for name in touched untouched; do
    printf '#!/usr/bin/env bash\n: >"%s"\n' "$tmp/ran-$name" >"$repo/tests/$name.test.sh"
  done
  git -C "$repo" init -q
  git -C "$repo" add .
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm baseline
  git -C "$repo" update-ref refs/remotes/origin/main HEAD
  printf 'exit 0\n' >>"$repo/tests/touched.test.sh"
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qam change

  # no-mistakes runs the command as `sh -c` in the run worktree.
  (cd "$repo" && env -u FM_TASK_ID sh -c "$cmd") >"$tmp/out" 2>&1 \
    || fail "the test command failed on a passing touched script: $(cat "$tmp/out")"
  assert_present "$tmp/ran-touched" "the test command did not run the touched script"
  assert_absent "$tmp/ran-untouched" "the test command ran a script the change does not touch"

  printf '#!/usr/bin/env bash\nexit 1\n' >"$repo/tests/touched.test.sh"
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qam broken
  rc=0
  (cd "$repo" && env -u FM_TASK_ID sh -c "$cmd") >"$tmp/out" 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "the test command passed although a touched script failed"

  rm -rf "$tmp"
  pass "the test command runs only the touched scripts and fails when one fails"
}

test_a_pass_starts_no_evidence_agent
test_command_runs_only_touched_scripts
