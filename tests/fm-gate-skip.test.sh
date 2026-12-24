#!/usr/bin/env bash
# Behavior tests for bin/fm-gate-skip.sh: all seven gate-skip conditions,
# structured TOON triage parsing (including both risk-path forms), allowlisted
# bundling stops vs blocking/unknown stops, default-branch .no-mistakes.yaml
# command execution routed through fm-validation-admit.sh (so the test command
# waits for the one slot on a temporarily capped project and runs at once
# elsewhere), audit logging to state/gate-skips.jsonl, record-pr, list, and
# fail-closed handling of missing/unreadable/unwritable prerequisites.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }

BASE_PATH=${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}
TMP_ROOT=$(fm_test_tmproot fm-gate-skip)
SCRIPT="$ROOT/bin/fm-gate-skip.sh"

make_home() {  # <name> [<project>...]
  local h="$TMP_ROOT/home-$1"
  shift
  mkdir -p "$h/config" "$h/state"
  if [ "$#" -gt 0 ]; then
    printf '%s\n' "$@" > "$h/config/gate-skip-projects"
  fi
  printf '%s\n' "$h"
}

# make_repo <name> [<test-cmd>] [<lint-cmd>]: create a git repo with main and
# feature branch fm/t1 plus .no-mistakes.yaml committed on main.
make_repo() {
  local r="$TMP_ROOT/repo-$1" test_cmd=${2:-'echo test-ok'} lint_cmd=${3:-'echo lint-ok'}
  mkdir -p "$r"
  git -C "$r" init -q -b main
  git -C "$r" config user.email test@example.test
  git -C "$r" config user.name Test
  cat > "$r/.no-mistakes.yaml" <<YAML
commands:
  test: '$test_cmd'
  lint: '$lint_cmd'
YAML
  printf 'hello\n' > "$r/app.sh"
  git -C "$r" add . && git -C "$r" commit -qm "init"
  git -C "$r" update-ref refs/remotes/origin/main HEAD
  git -C "$r" checkout -qb fm/t1
  printf 'world\n' >> "$r/app.sh"
  git -C "$r" add app.sh && git -C "$r" commit -qm "small change"
  printf '%s\n' "$r"
}

# make_triage_stub <name> <exit-code>: reads stub stdout from stdin.
make_triage_stub() {
  local stub="$TMP_ROOT/triage-$1.sh" rc=$2 body="$TMP_ROOT/triage-$1.out"
  cat > "$body"
  cat > "$stub" <<SH
#!/usr/bin/env bash
cat "$body"
exit $rc
SH
  chmod +x "$stub"
  printf '%s\n' "$stub"
}

run_skip() {  # <home> <stub> [args...]
  local h=$1 stub=$2
  shift 2
  FM_HOME="$h" FM_CONFIG_OVERRIDE="$h/config" FM_STATE_OVERRIDE="$h/state" \
    FM_GATE_SKIP_TRIAGE_BIN="$stub" bash "$SCRIPT" "$@" 2>&1
}

test_100_lines_skips_and_logs_and_records_pr() {
  local h r stub out rc head_sha listed
  h=$(make_home ok100 demo)
  r=$(make_repo ok100)
  stub=$(make_triage_stub ok100 0 <<'TOON'
triage:
  branch: fm/t1
  base: 11111111 (origin/main)
  tier: CODE
  review: "cheap - 100 of 2,000 production lines, no risk path; room for 1,900 more"
  gate: review
  files: 1
  production_files: 1
  production_lines: 100
  excluded_lines: 0
conflicts: none (being behind the base alone is not a reason to merge it or run again)
verdict: go
TOON
  )
  out=$(run_skip "$h" "$stub" check --project demo --task t1 --repo "$r"); rc=$?
  expect_code 0 "$rc" "100 production lines must skip"
  assert_contains "$out" 'gate-skip: skip project=demo task=t1 ' "must print skip verdict"
  head_sha=$(git -C "$r" rev-parse HEAD)
  listed=$(run_skip "$h" "$stub" list); rc=$?
  expect_code 0 "$rc" "list must succeed"
  assert_equals "demo t1 fm/t1 $head_sha 100 pass pass null" \
    "$(printf '%s\n' "$listed" | jq -r '[.project, .task, .branch, .head, (.production_lines|tostring), .test, .lint, (.pr_url // "null")] | join(" ")')" \
    "audit log entry must hold all required fields"
  assert_equals '["app.sh"]' "$(printf '%s\n' "$listed" | jq -c '.files')" "audit log must list changed files"

  run_skip "$h" "$stub" record-pr --task t1 --head "$head_sha" --pr-url 'https://example.test/pull/99' >/dev/null || fail "record-pr failed"
  listed=$(run_skip "$h" "$stub" list)
  assert_equals '1' "$(printf '%s\n' "$listed" | wc -l | tr -d ' ')" "record-pr keeps one JSON line per skip"
  assert_equals 'https://example.test/pull/99' "$(printf '%s\n' "$listed" | jq -r '.pr_url')" "record-pr writes PR URL"

  # Also verify project lookup from state/<task>.meta when --project is omitted.
  printf 'project=%s/projects/demo/\n' "$h" > "$h/state/t-meta.meta"
  out=$(run_skip "$h" "$stub" check --task t-meta --repo "$r"); rc=$?
  expect_code 0 "$rc" "project lookup from task meta must skip"
  assert_contains "$out" 'gate-skip: skip project=demo task=t-meta ' "must resolve project from meta"
  pass "100 production lines skips, runs test and lint, logs JSONL, updates PR URL, and lists audit log"
}

