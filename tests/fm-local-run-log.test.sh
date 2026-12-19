#!/usr/bin/env bash
# tests/fm-local-run-log.test.sh - portable regression tests for automatic
# local-model (pi) worker lifecycle logging across bin/fm-spawn.sh,
# bin/fm-park.sh, and bin/fm-teardown.sh.
#
# Exercises real spawn/relaunch, park, and teardown flows against stubbed
# terminal/forge binaries, plus config resolution, failure non-blocking, and
# concurrent appends to the shared append-only fm-local-run.v1 JSONL ledger.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

PARK="$ROOT/bin/fm-park.sh"
TEARDOWN="$ROOT/bin/fm-teardown.sh"
TMP_ROOT=$(fm_test_tmproot fm-local-run-log-tests)
OLD_ISO=2026-01-01T00:00:00Z

# Build a fakebin that supports both fresh fm-spawn.sh and fm-spawn.sh --relaunch
# across pi, claude, and codex harnesses.
make_spawn_world() {  # <name> <task-id>
  local name=$1 id=$2 dir fakebin home proj wt
  dir="$TMP_ROOT/$name"
  home="$dir/home"
  proj="$dir/repo-alpha"
  wt="$dir/wt"
  fakebin=$(fm_test_make_spawn_fakebin "$dir")
  cat > "$fakebin/pi" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  --help) printf 'pi --tui-mode regular --model <m>\n'; exit 0 ;;
  --version) printf 'pi 0.84.4\n'; exit 0 ;;
esac
exit 0
SH
  chmod +x "$fakebin/pi"
  cat > "$fakebin/claude" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  --version) printf 'claude 2.0.0\n'; exit 0 ;;
esac
exit 0
SH
  chmod +x "$fakebin/claude"
  cat > "$fakebin/codex" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  --version) printf 'codex 1.0.0\n'; exit 0 ;;
esac
exit 0
SH
  chmod +x "$fakebin/codex"
  # Wrap fake tmux so display-message reports a dead shell ("zsh") when
  # FM_FAKE_PANE_DEAD=1, enabling real fm-spawn.sh --relaunch validation.
  mv "$fakebin/tmux" "$fakebin/tmux.base"
  cat > "$fakebin/tmux" <<SH
#!/usr/bin/env bash
if [ "\${FM_FAKE_PANE_DEAD:-0}" = 1 ]; then
  case "\${1:-}" in
    list-windows)
      printf 'fm-placeholder\n'
      if [ -n "\${FM_FAKE_WINDOW_NAME:-}" ]; then
        printf '%s\n' "\$FM_FAKE_WINDOW_NAME"
      fi
      exit 0 ;;
    display-message)
      for a in "\$@"; do
        case "\$a" in
          *pane_current_command*) printf 'zsh\n'; exit 0 ;;
          *pane_pid*) printf '%s\n' "\$\$"; exit 0 ;;
          *pane_dead*) printf '0\n'; exit 0 ;;
          *pane_current_path*) printf '%s\n' "$wt"; exit 0 ;;
        esac
      done
      ;;
  esac
fi
exec '$fakebin/tmux.base' "\$@"
SH
  chmod +x "$fakebin/tmux"
  fm_test_spawn_home "$home" pi
  fm_git_worktree "$proj" "$wt" "wt-$name"
  fm_test_spawn_brief "$home" "$id"
  printf '%s\n' "$dir"
}

run_spawn_in() {  # <world-dir> <args...>
  local dir=$1
  shift
  FM_FAKE_LAUNCH_LOG="$dir/launch.log" FM_FAKE_PANE_LOG="$dir/pane.log" \
    fm_test_run_spawn "$dir/home" "$dir/wt" "$dir/fakebin" "$@"
}

add_handled_steers() {  # <state-dir> <task-id> <count>
  local state=$1 id=$2 n=$3 i
  mkdir -p "$state/$id.inbox/handled"
  i=1
  while [ "$i" -le "$n" ]; do
    printf 'schema=fm-task-inbox.v1\n--\nsteer %s\n' "$i" \
      > "$state/$id.inbox/handled/$(printf '%03d' "$i").msg"
    i=$((i + 1))
  done
}

