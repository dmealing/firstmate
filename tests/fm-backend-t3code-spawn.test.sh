#!/usr/bin/env bash
# tests/fm-backend-t3code-spawn.test.sh - fm-spawn.sh on the T3 Code backend:
# leases, launch settings, tracked config files, and refused or aborted
# launches, against a fake T3 server.
# shellcheck disable=SC2016  # $1/$2 inside single quotes belong to the bash -c snippet t3_run forwards.
set -u

# shellcheck source=tests/t3code-backend-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/t3code-backend-helpers.sh"

test_spawn_codex_refuses_tracked_codex_config() {
  local proj wt data state id out rc fb
  id=$(t3_uid t3codextrk1)
  t3_case spawn-codex-tracked
  proj="$CASE_DIR/spawn-project"; wt="$CASE_DIR/spawn-wt"; data="$CASE_DIR/data"; state="$CASE_DIR/state"
  fm_git_worktree "$proj" "$wt" "fm/$id"
  mkdir -p "$proj/.codex" "$data/$id" "$state" "$CASE_DIR/home/state"
  printf '[shell_environment_policy]\ninherit = "all"\n' > "$proj/.codex/config.toml"
  git -C "$proj" add .codex/config.toml
  git -C "$proj" -c user.name=t -c user.email=t@example.invalid commit -qm "track codex config"
  write_spawn_brief "$data" "$id"
  touch "$state/.last-watcher-beat"
  FM_T3_PROJ="$proj" t3_world_set 'w.projects[0].workspaceRoot = process.env.FM_T3_PROJ'
  fb=$(make_treehouse_fakebin "$CASE_DIR")
  out=$( HOME="$SPAWN_HOME" PATH="$fb:$PATH" FM_T3_TREEHOUSE_LOG="$LOG" FM_T3_TREEHOUSE_WT="$wt" \
    FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$CASE_DIR/home" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" FM_CONFIG_OVERRIDE="$CONFIG" \
    FM_PROJECTS_OVERRIDE="$CASE_DIR/unused-projects" FM_SPAWN_NO_GUARD=1 \
    "$ROOT/bin/fm-spawn.sh" "$id" "$proj" codex --scout --model gpt-5.6-sol --backend t3code 2>&1 ); rc=$?
  expect_code 1 "$rc" "a codex t3code spawn must refuse a project that tracks .codex/config.toml"$'\n'"$out"
  assert_contains "$out" ".codex/config.toml" "the refusal must name the tracked file"
  assert_contains "$out" "[shell_environment_policy]" "the refusal must name the policy table"
  [ -z "$(t3_dispatch_types)" ] || fail "the refusal must come before any T3 mutation, got '$(t3_dispatch_types)'"
  [ "$(t3_log_line_of 'r.tool === "treehouse"')" -eq 0 ] || fail "the refusal must come before the slot is leased"
  assert_absent "$state/$id.meta" "a refused spawn records nothing"
  pass "fm-spawn.sh --backend t3code codex: refuses to overwrite a project's tracked .codex/config.toml before any mutation"
}