test_101_lines_denies() {
  local h r stub out rc
  h=$(make_home over101 demo)
  r=$(make_repo over101)
  stub=$(make_triage_stub over101 0 <<'TOON'
triage:
  branch: fm/t1
  tier: CODE
  gate: run
  production_lines: 101
conflicts: none
verdict: go
TOON
  )
  out=$(run_skip "$h" "$stub" check --project demo --task t1 --repo "$r"); rc=$?
  expect_code 1 "$rc" "101 production lines must not skip"
  assert_contains "$out" 'gate-skip: no reason=over-line-limit' "must report over-line-limit"
  [ ! -e "$h/state/gate-skips.jsonl" ] || fail "denied check must not write audit log"
  pass "101 production lines falls back to normal gate"
}

test_risk_path_both_forms_and_real_triage() {
  local h r stub out rc
  h=$(make_home risk demo)
  r=$(make_repo risk)

  # Form 1: tier: RISK with inline risk_paths[1]: path (real no-mistakes TOON form).
  stub=$(make_triage_stub risk-inline 0 <<'TOON'
triage:
  branch: fm/t1
  tier: RISK
  gate: run
  production_lines: 5
  risk_paths[1]: secret/auth.sh
conflicts: none
verdict: go
TOON
  )
  out=$(run_skip "$h" "$stub" check --project demo --task t1 --repo "$r"); rc=$?
  expect_code 1 "$rc" "tier RISK with inline risk_paths must deny"
  assert_contains "$out" 'gate-skip: no reason=risk-path' "inline risk_paths must report risk-path"

  # Form 2: tier: CODE with multi-line/block risk_paths[2]: (proves risk_paths is checked independently of tier).
  stub=$(make_triage_stub risk-block 0 <<'TOON'
triage:
  branch: fm/t1
  tier: CODE
  gate: review
  production_lines: 5
  risk_paths[2]:
    secret/a.sh
    secret/b.sh
conflicts: none
verdict: go
TOON
  )
  out=$(run_skip "$h" "$stub" check --project demo --task t1 --repo "$r"); rc=$?
  expect_code 1 "$rc" "block risk_paths must deny even if tier is CODE"
  assert_contains "$out" 'gate-skip: no reason=risk-path' "block risk_paths must report risk-path"

  # Form 3: real no-mistakes axi triage --offline output on a repo with .nm-triage-risk (if installed).
  if command -v no-mistakes >/dev/null 2>&1; then
    local rr="$TMP_ROOT/repo-real-risk" real_out
    mkdir -p "$rr/secret"
    git -C "$rr" init -q -b main
    git -C "$rr" config user.email test@example.test
    git -C "$rr" config user.name Test
    printf 'secret/**\n' > "$rr/.nm-triage-risk"
    cat > "$rr/.no-mistakes.yaml" <<'YAML'
commands:
  test: 'true'
  lint: 'true'
YAML
    git -C "$rr" add . && git -C "$rr" commit -qm init
    git -C "$rr" update-ref refs/remotes/origin/main HEAD
    git -C "$rr" checkout -qb fm/risk-real
    printf 'x=1\n' > "$rr/secret/token.sh"
    git -C "$rr" add . && git -C "$rr" commit -qm risk
    real_out=$( (cd "$rr" && no-mistakes axi triage --offline) 2>&1 || true )
    stub=$(make_triage_stub risk-real 0 <<<"$real_out")
    out=$(run_skip "$h" "$stub" check --project demo --task t1 --repo "$rr"); rc=$?
    expect_code 1 "$rc" "real triage risk output must deny"
    assert_contains "$out" 'gate-skip: no reason=risk-path' "real triage risk output must report risk-path"
  fi
  pass "risk paths in inline, block, and real triage forms all deny skip"
}