test_spawn_relaunch_and_switch_off_pi() {
  local id=pi-switch-a1 dir home proj ledger out rc orig_gen orig_epoch
  local second_epoch line count
  dir=$(make_spawn_world spawn-switch "$id")
  home="$dir/home"
  proj="$dir/repo-alpha"
  ledger="$dir/ledger.jsonl"
  printf '%s\n' "$ledger" > "$home/config/local-worker-log"

  # 1. Fresh spawn on pi keeps meta clean and writes no ledger entry.
  out=$(run_spawn_in "$dir" "$id" "$proj" --harness pi --model local/qwen-a \
    --mode no-mistakes --yolo off)
  rc=$?
  expect_code 0 "$rc" "fresh pi spawn should succeed: $out"
  orig_gen=$(grep '^spawn_gen=' "$home/state/$id.meta" | tail -1 | cut -d= -f2-)
  orig_epoch=${orig_gen#s}
  orig_epoch=${orig_epoch%%.*}
  [ -n "$orig_epoch" ] || fail "fresh spawn should record spawn_gen with epoch: $orig_gen"
  if grep -q '^first_spawn_epoch=' "$home/state/$id.meta"; then
    fail "fresh spawn should not add first_spawn_epoch before any overwrite"
  fi
  if grep -q '^prior_harnesses=' "$home/state/$id.meta"; then
    fail "fresh spawn should not add prior_harnesses before any harness change"
  fi
  [ ! -e "$ledger" ] || fail "fresh pi spawn must not append to the ledger"

  # 2. Same-harness relaunch preserves first_spawn_epoch and adds no prior_harnesses.
  out=$(FM_FAKE_PANE_DEAD=1 FM_FAKE_WINDOW_NAME="fm-$id" \
    run_spawn_in "$dir" "$id" --relaunch --harness pi --model local/qwen-b)
  rc=$?
  expect_code 0 "$rc" "same-harness pi relaunch should succeed: $out"
  assert_equals "$orig_epoch" \
    "$(grep '^first_spawn_epoch=' "$home/state/$id.meta" | tail -1 | cut -d= -f2-)" \
    "same-harness relaunch should preserve first_spawn_epoch from original spawn_gen"
  if grep -q '^prior_harnesses=' "$home/state/$id.meta"; then
    fail "same-harness relaunch must not append prior_harnesses"
  fi
  [ ! -e "$ledger" ] || fail "same-harness pi relaunch must not emit a switched row"

  # Seed steers and branch outcomes before switching off pi.
  add_handled_steers "$home/state" "$id" 2
  {
    printf '{"seq":1,"epoch":%s,"task":"%s","wake":"w1","verdict":"routine","summary":"s1","silent":false}\n' \
      "$orig_epoch" "$id"
    printf '{"seq":2,"epoch":%s,"task":"%s","wake":"w2","verdict":"routine","summary":"s2","silent":true}\n' \
      "$orig_epoch" "$id"
    printf '{"seq":3,"epoch":%s,"task":"other","wake":"w3","verdict":"routine","summary":"s3","silent":false}\n' \
      "$orig_epoch"
  } > "$home/state/branch-outcomes.jsonl"

  # 3. Switch off pi -> claude appends prior_harnesses and immediately logs event=switched.
  out=$(FM_FAKE_PANE_DEAD=1 FM_FAKE_WINDOW_NAME="fm-$id" \
    run_spawn_in "$dir" "$id" --relaunch --harness claude --model sonnet)
  rc=$?
  expect_code 0 "$rc" "switch off pi to claude should succeed: $out"
  assert_equals "$orig_epoch" \
    "$(grep '^first_spawn_epoch=' "$home/state/$id.meta" | tail -1 | cut -d= -f2-)" \
    "switch off pi should preserve original first_spawn_epoch"
  assert_equals "pi:local/qwen-b" \
    "$(grep '^prior_harnesses=' "$home/state/$id.meta" | tail -1 | cut -d= -f2-)" \
    "switch off pi should record prior harness:model"
  [ -f "$ledger" ] || fail "switch off pi should create and append to the ledger"
  count=$(wc -l < "$ledger" | tr -d ' ')
  assert_equals "1" "$count" "switch off pi should append exactly one ledger line"
  line=$(cat "$ledger")
  printf '%s\n' "$line" | jq -e \
    --argjson start "$orig_epoch" \
    --arg id "$id" \
    '
    .schema == "fm-local-run.v1"
    and .event == "switched"
    and .outcome == "switched"
    and (.ended_at | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$"))
    and .started_epoch == $start
    and (.wall_sec | type == "number" and . >= 0)
    and .home == "home"
    and .task_id == $id
    and .project == "repo-alpha"
    and .kind == "ship"
    and .delivery_mode == "no-mistakes"
    and .initial_harness == "pi"
    and .final_harness == "claude"
    and .model == "sonnet"
    and .prior_harnesses == ["pi:local/qwen-b"]
    and .moved_off_pi == true
    and .pr_url == null
    and .inbox_steers == 2
    and .bo_non_silent == 1
    ' >/dev/null || fail "switched ledger row did not match contract: $line"

  # 4. Subsequent claude -> codex switch preserves first_spawn_epoch, appends
  #    claude:sonnet, and does not emit a second switched-off-pi row.
  out=$(FM_FAKE_PANE_DEAD=1 FM_FAKE_WINDOW_NAME="fm-$id" \
    run_spawn_in "$dir" "$id" --relaunch --harness codex --model gpt-5)
  rc=$?
  expect_code 0 "$rc" "claude to codex relaunch should succeed: $out"
  second_epoch=$(grep '^first_spawn_epoch=' "$home/state/$id.meta" | tail -1 | cut -d= -f2-)
  assert_equals "$orig_epoch" "$second_epoch" "multi-hop relaunch must keep original first_spawn_epoch"
  assert_equals "pi:local/qwen-b,claude:sonnet" \
    "$(grep '^prior_harnesses=' "$home/state/$id.meta" | tail -1 | cut -d= -f2-)" \
    "multi-hop relaunch should accumulate prior_harnesses CSV"
  assert_equals "1" "$(wc -l < "$ledger" | tr -d ' ')" \
    "switching claude -> codex must not emit another switched-off-pi row"
  pass "fm-spawn preserves first_spawn_epoch and prior_harnesses and logs switch off pi"
}

test_spawn_non_pi_and_switch_onto_pi() {
  local id=nonpi-a1 dir home proj ledger out rc
  dir=$(make_spawn_world spawn-nonpi "$id")
  home="$dir/home"
  proj="$dir/repo-alpha"
  ledger="$dir/ledger.jsonl"
  printf '%s\n' "$ledger" > "$home/config/local-worker-log"

  out=$(run_spawn_in "$dir" "$id" "$proj" --harness claude --model sonnet \
    --mode no-mistakes --yolo off)
  rc=$?
  expect_code 0 "$rc" "claude spawn should succeed: $out"
  out=$(FM_FAKE_PANE_DEAD=1 FM_FAKE_WINDOW_NAME="fm-$id" \
    run_spawn_in "$dir" "$id" --relaunch --harness codex --model gpt-5)
  rc=$?
  expect_code 0 "$rc" "claude -> codex relaunch should succeed: $out"
  assert_equals "claude:sonnet" \
    "$(grep '^prior_harnesses=' "$home/state/$id.meta" | tail -1 | cut -d= -f2-)" \
    "non-pi harness change still tracks prior_harnesses"
  [ ! -e "$ledger" ] || fail "non-pi switch must not write to the local-worker ledger"

  # Switching ONTO pi records prior_harnesses without emitting switched-off-pi.
  out=$(FM_FAKE_PANE_DEAD=1 FM_FAKE_WINDOW_NAME="fm-$id" \
    run_spawn_in "$dir" "$id" --relaunch --harness pi --model local/qwen-a)
  rc=$?
  expect_code 0 "$rc" "codex -> pi relaunch should succeed: $out"
  assert_equals "claude:sonnet,codex:gpt-5" \
    "$(grep '^prior_harnesses=' "$home/state/$id.meta" | tail -1 | cut -d= -f2-)" \
    "switch onto pi should preserve full prior_harnesses history"
  [ ! -e "$ledger" ] || fail "switch onto pi must not emit a switched-off-pi row"
  pass "non-pi switches and switches onto pi preserve metadata without false switched events"
}

make_park_world() {  # <name> <harness> <model> <url>
  local name=$1 harness=$2 model=$3 url=$4 world fakebin wt head now
  world="$TMP_ROOT/$name"
  fakebin="$world/fakebin"
  now=$(date +%s)
  mkdir -p "$world/state" "$world/config" "$fakebin" "$world/root/.treehouse/repo-1/3"
  git init -q -b main "$world/project-beta"
  git -C "$world/project-beta" commit -q --allow-empty -m base
  printf '{}\n' > "$world/root/.treehouse/repo-1/treehouse-state.json"
  wt="$world/root/.treehouse/repo-1/3/repo"
  git -C "$world/project-beta" worktree add -q -b fm/lane "$wt" main
  printf 'work\n' > "$wt/work.txt"
  git -C "$wt" add work.txt
  git -C "$wt" commit -q -m work
  head=$(git -C "$wt" rev-parse HEAD)
  fm_write_meta "$world/state/lane.meta" \
    "window=fm:fm-lane" "endpoint_task_id=lane" "worktree=$wt" \
    "project=$world/project-beta" "kind=ship" "mode=no-mistakes" "harness=$harness" \
    "model=$model" "spawn_gen=s$((now - 120)).100.1" "branch=fm/lane" "pr=$url"
  printf 'gen1\n' > "$world/state/lane.busy-gen"
  if [ "$harness" = claude ]; then
    printf 'v1 gen=gen1 seq=3 state=idle source=claude-hook event=Stop ts=%s\n' "$now" \
      > "$world/state/lane.busy-state"
  else
    printf 'v1 gen=gen1 seq=3 state=idle source=pi-ext event=agent_settled ts=%s\n' "$now" \
      > "$world/state/lane.busy-state"
  fi
  printf '#!/bin/sh\nexit 0\n' > "$world/state/lane.check.sh"
  printf 'done [at=1]: PR %s checks green\n' "$url" > "$world/state/lane.status"

  cat > "$world/gh.json" <<JSON
{"data":{"repository":{"pullRequest":{
  "state":"OPEN","isDraft":false,"headRefOid":"$head","baseRefName":"main",
  "mergeable":"MERGEABLE","mergeStateStatus":"BLOCKED","reviewDecision":null,
  "commits":{"nodes":[{"commit":{"oid":"$head","committedDate":"$OLD_ISO",
    "checkSuites":{"nodes":[{"createdAt":"$OLD_ISO"}]},
    "statusCheckRollup":{"state":"SUCCESS","contexts":{"pageInfo":{"hasNextPage":false},"nodes":[
      {"__typename":"CheckRun","name":"ci","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"$OLD_ISO","completedAt":"$OLD_ISO"}
    ]}}}}]},
  "reviewThreads":{"totalCount":0,"nodes":[]},
  "reviews":{"totalCount":0,"nodes":[]},
  "comments":{"totalCount":0,"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}
}}}}
JSON
  cat > "$fakebin/gh" <<SH
#!/usr/bin/env bash
case "\$*" in
  *"/rules/branches/"*) echo '[]'; exit 0 ;;
  *"/branches/"*) echo '{"protected":false}'; exit 0 ;;
esac
case "\$*" in
  *--paginate*) jq -s . "$world/gh.json" ;;
  *) cat "$world/gh.json" ;;
esac
SH
  cat > "$fakebin/treehouse" <<SH
#!/usr/bin/env bash
if [ "\${1:-} \${2:-}" = "status --json" ]; then echo '[]'; exit 0; fi
[ "\${1:-}" = lease ] || exit 1
printf '%s\n' "$wt"
SH
  cat > "$fakebin/fm-control.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  cat > "$fakebin/fm-crew-state.sh" <<'SH'
#!/usr/bin/env bash
printf 'state: done (PR ready)\n'
SH
  chmod +x "$fakebin/gh" "$fakebin/treehouse" "$fakebin/fm-control.sh" "$fakebin/fm-crew-state.sh"
  printf '%s\n' "$world"
}