test_spawn_codex_preserves_tracked_codex_config() {
  local proj wt data state id out rc fb neutral original
  t3_require_tomllib test_spawn_codex_preserves_tracked_codex_config || return 0
  id=$(t3_uid t3codextrk2)
  t3_task_id "$id"
  t3_case spawn-codex-tracked-compatible
  proj="$CASE_DIR/spawn-project"; wt="$CASE_DIR/spawn-wt"; data="$CASE_DIR/data"; state="$CASE_DIR/state"
  fm_git_worktree "$proj" "$wt" "fm/$id"
  mkdir -p "$proj/.codex" "$data/$id" "$state" "$CASE_DIR/home/state"
  original="$CASE_DIR/original.toml"
  printf '# Project settings, preserved verbatim\r\nmodel = "gpt-5.6-sol"\r\n[features]\r\n# shell_environment_policy in a comment is harmless\r\nweb_search_request = true' > "$original"
  cp "$original" "$proj/.codex/config.toml"
  git -C "$proj" add .codex/config.toml
  git -C "$proj" -c user.name=t -c user.email=t@example.invalid commit -qm "track codex config"
  git -C "$proj" push -q origin main
  git -C "$wt" merge --ff-only -q main
  write_spawn_brief "$data" "$id"
  touch "$state/.last-watcher-beat"
  FM_T3_PROJ="$proj" t3_world_set 'w.projects[0].workspaceRoot = process.env.FM_T3_PROJ'
  fb=$(make_treehouse_fakebin "$CASE_DIR")
  out=$( HOME="$SPAWN_HOME" PATH="$fb:$PATH" FM_T3_TREEHOUSE_LOG="$LOG" FM_T3_TREEHOUSE_WT="$wt" \
    FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$CASE_DIR/home" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" FM_CONFIG_OVERRIDE="$CONFIG" \
    FM_PROJECTS_OVERRIDE="$CASE_DIR/unused-projects" FM_SPAWN_NO_GUARD=1 \
    "$ROOT/bin/fm-spawn.sh" "$id" "$proj" codex --scout --model gpt-5.6-sol --backend t3code 2>&1 ); rc=$?
  expect_code 0 "$rc" "a codex t3code spawn must accept compatible tracked configuration"$'\n'"$out"
  [ "$(t3_toml_env "$wt/.codex/config.toml" FM_TASK_ID)" = "$id" ] || fail "tracked config must deliver FM_TASK_ID"
  "$T3_PYTHON" - "$original" "$wt/.codex/config.toml" <<'CHECK'
import pathlib, sys, tomllib
original, installed = (pathlib.Path(p).read_bytes() for p in sys.argv[1:])
assert installed.startswith(original), "project bytes must remain an unchanged prefix"
assert tomllib.loads(installed.decode())["model"] == "gpt-5.6-sol"
CHECK
  expect_code 0 $? "merged config must be valid TOML and retain the project settings"
  t3_verify_live_codex_env "$wt" "$id" "$CASE_DIR/codex-home" || fail "installed Codex failed the tracked configuration guard"
  [ -z "$(git -C "$proj" status --porcelain -- .codex/config.toml)" ] || fail "the primary checkout must not inherit the overlay"
  [ "$(git -C "$proj" ls-files -v -- .codex/config.toml)" = "H .codex/config.toml" ] || fail "skip-worktree must stay private to the leased worktree"
  [ -z "$(git -C "$wt" status --porcelain -- .codex/config.toml)" ] || fail "the environment overlay must not appear as a tracked edit"
  printf 'worker change\n' > "$wt/worker.txt"
  git -C "$wt" add -A
  git -C "$wt" -c user.name=t -c user.email=t@example.invalid commit -qam "worker change"
  git -C "$wt" show HEAD:.codex/config.toml > "$CASE_DIR/committed.toml"
  cmp -s "$original" "$CASE_DIR/committed.toml" || fail "git add -A and commit -a must not commit the environment overlay"
  printf 'report\n' > "$data/$id/report.md"
  printf 'decisions_reviewed=1\ndecision_keys=\n' >> "$state/$id.meta"
  neutral=$(neutral_fm_root "$CASE_DIR/neutral")
  out=$( HOME="$SPAWN_HOME" PATH="$fb:$PATH" FM_T3_TREEHOUSE_LOG="$LOG" FM_T3_TREEHOUSE_WT="$wt" \
    FM_ROOT_OVERRIDE="$neutral" FM_HOME="$CASE_DIR/home" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" FM_CONFIG_OVERRIDE="$CONFIG" \
    "$ROOT/bin/fm-teardown.sh" "$id" 2>&1 ); rc=$?
  expect_code 0 "$rc" "teardown must restore the tracked config"$'\n'"$out"
  cmp -s "$original" "$wt/.codex/config.toml" || fail "cleanup must restore the exact tracked bytes"
  [ -z "$(git -C "$wt" status --porcelain -- .codex/config.toml)" ] || fail "cleanup must leave the tracked config clean"
  "$ROOT/bin/fm-t3code-codex-env.sh" cleanup "$wt" || fail "repeated cleanup must succeed"
  cmp -s "$original" "$wt/.codex/config.toml" || fail "repeated cleanup changed tracked bytes"
  printf '\n# visible after cleanup\n' >> "$wt/.codex/config.toml"
  [ -n "$(git -C "$wt" status --porcelain -- .codex/config.toml)" ] || fail "cleanup must restore ordinary Git tracking"
  pass "fm-spawn.sh backend=t3code: compatible tracked Codex config launches, stays out of commits, and survives cleanup"
}

test_tracked_codex_overlay_recovery() {
  local proj out rc original unicode_value
  t3_require_tomllib test_tracked_codex_overlay_recovery || return 0
  t3_case codex-overlay-recovery
  proj="$CASE_DIR/project"
  fm_git_init_commit "$proj"
  mkdir "$proj/.codex"
  original="$CASE_DIR/original.toml"
  printf 'model = "gpt-5.6-sol"\n' > "$original"
  cp "$original" "$proj/.codex/config.toml"
  git -C "$proj" add .codex/config.toml
  git -C "$proj" -c user.name=t -c user.email=t@example.invalid commit -qm config
  unicode_value=$'space "quote" \\ path-🧭\nnext line'
  "$ROOT/bin/fm-t3code-codex-env.sh" install "$proj" FM_TASK_ID=recovery "FM_HOME=$unicode_value" || fail "install recovery overlay"
  [ "$(t3_toml_env "$proj/.codex/config.toml" FM_HOME)" = "$unicode_value" ] || fail "TOML encoding must preserve Unicode, quotes, backslashes, and newlines"
  printf '\n# worker edit\n' >> "$proj/.codex/config.toml"
  cp "$proj/.codex/config.toml" "$CASE_DIR/edited.toml"
  out=$("$ROOT/bin/fm-t3code-codex-env.sh" cleanup "$proj" 2>&1); rc=$?
  expect_code 1 "$rc" "cleanup must refuse unexpected configuration edits"
  assert_contains "$out" "configuration changed" "cleanup must explain the conflict"
  cmp -s "$CASE_DIR/edited.toml" "$proj/.codex/config.toml" || fail "refused cleanup must preserve edits"
  # Simulate interruption after restoring the file but before restoring Git flags.
  cp "$original" "$proj/.codex/config.toml"
  "$ROOT/bin/fm-t3code-codex-env.sh" cleanup "$proj" || fail "interrupted restoration must converge"
  [ "$(git -C "$proj" ls-files -v -- .codex/config.toml)" = "H .codex/config.toml" ] || fail "recovered cleanup must clear skip-worktree"
  cmp -s "$original" "$proj/.codex/config.toml" || fail "recovery must preserve original bytes"
  # TOML syntax, rather than textual spelling, determines policy ownership.
  for policy in '["shell_environment_policy"]' 'shell_environment_policy.set.FOO = "bar"' 'shell_environment_policy = { set = { FOO = "bar" } }'; do
    printf '%s\n' "$policy" > "$proj/.codex/config.toml"
    out=$("$ROOT/bin/fm-t3code-codex-env.sh" check "$proj" 2>&1); rc=$?
    expect_code 1 "$rc" "every TOML spelling of a project policy must refuse"
    assert_contains "$out" "[shell_environment_policy]" "policy conflict must name the table"
  done
  pass "tracked Codex overlay: edited files survive refusal, interrupted restoration recovers, quoted and dotted policy keys refuse"
}

test_spawn_claude_refuses_tracked_claude_local_md() {
  local proj wt data state id out rc fb
  id=$(t3_uid t3claudetrk1)
  t3_case spawn-claude-tracked
  proj="$CASE_DIR/spawn-project"; wt="$CASE_DIR/spawn-wt"; data="$CASE_DIR/data"; state="$CASE_DIR/state"
  fm_git_worktree "$proj" "$wt" "fm/$id"
  mkdir -p "$data/$id" "$state" "$CASE_DIR/home/state"
  printf 'project instructions\n' > "$proj/CLAUDE.local.md"
  git -C "$proj" add CLAUDE.local.md
  git -C "$proj" -c user.name=t -c user.email=t@example.invalid commit -qm "track local instructions"
  write_spawn_brief "$data" "$id"
  touch "$state/.last-watcher-beat"
  FM_T3_PROJ="$proj" t3_world_set 'w.projects[0].workspaceRoot = process.env.FM_T3_PROJ'
  fb=$(make_treehouse_fakebin "$CASE_DIR")
  out=$( HOME="$SPAWN_HOME" CLAUDE_CONFIG_DIR='' PATH="$fb:$PATH" FM_T3_TREEHOUSE_LOG="$LOG" FM_T3_TREEHOUSE_WT="$wt" \
    FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$CASE_DIR/home" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" FM_CONFIG_OVERRIDE="$CONFIG" \
    FM_PROJECTS_OVERRIDE="$CASE_DIR/unused-projects" FM_SPAWN_NO_GUARD=1 \
    "$ROOT/bin/fm-spawn.sh" "$id" "$proj" claude --scout --model claude-sonnet-5 --backend t3code 2>&1 ); rc=$?
  expect_code 1 "$rc" "a claude t3code spawn must refuse a project that tracks CLAUDE.local.md"$'\n'"$out"
  assert_contains "$out" "tracks CLAUDE.local.md" "the refusal must name the tracked file"
  [ -z "$(t3_dispatch_types)" ] || fail "the refusal must come before any T3 mutation, got '$(t3_dispatch_types)'"
  [ "$(t3_log_line_of 'r.tool === "treehouse"')" -eq 0 ] || fail "the refusal must come before the slot is leased"
  assert_absent "$state/$id.meta" "a refused spawn records nothing"
  pass "fm-spawn.sh --backend t3code claude: refuses to overwrite a project's tracked CLAUDE.local.md before any mutation"
}

test_spawn_claude_refuses_worktree_symlink() {
  local proj wt data state id out rc fb target exclude
  id=$(t3_uid t3claudelink)
  t3_task_id "$id"
  t3_case spawn-claude-symlink
  proj="$CASE_DIR/spawn-project"; wt="$CASE_DIR/spawn-wt"; data="$CASE_DIR/data"; state="$CASE_DIR/state"
  fm_git_worktree "$proj" "$wt" "fm/$id"
  mkdir -p "$data/$id" "$state" "$CASE_DIR/home/state"
  target="$CASE_DIR/project-instructions"
  printf 'keep these instructions\n' > "$target"
  ln -s "$target" "$wt/CLAUDE.local.md"
  exclude=$(git -C "$wt" rev-parse --git-path info/exclude)
  printf 'CLAUDE.local.md\n' >> "$exclude"
  write_spawn_brief "$data" "$id"
  touch "$state/.last-watcher-beat"
  FM_T3_PROJ="$proj" t3_world_set 'w.projects[0].workspaceRoot = process.env.FM_T3_PROJ'
  fb=$(make_treehouse_fakebin "$CASE_DIR")
  out=$( HOME="$SPAWN_HOME" CLAUDE_CONFIG_DIR='' PATH="$fb:$PATH" FM_T3_TREEHOUSE_LOG="$LOG" FM_T3_TREEHOUSE_WT="$wt" \
    FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$CASE_DIR/home" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" FM_CONFIG_OVERRIDE="$CONFIG" \
    FM_PROJECTS_OVERRIDE="$CASE_DIR/unused-projects" FM_SPAWN_NO_GUARD=1 \
    "$ROOT/bin/fm-spawn.sh" "$id" "$proj" claude --scout --model claude-sonnet-5 --backend t3code 2>&1 ); rc=$?
  expect_code 1 "$rc" "a symlinked worktree channel must refuse"
  assert_contains "$out" "CLAUDE.local.md already exists" "refusal must name the channel"
  [ "$(cat "$target")" = 'keep these instructions' ] || fail "symlink target was changed"
  [ -L "$wt/CLAUDE.local.md" ] || fail "symlink must remain after refused spawn"
  pass "Claude channel refuses a symlink in the leased worktree without following it"
}

test_untracked_codex_config_is_preserved() {
  local proj out rc
  t3_case untracked-codex
  proj="$CASE_DIR/project"
  fm_git_init_commit "$proj"
  mkdir -p "$proj/.codex"
  printf 'model = "captain-model"\n' > "$proj/.codex/config.toml"
  out=$("$ROOT/bin/fm-t3code-codex-env.sh" check "$proj" 2>&1); rc=$?
  expect_code 1 "$rc" "pre-existing untracked Codex config must refuse"
  assert_contains "$out" "untracked configuration already exists" "refusal must explain ownership"
  "$ROOT/bin/fm-t3code-codex-env.sh" cleanup "$proj" || fail "cleanup must leave a pre-existing config alone"
  [ "$(cat "$proj/.codex/config.toml")" = 'model = "captain-model"' ] || fail "cleanup changed the captain's config"
  printf '# Generated by Firstmate T3 Code\n[shell_environment_policy]\n' > "$proj/.codex/config.toml"
  "$ROOT/bin/fm-t3code-codex-env.sh" check "$proj" || fail "marked config should be accepted"
  "$ROOT/bin/fm-t3code-codex-env.sh" cleanup "$proj" || fail "marked config should be removed"
  [ ! -e "$proj/.codex/config.toml" ] || fail "cleanup left a Firstmate config behind"
  pass "untracked Codex config is preserved unless Firstmate's marker owns it"
}

# A worker's leased worktree never shares the main checkout's untracked files,
# so a personal Codex config there does not refuse the worker's spawn.
test_codex_worker_ignores_untracked_config_in_main_checkout() {
  local id out rc
  id=$(t3_uid t3codexmainz)
  t3_case codex-main-untracked
  t3_worker_setup "$id"
  # The project tracks other .codex content, but not the config itself.
  mkdir -p "$WORKER_PROJ/.codex/skills/x"
  printf '# Skill\n' > "$WORKER_PROJ/.codex/skills/x/SKILL.md"
  git -C "$WORKER_PROJ" add .codex/skills/x/SKILL.md
  git -C "$WORKER_PROJ" -c user.name=t -c user.email=t@example.invalid commit -qm skill
  printf 'model = "personal-model"\n' > "$WORKER_PROJ/.codex/config.toml"
  out=$(t3_worker_spawn "$id" codex --model gpt-5.6-sol); rc=$?
  expect_code 0 "$rc" "an untracked Codex config in the main checkout must not refuse a worker spawn"$'\n'"$out"
  [ "$(cat "$WORKER_PROJ/.codex/config.toml")" = 'model = "personal-model"' ] || fail "the main checkout's own Codex config must be untouched"
  [ "$(head -n 1 "$WORKER_WT/.codex/config.toml")" = '# Generated by Firstmate T3 Code' ] \
    || fail "the worker's environment must be written into its leased worktree"
  pass "fm-spawn.sh --backend t3code codex: an untracked Codex config in the main checkout does not refuse a worker"
}

test_spawn_leases_slot_creates_thread_and_starts_launch_turn() {
  local proj wt data state id out fb thread
  id=$(t3_uid t3spawnz1)
  t3_task_id "$id"
  t3_case spawn
  proj="$CASE_DIR/spawn-project"
  wt="$CASE_DIR/spawn-wt"
  data="$CASE_DIR/data"
  state="$CASE_DIR/state"
  fm_git_worktree "$proj" "$wt" "fm/$id"
  mkdir -p "$data/$id" "$state" "$CASE_DIR/home/state"
  write_spawn_brief "$data" "$id"
  touch "$state/.last-watcher-beat"
  FM_T3_PROJ="$proj" t3_world_set 'w.projects[0].workspaceRoot = process.env.FM_T3_PROJ'
  fb=$(make_treehouse_fakebin "$CASE_DIR")
  out=$( HOME="$SPAWN_HOME" CLAUDE_CONFIG_DIR='' PATH="$fb:$PATH" FM_T3_TREEHOUSE_LOG="$LOG" FM_T3_TREEHOUSE_WT="$wt" \
    FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$CASE_DIR/home" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" FM_CONFIG_OVERRIDE="$CONFIG" \
    FM_PROJECTS_OVERRIDE="$CASE_DIR/unused-projects" FM_SPAWN_NO_GUARD=1 \
    "$ROOT/bin/fm-spawn.sh" "$id" "$proj" claude --mode no-mistakes --yolo off --model claude-sonnet-5 --effort high --backend t3code 2>&1 )
  expect_code 0 $? "fm-spawn.sh --backend t3code should succeed against the fake T3 server"$'\n'"$out"
  assert_contains "$out" "spawned $id harness=claude kind=ship mode=no-mistakes yolo=off window=fm-$id worktree=$wt" \
    "spawn output missing the T3 window alias and worktree summary"
  assert_grep "backend=t3code" "$state/$id.meta" "meta missing backend=t3code"
  assert_grep "window=fm-$id" "$state/$id.meta" "meta missing the stable window alias"
  assert_grep "t3_project_id=proj-1" "$state/$id.meta" "meta missing the matched T3 project id"
  assert_grep "worktree=$wt" "$state/$id.meta" "meta missing the leased worktree"
  thread=$(bash -c '. "$1"; fm_meta_get "$2" t3_thread_id' _ "$ROOT/bin/fm-backend.sh" "$state/$id.meta")
  case "$thread" in mcp:*) ;; *) fail "meta t3_thread_id should be the id T3 assigned, got '$thread'" ;; esac
  [ "$(t3_dispatch_types)" = "t3_thread_launch t3_thread_send" ] || fail "spawn must launch an idle thread, then send the brief, got '$(t3_dispatch_types)'"
  [ "$(t3_log_line_of 'r.tool === "treehouse" && r.args === "get --lease --lease-holder '"$id"'" && r.cwd === "'"$proj"'"')" -gt 0 ] \
    || fail "spawn must lease the slot with treehouse get --lease --lease-holder <id> from the project"
  local create turn
  create=$(t3_log_line_of 'r.tool === "t3_thread_launch"')
  turn=$(t3_log_line_of 'r.tool === "t3_thread_send"')
  [ "$(t3_request "$create" 'r.arguments.workspaceStrategy.type')" = existing_worktree ] || fail "the launch must bind an existing worktree"
  [ "$(t3_request "$create" 'r.arguments.workspaceStrategy.worktreePath')" = "$wt" ] || fail "the launch must point at the leased worktree"
  [ "$(t3_request "$create" 'r.arguments.workspaceStrategy.branch')" = "fm/$id" ] || fail "the launch must carry the slot's branch"
  [ "$(t3_request "$create" 'r.arguments.title')" = "fm-$id" ] || fail "the launch title should be the window alias"
  [ "$(t3_request "$create" 'r.arguments.runtimeMode')" = full-access ] || fail "the launch must run full-access"
  [ "$(t3_request "$create" 'r.arguments.modelSelection')" = '{"instanceId":"claudeAgent","model":"claude-sonnet-5","options":[{"id":"effort","value":"high"}]}' ] \
    || fail "the launch must carry --model/--effort as the model selection"
  [ "$(t3_request "$turn" 'r.arguments.threadId')" = "$thread" ] || fail "the brief must go to the launched thread"
  assert_contains "$(t3_request "$turn" 'r.arguments.message')" "FIRSTMATE_OP: v1 launch-brief:" "the first message must carry the encoded launch brief"
  assert_contains "$(t3_request "$turn" 'r.arguments.message')" "Verify the T3 lifecycle behavior under test." "the first message must carry the brief body"
  assert_present "$wt/.claude/settings.local.json" "spawn must still arm the Claude busy hooks in the worktree before the launch turn"
  local settings="$wt/.claude/settings.local.json"
  [ "$(t3_json_field "$settings" 'Object.keys(d.hooks).sort().join(" ")')" = "PermissionRequest PreToolUse SessionEnd Stop StopFailure UserPromptSubmit" ] \
    || fail "the env merge must keep the worker hooks, got hooks '$(t3_json_field "$settings" 'Object.keys(d.hooks || {})')'"
  [ "$(t3_json_field "$settings" 'd.env.GOTMPDIR')" = "/tmp/fm-$id/gotmp" ] || fail "settings env must carry GOTMPDIR, got '$(t3_json_field "$settings" 'd.env')'"
  [ "$(t3_json_field "$settings" 'd.env.FM_TASK_ID')" = "$id" ] || fail "a ship worker's settings env must carry FM_TASK_ID"
  [ "$(t3_json_field "$settings" 'd.env.FM_TASK_INBOX')" = "$state/$id.inbox" ] || fail "a ship worker's settings env must carry its steering inbox"
  [ "$(t3_json_field "$settings" 'd.env.FM_HOME')" = "$CASE_DIR/home" ] || fail "a ship worker's settings env must carry the active home"
  [ "$(t3_json_field "$settings" 'd.env.GIT_CONFIG_VALUE_0')" = "$state/$id.git-hooks" ] || fail "T3 workers must select the installed Git hook"
  [ "$(t3_json_field "$settings" 'd.env.GIT_CONFIG_KEY_0')" = core.hooksPath ] || fail "T3 workers must select core.hooksPath"
  [ "$(t3_json_field "$settings" 'd.env.GIT_CONFIG_COUNT')" = 1 ] || fail "T3 workers must select one Git config override"
  [ "$(t3_json_field "$settings" 'd.env.TRACEPARENT')" = undefined ] || fail "TRACEPARENT must be absent when trace context is off"
  [ "$(t3_json_field "$settings" 'd.env.COMPACT_ADVISER_DISABLE')" = 1 ] || fail "settings env must carry the compact-adviser kill switch every launch carries"
  [ "$(t3_json_field "$settings" 'Object.keys(d.env).sort().join(" ")')" = "COMPACT_ADVISER_DISABLE FM_HOME FM_SUPERVISOR_SESSION FM_T3CODE_ENV_KEYS FM_TASK_ID FM_TASK_INBOX GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0 GOTMPDIR" ] || fail "a worker env block carries the task inbox and Git hook with the launch environment"
  t3_excluded "$wt" .claude/settings.local.json || fail "the settings file must be git-excluded"
  assert_present "$wt/CLAUDE.local.md" "a claude worker gets the task-worker channel statement as CLAUDE.local.md"
  assert_grep "task worker launched by Firstmate" "$wt/CLAUDE.local.md" "CLAUDE.local.md must carry the channel statement"
  assert_grep "first-party task instructions" "$wt/CLAUDE.local.md" "CLAUDE.local.md must name the brief and inbox as first-party"
  assert_grep "link_pull_request, list_thread_pull_requests, and unlink_pull_request tools were verified" "$wt/CLAUDE.local.md" \
    "on a server older than the verified build CLAUDE.local.md must steer the worker off T3's PR tools"
  assert_grep "done: PR <url> status line" "$wt/CLAUDE.local.md" "CLAUDE.local.md must name Firstmate's PR-recording channel"
  t3_excluded "$wt" CLAUDE.local.md || fail "CLAUDE.local.md must be git-excluded"
  [ "$(t3_log_line_of 'r.tool === "t3_thread_launch"')" -gt "$(t3_log_line_of 'r.tool === "treehouse"')" ] \
    || fail "the thread launch must follow the lease"
  pass "fm-spawn.sh --backend t3code: leases the slot, launches the thread on it, records metadata, sends the launch brief"
}