test_dependency_change_denies() {
  local h r stub out rc
  h=$(make_home dep demo)
  r=$(make_repo dep)
  printf '{"name":"demo","dependencies":{"a":"1"}}\n' > "$r/package.json"
  git -C "$r" add package.json && git -C "$r" commit -qm "add dep"
  stub=$(make_triage_stub dep 0 <<'TOON'
triage:
  branch: fm/t1
  tier: CODE
  gate: review
  production_lines: 2
conflicts: none
verdict: go
TOON
  )
  out=$(run_skip "$h" "$stub" check --project demo --task t1 --repo "$r"); rc=$?
  expect_code 1 "$rc" "package.json change must deny even if triage says review"
  assert_contains "$out" 'gate-skip: no reason=dependency-change' "dependency manifest must report dependency-change"

  # Also when triage itself reports gate: run (e.g. an unfamiliar manifest).
  r=$(make_repo dep-gate)
  stub=$(make_triage_stub dep-gate 0 <<'TOON'
triage:
  branch: fm/t1
  tier: CODE
  gate: run
  production_lines: 2
conflicts: none
verdict: go
TOON
  )
  out=$(run_skip "$h" "$stub" check --project demo --task t1 --repo "$r"); rc=$?
  expect_code 1 "$rc" "triage gate: run must deny"
  assert_contains "$out" 'gate-skip: no reason=gate-run' "triage gate: run must report gate-run"
  pass "dependency manifest/lockfile changes and gate: run deny skip"
}

test_conflict_and_stop_rules() {
  local h r stub out rc
  h=$(make_home stops demo)
  r=$(make_repo stops)

  # Conflict with open PR denies even when verdict is go.
  stub=$(make_triage_stub conflict-pr 0 <<'TOON'
triage:
  branch: fm/t1
  tier: CODE
  gate: review
  production_lines: 5
conflicts[1]{kind,with,files}:
  open-pr,open PR #59 (fm/other),app.sh
verdict: go
TOON
  )
  out=$(run_skip "$h" "$stub" check --project demo --task t1 --repo "$r"); rc=$?
  expect_code 1 "$rc" "open PR conflict must deny"
  assert_contains "$out" 'gate-skip: no reason=conflict' "conflict must report conflict"

  # in-validation-conflict stop denies.
  stub=$(make_triage_stub stop-conflict 3 <<'TOON'
triage:
  branch: fm/t1
  tier: CODE
  gate: review
  production_lines: 5
conflicts: none
verdict: stop
stops[1]{rule,detail}:
  in-validation-conflict,"conflicts with branch in validation"
TOON
  )
  out=$(run_skip "$h" "$stub" check --project demo --task t1 --repo "$r"); rc=$?
  expect_code 1 "$rc" "in-validation-conflict stop must deny"
  assert_contains "$out" 'gate-skip: no reason=stop:in-validation-conflict' "must name blocking stop"

  # Fleet hold and unknown stop both deny.
  stub=$(make_triage_stub stop-unknown 3 <<'TOON'
triage:
  branch: fm/t1
  tier: CODE
  gate: review
  production_lines: 5
conflicts: none
verdict: stop
stops[1]{rule,detail}:
  future-unknown-stop,"something new"
TOON
  )
  out=$(run_skip "$h" "$stub" check --project demo --task t1 --repo "$r"); rc=$?
  expect_code 1 "$rc" "unknown stop must deny"
  assert_contains "$out" 'gate-skip: no reason=stop:future-unknown-stop' "unknown stop must fail closed"

  # Run-limiting / bundling stops DO allow skip when conflicts: none.
  stub=$(make_triage_stub stop-sibling 3 <<'TOON'
triage:
  branch: fm/t1
  tier: CODE
  gate: review
  production_lines: 12
conflicts: none
verdict: stop
stops[4]{rule,detail}:
  small-change-with-sibling,"small change while sibling validates"
  held-sibling,"fold held sibling"
  third-branch,"2 other branches in validation"
  one-per-repo,"one validation per repo"
TOON
  )
  out=$(run_skip "$h" "$stub" check --project demo --task t1 --repo "$r"); rc=$?
  expect_code 0 "$rc" "bundling and run-limiting stops must not block a skip"
  assert_contains "$out" 'gate-skip: skip project=demo task=t1 ' "sibling stops must allow skip"
  pass "conflicts, blocking stops, and unknown stops deny; bundling/run-limiting stops allow skip"
}