run_park_in() {  # <world> <args...>
  local world=$1
  shift
  PATH="$world/fakebin:$PATH" FM_HOME="$world" \
    FM_PARK_CONTROL_BIN="$world/fakebin/fm-control.sh" \
    FM_PARK_CREW_STATE_BIN="$world/fakebin/fm-crew-state.sh" \
    FM_PARK_QUIET_SECS=60 "$PARK" "$@"
}

test_park_logs_pi_and_skips_non_pi() {
  local url=https://github.com/example/repo/pull/19
  local world ledger out rc now line
  now=$(date +%s)
  world=$(make_park_world park-pi pi local/qwen-a "$url")
  printf 'review-mate\n' > "$world/.fm-secondmate-home"
  ledger="$world/ledger.jsonl"
  printf '%s\n' "$ledger" > "$world/config/local-worker-log"
  add_handled_steers "$world/state" lane 2
  {
    printf '{"seq":1,"epoch":%s,"task":"lane","wake":"w1","verdict":"routine","summary":"old","silent":false}\n' "$((now - 500))"
    printf '{"seq":2,"epoch":%s,"task":"lane","wake":"w2","verdict":"routine","summary":"ok1","silent":false}\n' "$((now - 60))"
    printf '{"seq":3,"epoch":%s,"task":"lane","wake":"w3","verdict":"routine","summary":"silent","silent":true}\n' "$((now - 30))"
    printf '{"seq":4,"epoch":%s,"task":"lane","wake":"w4","verdict":"captain","summary":"ok2"}\n' "$((now - 10))"
  } > "$world/state/branch-outcomes.jsonl"

  out=$(run_park_in "$world" park lane)
  rc=$?
  expect_code 0 "$rc" "parking a pi lane should succeed: $out"
  assert_contains "$out" "parked lane: PR $url clean" "park stdout should stay unchanged"
  [ -f "$ledger" ] || fail "parking a pi lane should append a ledger row"
  assert_equals "1" "$(wc -l < "$ledger" | tr -d ' ')" "park should append one row"
  line=$(cat "$ledger")
  printf '%s\n' "$line" | jq -e --arg url "$url" '
    .schema == "fm-local-run.v1"
    and .event == "park"
    and .outcome == "parked"
    and .home == "review-mate"
    and .task_id == "lane"
    and .project == "project-beta"
    and .kind == "ship"
    and .delivery_mode == "no-mistakes"
    and .initial_harness == "pi"
    and .final_harness == "pi"
    and .model == "local/qwen-a"
    and .prior_harnesses == []
    and .moved_off_pi == false
    and .pr_url == $url
    and .inbox_steers == 2
    and .bo_non_silent == 2
    and (.started_epoch | type == "number")
    and (.wall_sec | type == "number" and . >= 100)
  ' >/dev/null || fail "park ledger row did not match contract: $line"

  # Non-pi lane must write nothing to the ledger.
  world=$(make_park_world park-claude claude sonnet "$url")
  ledger="$world/ledger.jsonl"
  printf '%s\n' "$ledger" > "$world/config/local-worker-log"
  out=$(run_park_in "$world" park lane)
  rc=$?
  expect_code 0 "$rc" "parking a claude lane should succeed: $out"
  [ ! -e "$ledger" ] || fail "parking a non-pi lane must not write to the ledger"
  pass "fm-park logs pi lanes with home/steers/outcomes and skips non-pi lanes"
}