test_spawn_codex_scout_writes_toml_env_with_traceparent() {
  local proj wt data state id out fb toml tp
  t3_require_tomllib test_spawn_codex_scout_writes_toml_env_with_traceparent || return 0
  id=$(t3_uid t3codexz1)
  t3_task_id "$id"
  t3_case spawn-codex
  proj="$CASE_DIR/spawn-project"; wt="$CASE_DIR/spawn-wt"; data="$CASE_DIR/data"; state="$CASE_DIR/state"
  fm_git_worktree "$proj" "$wt" "fm/$id"
  mkdir -p "$data/$id" "$state" "$CASE_DIR/home/state"
  write_spawn_brief "$data" "$id"
  touch "$state/.last-watcher-beat"
  # A worker's trace context is this home's frozen session decision
  # (bin/fm-trace-context-lib.sh): the session lock pid plus an `on` record.
  printf '%s\n' "$$" > "$state/.lock"
  printf '%s on\n' "$$" > "$state/.trace-context-effective"
  FM_T3_PROJ="$proj" t3_world_set 'w.projects[0].workspaceRoot = process.env.FM_T3_PROJ'
  fb=$(make_treehouse_fakebin "$CASE_DIR")
  out=$( HOME="$SPAWN_HOME" PATH="$fb:$PATH" FM_T3_TREEHOUSE_LOG="$LOG" FM_T3_TREEHOUSE_WT="$wt" \
    FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$CASE_DIR/home" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" FM_CONFIG_OVERRIDE="$CONFIG" \
    FM_PROJECTS_OVERRIDE="$CASE_DIR/unused-projects" FM_SPAWN_NO_GUARD=1 \
    "$ROOT/bin/fm-spawn.sh" "$id" "$proj" codex --scout --model gpt-5.6-sol --backend t3code 2>&1 )
  expect_code 0 $? "a codex scout on t3code should spawn against the fake T3 server"$'\n'"$out"
  toml="$wt/.codex/config.toml"
  assert_present "$toml" "a codex worker gets .codex/config.toml in its worktree"
  [ "$(t3_toml_env "$toml" GOTMPDIR)" = "/tmp/fm-$id/gotmp" ] || fail "config.toml must set GOTMPDIR, got '$(cat "$toml")'"
  [ "$(t3_toml_env "$toml" FM_TASK_ID)" = "$id" ] || fail "a scout's config.toml must set FM_TASK_ID"
  [ "$(t3_toml_env "$toml" FM_TASK_INBOX)" = "$state/$id.inbox" ] || fail "a scout's config.toml must set FM_TASK_INBOX"
  [ "$(t3_toml_env "$toml" GIT_CONFIG_VALUE_0)" = "$state/$id.git-hooks" ] || fail "a scout's config.toml must select the installed Git hook"
  [ "$(t3_toml_env "$toml" COMPACT_ADVISER_DISABLE)" = 1 ] || fail "config.toml must set the compact-adviser kill switch"
  tp=$(t3_toml_env "$toml" TRACEPARENT)
  case "$tp" in 00-????????????????????????????????-????????????????-??) ;; *) fail "config.toml must set a W3C TRACEPARENT when trace context is on, got '$(cat "$toml")'" ;; esac
  grep -qxF "traceparent=$tp" "$state/$id.meta" || fail "the delivered TRACEPARENT must be the one recorded in the meta, got '$(grep '^traceparent=' "$state/$id.meta")'"
  assert_absent "$wt/.claude/settings.local.json" "a codex worker writes no Claude settings"
  assert_absent "$wt/CLAUDE.local.md" "a codex worker gets no Claude channel statement"
  t3_excluded "$wt" .codex/config.toml || fail "config.toml must be git-excluded"
  [ "$(t3_dispatch_types)" = "t3_thread_launch t3_thread_send" ] || fail "spawn must launch then send the brief, got '$(t3_dispatch_types)'"
  pass "fm-spawn.sh --backend t3code codex: writes .codex/config.toml with GOTMPDIR, FM_TASK_ID, and TRACEPARENT"
}