test_unlisted_project_and_require_workflow() {
  local h r stub out rc
  r=$(make_repo unlisted)
  stub=$(make_triage_stub unlisted 0 <<'TOON'
triage:
  branch: fm/t1
  tier: CODE
  gate: review
  production_lines: 2
conflicts: none
verdict: go
TOON
  )
  # Absent config/gate-skip-projects denies.
  h=$(make_home absent)
  out=$(run_skip "$h" "$stub" check --project demo --task t1 --repo "$r"); rc=$?
  expect_code 1 "$rc" "absent allowlist must deny"
  assert_contains "$out" 'gate-skip: no reason=project-not-listed' "absent allowlist must report project-not-listed"

  # Unlisted project denies.
  h=$(make_home other other-proj)
  out=$(run_skip "$h" "$stub" check --project demo --task t1 --repo "$r"); rc=$?
  expect_code 1 "$rc" "unlisted project must deny"
  assert_contains "$out" 'gate-skip: no reason=project-not-listed' "unlisted project must report project-not-listed"

  # Workflow with require-no-mistakes denies.
  h=$(make_home reqwf demo)
  mkdir -p "$r/.github/workflows"
  printf 'uses: example/no-mistakes/.github/actions/require-no-mistakes@v1\n' > "$r/.github/workflows/req.yml"
  git -C "$r" add .github/workflows/req.yml && git -C "$r" commit -qm "add workflow"
  out=$(run_skip "$h" "$stub" check --project demo --task t1 --repo "$r"); rc=$?
  expect_code 1 "$rc" "require-no-mistakes workflow must deny"
  assert_contains "$out" 'gate-skip: no reason=require-no-mistakes' "workflow must report require-no-mistakes"
  pass "unlisted projects, absent allowlists, and require-no-mistakes workflows deny skip"
}

test_default_branch_commands_and_failures() {
  local h r stub out rc
  h=$(make_home cmds demo)
  stub=$(make_triage_stub cmds 0 <<'TOON'
triage:
  branch: fm/t1
  tier: CODE
  gate: review
  production_lines: 2
conflicts: none
verdict: go
TOON
  )

  # Failed test on default branch denies even if feature branch weakens .no-mistakes.yaml!
  r=$(make_repo fail-test 'exit 1' 'echo lint-ok')
  cat > "$r/.no-mistakes.yaml" <<'YAML'
commands:
  test: 'true'
  lint: 'true'
YAML
  git -C "$r" add .no-mistakes.yaml && git -C "$r" commit -qm "try to weaken test"
  out=$(run_skip "$h" "$stub" check --project demo --task t1 --repo "$r"); rc=$?
  expect_code 1 "$rc" "default-branch failing test must deny despite feature-branch edit"
  assert_contains "$out" 'gate-skip: no reason=test-failed' "failing test must report test-failed"
  [ ! -e "$h/state/gate-skips.jsonl" ] || fail "failed test must not log a skip"

  # Failed lint denies.
  r=$(make_repo fail-lint 'echo test-ok' 'exit 1')
  out=$(run_skip "$h" "$stub" check --project demo --task t1 --repo "$r"); rc=$?
  expect_code 1 "$rc" "failing lint must deny"
  assert_contains "$out" 'gate-skip: no reason=lint-failed' "failing lint must report lint-failed"

  # Missing lint command on default branch denies.
  r=$(make_repo missing-lint)
  git -C "$r" checkout -q main
  cat > "$r/.no-mistakes.yaml" <<'YAML'
commands:
  test: 'true'
YAML
  git -C "$r" add .no-mistakes.yaml && git -C "$r" commit -qm "drop lint"
  git -C "$r" update-ref refs/remotes/origin/main HEAD
  git -C "$r" checkout -q fm/t1
  out=$(run_skip "$h" "$stub" check --project demo --task t1 --repo "$r"); rc=$?
  expect_code 1 "$rc" "missing lint command must deny"
  assert_contains "$out" 'gate-skip: no reason=missing-lint-command' "missing lint command must report missing-lint-command"
  pass "default-branch test and lint commands run on committed HEAD; missing or failing commands deny skip"
}