# Build a minimal teardown fixture for a ship or scout task.
make_teardown_world() {  # <name> <task-id> <kind> <mode> <harness> <model> [extra-meta-lines...]
  local name=$1 id=$2 kind=$3 mode=$4 harness=$5 model=$6
  shift 6
  local dir home fakebin proj bare wt now
  dir="$TMP_ROOT/$name"
  home="$dir/home"
  fakebin="$dir/fakebin"
  proj="$dir/project-gamma"
  bare="$dir/origin.git"
  wt="$dir/wt"
  now=$(date +%s)
  mkdir -p "$home/state" "$home/data/$id" "$home/config" "$fakebin"
  printf 'manual\n' > "$home/config/backlog-backend"
  git init -q --bare "$bare"
  git init -q -b main "$proj"
  git -C "$proj" remote add origin "$bare"
  git -C "$proj" commit -q --allow-empty -m base
  git -C "$proj" push -q -u origin main
  if [ "$kind" = scout ]; then
    git -C "$proj" worktree add -q --detach "$wt" main
    printf '# Report\n' > "$home/data/$id/report.md"
  else
    git -C "$proj" worktree add -q -b "fm/$id" "$wt" main
    printf 'change\n' > "$wt/file.txt"
    git -C "$wt" add file.txt
    git -C "$wt" commit -q -m work
    if [ "$mode" = local-only ]; then
      git -C "$proj" merge -q --ff-only "fm/$id"
    else
      git -C "$wt" push -q origin "fm/$id"
    fi
  fi
  fm_write_meta "$home/state/$id.meta" \
    "window=fm:fm-$id" "endpoint_task_id=$id" "worktree=$wt" \
    "project=$proj" "kind=$kind" "harness=$harness" "model=$model" \
    "spawn_gen=s$((now - 90)).200.1" \
    ${mode:+"mode=$mode"} \
    "$@"
  if [ "$kind" = scout ]; then
    FM_HOME="$home" "$ROOT/bin/fm-captain-hold.sh" complete "$id" --none >/dev/null \
      || fail "failed to record scout completion inventory for $id"
  fi
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  list-windows) exit 0 ;;
  kill-window) exit 0 ;;