# Codex applies the worktree's .codex/config.toml only when its main checkout
# is trusted, so spawn warns once, and still launches, unless the Codex
# configuration shows that trust. Trust resolves from the thread's launch
# directory: a worker's leased worktree is covered only by its main checkout's
# entry, never a parent directory's or a linked checkout's own, while a
# secondmate's home is also covered by its own.
test_spawn_codex_warns_unless_codex_trusts_the_project() {
  local proj wt data state id out rc fb codex_home trust linked warning='could not confirm that'
  t3_require_tomllib test_spawn_codex_warns_unless_codex_trusts_the_project || return 0
  for trust in absent project; do
    id=$(t3_uid "t3trust$trust")
    t3_task_id "$id"
    t3_case "spawn-codex-trust-$trust"
    proj="$CASE_DIR/spawn-project"; wt="$CASE_DIR/spawn-wt"; data="$CASE_DIR/data"; state="$CASE_DIR/state"
    codex_home="$CASE_DIR/codex-home"
    fm_git_worktree "$proj" "$wt" "fm/$id"
    mkdir -p "$data/$id" "$state" "$CASE_DIR/home/state" "$codex_home"
    [ "$trust" = absent ] || printf '[projects."%s"]\ntrust_level = "trusted"\n' "$(cd -P "$proj" && pwd)" > "$codex_home/config.toml"
    write_spawn_brief "$data" "$id"
    touch "$state/.last-watcher-beat"
    FM_T3_PROJ="$proj" t3_world_set 'w.projects[0].workspaceRoot = process.env.FM_T3_PROJ'
    fb=$(make_treehouse_fakebin "$CASE_DIR")
    out=$( HOME="$SPAWN_HOME" CODEX_HOME="$codex_home" PATH="$fb:$PATH" FM_T3_TREEHOUSE_LOG="$LOG" FM_T3_TREEHOUSE_WT="$wt" \
      FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$CASE_DIR/home" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" FM_CONFIG_OVERRIDE="$CONFIG" \
      FM_PROJECTS_OVERRIDE="$CASE_DIR/unused-projects" FM_SPAWN_NO_GUARD=1 \
      "$ROOT/bin/fm-spawn.sh" "$id" "$proj" codex --scout --model gpt-5.6-sol --backend t3code 2>&1 ); rc=$?
    expect_code 0 "$rc" "a codex t3code spawn with Codex trust '$trust' must still launch"$'\n'"$out"
    [ "$(t3_dispatch_types)" = "t3_thread_launch t3_thread_send" ] || fail "trust '$trust': spawn must launch then send the brief, got '$(t3_dispatch_types)'"
    if [ "$trust" = project ]; then
      case "$out" in *"$warning"*) fail "a project the Codex configuration trusts must not warn, got '$out'" ;; esac
    else
      assert_equals 1 "$(printf '%s\n' "$out" | grep -c "$warning")" "trust '$trust' must warn exactly once"
      assert_contains "$out" "$codex_home/config.toml trusts $proj" "the warning must name the configuration and project it checked"
      assert_contains "$out" "FM_TASK_ID, FM_TASK_INBOX, GOTMPDIR, and the core.hooksPath push guard" "the warning must name what the thread runs without"
      assert_contains "$out" "trust the project in the Codex configuration T3 uses" "the warning must name the fix"
    fi
  done
  linked="$CASE_DIR/linked-checkout"
  git -C "$proj" worktree add --quiet -b fm/linked "$linked"
  codex_trusts() {  # <trusted-path> <project> <kind>
    printf '[projects."%s"]\ntrust_level = "trusted"\n' "$(cd -P "$1" && pwd)" > "$codex_home/config.toml"
    CODEX_HOME="$codex_home" t3_run 'fm_backend_t3code_codex_trusted "$1" "$2"' "$2" "$3"
  }
  codex_trusts "$CASE_DIR" "$proj" scout && fail "a trusted parent directory must not confirm a worker's trust"
  codex_trusts "$linked" "$linked" scout && fail "a linked checkout trusted only by its own path must not confirm a worker's trust"
  codex_trusts "$proj" "$linked" ship || fail "the main checkout's trust must confirm a worker spawned from its linked checkout"
  codex_trusts "$linked" "$linked" secondmate || fail "a secondmate home trusted by its own path must confirm its trust"
  pass "fm-spawn.sh --backend t3code codex: warns once, and still launches, unless the Codex configuration trusts the launch directory's main checkout"
}

# A seeded secondmate home on its own git branch, with the charter the launch
# turn must carry (validate_firstmate_home_for_spawn needs the marker,
# AGENTS.md, and bin/). The primary home is $CASE_DIR/home with the case's
# config dir, so the bearer is read from there.
make_t3_secondmate_home() {  # <home> <id>
  local home=$1 id=$2
  t3_task_id "$id"
  mkdir -p "$home/bin" "$home/data"
  printf '# Firstmate\n' > "$home/AGENTS.md"
  printf '%s\n' "$id" > "$home/.fm-secondmate-home"
  printf '# Charter\nRun the fleet for the T3 secondmate test.\n' > "$home/data/charter.md"
  git -C "$home" init -q -b sm/home
  git -C "$home" add -A
  git -C "$home" -c user.name=t -c user.email=t@example.invalid commit -qm seed
}

# spawn_t3_secondmate <id> <home> <harness> <model> -> spawn output; status in $?
spawn_t3_secondmate() {
  local id=$1 home=$2 harness=$3 model=$4
  mkdir -p "$CASE_DIR/home/state" "$CASE_DIR/home/data"
  touch "$CASE_DIR/home/state/.last-watcher-beat"
  HOME="$SPAWN_HOME" CLAUDE_CONFIG_DIR='' \
    FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$CASE_DIR/home" FM_STATE_OVERRIDE="$CASE_DIR/home/state" FM_DATA_OVERRIDE="$CASE_DIR/home/data" \
    FM_CONFIG_OVERRIDE="$CONFIG" FM_PROJECTS_OVERRIDE="$CASE_DIR/home/projects" FM_SPAWN_NO_GUARD=1 \
    "$ROOT/bin/fm-spawn.sh" "$id" "$home" "$harness" --model "$model" --backend t3code --secondmate 2>&1
}

# A t3code secondmate receives the pane launch facts plus its supervisor,
# steering inbox, and Git hook identity through the per-directory environment.
assert_t3_secondmate_env() {  # <reader "<file>"> <label> <home> <thread> <supervision-model> <id>
  local read=$1 label=$2 home=$3 thread=$4 model=$5 id=$6 name expect
  while IFS='=' read -r name expect; do
    [ "$($read "$name")" = "$expect" ] || fail "$label: $name should be '$expect', got '$($read "$name")'"
  done <<EOF
FM_ROOT_OVERRIDE=
FM_STATE_OVERRIDE=
FM_DATA_OVERRIDE=
FM_PROJECTS_OVERRIDE=
FM_CONFIG_OVERRIDE=
COMPACT_ADVISER_DISABLE=1
FM_PUBLIC_FOLLOWUP_PRIMARY_HOME=$CASE_DIR/home
FM_HOME=$home
FM_TRACE_CONTEXT=off
FM_SUPERVISION_MODEL=$model
FM_SUPERVISOR_BACKEND=t3code
FM_SUPERVISOR_TARGET=$thread
FM_TASK_INBOX=$CASE_DIR/home/state/$id.inbox
GIT_CONFIG_COUNT=1
GIT_CONFIG_KEY_0=core.hooksPath
GIT_CONFIG_VALUE_0=$CASE_DIR/home/state/$id.git-hooks
EOF
  [ "$($read FM_TASK_ID)" = undefined ] || fail "$label: a secondmate is not a task worker and must not carry FM_TASK_ID"
  [ "$($read TRACEPARENT)" = undefined ] || fail "$label: TRACEPARENT must be absent when trace context is off"
}

