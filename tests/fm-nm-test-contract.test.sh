#!/usr/bin/env bash
# Contract: the no-mistakes Test command runs no behavior test, even one the
# change touches, fails when the GitHub job coverage check fails, and a pass
# starts no evidence agent.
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

test_command_runs_no_behavior_test() {
  local tmp repo cmd script rc
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-nm-test-contract.XXXXXX")
  repo="$tmp/repo"
  cmd=$(ruby -ryaml -e 'puts YAML.load_file(ARGV[0]).fetch("commands").fetch("test")' \
    "$ROOT/.no-mistakes.yaml") || fail "commands.test is not configured"
  mkdir -p "$repo/bin" "$repo/tests"
  cp "$ROOT/bin/fm-test-run.sh" "$ROOT/bin/fm-timeout-lib.sh" "$repo/bin/"
  cp "$ROOT/tests/git-config-helpers.sh" "$ROOT/tests/fm-test-ci-timings.tsv" "$repo/tests/"
  # The real inventory, with every script replaced by one that records a run.
  while IFS= read -r script; do
    printf '#!/usr/bin/env bash\n: >"%s"\n' "$tmp/ran" >"$repo/$script"
  done < <("$ROOT/bin/fm-test-run.sh" --list --all)
  git -C "$repo" init -q
  git -C "$repo" add .
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm baseline
  git -C "$repo" update-ref refs/remotes/origin/main HEAD
  printf 'exit 1\n' >>"$repo/tests/fm-nm-test-contract.test.sh"
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qam change

  # no-mistakes runs the command as `sh -c` in the run worktree.
  (cd "$repo" && env -u FM_TASK_ID sh -c "$cmd") >"$tmp/out" 2>&1 \
    || fail "the test command failed on a complete inventory: $(cat "$tmp/out")"
  assert_absent "$tmp/ran" "the test command ran a behavior test"

  # Without duration hints the coverage check cannot vouch for the GitHub jobs.
  printf 'path\tduration_ms\n' >"$repo/tests/fm-test-ci-timings.tsv"
  rc=0
  (cd "$repo" && env -u FM_TASK_ID sh -c "$cmd") >"$tmp/out" 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "the test command passed although the coverage check failed"
  assert_absent "$tmp/ran" "the test command ran a behavior test"

  rm -rf "$tmp"
  pass "the test command runs no behavior test and fails when the coverage check fails"
}

test_a_pass_starts_no_evidence_agent
test_command_runs_no_behavior_test