esac
exit 0
SH
  cat > "$fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  cat > "$fakebin/gh" <<'SH'
#!/usr/bin/env bash
case "$*" in
  *"pr view"*) printf 'MERGED\t2026-01-01T00:00:00Z\n'; exit 0 ;;
esac
exit 1
SH
  chmod +x "$fakebin/tmux" "$fakebin/treehouse" "$fakebin/gh"
  printf '%s\n' "$dir"
}

run_teardown_in() {  # <world-dir> <args...>
  local dir=$1
  shift
  PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" "$TEARDOWN" "$@"
}

test_teardown_logs_all_outcomes_and_skips_non_pi() {
  local ledger="$TMP_ROOT/teardown-shared.jsonl"
  local dir out rc line url=https://github.com/example/repo/pull/42

  # 1. pi ship with merged PR + handled steers + branch outcome.
  dir=$(make_teardown_world td-merged td-merged ship no-mistakes pi local/qwen-a "pr=$url")
  printf '%s\n' "$ledger" > "$dir/home/config/local-worker-log"
  add_handled_steers "$dir/home/state" td-merged 3
  printf '{"seq":1,"epoch":%s,"task":"td-merged","wake":"w1","verdict":"routine","summary":"ok","silent":false}\n' \
    "$(date +%s)" > "$dir/home/state/branch-outcomes.jsonl"
  printf 'pr=%s\n' "$url" > "$dir/home/state/td-merged.merged"
  out=$(run_teardown_in "$dir" td-merged)
  rc=$?
  expect_code 0 "$rc" "merged pi ship teardown should succeed: $out"
  [ ! -e "$dir/home/state/td-merged.meta" ] || fail "teardown should remove task record"
  [ ! -e "$dir/home/state/td-merged.inbox" ] || fail "teardown should remove steering inbox"
  line=$(tail -n 1 "$ledger")
  printf '%s\n' "$line" | jq -e --arg url "$url" '
    .schema == "fm-local-run.v1"
    and .event == "teardown"
    and .outcome == "merged"
    and .task_id == "td-merged"
    and .project == "project-gamma"
    and .kind == "ship"
    and .delivery_mode == "no-mistakes"
    and .initial_harness == "pi"
    and .final_harness == "pi"
    and .model == "local/qwen-a"
    and .moved_off_pi == false
    and .pr_url == $url
    and .inbox_steers == 3
    and .bo_non_silent == 1
  ' >/dev/null || fail "merged pi ship teardown row mismatch: $line"

  # 2. pi ship in local-only mode.
  dir=$(make_teardown_world td-local td-local ship local-only pi local/qwen-a)
  printf '%s\n' "$ledger" > "$dir/home/config/local-worker-log"
  out=$(run_teardown_in "$dir" td-local)
  rc=$?
  expect_code 0 "$rc" "local-only pi ship teardown should succeed: $out"
  line=$(tail -n 1 "$ledger")
  printf '%s\n' "$line" | jq -e '
    .event == "teardown" and .outcome == "local-main"
    and .delivery_mode == "local-only" and .pr_url == null
  ' >/dev/null || fail "local-only teardown row mismatch: $line"

  # 3. pi scout completed.
  dir=$(make_teardown_world td-scout td-scout scout "" pi local/qwen-a)
  printf '%s\n' "$ledger" > "$dir/home/config/local-worker-log"
  out=$(run_teardown_in "$dir" td-scout)
  rc=$?
  expect_code 0 "$rc" "pi scout teardown should succeed: $out"
  line=$(tail -n 1 "$ledger")
  printf '%s\n' "$line" | jq -e '
    .event == "teardown" and .outcome == "completed"
    and .kind == "scout" and .delivery_mode == null
  ' >/dev/null || fail "scout teardown row mismatch: $line"

  # 4. pi ship discarded via --force.
  dir=$(make_teardown_world td-discard td-discard ship no-mistakes pi local/qwen-a)
  printf '%s\n' "$ledger" > "$dir/home/config/local-worker-log"
  out=$(run_teardown_in "$dir" td-discard --force)
  rc=$?
  expect_code 0 "$rc" "forced pi ship teardown should succeed: $out"
  line=$(tail -n 1 "$ledger")
  printf '%s\n' "$line" | jq -e '
    .event == "teardown" and .outcome == "discarded" and .task_id == "td-discard"
  ' >/dev/null || fail "discarded teardown row mismatch: $line"

  # 5. Task that started on pi and moved off pi to claude.
  dir=$(make_teardown_world td-moved td-moved ship no-mistakes claude sonnet \
    "first_spawn_epoch=1700000000" "prior_harnesses=pi:local/qwen-a" "pr=$url")
  printf '%s\n' "$ledger" > "$dir/home/config/local-worker-log"
  printf 'pr=%s\n' "$url" > "$dir/home/state/td-moved.merged"
  out=$(run_teardown_in "$dir" td-moved)
  rc=$?
  expect_code 0 "$rc" "moved-off-pi teardown should succeed: $out"
  line=$(tail -n 1 "$ledger")
  printf '%s\n' "$line" | jq -e --arg url "$url" '
    .event == "teardown"
    and .outcome == "merged"
    and .started_epoch == 1700000000
    and .initial_harness == "pi"
    and .final_harness == "claude"
    and .model == "sonnet"
    and .prior_harnesses == ["pi:local/qwen-a"]
    and .moved_off_pi == true
    and .pr_url == $url
  ' >/dev/null || fail "moved-off-pi teardown row mismatch: $line"

  # 6. Non-pi task writes nothing.
  local before_lines after_lines
  before_lines=$(wc -l < "$ledger" | tr -d ' ')
  dir=$(make_teardown_world td-claude td-claude ship local-only claude sonnet)
  printf '%s\n' "$ledger" > "$dir/home/config/local-worker-log"
  out=$(run_teardown_in "$dir" td-claude)
  rc=$?
  expect_code 0 "$rc" "claude ship teardown should succeed: $out"
  after_lines=$(wc -l < "$ledger" | tr -d ' ')
  assert_equals "$before_lines" "$after_lines" "non-pi teardown must not append to the ledger"
  pass "fm-teardown logs merged/local-main/completed/discarded/moved-off-pi rows before deletion and skips non-pi"
}