test_spawn_secondmate_runs_thread_in_home_with_env() {
  local id home out thread project create turn settings
  id=$(t3_uid t3smz1)
  t3_case spawn-secondmate
  home="$CASE_DIR/sm-home"
  make_t3_secondmate_home "$home" "$id"
  # The home's own settings, plus a key an earlier spawn wrote that this one does not.
  mkdir -p "$home/.claude"
  printf '{"permissions":{"allow":["Bash(ls:*)"]},"env":{"CAPTAIN_VAR":"keep","LAVISH_AXI_HOST":"stale","FM_T3CODE_ENV_KEYS":"LAVISH_AXI_HOST"}}\n' \
    > "$home/.claude/settings.local.json"
  out=$(spawn_t3_secondmate "$id" "$home" claude claude-sonnet-5)
  expect_code 0 $? "fm-spawn.sh --backend t3code --secondmate should succeed against the fake T3 server"$'\n'"$out"
  [ "$(t3_dispatch_types)" = "t3_project_create t3_thread_launch t3_thread_send" ] \
    || fail "a secondmate spawn must create the home's project, then launch the thread, then send the charter, got '$(t3_dispatch_types)'"
  create=$(t3_log_line_of 'r.tool === "t3_project_create"')
  [ "$(t3_request "$create" 'r.arguments.title')" = fm-sm-home ] || fail "the home's T3 project must carry the fm- prefixed title, got '$(t3_request "$create" 'r.arguments.title')'"
  [ "$(t3_request "$create" 'r.arguments.workspaceRoot')" = "$(cd "$home" && pwd -P)" ] || fail "the home's T3 project workspaceRoot must be the home"
  project=$(bash -c '. "$1"; fm_meta_get "$2" t3_project_id' _ "$ROOT/bin/fm-backend.sh" "$CASE_DIR/home/state/$id.meta")
  thread=$(bash -c '. "$1"; fm_meta_get "$2" t3_thread_id' _ "$ROOT/bin/fm-backend.sh" "$CASE_DIR/home/state/$id.meta")
  create=$(t3_log_line_of 'r.tool === "t3_thread_launch"')
  [ "$(t3_request "$create" 'r.arguments.projectId')" = "$project" ] || fail "the thread must be launched on the home's project"
  [ "$(t3_request "$create" 'r.arguments.workspaceStrategy')" = '{"type":"root","branch":"sm/home"}' ] || fail "a secondmate thread runs at the home's root on its current branch, got '$(t3_request "$create" 'r.arguments.workspaceStrategy')'"
  [ "$(t3_request "$create" 'r.arguments.title')" = "fm-$id" ] || fail "the launch title should be the window alias"
  [ "$(t3_request "$create" 'r.arguments.modelSelection')" = '{"instanceId":"claudeAgent","model":"claude-sonnet-5"}' ] || fail "the launch must carry the secondmate's model selection"
  turn=$(t3_log_line_of 'r.tool === "t3_thread_send"')
  [ "$(t3_request "$turn" 'r.arguments.threadId')" = "$thread" ] || fail "the charter must go to the launched thread"
  assert_contains "$(t3_request "$turn" 'r.arguments.message')" "FIRSTMATE_OP: v1 launch-brief:" "the first message must carry the encoded brief"
  assert_contains "$(t3_request "$turn" 'r.arguments.message')" "Run the fleet for the T3 secondmate test." "the first message must carry the charter body"
  assert_grep "backend=t3code" "$CASE_DIR/home/state/$id.meta" "meta missing backend=t3code"
  assert_grep "kind=secondmate" "$CASE_DIR/home/state/$id.meta" "meta missing kind=secondmate"
  assert_grep "home=$home" "$CASE_DIR/home/state/$id.meta" "meta missing home="
  assert_absent "$home/CLAUDE.local.md" "a secondmate runs under its own supervisor contract and gets no task-worker statement"
  assert_grep "t3_thread_id=$thread" "$CASE_DIR/home/state/$id.meta" "meta missing the created thread id"
  assert_grep "t3_project_id=$project" "$CASE_DIR/home/state/$id.meta" "meta missing the created project id"
  settings="$home/.claude/settings.local.json"
  assert_present "$settings" "a claude secondmate home gets .claude/settings.local.json"
  [ "$(t3_json_field "$settings" 'd.hooks')" = undefined ] || fail "a secondmate home carries no busy hooks"
  [ "$(t3_json_field "$settings" 'd.env.FM_T3CODE_ENV_KEYS.split(",").length')" = 18 ] || fail "the env block should carry GOTMPDIR plus the secondmate environment, got $(t3_json_field "$settings" 'Object.keys(d.env)')"
  [ "$(t3_json_field "$settings" 'd.env.CAPTAIN_VAR')" = keep ] || fail "the home's own env entries must survive the T3 environment install"
  [ "$(t3_json_field "$settings" 'd.permissions.allow[0]')" = 'Bash(ls:*)' ] || fail "the home's own settings must survive the T3 environment install"
  [ "$(t3_json_field "$settings" 'd.env.LAVISH_AXI_HOST')" = undefined ] || fail "a key an earlier spawn wrote and this one does not must not linger"
  [ "$(t3_json_field "$settings" 'Object.keys(d.env).length')" = 20 ] || fail "the env block should hold the home's entry, the 18 Firstmate keys, and their list, got $(t3_json_field "$settings" 'Object.keys(d.env)')"
  [ "$(t3_json_field "$settings" 'd.env.GOTMPDIR')" = "/tmp/fm-$id/gotmp" ] || fail "settings env must carry GOTMPDIR"
  read_settings() { t3_json_field "$settings" "d.env[\"$1\"]"; }
  assert_t3_secondmate_env read_settings "claude secondmate settings env" "$home" "$thread" autoarm "$id"
  t3_excluded "$home" .claude/settings.local.json || fail "the settings file must be git-excluded in the home"
  assert_absent "$home/.codex/config.toml" "a claude secondmate writes no codex config"
  [ -L "$home/config/t3code-token" ] || fail "the secondmate home must link the primary's credential, not copy it"
  cmp -s "$home/config/t3code-token" "$CONFIG/t3code-token" || fail "the home's credential link must resolve to the primary's credential"
  printf 'rotated\n' > "$CONFIG/t3code-token"
  [ "$(cat "$home/config/t3code-token")" = rotated ] || fail "a fresh primary sign-in must reach the secondmate home"
  pass "fm-spawn.sh --backend t3code --secondmate: project on the home, root-strategy thread, charter message, launch prefix as settings env"
}

test_spawn_codex_secondmate_writes_toml_env() {
  local id home out thread toml
  t3_require_tomllib test_spawn_codex_secondmate_writes_toml_env || return 0
  id=$(t3_uid t3smz2)
  t3_case spawn-secondmate-codex
  home="$CASE_DIR/sm-home-codex"
  make_t3_secondmate_home "$home" "$id"
  out=$(spawn_t3_secondmate "$id" "$home" codex gpt-5.6-sol)
  expect_code 0 $? "a codex secondmate on t3code should spawn against the fake T3 server"$'\n'"$out"
  [ "$(t3_dispatch_types)" = "t3_project_create t3_thread_launch t3_thread_send" ] || fail "unexpected mutations '$(t3_dispatch_types)'"
  thread=$(bash -c '. "$1"; fm_meta_get "$2" t3_thread_id' _ "$ROOT/bin/fm-backend.sh" "$CASE_DIR/home/state/$id.meta")
  toml="$home/.codex/config.toml"
  assert_present "$toml" "a codex secondmate home gets .codex/config.toml"
  [ "$(t3_toml_env "$toml" GOTMPDIR)" = "/tmp/fm-$id/gotmp" ] || fail "config.toml must set GOTMPDIR, got '$(cat "$toml")'"
  read_toml() { t3_toml_env "$toml" "$1"; }
  assert_t3_secondmate_env read_toml "codex secondmate config.toml" "$home" "$thread" persistent "$id"
  t3_excluded "$home" .codex/config.toml || fail "config.toml must be git-excluded in the home"
  assert_absent "$home/.claude/settings.local.json" "a codex secondmate writes no Claude settings"
  pass "fm-spawn.sh --backend t3code --secondmate codex: launch prefix as .codex/config.toml shell_environment_policy"
}

test_spawn_refuses_t3code_when_token_rejected() {
  local proj data state id out status fb
  id=$(t3_uid t3authz1)
  t3_case spawn-bad-token
  t3_world_set 'w.revoked = true'
  proj="$CASE_DIR/project"; data="$CASE_DIR/data"; state="$CASE_DIR/state"
  fm_git_init_commit "$proj"
  mkdir -p "$data/$id" "$state" "$CASE_DIR/home/state"
  write_spawn_brief "$data" "$id"
  touch "$state/.last-watcher-beat"
  fb=$(make_treehouse_fakebin "$CASE_DIR")
  out=$( HOME="$SPAWN_HOME" CLAUDE_CONFIG_DIR='' PATH="$fb:$PATH" FM_T3_TREEHOUSE_LOG="$LOG" FM_T3_TREEHOUSE_WT="$proj" \
    FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$CASE_DIR/home" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" FM_CONFIG_OVERRIDE="$CONFIG" \
    FM_PROJECTS_OVERRIDE="$CASE_DIR/unused-projects" FM_SPAWN_NO_GUARD=1 \
    "$ROOT/bin/fm-spawn.sh" "$id" "$proj" claude --mode no-mistakes --yolo off --backend t3code 2>&1 )
  status=$?
  [ "$status" -ne 0 ] || fail "fm-spawn.sh --backend t3code should refuse when the T3 server rejects the credential"
  assert_contains "$out" "signs in again" "the refusal must name the fresh sign-in"
  assert_absent "$state/$id.meta" "a runtime refusal must not record metadata"
  [ "$(t3_log_line_of 'r.tool === "treehouse"')" -eq 0 ] || fail "spawn must refuse before leasing a slot"
  [ -z "$(t3_dispatch_types)" ] || fail "spawn must refuse before dispatching anything"
  pass "fm-spawn.sh --backend t3code: refuses before mutation when the credential is rejected"
}