test_test_command_routes_through_the_validation_cap() {
  if ! command -v sqlite3 >/dev/null 2>&1; then
    pass "skip: sqlite3 not found (capped-project test-command wait)"
    return
  fi
  local h r stub out rc fakebin w
  w="$TMP_ROOT/cap-world"
  h=$(make_home cap demo)
  r=$(make_repo cap)
  git -C "$r" remote add origin git@github.com:acme/widget.git
  mkdir -p "$w/nm"

  fakebin=$(fm_fakebin "$w")
  printf '#!/usr/bin/env bash\necho Darwin\n' > "$fakebin/uname"
  cat > "$fakebin/sysctl" <<SH
#!/usr/bin/env bash
case "\$2" in
  vm.loadavg) echo '{ 1.00 1.00 1.00 }' ;;
  kern.memorystatus_level) echo 60 ;;
  kern.memorystatus_vm_pressure_level) echo 1 ;;
  hw.memsize) echo 68719476736 ;;
  hw.logicalcpu) echo 8 ;;
esac
SH
  printf '#!/usr/bin/env bash\nprintf "Mach Virtual Memory Statistics: (page size of 16384 bytes)\\nSwapins: 0.\\nSwapouts: 0.\\n"\n' > "$fakebin/vm_stat"
  printf '#!/usr/bin/env bash\n[ ! -f "%s/on-sleep" ] || . "%s/on-sleep"\n' "$w" "$w" > "$fakebin/sleep"
  chmod +x "$fakebin"/*

  sqlite3 "$w/nm/state.sqlite" "
    create table repos (id text, upstream_url text);
    create table runs (id text, repo_id text, branch text, status text, created_at integer, awaiting_agent_since integer);
    create table step_results (run_id text, step_name text, status text);
    insert into repos values ('r1', 'git@github.com:acme/widget.git');
    insert into runs values ('run1', 'r1', 'theirs', 'running', strftime('%s','now'), null);
    insert into step_results values ('run1', 'test', 'running');" || fail "fixture database"

  printf 'repo=acme/widget\n' > "$w/cap"

  # on-sleep advances: the second fake sleep (cap_wait's retry loop) marks the
  # other run's test step complete, freeing the slot.
  cat > "$w/on-sleep" <<SH
echo x >> "$w/naps"
[ "\$(wc -l < "$w/naps")" -lt 2 ] || sqlite3 "$w/nm/state.sqlite" "update step_results set status = 'completed' where step_name = 'test'"
SH

  stub=$(make_triage_stub cap 0 <<'TOON'
triage:
  branch: fm/t1
  tier: CODE
  gate: review
  production_lines: 2
conflicts: none
verdict: go
TOON
  )

  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$h" FM_CONFIG_OVERRIDE="$h/config" FM_STATE_OVERRIDE="$h/state" \
    FM_GATE_SKIP_TRIAGE_BIN="$stub" FM_VALIDATION_CAP_FILE="$w/cap" FM_VALIDATION_START_FILE="$w/start" \
    NM_HOME="$w/nm" bash "$SCRIPT" check --project demo --task t1 --repo "$r" 2>&1); rc=$?
  expect_code 0 "$rc" "a capped project's test command must wait then skip: $out"
  assert_contains "$out" 'validation-cap: wait reason=slot' "it must wait while another run tests, not start the test command at once"
  assert_contains "$out" 'gate-skip: skip project=demo task=t1 ' "it must skip once the test command finally runs and passes"
  [ "$(wc -l < "$w/naps")" -ge 2 ] || fail "the wait must actually retry, not return at once"
  pass "fm-gate-skip.sh routes its test command through fm-validation-admit.sh, so a temporarily capped project waits for the one slot first"
}

test_unwritable_log_denies() {
  local h r stub out rc
  h=$(make_home unwritable demo)
  r=$(make_repo unwritable)
  stub=$(make_triage_stub unwritable 0 <<'TOON'
triage:
  branch: fm/t1
  tier: CODE
  gate: review
  production_lines: 2
conflicts: none
verdict: go
TOON
  )
  # Symlinked log file must be refused everywhere (including as root).
  ln -s "$TMP_ROOT/outside.jsonl" "$h/state/gate-skips.jsonl"
  out=$(run_skip "$h" "$stub" check --project demo --task t1 --repo "$r"); rc=$?
  expect_code 1 "$rc" "symlinked log must deny"
  assert_contains "$out" 'gate-skip: no reason=log-unwritable' "symlinked log must report log-unwritable"
  rm -f "$h/state/gate-skips.jsonl"

  # Read-only log file denies when not running as root.
  : > "$h/state/gate-skips.jsonl"
  chmod 444 "$h/state/gate-skips.jsonl"
  if [ ! -w "$h/state/gate-skips.jsonl" ]; then
    out=$(run_skip "$h" "$stub" check --project demo --task t1 --repo "$r"); rc=$?
    expect_code 1 "$rc" "unwritable log must deny"
    assert_contains "$out" 'gate-skip: no reason=log-unwritable' "unwritable log must report log-unwritable"
  fi
  chmod 644 "$h/state/gate-skips.jsonl"
  pass "unwritable or symlinked audit log refuses skip"
}

test_unprovable_trees_deny() {
  local h r stub out rc path
  h=$(make_home gaps demo)
  stub=$(make_triage_stub gaps 0 <<'TOON'
triage:
  branch: fm/t1
  tier: CODE
  gate: review
  production_lines: 2
conflicts: none
verdict: go
TOON
  )
  r=$(make_repo untracked)
  : > "$r/stray.sh"
  out=$(run_skip "$h" "$stub" check --project demo --task t1 --repo "$r"); rc=$?
  expect_code 1 "$rc" "untracked file must deny"
  assert_contains "$out" 'gate-skip: no reason=dirty-worktree' "untracked file must report dirty-worktree"

  for path in go.work requirements/base.txt dev-requirements.txt gradle/libs.versions.toml pnpm-workspace.yaml Directory.Build.props; do
    r=$(make_repo "manifest-${path//\//-}")
    mkdir -p "$r/$(dirname "$path")"
    printf 'x\n' > "$r/$path"
    git -C "$r" add . && git -C "$r" commit -qm manifest
    out=$(run_skip "$h" "$stub" check --project demo --task t1 --repo "$r"); rc=$?
    assert_contains "$out" 'gate-skip: no reason=dependency-change' "$path must report dependency-change"
  done

  r=$(make_repo renamed)
  git -C "$r" checkout -q main
  printf '{"name":"demo","version":"1.0.0"}\n' > "$r/package.json"
  git -C "$r" add . && git -C "$r" commit -qm manifest
  git -C "$r" update-ref refs/remotes/origin/main HEAD
  git -C "$r" checkout -qB fm/t1
  git -C "$r" mv package.json old-manifest.txt && git -C "$r" commit -qm rename
  out=$(run_skip "$h" "$stub" check --project demo --task t1 --repo "$r"); rc=$?
  assert_contains "$out" 'gate-skip: no reason=dependency-change' "a renamed manifest must report dependency-change"

  r=$(make_repo unreadable-wf)
  mkdir -p "$r/.github/workflows"
  printf 'name: ci\n' > "$r/.github/workflows/ci.yml"
  git -C "$r" add . && git -C "$r" commit -qm workflow
  chmod 000 "$r/.github/workflows/ci.yml"
  if [ ! -r "$r/.github/workflows/ci.yml" ]; then
    out=$(run_skip "$h" "$stub" check --project demo --task t1 --repo "$r"); rc=$?
    expect_code 1 "$rc" "unreadable workflow must deny"
    assert_contains "$out" 'gate-skip: no reason=' "unreadable workflow must give a reason"
  fi
  chmod 644 "$r/.github/workflows/ci.yml"
  [ ! -e "$h/state/gate-skips.jsonl" ] || fail "a denied check logged a skip"
  pass "untracked files, renamed or less common manifests, and unreadable workflows deny skip"
}

test_100_lines_skips_and_logs_and_records_pr
test_unprovable_trees_deny
test_101_lines_denies
test_risk_path_both_forms_and_real_triage
test_dependency_change_denies
test_conflict_and_stop_rules
test_unlisted_project_and_require_workflow
test_default_branch_commands_and_failures
test_test_command_routes_through_the_validation_cap
test_unwritable_log_denies

echo '# all fm-gate-skip tests passed'