test_config_override_xdg_default_and_off() {
  local dir xdg default_ledger custom_ledger out rc err
  # 1. Default XDG path when config/local-worker-log and FM_LOCAL_WORKER_LOG are absent.
  dir=$(make_teardown_world cfg-xdg cfg-xdg ship local-only pi local/qwen-a)
  xdg="$dir/xdg-state"
  default_ledger="$xdg/firstmate/local-worker-runs.jsonl"
  out=$(env -u FM_LOCAL_WORKER_LOG XDG_STATE_HOME="$xdg" \
    PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" "$TEARDOWN" cfg-xdg)
  rc=$?
  expect_code 0 "$rc" "default XDG teardown should succeed: $out"
  [ -f "$default_ledger" ] || fail "default XDG ledger should be created at $default_ledger"
  assert_equals "1" "$(wc -l < "$default_ledger" | tr -d ' ')" "default XDG ledger should hold one row"

  # 2. config/local-worker-log with comments and blank lines overrides XDG and env.
  dir=$(make_teardown_world cfg-custom cfg-custom ship local-only pi local/qwen-a)
  custom_ledger="$dir/custom/runs.jsonl"
  printf '\n# custom ledger location\n  %s  \n' "$custom_ledger" > "$dir/home/config/local-worker-log"
  out=$(FM_LOCAL_WORKER_LOG="$dir/ignored.jsonl" XDG_STATE_HOME="$dir/ignored-xdg" \
    PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" "$TEARDOWN" cfg-custom)
  rc=$?
  expect_code 0 "$rc" "custom config teardown should succeed: $out"
  [ -f "$custom_ledger" ] || fail "config/local-worker-log should redirect ledger to $custom_ledger"
  [ ! -e "$dir/ignored.jsonl" ] || fail "config/local-worker-log must beat FM_LOCAL_WORKER_LOG"

  # 3. config/local-worker-log=off disables logging.
  dir=$(make_teardown_world cfg-off cfg-off ship local-only pi local/qwen-a)
  printf 'off\n' > "$dir/home/config/local-worker-log"
  out=$(FM_LOCAL_WORKER_LOG="$dir/must-not-exist.jsonl" \
    PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" "$TEARDOWN" cfg-off)
  rc=$?
  expect_code 0 "$rc" "off config teardown should succeed: $out"
  [ ! -e "$dir/must-not-exist.jsonl" ] || fail "config/local-worker-log=off must suppress ledger writes"

  # 4. Relative path in config/local-worker-log warns without failing teardown.
  dir=$(make_teardown_world cfg-rel cfg-rel ship local-only pi local/qwen-a)
  printf 'relative/runs.jsonl\n' > "$dir/home/config/local-worker-log"
  err="$dir/stderr.txt"
  out=$(PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" "$TEARDOWN" cfg-rel 2>"$err")
  rc=$?
  expect_code 0 "$rc" "relative config path must not fail teardown: $out"
  assert_contains "$(cat "$err")" "local-worker-log" "relative config path should emit a stderr warning"
  pass "default XDG path, config/local-worker-log override, off opt-out, and malformed config behave as documented"
}

test_failure_modes_never_block_or_fail_park_or_teardown() {
  local url=https://github.com/example/repo/pull/77
  local dir world err out rc ledger target

  # 1. Unwritable ledger parent (a file where parent directory would be) must not fail park or teardown.
  world=$(make_park_world fail-park-unwritable pi local/qwen-a "$url")
  printf 'blocker\n' > "$world/not-a-dir"
  printf '%s/not-a-dir/runs.jsonl\n' "$world" > "$world/config/local-worker-log"
  err="$world/stderr.txt"
  out=$(run_park_in "$world" park lane 2>"$err")
  rc=$?
  expect_code 0 "$rc" "unwritable ledger path must not fail park: $out"
  assert_contains "$out" "parked lane:" "park output should remain intact on ledger failure"
  assert_contains "$(cat "$err")" "local-worker-log" "unwritable ledger should warn on stderr"

  dir=$(make_teardown_world fail-td-unwritable fail-td-unwritable ship local-only pi local/qwen-a)
  printf 'blocker\n' > "$dir/not-a-dir"
  printf '%s/not-a-dir/runs.jsonl\n' "$dir" > "$dir/home/config/local-worker-log"
  err="$dir/stderr.txt"
  out=$(run_teardown_in "$dir" fail-td-unwritable 2>"$err")
  rc=$?
  expect_code 0 "$rc" "unwritable ledger path must not fail teardown: $out"
  [ ! -e "$dir/home/state/fail-td-unwritable.meta" ] || fail "teardown should still delete meta on ledger failure"

  # 2. Symlinked ledger target is refused without touching the target or failing teardown.
  dir=$(make_teardown_world fail-td-symlink fail-td-symlink ship local-only pi local/qwen-a)
  target="$dir/real-target.jsonl"
  ledger="$dir/symlink-ledger.jsonl"
  printf 'untouched\n' > "$target"
  ln -s "$target" "$ledger"
  printf '%s\n' "$ledger" > "$dir/home/config/local-worker-log"
  err="$dir/stderr.txt"
  out=$(run_teardown_in "$dir" fail-td-symlink 2>"$err")
  rc=$?
  expect_code 0 "$rc" "symlinked ledger must not fail teardown: $out"
  assert_equals "untouched" "$(cat "$target")" "symlinked ledger target must never be written through"
  assert_contains "$(cat "$err")" "refusing unsafe ledger target" "symlinked ledger should warn on stderr"

  # 3. Held ledger lock times out cleanly within bounded wait without blocking teardown or park.
  dir=$(make_teardown_world fail-td-lock fail-td-lock ship local-only pi local/qwen-a)
  ledger="$dir/locked.jsonl"
  printf '%s\n' "$ledger" > "$dir/home/config/local-worker-log"
  mkdir -p "$ledger.lock"
  printf '%s\n' "$$" > "$ledger.lock/pid"
  err="$dir/stderr.txt"
  out=$(FM_LOCAL_WORKER_LOG_LOCK_SECS=1 run_teardown_in "$dir" fail-td-lock 2>"$err")
  rc=$?
  rm -rf "$ledger.lock"
  expect_code 0 "$rc" "contended ledger lock must not fail teardown: $out"
  [ ! -e "$dir/home/state/fail-td-lock.meta" ] || fail "teardown should finish when ledger lock times out"
  assert_contains "$(cat "$err")" "timed out waiting for lock" "contended lock should warn on stderr"
  pass "unwritable paths, symlinks, and contended locks never block or fail park or teardown"
}

test_concurrent_shared_ledger_appends() {
  local dir shared_ledger i pids=() home_a home_b lines valid distinct
  dir="$TMP_ROOT/concurrent"
  shared_ledger="$dir/shared.jsonl"
  home_a="$dir/home-a"
  home_b="$dir/home-b"
  mkdir -p "$home_a/state" "$home_a/config" "$home_b/state" "$home_b/config"
  printf 'mate-a\n' > "$home_a/.fm-secondmate-home"
  printf 'mate-b\n' > "$home_b/.fm-secondmate-home"
  printf '%s\n' "$shared_ledger" > "$home_a/config/local-worker-log"
  printf '%s\n' "$shared_ledger" > "$home_b/config/local-worker-log"

  i=1
  while [ "$i" -le 12 ]; do
    local h="$home_a"
    [ $((i % 2)) -eq 0 ] && h="$home_b"
    fm_write_meta "$h/state/task-$i.meta" \
      "worktree=/tmp/wt-$i" "project=/tmp/proj-$i" "kind=ship" "mode=direct-pr" \
      "harness=pi" "model=local/qwen-a" "spawn_gen=s1700000000.$i.1"
    (
      # shellcheck source=bin/fm-local-run-log-lib.sh
      . "$ROOT/bin/fm-local-run-log-lib.sh"
      FM_LOCAL_WORKER_LOG_LOCK_SECS=15 \
        fm_local_run_log_record "$h" "$h/state" "$h/config" "task-$i" teardown merged "https://github.com/example/repo/pull/$i"
    ) &
    pids+=("$!")
    i=$((i + 1))
  done
  for i in "${pids[@]}"; do
    wait "$i" || fail "concurrent writer exited non-zero"
  done
  [ -f "$shared_ledger" ] || fail "concurrent appends should create the shared ledger"
  lines=$(wc -l < "$shared_ledger" | tr -d ' ')
  assert_equals "12" "$lines" "all 12 concurrent appends must land in the shared ledger"
  valid=$(jq -s '[.[] | select(.schema == "fm-local-run.v1")] | length' "$shared_ledger") \
    || fail "shared ledger must parse cleanly as JSONL after concurrent writes"
  assert_equals "12" "$valid" "every concurrent line must be valid fm-local-run.v1 JSON"
  distinct=$(jq -s '[.[].task_id] | unique | length' "$shared_ledger")
  assert_equals "12" "$distinct" "all 12 distinct task ids must be present"
  pass "concurrent appends from multiple homes serialize cleanly into one shared JSONL ledger"
}

fm_test_run \
  test_spawn_relaunch_and_switch_off_pi \
  test_spawn_non_pi_and_switch_onto_pi \
  test_park_logs_pi_and_skips_non_pi \
  test_teardown_logs_all_outcomes_and_skips_non_pi \
  test_config_override_xdg_default_and_off \
  test_failure_modes_never_block_or_fail_park_or_teardown \
  test_concurrent_shared_ledger_appends