# t3_worker_setup <id> -> sets WORKER_PROJ and WORKER_WT: a project and the
# worktree the fake treehouse leases for it, in the current case.
t3_worker_setup() {
  local id=$1
  t3_task_id "$id"
  WORKER_PROJ="$CASE_DIR/spawn-project"; WORKER_WT="$CASE_DIR/spawn-wt"
  fm_git_worktree "$WORKER_PROJ" "$WORKER_WT" "fm/$id"
  mkdir -p "$CASE_DIR/data/$id" "$CASE_DIR/state" "$CASE_DIR/home/state"
  write_spawn_brief "$CASE_DIR/data" "$id"
  touch "$CASE_DIR/state/.last-watcher-beat"
  FM_T3_PROJ="$WORKER_PROJ" t3_world_set 'w.projects[0].workspaceRoot = process.env.FM_T3_PROJ'
}

# t3_worker_spawn <id> <harness> [spawn-arg ...] -> output; status in $?.
t3_worker_spawn() {
  local id=$1 harness=$2 fb
  shift 2
  fb=$(make_treehouse_fakebin "$CASE_DIR")
  HOME="$SPAWN_HOME" CLAUDE_CONFIG_DIR='' PATH="$fb:$PATH" FM_T3_TREEHOUSE_LOG="$LOG" FM_T3_TREEHOUSE_WT="$WORKER_WT" \
    FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$CASE_DIR/home" FM_STATE_OVERRIDE="$CASE_DIR/state" FM_DATA_OVERRIDE="$CASE_DIR/data" FM_CONFIG_OVERRIDE="$CONFIG" \
    FM_PROJECTS_OVERRIDE="$CASE_DIR/unused-projects" FM_SPAWN_NO_GUARD=1 \
    "$ROOT/bin/fm-spawn.sh" "$id" "$WORKER_PROJ" "$harness" --scout --backend t3code "$@" 2>&1
}

test_spawn_refuses_launch_settings_t3_cannot_honor() {  # <config-file> <content> <expected-error> [harness]
  local file=$1 content=$2 expect=$3 harness=${4:-claude} model id out rc
  case "$harness" in claude) model=claude-sonnet-5 ;; codex) model=gpt-5.6-sol ;; esac
  id=$(t3_uid "t3cfgz-$file")
  t3_case "spawn-refuse-$file"
  printf '%s\n' "$content" > "$CONFIG/$file"
  t3_worker_setup "$id"
  out=$(t3_worker_spawn "$id" "$harness" --model "$model"); rc=$?
  expect_code 1 "$rc" "a t3code $harness spawn must refuse config/$file=$content"$'\n'"$out"
  assert_contains "$out" "$expect" "the refusal must name config/$file"
  [ -z "$(t3_dispatch_types)" ] || fail "the refusal must come before any T3 mutation, got '$(t3_dispatch_types)'"
  [ "$(t3_log_line_of 'r.tool === "treehouse"')" -eq 0 ] || fail "the refusal must come before the slot is leased"
  assert_absent "$CASE_DIR/state/$id.meta" "a refused spawn records nothing"
  pass "fm-spawn.sh --backend t3code $harness: refuses config/$file=$content it cannot honor before any mutation"
}

# The default posture is T3's own full-access mode, so an explicit bypass file
# changes nothing and the codex worker still launches.
test_spawn_codex_accepts_bypass_approval_mode() {
  local id out rc mode
  id=$(t3_uid t3cfgzcodexbypass)
  t3_case spawn-codex-approval-bypass
  printf 'bypass\n' > "$CONFIG/codex-approval-mode"
  t3_worker_setup "$id"
  out=$(t3_worker_spawn "$id" codex --model gpt-5.6-sol); rc=$?
  expect_code 0 "$rc" "a t3code codex spawn with config/codex-approval-mode=bypass should launch"$'\n'"$out"
  mode=$(sed -n 's/^approval_mode=//p' "$CASE_DIR/state/$id.meta")
  [ "$mode" = bypass ] || fail "the launched codex worker records approval_mode=bypass, got '$mode'"
  pass "fm-spawn.sh --backend t3code codex: config/codex-approval-mode=bypass still launches"
}

test_spawn_refuses_raw_launch_command() {
  local id out rc
  id=$(t3_uid t3rawz)
  t3_case spawn-refuse-raw-launch
  t3_worker_setup "$id"
  out=$(t3_worker_spawn "$id" 'claude --dangerously-skip-permissions --verbose'); rc=$?
  expect_code 1 "$rc" "a t3code spawn must refuse a raw launch command"$'\n'"$out"
  assert_contains "$out" "backend=t3code cannot run a raw launch command" "the refusal must name the raw launch command"
  [ -z "$(t3_dispatch_types)" ] || fail "the refusal must come before any T3 mutation, got '$(t3_dispatch_types)'"
  [ "$(t3_log_line_of 'r.tool === "treehouse"')" -eq 0 ] || fail "the refusal must come before the slot is leased"
  assert_absent "$CASE_DIR/state/$id.meta" "a refused spawn records nothing"
  pass "fm-spawn.sh --backend t3code: refuses a raw launch command before any mutation"
}

test_spawn_abort_returns_lease_only_after_archive() {  # <ok|fail>
  local archive=$1 id out rc return_line
  id=$(t3_uid "t3abortz$archive")
  t3_case "spawn-abort-$archive"
  [ "$archive" = ok ] || t3_world_set 'w.failTools = { t3_thread_organize: { code: "boom", message: "archive failed" } }'
  # A regular file where the Claude hooks go aborts the spawn after the
  # thread exists and before its record is published.
  t3_worker_setup "$id"
  printf 'blocker\n' > "$WORKER_WT/.claude"
  printf '.claude\n' >> "$(git -C "$WORKER_WT" rev-parse --git-path info/exclude)"
  out=$(t3_worker_spawn "$id" claude --model claude-sonnet-5); rc=$?
  [ "$rc" -ne 0 ] || fail "the blocked spawn should abort"$'\n'"$out"
  return_line=$(t3_log_line_of 'r.tool === "treehouse" && r.args.indexOf("return --force") === 0')
  if [ "$archive" = ok ]; then
    [ "$(t3_dispatch_types)" = "t3_thread_launch t3_thread_organize" ] || fail "an abort must archive the idle thread, got '$(t3_dispatch_types)'"
    [ "$return_line" -gt "$(t3_log_line_of 'r.tool === "t3_thread_organize"')" ] || fail "an abort must return the lease after the archive"$'\n'"$out"
    pass "fm-spawn.sh --backend t3code: an abort archives the thread, then returns the lease"
  else
    [ "$return_line" -eq 0 ] || fail "an abort whose archive failed must keep the lease a live thread still points at"
    assert_contains "$out" "stays leased" "the warning must say the lease was kept"
    assert_contains "$out" "treehouse return --force" "the warning must name the manual return"
    pass "fm-spawn.sh --backend t3code: an abort that cannot archive the thread keeps the lease"
  fi
}

test_uncertain_thread_launch_keeps_lease() {
  local id out rc
  id=$(t3_uid t3uncertain)
  t3_case spawn-uncertain
  t3_world_set 'w.dropTools = { t3_thread_launch: 1 }'
  t3_worker_setup "$id"
  out=$(t3_worker_spawn "$id" claude --model claude-sonnet-5); rc=$?
  expect_code 1 "$rc" "a lost launch response must abort spawn"
  [ "$(t3_dispatch_types)" = 't3_thread_launch!' ] || fail "a launch without an idempotency key must not be retried, got '$(t3_dispatch_types)'"
  assert_contains "$out" "did not report an outcome" "an uncertain launch must say so"
  assert_contains "$out" "stays leased until any thread T3 bound to it is found" "an uncertain launch must retain the slot"
  [ "$(t3_log_line_of 'r.tool === "treehouse" && r.args.indexOf("return --force") === 0')" -eq 0 ] || fail "an uncertain launch returned the lease"
  assert_absent "$CASE_DIR/state/$id.meta" "an uncertain launch must not publish metadata"
  pass "fm-spawn.sh --backend t3code: a launch whose response was lost keeps the lease"
}

# Inherited Git config can carry credentials (an extraheader bearer token, a
# url.insteadOf with an embedded token), so the T3 env file carries only
# Firstmate's own hook entry, for every harness's file.
test_spawn_never_writes_inherited_git_config() {
  local harness model id out rc settings secret=fm-inherited-secret-7f3a
  for harness in claude codex; do
    case "$harness" in claude) model=claude-sonnet-5 ;; codex) model=gpt-5.6-sol ;; esac
    id=$(t3_uid "t3gitcfgz$harness")
    t3_case "spawn-git-config-$harness"
    t3_worker_setup "$id"
    out=$(GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=http.https://example.invalid/.extraheader \
      GIT_CONFIG_VALUE_0="AUTHORIZATION: bearer $secret" \
      t3_worker_spawn "$id" "$harness" --model "$model"); rc=$?
    expect_code 0 "$rc" "a $harness spawn with inherited Git config entries should succeed"$'\n'"$out"
    if grep -rqF "$secret" "$WORKER_WT" "$CASE_DIR/state"; then
      fail "an inherited GIT_CONFIG_VALUE must never be written to disk by a $harness spawn: $(grep -rlF "$secret" "$WORKER_WT" "$CASE_DIR/state")"
    fi
  done
  t3_case spawn-git-config-entries
  id=$(t3_uid t3gitcfgzentries)
  t3_worker_setup "$id"
  out=$(GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=credential.helper GIT_CONFIG_VALUE_0=fm-inherited-helper \
    t3_worker_spawn "$id" claude --model claude-sonnet-5); rc=$?
  expect_code 0 "$rc" "a claude spawn with an inherited credential helper should succeed"$'\n'"$out"
  settings="$WORKER_WT/.claude/settings.local.json"
  [ "$(t3_json_field "$settings" 'Object.keys(d.env).filter((k) => k.startsWith("GIT_CONFIG_")).sort().join(" ")')" = \
    "GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0" ] || fail "the env file carries exactly one Git config entry, got $(t3_json_field "$settings" 'd.env')"
  [ "$(t3_json_field "$settings" 'd.env.GIT_CONFIG_COUNT')" = 1 ] || fail "the env file's Git config count is Firstmate's one hook entry"
  [ "$(t3_json_field "$settings" 'd.env.GIT_CONFIG_KEY_0')" = core.hooksPath ] || fail "the env file's one Git config entry is core.hooksPath"
  [ "$(t3_json_field "$settings" 'd.env.GIT_CONFIG_VALUE_0')" = "$CASE_DIR/state/$id.git-hooks" ] \
    || fail "the env file's hook entry selects the installed hook"
  pass "fm-spawn.sh --backend t3code: inherited Git config values never reach the env file, which carries only Firstmate's hook entry"
}

test_spawn_secondmate_refuses_symlinked_claude_settings() {
  local id home out rc target
  id=$(t3_uid t3smlinkz)
  t3_case spawn-secondmate-settings-link
  home="$CASE_DIR/sm-home"
  make_t3_secondmate_home "$home" "$id"
  target="$CASE_DIR/outside-settings.json"
  printf '{"env":{"OUTSIDE":"1"}}\n' > "$target"
  mkdir -p "$home/.claude"
  ln -s "$target" "$home/.claude/settings.local.json"
  out=$(spawn_t3_secondmate "$id" "$home" claude claude-sonnet-5); rc=$?
  [ "$rc" -ne 0 ] || fail "a symlinked Claude settings file must refuse the spawn"$'\n'"$out"
  assert_contains "$out" "is a symlink" "the refusal names the symlink"
  [ "$(cat "$target")" = '{"env":{"OUTSIDE":"1"}}' ] || fail "the symlink's target must be left untouched, got '$(cat "$target")'"
  pass "fm-spawn.sh --backend t3code --secondmate: a symlinked .claude/settings.local.json is refused, never written through"
}

test_launch_gate_failure_returns_lease() {
  local id out rc
  id=$(t3_uid t3gatez)
  t3_case spawn-launch-gate-down
  t3_worker_setup "$id"
  out=$(T3_FAKE_WORLD="$T3_FAKE_WORLD" FM_T3_TREEHOUSE_GET_WORLD='w.dropTools = { t3_environment_read: 1 }' \
    t3_worker_spawn "$id" claude --model claude-sonnet-5); rc=$?
  expect_code 1 "$rc" "a launch whose gate failed must abort spawn"$'\n'"$out"
  [ -z "$(t3_dispatch_types)" ] || fail "no launch may be requested after the gate failed, got '$(t3_dispatch_types)'"
  assert_not_contains "$out" "did not report an outcome" "a launch that was never requested is not an uncertain launch"
  [ "$(t3_log_line_of 'r.tool === "treehouse" && r.args.indexOf("return --force") === 0')" -gt 0 ] \
    || fail "a launch that was never requested must return the lease"$'\n'"$out"
  assert_absent "$CASE_DIR/state/$id.meta" "a refused spawn records nothing"
  pass "fm-spawn.sh --backend t3code: a gate failure before the launch request returns the lease"
}

test_refused_launch_turn_archives_thread_and_returns_lease() {
  local harness model id out rc
  for harness in claude codex; do
    case "$harness" in claude) model=claude-sonnet-5 ;; codex) model=gpt-5.6-sol ;; esac
    id=$(t3_uid "t3turnz$harness")
    t3_case "spawn-launch-turn-refused-$harness"
    t3_world_set 'w.failTools = { t3_thread_send: { code: "turn_refused", message: "launch turn refused" } }'
    t3_worker_setup "$id"
    out=$(t3_worker_spawn "$id" "$harness" --model "$model"); rc=$?
    expect_code 1 "$rc" "a refused $harness launch turn must abort spawn"$'\n'"$out"
    assert_contains "$out" "T3 refused the launch turn" "the refusal is reported"
    [ "$(t3_log_line_of 'r.tool === "t3_thread_organize"')" -gt "$(t3_log_line_of 'r.tool === "t3_thread_send"')" ] \
      || fail "the idle thread of a rolled-back $harness dispatch must be archived"$'\n'"$out"
    [ "$(t3_log_line_of 'r.tool === "treehouse" && r.args.indexOf("return --force") === 0')" -gt \
      "$(t3_log_line_of 'r.tool === "t3_thread_organize"')" ] || fail "the lease must return after the archive"$'\n'"$out"
    assert_absent "$CASE_DIR/state/$id.meta" "the rolled-back dispatch leaves no record"
    assert_absent "$WORKER_WT/.claude/settings.local.json" "a returned $harness slot must not keep the aborted spawn's Claude settings"
    assert_absent "$WORKER_WT/CLAUDE.local.md" "a returned $harness slot must not keep the aborted spawn's channel statement"
    assert_absent "$WORKER_WT/.codex/config.toml" "a returned $harness slot must not keep the aborted spawn's Codex environment"
  done
  pass "fm-spawn.sh --backend t3code: a refused launch turn archives the thread, removes its environment files, then returns the lease"
}

test_misbound_thread_launch_returns_lease() {
  local id out rc
  id=$(t3_uid t3misbound)
  t3_case spawn-misbound
  t3_world_set 'w.bindWorktree = "/somewhere/else"'
  t3_worker_setup "$id"
  out=$(t3_worker_spawn "$id" claude --model claude-sonnet-5); rc=$?
  expect_code 1 "$rc" "a thread T3 bound to another worktree must abort spawn"$'\n'"$out"
  [ "$(t3_dispatch_types)" = "t3_thread_launch t3_thread_organize" ] || fail "the mis-bound thread must be archived, got '$(t3_dispatch_types)'"
  assert_not_contains "$out" "did not report an outcome" "an archived mis-bound thread is not an uncertain launch"
  [ "$(t3_log_line_of 'r.tool === "treehouse" && r.args.indexOf("return --force") === 0')" -gt \
    "$(t3_log_line_of 'r.tool === "t3_thread_organize"')" ] || fail "the lease must return after the archive"$'\n'"$out"
  pass "fm-spawn.sh --backend t3code: a thread T3 bound elsewhere is archived and the lease returned"
}

# The lease is returned with --force, which discards what the slot holds, so a
# slot holding uncommitted work gets no thread and is never returned.
test_dirty_leased_slot_is_kept_without_a_thread() {
  local id out rc
  id=$(t3_uid t3dirtyz)
  t3_case spawn-dirty-slot
  t3_worker_setup "$id"
  printf 'uncommitted\n' > "$WORKER_WT/work-in-progress.txt"
  out=$(t3_worker_spawn "$id" claude --model claude-sonnet-5); rc=$?
  expect_code 1 "$rc" "a leased slot holding uncommitted work must refuse the spawn"$'\n'"$out"
  assert_contains "$out" "refusing to discard uncommitted work" "the refusal names the uncommitted work"
  assert_contains "$out" "treehouse return --force $WORKER_WT" "the refusal must name the manual return"
  [ -z "$(t3_dispatch_types)" ] || fail "no thread may be launched on a slot holding uncommitted work, got '$(t3_dispatch_types)'"
  [ "$(t3_log_line_of 'r.tool === "treehouse" && r.args.indexOf("return --force") === 0')" -eq 0 ] \
    || fail "a slot holding uncommitted work must never be force-returned"$'\n'"$out"
  assert_absent "$CASE_DIR/state/$id.meta" "a refused spawn records nothing"
  pass "fm-spawn.sh --backend t3code: a leased slot holding uncommitted work gets no thread and keeps its lease"
}

# A clean slot whose refresh fails holds nothing to lose, so it gets no thread
# and goes back to the pool.
test_clean_slot_refresh_failure_returns_lease() {
  local id out rc
  id=$(t3_uid t3fetchz)
  t3_case spawn-fetch-failure
  t3_worker_setup "$id"
  git -C "$WORKER_PROJ" remote set-url origin "$CASE_DIR/missing-origin.git"
  out=$(t3_worker_spawn "$id" claude --model claude-sonnet-5); rc=$?
  expect_code 1 "$rc" "a leased slot whose origin cannot be fetched must refuse the spawn"$'\n'"$out"
  assert_contains "$out" "could not fetch origin" "the refusal names the failed fetch"
  assert_not_contains "$out" "stays leased" "a clean slot must not be kept leased"
  [ -z "$(t3_dispatch_types)" ] || fail "no thread may be launched on a slot that could not be brought current, got '$(t3_dispatch_types)'"
  [ "$(t3_log_line_of 'r.tool === "treehouse" && r.args.indexOf("return --force") === 0')" -gt 0 ] \
    || fail "a clean slot whose refresh failed must be returned"$'\n'"$out"
  assert_absent "$CASE_DIR/state/$id.meta" "a refused spawn records nothing"
  pass "fm-spawn.sh --backend t3code: a clean leased slot whose refresh fails gets no thread and is returned"
}

# A secondmate home outlives an aborted spawn, so once the thread's archive is
# proven the T3 environment the spawn wrote there leaves with it, and the
# home's own settings stay.
test_aborted_t3_secondmate_spawn_removes_home_env() {
  local harness model id home out rc settings
  for harness in claude codex; do
    case "$harness" in claude) model=claude-sonnet-5 ;; codex) model=gpt-5.6-sol ;; esac
    id=$(t3_uid "t3smabortz$harness")
    t3_case "spawn-secondmate-abort-$harness"
    t3_world_set 'w.failTools = { t3_thread_send: { code: "turn_refused", message: "launch turn refused" } }'
    home="$CASE_DIR/sm-home"
    make_t3_secondmate_home "$home" "$id"
    settings="$home/.claude/settings.local.json"
    mkdir -p "$home/.claude"
    printf '{"permissions":{"allow":["Bash(ls:*)"]},"env":{"CAPTAIN_VAR":"keep"}}\n' > "$settings"
    out=$(spawn_t3_secondmate "$id" "$home" "$harness" "$model"); rc=$?
    expect_code 1 "$rc" "a refused $harness secondmate launch turn must abort spawn"$'\n'"$out"
    [ "$(t3_log_line_of 'r.tool === "t3_thread_organize"')" -gt "$(t3_log_line_of 'r.tool === "t3_thread_send"')" ] \
      || fail "the aborted $harness secondmate's thread must be archived"$'\n'"$out"
    [ "$(t3_json_field "$settings" 'JSON.stringify(d)')" = '{"permissions":{"allow":["Bash(ls:*)"]},"env":{"CAPTAIN_VAR":"keep"}}' ] \
      || fail "an aborted $harness secondmate spawn must leave only the home's own settings, got '$(cat "$settings")'"
    assert_absent "$home/.codex/config.toml" "an aborted $harness secondmate spawn must not leave its Codex environment"
    [ ! -L "$home/config/t3code-token" ] || fail "an aborted $harness secondmate spawn must not leave the credential link"
    [ -e "$CONFIG/t3code-token" ] || fail "removing the home's credential link must leave the primary's credential"
    assert_absent "$CASE_DIR/home/state/$id.meta" "the rolled-back secondmate leaves no record"
  done
  pass "fm-spawn.sh --backend t3code --secondmate: an aborted spawn archives its thread, then removes the T3 environment it wrote into the home"
}

test_uncertain_launch_message_keeps_task_record() {
  local id out rc thread
  id=$(t3_uid t3uncertainturn)
  t3_case spawn-uncertain-turn
  t3_world_set 'w.dropReplyTools = { t3_thread_send: 1 }'
  t3_worker_setup "$id"
  out=$(t3_worker_spawn "$id" claude --model claude-sonnet-5); rc=$?
  expect_code 1 "$rc" "a launch brief whose reply was lost must still fail the spawn"$'\n'"$out"
  assert_not_contains "$out" "T3 refused the launch turn" "a possibly delivered brief must never be reported as refused"
  assert_contains "$out" "may already have been delivered" "a lost launch reply must say the brief may have landed"
  assert_contains "$out" "resend only the identical brief text, which reuses its request id" "the error must name the only safe resend"
  assert_present "$CASE_DIR/state/$id.meta" "a possibly delivered launch must keep its task record"
  thread=$(bash -c '. "$1"; fm_meta_get "$2" t3_thread_id' _ "$ROOT/bin/fm-backend.sh" "$CASE_DIR/state/$id.meta")
  assert_contains "$out" "T3 thread $thread" "the error must name the thread to inspect"
  [ "$(t3_fake_calls t3_thread_send | grep -c .)" = 1 ] || fail "the launch brief must never be retried automatically"
  [ "$(t3_dispatch_types)" = "t3_thread_launch t3_thread_send" ] || fail "the thread must be neither archived nor relaunched, got '$(t3_dispatch_types)'"
  [ "$(t3_log_line_of 'r.tool === "treehouse" && r.args.indexOf("return --force") === 0')" -eq 0 ] || fail "a possibly running worker must keep its lease"
  [ -d "$CASE_DIR/state/$id.git-hooks" ] || fail "an uncertain accepted launch must keep the Git hook directory its thread uses"$'\n'"$out"
  pass "fm-spawn.sh --backend t3code: a launch brief whose reply is lost is reported unconfirmed and keeps its task record"
}

# The Claude PR-tool clause is scoped to servers older than the first build
# on which T3's pull-request tools were verified safe in a Claude session.
test_claude_pr_tool_clause_version_boundary() {
  local version
  t3_case pr-tool-boundary
  for version in 0.0.46-nightly.20261010.2935:yes 0.0.46-nightly.20261011.1:yes 0.0.46:yes 0.0.47-nightly.20261001.1:yes \
      0.0.46-nightly.20261010.2934:no 0.0.46-nightly.20261008.2833:no 0.0.45:no 0.0.46-nightly.fake:no; do
    FM_T3_V="${version%%:*}" t3_world_set 'w.serverVersion = process.env.FM_T3_V'
    if t3_run 'fm_backend_t3code_claude_pr_tools_verified'; then
      [ "${version#*:}" = yes ] || fail "T3 ${version%%:*} predates the verified build, so its Claude workers keep the PR-tool clause"
    else
      [ "${version#*:}" = no ] || fail "T3 ${version%%:*} is at or past the verified build, so its Claude workers need no PR-tool clause"
    fi
  done
  t3_world_set 'w.serverVersion = "0.0.46-nightly.20261010.2935"; w.revoked = true'
  t3_run 'fm_backend_t3code_claude_pr_tools_verified' && fail "an unreadable server must keep the safer clause"
  pass "t3code Claude PR-tool clause: dropped only at or past the verified T3 build, kept for older or unreadable servers"
}

# Treehouse handing back the spawning project itself is refused by the
# isolation guard; the abort then leaves that checkout and its lease alone.
test_spawn_rejected_lease_is_neither_cleaned_nor_returned() {
  local id out rc
  id=$(t3_uid t3rejectz)
  t3_case spawn-rejected-lease
  t3_worker_setup "$id"
  mkdir -p "$WORKER_PROJ/.claude"
  printf '{"permissions":{"allow":["Bash(ls)"]}}\n' > "$WORKER_PROJ/.claude/settings.local.json"
  WORKER_WT=$WORKER_PROJ
  out=$(t3_worker_spawn "$id" claude --model claude-sonnet-5); rc=$?
  expect_code 1 "$rc" "a lease on the spawning project must be refused"$'\n'"$out"
  assert_contains "$out" "did not yield an isolated worktree" "the isolation guard must refuse the project itself"
  assert_contains "$out" "treehouse return --force $WORKER_PROJ" "the refusal must name the manual return"
  assert_grep "Bash(ls)" "$WORKER_PROJ/.claude/settings.local.json" "the abort must leave the project's own settings in place"
  [ "$(t3_log_line_of 'r.tool === "treehouse" && r.args.indexOf("return --force") === 0')" -eq 0 ] \
    || fail "the abort must not return a path the isolation guard rejected"
  [ -z "$(t3_dispatch_types)" ] || fail "no thread may be launched on a rejected path, got '$(t3_dispatch_types)'"
  pass "fm-spawn.sh --backend t3code: a lease the isolation guard rejects is neither cleaned nor returned"
}

if [ -n "${FM_TEST_ONLY:-}" ]; then
  "$FM_TEST_ONLY"
  exit
fi

test_spawn_leases_slot_creates_thread_and_starts_launch_turn
test_claude_pr_tool_clause_version_boundary
test_spawn_codex_preserves_tracked_codex_config
test_tracked_codex_overlay_recovery
test_spawn_codex_refuses_tracked_codex_config
test_spawn_claude_refuses_tracked_claude_local_md
test_spawn_claude_refuses_worktree_symlink
test_untracked_codex_config_is_preserved
test_codex_worker_ignores_untracked_config_in_main_checkout
test_spawn_codex_scout_writes_toml_env_with_traceparent
test_spawn_codex_warns_unless_codex_trusts_the_project
test_spawn_secondmate_runs_thread_in_home_with_env
test_spawn_codex_secondmate_writes_toml_env
test_spawn_refuses_t3code_when_token_rejected
test_spawn_refuses_launch_settings_t3_cannot_honor claude-permission-mode auto "config/claude-permission-mode=auto"
test_spawn_refuses_launch_settings_t3_cannot_honor codex-approval-mode approve-for-me "config/codex-approval-mode=approve-for-me" codex
test_spawn_refuses_launch_settings_t3_cannot_honor codex-permission-mode restricted "config/codex-permission-mode=restricted" codex
test_spawn_codex_accepts_bypass_approval_mode
test_spawn_refuses_launch_settings_t3_cannot_honor launch-env-allowlist HOME "config/launch-env-allowlist"
test_spawn_refuses_raw_launch_command
test_spawn_abort_returns_lease_only_after_archive ok
test_spawn_abort_returns_lease_only_after_archive fail
test_uncertain_thread_launch_keeps_lease
test_spawn_never_writes_inherited_git_config
test_spawn_secondmate_refuses_symlinked_claude_settings
test_launch_gate_failure_returns_lease
test_refused_launch_turn_archives_thread_and_returns_lease
test_misbound_thread_launch_returns_lease
test_dirty_leased_slot_is_kept_without_a_thread
test_clean_slot_refresh_failure_returns_lease
test_aborted_t3_secondmate_spawn_removes_home_env
test_uncertain_launch_message_keeps_task_record
test_spawn_rejected_lease_is_neither_cleaned_nor_returned
