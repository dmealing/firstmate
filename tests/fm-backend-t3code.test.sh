#!/usr/bin/env bash
# tests/fm-backend-t3code.test.sh - the T3 Code adapter primitives in
# bin/backends/t3code.sh, their dispatcher routing, the watcher and away daemon
# on T3 threads, and task control, against a fake T3 server.
# shellcheck disable=SC2016  # $1/$2 inside single quotes belong to the bash -c snippet t3_run forwards.
set -u

# shellcheck source=tests/t3code-backend-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/t3code-backend-helpers.sh"

test_missing_credential_names_signin() {
  local out status
  t3_case missing-token
  rm -f "$CONFIG/t3code-token"
  out=$(t3_run 'fm_backend_t3code_runtime_check' 2>&1)
  status=$?
  [ "$status" -ne 0 ] || fail "runtime_check must fail without a credential"
  assert_contains "$out" "fm-t3-mcp.mjs login --access full-access" "a missing credential must name the captain's sign-in"
  assert_contains "$out" "$CONFIG/t3code-token" "a missing credential must name the token file"
  [ ! -s "$LOG" ] || fail "a missing credential must not reach the server"
  pass "fm_backend_t3code_runtime_check: a missing credential names the sign-in"
}

test_revoked_credential_names_signin() {
  local out status
  t3_case revoked-token
  t3_world_set 'w.revoked = true'
  out=$(t3_run 'fm_backend_t3code_runtime_check' 2>&1)
  status=$?
  [ "$status" -ne 0 ] || fail "runtime_check must fail on 401"
  assert_contains "$out" "rejected the credential (HTTP 401)" "a revoked credential must surface the 401"
  assert_contains "$out" "signs in again" "a revoked credential must name the fresh sign-in"
  pass "fm_backend_t3code_runtime_check: a 401 names the fresh sign-in"
}

test_capability_gate_refuses_control() {
  local out
  t3_case gate running
  t3_run 'fm_backend_t3code_runtime_check' || fail "runtime_check must pass the full V2 tool set"
  assert_grep '"method":"tools/list"' "$LOG" "runtime_check must list the server's tools"
  assert_grep '"tool":"t3_environment_read"' "$LOG" "runtime_check must read the environment identity"
  t3_world_set 'w.tools = ["t3_thread_send","t3_thread_read","t3_thread_wait","t3_thread_interrupt","t3_thread_organize","t3_project_list","t3_project_create","t3_environment_read"]'
  out=$(t3_run 'fm_backend_t3code_runtime_check' 2>&1) && fail "a server without t3_thread_launch must be refused"
  assert_contains "$out" "lacks t3_thread_launch" "the gate refusal must name the missing tool"
  out=$(t3_run 'fm_backend_t3code_kill thread-live' 2>&1) && fail "teardown must refuse a server the gate refuses"
  t3_world_set 'delete w.tools; w.environmentId = "env-other"'
  out=$(t3_run 'fm_backend_t3code_runtime_check' 2>&1) && fail "another environment behind the origin must be refused"
  assert_contains "$out" "not the env-fake-1 this credential was issued by" "the identity refusal must name both environments"
  out=$(t3_run 'fm_backend_t3code_kill thread-live' 2>&1) && fail "teardown must refuse another environment"
  [ -z "$(t3_dispatch_types)" ] || fail "a refused gate must not mutate anything, got '$(t3_dispatch_types)'"
  pass "fm_backend_t3code_runtime_check: the tools/list gate and environment pin refuse control and teardown without a mutation"
}

test_project_ensure_matches_realpath_or_creates() {
  local out id create
  t3_case project-ensure
  mkdir -p "$CASE_DIR/link-parent"
  ln -s "$REPO" "$CASE_DIR/link-parent/repo-link"
  out=$(t3_run 'fm_backend_t3code_project_ensure "$1"' "$CASE_DIR/link-parent/repo-link") || fail "project_ensure failed: $out"
  [ "$out" = proj-1 ] || fail "project_ensure should match the existing project through the symlink, got '$out'"
  [ -z "$(t3_dispatch_types)" ] || fail "a matched project must not call t3_project_create"
  mkdir -p "$CASE_DIR/other"
  id=$(t3_run 'fm_backend_t3code_project_ensure "$1"' "$CASE_DIR/other") || fail "project_ensure create failed"
  case "$id" in mcp:proj-*) ;; *) fail "project_ensure should print T3's id for a new project, got '$id'" ;; esac
  [ "$(t3_dispatch_types)" = t3_project_create ] || fail "an unmatched project must call t3_project_create"
  create=$(t3_log_line_of 'r.tool === "t3_project_create"')
  [ "$(t3_request "$create" 'r.arguments.workspaceRoot')" = "$(cd "$CASE_DIR/other" && pwd -P)" ] || fail "t3_project_create must carry the realpath workspaceRoot"
  [ "$(t3_request "$create" 'r.arguments.title')" = fm-other ] || fail "the project title should be the fm- prefixed directory name, got '$(t3_request "$create" 'r.arguments.title')'"
  pass "fm_backend_t3code_project_ensure: matches by realpath, otherwise creates with the fm- title"
}

test_model_selection_table() {
  local out
  t3_case model-selection
  out=$(t3_run 'fm_backend_t3code_model_selection claude claude-fable-5-1 high proj-1')
  [ "$out" = '{"instanceId":"claudeAgent","model":"claude-fable-5-1","options":[{"id":"effort","value":"high"}]}' ] \
    || fail "claude effort should ride options id effort, got '$out'"
  out=$(t3_run 'fm_backend_t3code_model_selection codex gpt-5.6-sol xhigh proj-1')
  [ "$out" = '{"instanceId":"codex","model":"gpt-5.6-sol","options":[{"id":"reasoningEffort","value":"xhigh"}]}' ] \
    || fail "codex effort should ride options id reasoningEffort, got '$out'"
  out=$(t3_run 'fm_backend_t3code_model_selection claude claude-sonnet-5 default proj-1')
  [ "$out" = '{"instanceId":"claudeAgent","model":"claude-sonnet-5"}' ] || fail "effort default must omit options, got '$out'"
  out=$(t3_run 'fm_backend_t3code_model_selection claude default max proj-1')
  [ "$out" = '{"instanceId":"claudeAgent","model":"claude-sonnet-5","options":[{"id":"effort","value":"max"}]}' ] \
    || fail "model default should take the project default and still apply effort, got '$out'"
  out=$(t3_run 'fm_backend_t3code_model_selection codex gpt-5.6-sol max proj-1' 2>&1) && fail "codex max must be refused"
  assert_contains "$out" "cannot pass effort 'max' to harness 'codex'" "the codex max refusal must name the harness and value"
  t3_world_set 'w.projects[0].defaultModelSelection = { instanceId: "codex", model: "gpt-5.6-sol", options: [{ id: "reasoningEffort", value: "low" }, { id: "serviceTier", value: "priority" }] }'
  printf 'codex=codex\n' > "$CONFIG/t3code-instances"
  out=$(t3_run 'fm_backend_t3code_model_selection codex default high proj-1')
  [ "$out" = '{"instanceId":"codex","model":"gpt-5.6-sol","options":[{"id":"reasoningEffort","value":"high"},{"id":"serviceTier","value":"priority"}]}' ] \
    || fail "an effort override must keep the project's other default options, got '$out'"
  printf 'claude=codex\n' > "$CONFIG/t3code-instances"
  out=$(t3_run 'fm_backend_t3code_model_selection claude gpt-5.6-sol high proj-1' 2>&1) && fail "a claude harness mapped onto a codex instance must be refused"
  assert_contains "$out" "runs the codex driver, not claudeAgent" "the refusal names the driver T3's catalog reports"
  rm -f "$CONFIG/t3code-instances"
  t3_world_set 'w.projects[0].defaultModelSelection = { instanceId: "claudeAgent", model: "claude-sonnet-5" }'
  out=$(t3_run 'fm_backend_t3code_model_selection pi x high proj-1' 2>&1) && fail "a non-T3 harness must be refused"
  assert_contains "$out" "only the claude and codex harnesses" "the harness refusal must name the supported set"
  t3_world_set 'w.projects[0].defaultModelSelection = null'
  out=$(t3_run 'fm_backend_t3code_model_selection claude default default proj-1' 2>&1) && fail "model default with no project default must be refused"
  assert_contains "$out" "has no default model; pass --model" "the default-model refusal must name the fix"
  printf 'claude=claude-pool\n' > "$CONFIG/t3code-instances"
  t3_world_set 'w.providers = [{ providerInstanceId: "claude-pool", driverKind: "claudeAgent", constraints: [], models: ["claude-sonnet-5", "claude-fable-5-1"].map((id) => ({ id, options: [{ id: "effort", type: "select", options: ["low", "high", "max"].map((v) => ({ id: v })) }] })) }]'
  t3_world_set 'w.projects[0].defaultModelSelection = { instanceId: "claudeAgent", model: "claude-sonnet-5" }'
  out=$(t3_run 'fm_backend_t3code_model_selection claude default default proj-1' 2>&1) && fail "default model on another instance must refuse"
  assert_contains "$out" "pass --model explicitly" "mismatched default must name the remedy"
  out=$(t3_run 'fm_backend_t3code_model_selection claude claude-fable-5-1 default proj-1')
  [ "$out" = '{"instanceId":"claude-pool","model":"claude-fable-5-1"}' ] || fail "config/t3code-instances must override the instance id, got '$out'"
  t3_world_set 'w.projects[0].defaultModelSelection.instanceId = "claude-pool"'
  out=$(t3_run 'fm_backend_t3code_model_selection claude default default proj-1')
  [ "$out" = '{"instanceId":"claude-pool","model":"claude-sonnet-5"}' ] || fail "matching default must use the configured instance, got '$out'"
  pass "fm_backend_t3code_model_selection: T3's catalog decides driver, model, and effort; overrides keep other options; default handling, instances file"
}

test_thread_create_and_turn_start_payloads() {
  local id selection launch send
  t3_case thread-lifecycle
  selection='{"instanceId":"claudeAgent","model":"claude-sonnet-5"}'
  id=$(t3_run 'fm_backend_t3code_thread_create proj-1 fm-task1 fm/task1 "$1" "$2"' "$REPO" "$selection") || fail "thread_create failed"
  case "$id" in mcp:*) ;; *) fail "thread_create must print the thread id T3 assigned, got '$id'" ;; esac
  launch=$(t3_log_line_of 'r.tool === "t3_thread_launch"')
  [ "$(t3_request "$launch" 'r.arguments.projectId')" = proj-1 ] || fail "the launch must target the project"
  [ "$(t3_request "$launch" 'r.arguments.title')" = fm-task1 ] || fail "the launch must carry the title"
  [ "$(t3_request "$launch" 'r.arguments.workspaceStrategy')" = "{\"type\":\"existing_worktree\",\"worktreePath\":\"$REPO\",\"branch\":\"fm/task1\"}" ] \
    || fail "the launch must bind the existing worktree and branch, got '$(t3_request "$launch" 'r.arguments.workspaceStrategy')'"
  [ "$(t3_request "$launch" 'r.arguments.runtimeMode')" = full-access ] || fail "the launch must run full-access"
  [ "$(t3_request "$launch" 'r.arguments.interactionMode')" = default ] || fail "the launch must use the default interaction mode"
  [ "$(t3_request "$launch" 'r.arguments.modelSelection')" = "$selection" ] || fail "the launch must carry the model selection verbatim"
  [ "$(t3_request "$launch" 'r.arguments.message')" = undefined ] || fail "the launch creates an idle thread"
  [ -n "$(t3_request "$launch" 'r.auth')" ] || fail "the launch must carry the credential"
  t3_run 'fm_backend_t3code_turn_start "$1" "$(printf "line one\nline two")" "$2"' "$id" "$selection" || fail "turn_start failed"
  send=$(t3_log_line_of 'r.tool === "t3_thread_send"')
  [ "$(t3_request "$send" 'r.arguments.threadId')" = "$id" ] || fail "turn_start must target the thread"
  [ "$(t3_request "$send" 'r.arguments.message')" = $'line one\nline two' ] || fail "turn_start must carry the text verbatim"
  [ "$(t3_request "$send" 'r.arguments.mode')" = auto ] || fail "turn_start must start or steer (mode auto)"
  case "$(t3_request "$send" 'r.arguments.clientRequestId')" in fm-*) ;; *) fail "turn_start must send an idempotency key" ;; esac
  [ "$(t3_dispatch_types)" = "t3_thread_launch t3_thread_send" ] || fail "unexpected mutations '$(t3_dispatch_types)'"
  id=$(t3_run 'fm_backend_t3code_thread_create proj-1 fm-home "" "" "$1"' "$selection") || fail "thread_create without a worktree failed"
  launch=$(t3_log_line_of 'r.tool === "t3_thread_launch" && r.arguments.title === "fm-home"')
  [ "$(t3_request "$launch" 'r.arguments.workspaceStrategy')" = '{"type":"root"}' ] || fail "an empty worktree must launch at the project root, got '$(t3_request "$launch" 'r.arguments.workspaceStrategy')'"
  pass "fm_backend_t3code_thread_create/turn_start: verified t3_thread_launch and t3_thread_send payloads"
}

test_thread_create_uncertain_and_refused_outcomes() {
  local out rc selection='{"instanceId":"claudeAgent","model":"claude-sonnet-5"}'
  t3_case create-outcomes
  t3_world_set 'w.dropTools = { t3_thread_launch: 1 }'
  out=$(t3_run 'fm_backend_t3code_thread_create proj-1 fm-lost "" "$1" "$2"' "$REPO" "$selection" 2>&1); rc=$?
  expect_code 1 "$rc" "a launch whose reply was lost is uncertain (exit 1)"
  [ "$(t3_dispatch_types)" = 't3_thread_launch!' ] || fail "a lost launch must not be retried without an idempotency key, got '$(t3_dispatch_types)'"
  : > "$LOG"
  t3_world_set 'w.bindWorktree = "/somewhere/else"'
  out=$(t3_run 'fm_backend_t3code_thread_create proj-1 fm-bound "" "$1" "$2"' "$REPO" "$selection" 2>&1); rc=$?
  expect_code 4 "$rc" "a thread T3 bound elsewhere is archived and refused (exit 4)"
  assert_contains "$out" "archived it" "the binding refusal must say the thread was archived"
  [ "$(t3_dispatch_types)" = 't3_thread_launch t3_thread_organize' ] || fail "the mis-bound thread must be archived, got '$(t3_dispatch_types)'"
  pass "fm_backend_t3code_thread_create: a lost reply is uncertain and never retried; a mis-bound thread is archived and refused"
}

test_thread_for_home_zero_one_and_ambiguous() {
  local out status home down
  t3_case thread-for-home
  home="$CASE_DIR/link-parent/home-link"
  mkdir -p "$CASE_DIR/link-parent"
  ln -s "$REPO" "$home"
  FM_T3_REPO="$REPO" t3_world_set '
const base = w.threads["thread-live"];
const mk = (id, extra) => ({ ...base, threadId: id, ...extra });
w.projects.push({ id: "proj-2", title: "fm-elsewhere", workspaceRoot: "/nowhere", deletedAt: null, defaultModelSelection: null });
w.threads = {
  "t-worker": mk("t-worker", { status: "running", activeRunId: "r", worktreePath: process.env.FM_T3_REPO + "/wt" }),
  "t-archived": mk("t-archived", { status: "running", activeRunId: "r", archived: true }),
  "t-ready": mk("t-ready", { status: "completed" }),
  "t-other": mk("t-other", { status: "running", activeRunId: "r", projectId: "proj-2" }),
};'
  out=$(t3_run 'fm_backend_t3code_thread_for_home "$1"' "$home" 2>&1)
  status=$?
  [ "$status" -eq 1 ] && [ -z "$out" ] || fail "no live thread on the home must print nothing and return 1 (worktree threads, archived, finished, and other projects excluded), got status $status '$out'"
  t3_world_set 'w.threads["t-captain"] = { ...w.threads["t-ready"], threadId: "t-captain", status: "running", activeRunId: "r" }'
  out=$(t3_run 'fm_backend_t3code_thread_for_home "$1"' "$home" 2>&1) || fail "one live thread must resolve: $out"
  [ "$out" = t-captain ] || fail "the one live worktree-less thread on the home should resolve through the symlinked path, got '$out'"
  t3_world_set 'w.threads["t-second"] = { ...w.threads["t-captain"], threadId: "t-second", status: "starting" }'
  out=$(t3_run 'fm_backend_t3code_thread_for_home "$1"' "$home" 2>&1)
  status=$?
  [ "$status" -eq 2 ] || fail "two live threads must return 2, got $status"
  assert_contains "$out" "t-captain, t-second" "the ambiguity error must name the thread ids"
  assert_contains "$out" "FM_SUPERVISOR_TARGET" "the ambiguity error must tell the operator how to pin the target"
  down=$(t3_down_config)
  out=$(FM_CONFIG_OVERRIDE="$down" bash -c '. "$0/bin/fm-backend.sh"; fm_backend_source t3code; fm_backend_t3code_thread_for_home "$1"' "$ROOT" "$home" 2>&1)
  status=$?
  [ "$status" -eq 1 ] && [ -z "$out" ] || fail "an unreachable server must be silent and return 1, got status $status '$out'"
  pass "fm_backend_t3code_thread_for_home: zero, one, ambiguous, and unreachable"
}

test_explicit_t3_selection_and_precedence() {
  local out
  t3_case autodetect running
  # Disable host cmux ancestry while retaining all explicit marker precedence.
  detect() {
    t3_run 'FM_HOME="$1"; unset TMUX HERDR_ENV CMUX_WORKSPACE_ID FM_BACKEND; fm_backend_detect_cmux_fallback() { return 1; }; eval "$2"; fm_backend_name' "$REPO" "$1"
  }
  out=$(detect '' 2>"$CASE_DIR/notice")
  [ "$out" = tmux ] || fail "T3 must require explicit selection, got $out"
  [ ! -s "$LOG" ] || fail "implicit backend detection must make no T3 request"
  for pair in 'TMUX=socket:tmux' 'HERDR_ENV=1:herdr' 'CMUX_WORKSPACE_ID=workspace:cmux' 'FM_BACKEND=tmux:tmux'; do
    out=$(detect "${pair%:*}" 2>/dev/null)
    [ "$out" = "${pair##*:}" ] || fail "${pair%:*} must select ${pair##*:} over T3 discovery, got '$out'"
  done
  printf 'zellij\n' > "$CONFIG/backend"
  [ "$(detect '' 2>/dev/null)" = zellij ] || fail 'explicit config/backend must win'
  rm "$CONFIG/backend"
  rm "$CONFIG/t3code-token"
  : > "$LOG"
  [ "$(detect '')" = tmux ] || fail 'a missing credential must not auto-detect T3'
  [ ! -s "$LOG" ] || fail 'unconfigured T3 discovery must make no request'
  pass 'T3 requires explicit selection and does not query the server during runtime detection'
}

test_capture_renders_activity_and_status() {
  local out read
  t3_case capture running
  out=$(t3_run 'fm_backend_t3code_capture thread-live 40')
  [ "$out" = $'[user_message/completed] do the thing\n[assistant_message/completed] done\nt3code: status=running run=run-1' ] \
    || fail "capture should render [type/status] text then the status line, got '$out'"
  out=$(t3_run 'fm_backend_t3code_capture thread-live 1')
  [ "$out" = 't3code: status=running run=run-1' ] || fail "capture must honour the line bound, got '$out'"
  read=$(t3_log_line_of 'r.tool === "t3_thread_read" && r.arguments.view === "activity"')
  [ -n "$read" ] || fail "capture must read the activity view"
  # T3 pages oldest-first, so a thread longer than one page must still show its newest items.
  t3_fake_set 'w.threads["thread-live"].items = Array.from({ length: 250 }, (_, i) => ({ type: "assistant_message", status: "completed", text: `item ${i}` }));'
  out=$(t3_run 'fm_backend_t3code_capture thread-live 3')
  [ "$out" = $'[assistant_message/completed] item 248\n[assistant_message/completed] item 249\nt3code: status=running run=run-1' ] \
    || fail "capture must show the newest items of a long thread, got '$out'"
  t3_run 'fm_backend_t3code_capture thread-gone 40' >/dev/null 2>&1 && fail "capture of a missing thread must fail"
  pass "fm_backend_t3code_capture: renders the activity tail and the thread's status line"
}

test_send_key_mapping() {
  local out interrupt
  t3_case send-key running
  t3_run 'fm_backend_t3code_send_key thread-live Escape; fm_backend_t3code_send_key thread-live C-c' || fail "Escape and C-c should succeed"
  [ "$(t3_dispatch_types)" = "t3_thread_interrupt t3_thread_interrupt" ] || fail "Escape and C-c must each call t3_thread_interrupt, got '$(t3_dispatch_types)'"
  interrupt=$(t3_log_line_of 'r.tool === "t3_thread_interrupt"')
  [ "$(t3_request "$interrupt" 'r.arguments.threadId')" = thread-live ] || fail "interrupt must name the thread"
  [ "$(t3_log_line_of 'r.tool === "t3_thread_wait"')" -gt "$interrupt" ] || fail "interrupt must be confirmed by T3's run wait"
  t3_run 'fm_backend_t3code_send_key thread-live Enter' || fail "Enter must be a no-op success"
  [ "$(t3_dispatch_types)" = "t3_thread_interrupt t3_thread_interrupt" ] || fail "Enter must call nothing"
  out=$(t3_run 'fm_backend_t3code_send_key thread-live C-u' 2>&1) && fail "C-u must be refused"
  assert_contains "$out" "unsupported T3 key 'C-u'" "the refusal must name the key"
  pass "fm_backend_t3code_send_key: Escape and C-c interrupt, Enter no-ops, others refuse"
}

test_send_text_submit_verdicts() {
  local out
  t3_case send-text
  out=$(t3_run 'fm_backend_t3code_send_text_submit thread-live "hello" 3 0.01 0.01')
  [ "$out" = empty ] || fail "an accepted message must report empty, got '$out'"
  t3_world_set 'w.failTools = { t3_thread_send: { code: "thread_busy", message: "turn already queued" } }'
  out=$(t3_run 'fm_backend_t3code_send_text_submit thread-live "hello" 3 0.01 0.01' 2>/dev/null)
  [ "$out" = send-failed ] || fail "a rejected message must report send-failed, got '$out'"
  pass "fm_backend_t3code_send_text_submit: empty on accept, send-failed on rejection"
}

test_status_table() {
  local status expect got down
  t3_case status-table
  for status in preparing:busy:alive queued:busy:alive starting:busy:alive running:busy:alive waiting:busy:alive \
      idle:idle:alive completed:idle:alive interrupted:idle:alive cancelled:idle:alive rolled_back:idle:alive \
      failed:unknown:dead; do
    t3_world "$(t3_thread_json thread-live "${status%%:*}" false)"
    expect=${status#*:}
    got="$(t3_run 'fm_backend_t3code_busy_state thread-live'):$(t3_run 'fm_backend_t3code_agent_state thread-live')"
    [ "$got" = "$expect" ] || fail "thread status ${status%%:*} should classify $expect, got $got"
  done
  t3_world "$(t3_thread_json thread-live running false)"
  t3_world_set 'w.threads["thread-live"].runtimeRequests = [{ id: "req-q", kind: "user_input", status: "pending", questions: [] }]'
  [ "$(t3_run 'fm_backend_t3code_probe thread-live')" = blocked ] || fail "a running thread with a pending request must probe blocked"
  got="$(t3_run 'fm_backend_t3code_busy_state thread-live'):$(t3_run 'fm_backend_t3code_agent_state thread-live')"
  [ "$got" = idle:alive ] || fail "a thread waiting on a pending request is not busy progress, got $got"
  t3_world "$(t3_thread_json thread-live completed true)"
  got="$(t3_run 'fm_backend_t3code_busy_state thread-live'):$(t3_run 'fm_backend_t3code_agent_state thread-live')"
  [ "$got" = unknown:missing ] || fail "an archived thread should classify unknown:missing, got $got"
  t3_run 'fm_backend_t3code_target_exists thread-live' && fail "an archived thread must not exist"
  [ "$(t3_run 'fm_backend_t3code_composer_state thread-live')" = unknown ] || fail "an archived thread's composer is unknown"
  t3_world "$(t3_thread_json thread-live running true)"
  got="$(t3_run 'fm_backend_t3code_busy_state thread-live'):$(t3_run 'fm_backend_t3code_agent_state thread-live')"
  [ "$got" = unknown:unreadable ] || fail "an archived thread whose run still drains is not proven closed and must classify unknown:unreadable, got $got"
  [ "$(t3_run 'fm_backend_t3code_composer_state thread-live')" = unknown ] || fail "an archived thread whose run still drains has an unknown composer"
  got="$(t3_run 'fm_backend_t3code_busy_state thread-gone'):$(t3_run 'fm_backend_t3code_agent_state thread-gone')"
  [ "$got" = unknown:missing ] || fail "a thread the verified server lacks should classify unknown:missing, got $got"
  down=$(t3_down_config)
  got="$(FM_CONFIG_OVERRIDE="$down" bash -c '. "$0/bin/fm-backend.sh"; fm_backend_source t3code; printf "%s:%s" "$(fm_backend_t3code_busy_state thread-live)" "$(fm_backend_t3code_agent_state thread-live)"' "$ROOT")"
  [ "$got" = unknown:unreadable ] || fail "an unreachable server should classify unknown:unreadable, got $got"
  t3_world "$(t3_thread_json thread-live completed false)"
  t3_world_set 'w.failTools = { t3_thread_read: { code: "unavailable", message: "read unavailable" } }'
  got="$(t3_run 'fm_backend_t3code_busy_state thread-live'):$(t3_run 'fm_backend_t3code_agent_state thread-live')"
  [ "$got" = unknown:unreadable ] || fail "a failed thread read should classify unknown:unreadable, got $got"
  t3_world_set 'w.failTools = {}'
  t3_run 'fm_backend_t3code_target_exists thread-live' || fail "a live thread must exist"
  [ "$(t3_run 'fm_backend_t3code_composer_state thread-live')" = empty ] || fail "a live thread's composer is always empty"
  pass "t3code status table: every V2 thread status, a pending request, archived, archived-but-draining, missing, unreachable, and unreadable rows"
}

test_unreadable_thread_defers_like_busy() {
  local got state harness
  t3_case read-failure completed
  t3_world_set 'w.failTools = { t3_thread_read: { code: "unavailable", message: "read unavailable" } }'
  [ "$(t3_run 'fm_backend_t3code_busy_state thread-live')" = unknown ] || fail "a failed thread read must leave busy state unknown"
  state="$CASE_DIR/state"
  mkdir -p "$state"
  # A previously idle hook record must not override native uncertainty.
  "$ROOT/bin/fm-busy-event.sh" arm "$state" worker --state idle --source claude-hook --event stop >/dev/null
  fm_write_meta "$state/worker.meta" "window=fm-worker" "backend=t3code" "t3_thread_id=thread-live" "harness=claude"
  for harness in claude codex; do
    got=$(t3_run '. "$0/bin/fm-busy-lib.sh"; fm_busy_classify t3code thread-live "$1" worker "$2"' "$harness" "$state")
    [ "$got" = 'unknown t3code-native' ] || fail "$harness must preserve native uncertainty, got $got"
    got=$(t3_run '. "$0/bin/fm-pending-reply-lib.sh"; fm_pending_reply_backend_observation t3code thread-live fm-worker "$1"' "$harness")
    [ "$got" = unknown ] || fail "$harness reply tracking must preserve native uncertainty, got $got"
  done
  got=$(t3_run '
    . "$0/bin/fm-supervise-daemon.sh"
    FM_SUPERVISOR_TARGET=thread-live FM_SUPERVISOR_BACKEND=t3code FM_DAEMON_PRIMARY_HARNESS=claude
    afk_enter "$1"
    inject_msg "worker needs attention" "$1"; rc=$?
    printf "%s:%s:%s" "$rc" "$INJECT_SUBMIT_ATTEMPTED" "$INJECT_LAST_FAILURE"
  ' "$state")
  case "$got" in 1:0:*) ;; *) fail "an unreadable thread must refuse away-mode injection before submitting, got $got" ;; esac
  got=$(t3_run '. "$0/bin/fm-supervise-daemon.sh"; stale_window_is_busy thread-live "$1"; printf "%s" "$?"' "$state")
  [ "$got" = 3 ] || fail "the stale recheck must preserve uncertainty, got $got"
  [ -z "$(t3_dispatch_types)" ] || fail "an unreadable thread must not be sent a message"
  pass "t3code: a failed thread read reports unknown busy state, submits no away-mode injection, and keeps stale rechecks uncertain"
}

# A digest whose T3 reply was lost may already be delivered. Its generation is
# frozen and retried verbatim under its own request id, even after an outage
# longer than an hour, and an event arriving meanwhile goes out in the next
# digest, so every event lands exactly once.
test_daemon_unconfirmed_digest_is_frozen_and_retried_verbatim() {
  local state got
  t3_case daemon-digest-freeze completed
  state="$CASE_DIR/state"
  mkdir -p "$state"
  fm_touch_epoch "$(( $(date +%s) - 7200 ))" "$CASE_DIR/two-hours-ago"
  t3_world_set 'w.dropReplyTools = { t3_thread_send: 1 }'
  got=$(t3_run '
    . "$0/bin/fm-supervise-daemon.sh"
    FM_SUPERVISOR_TARGET=thread-live FM_SUPERVISOR_BACKEND=t3code FM_DAEMON_PRIMARY_HARNESS=codex
    afk_enter "$1"
    escalate_add "$1" "event-one"
    escalate_add "$1" "event-two"
    escalate_flush "$1"; printf "first=%s\n" "$?"
    find "$1" -type f -exec touch -r "$3" {} +
    escalate_add "$1" "event-three"
    node -e "
const fs = require(\"fs\"), f = process.argv[1], w = JSON.parse(fs.readFileSync(f, \"utf8\"));
const t = w.threads[\"thread-live\"]; t.status = \"completed\"; t.activeRunId = null;
fs.writeFileSync(f, JSON.stringify(w));
" "$2"
    escalate_flush "$1"; printf "second=%s\n" "$?"
  ' "$state" "$T3_FAKE_WORLD" "$CASE_DIR/two-hours-ago" 2>&1)
  assert_contains "$got" "first=1" "an unconfirmed digest is not reported delivered: $got"
  assert_contains "$got" "second=0" "the frozen digest and the next generation are delivered: $got"
  [ ! -s "$state/.subsuper-escalations" ] || fail "every event was delivered, buffer still holds '$(cat "$state/.subsuper-escalations")'"
  [ ! -e "$state/.subsuper-escalations.frozen" ] || fail "a confirmed frozen generation must be cleared"
  [ "$(t3_fake_calls t3_thread_send | node -e '
const ids = require("fs").readFileSync(0, "utf8").trim().split("\n").map((l) => JSON.parse(l).clientRequestId);
process.stdout.write(ids.length === 3 && ids[0] === ids[1] && ids[1] !== ids[2] ? "ok" : ids.join(","));
')" = ok ] || fail "the frozen digest must be retried with its request id, then the new event sent once, got '$(t3_fake_calls t3_thread_send)'"
  node -e '
const w = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
const texts = w.threads["thread-live"].items.filter((i) => i.type === "user_message").map((i) => i.text);
const count = (s) => texts.filter((t) => t.includes(s)).length;
if (count("event-one") !== 1 || count("event-two") !== 1 || count("event-three") !== 1) {
  console.error(JSON.stringify(texts)); process.exit(1);
}
' "$T3_FAKE_WORLD" || fail "each event must reach the supervisor thread exactly once"
  pass "away daemon on T3: an unconfirmed digest is frozen and retried verbatim; a later event goes in the next digest, each event once"
}

# Items buffered behind a frozen digest keep their own undelivered age once
# the frozen digest is delivered after a long outage: the age of the first of
# them, not the outage's age, and not a fresh window that would hide how long
# they have already waited.
test_frozen_flush_keeps_the_next_generation_arrival() {
  local state got age
  t3_case daemon-digest-restamp completed
  state="$CASE_DIR/state"
  mkdir -p "$state"
  t3_world_set 'w.dropTools = { t3_thread_send: 1 }'
  got=$(t3_run '
    . "$0/bin/fm-supervise-daemon.sh"
    FM_SUPERVISOR_TARGET=thread-live FM_SUPERVISOR_BACKEND=t3code FM_DAEMON_PRIMARY_HARNESS=codex
    afk_enter "$1"
    escalate_add "$1" "event-one"
    escalate_flush "$1"; printf "first=%s\n" "$?"
    old=$(( $(_now) - 7200 ))
    printf "%s\n" "$old" > "$1/.subsuper-escalations.since"
    { printf "since=%s\n" "$old"; tail -n +2 "$1/.subsuper-escalations.frozen"; } > "$1/frozen.tmp"
    mv "$1/frozen.tmp" "$1/.subsuper-escalations.frozen"
    real_now=$(declare -f _now)
    _now() { echo $(( $(date +%s) - 1740 )); }
    escalate_add "$1" "event-two"
    eval "$real_now"
    escalate_add "$1" "event-three"
    escalate_flush "$1"; printf "second=%s\n" "$?"
    printf "age=%s\n" "$(_oldest_line_age "$1/.subsuper-escalations")"
  ' "$state" 2>&1)
  assert_contains "$got" "first=1" "the lost digest is frozen, not delivered: $got"
  assert_contains "$got" "second=1" "the next generation defers on the supervisor turn the frozen digest started: $got"
  [ "$(cat "$state/.subsuper-escalations")" = "event-two
event-three" ] || fail "only the next generation stays buffered, got '$(cat "$state/.subsuper-escalations")'"
  age=$(printf '%s\n' "$got" | sed -n 's/^age=//p')
  [ "$age" -ge 1740 ] && [ "$age" -lt 1800 ] \
    || fail "items left behind a delivered frozen digest must keep the first one's arrival, not the outage's or a fresh window: $got"
  assert_absent "$state/.subsuper-escalations.next-since" "the next generation's arrival moves into its since-stamp"
  pass "away daemon on T3: a delivered frozen digest leaves the items behind it with the first one's undelivered age"
}

# A supervisor thread waiting on a pending request is not free to take a
# digest: the message would steer the turn that waits on the human, so the
# digest stays buffered until the request is answered.
test_daemon_defers_digest_while_supervisor_waits_on_request() {
  local state got
  t3_case daemon-supervisor-blocked completed
  state="$CASE_DIR/state"
  mkdir -p "$state"
  t3_world_set 'w.threads["thread-live"].runtimeRequests = [{ id: "req-1", kind: "user_input", status: "pending", questions: [] }]'
  got=$(t3_run '
    . "$0/bin/fm-supervise-daemon.sh"
    FM_SUPERVISOR_TARGET=thread-live FM_SUPERVISOR_BACKEND=t3code FM_DAEMON_PRIMARY_HARNESS=claude
    afk_enter "$1"
    inject_msg "worker needs attention" "$1"; rc=$?
    printf "%s:%s:%s" "$rc" "$INJECT_SUBMIT_ATTEMPTED" "$INJECT_LAST_FAILURE"
  ' "$state")
  case "$got" in 1:0:deferred*) ;; *) fail "a supervisor thread waiting on a pending request must defer the digest, got $got" ;; esac
  [ -z "$(t3_dispatch_types)" ] || fail "no digest may be sent while the supervisor waits on a request, got '$(t3_dispatch_types)'"
  t3_world_set 'w.threads["thread-live"].runtimeRequests[0].status = "resolved"'
  got=$(t3_run '
    . "$0/bin/fm-supervise-daemon.sh"
    FM_SUPERVISOR_TARGET=thread-live FM_SUPERVISOR_BACKEND=t3code FM_DAEMON_PRIMARY_HARNESS=claude
    inject_msg "worker needs attention" "$1"; printf "%s" "$?"
  ' "$state")
  [ "$got" = 0 ] || fail "once the request is answered the digest is delivered, got $got"
  [ "$(t3_dispatch_types)" = t3_thread_send ] || fail "the answered supervisor receives the digest once, got '$(t3_dispatch_types)'"
  pass "away daemon on T3: a supervisor thread waiting on a pending request defers digests until it is answered"
}

# The helper's own entry check resolves symlinks, so a Firstmate root reached
# through a symlinked path still drives T3; a kill that cannot read the
# thread's state fails closed instead of reporting it gone.
test_helper_through_symlinked_root_reaches_t3_and_kill_fails_closed() {
  local link out
  t3_case symlinked-root
  t3_world "$(t3_thread_json thread-live running false)"
  link="$CASE_DIR/root-link"
  ln -s "$ROOT" "$link"
  FM_CONFIG_OVERRIDE="$CONFIG" FM_STATE_OVERRIDE="$CASE_DIR/state" \
    bash -c '. "$0/bin/fm-backend.sh"; fm_backend_source t3code || exit 1; fm_backend_t3code_kill thread-live' "$link" \
    || fail "a kill through a symlinked Firstmate root must close the thread"
  [ "$(t3_dispatch_types)" = "t3_thread_interrupt t3_thread_organize" ] \
    || fail "a kill through a symlinked root must interrupt, then archive, got '$(t3_dispatch_types)'"
  out=$(t3_run 'fm_backend_t3code_thread_state() { printf "not json"; }; fm_backend_t3code_kill thread-live && echo closed || echo refused')
  [ "$out" = refused ] || fail "a kill whose state read is unparseable must fail closed, got '$out'"
  pass "t3code helper: runs through a symlinked Firstmate root, and a kill that cannot read the thread fails closed"
}

# A stall reported while T3's verdict was unknown is the same stall once T3
# reads idle, so it is settled without a second possible-wedge report.
test_reported_unknown_stall_is_not_escalated_again_when_idle() {
  local state marker
  t3_case housekeeping-unknown-then-idle completed
  t3_unknown completed
  state="$CASE_DIR/state"; mkdir -p "$state"
  marker="$state/.subsuper-stale-worker"
  fm_write_meta "$state/worker.meta" "window=fm-worker" "backend=t3code" \
    "t3_thread_id=thread-live" "harness=claude"
  printf 'working: waiting for results\n' > "$state/worker.status"
  t3_run '
    . "$0/bin/fm-supervise-daemon.sh"
    _now() { printf 1000; }
    LOG="$1/daemon.log"
    FM_STATE_OVERRIDE=$1 FM_ESCALATE_BATCH_SECS=999999 FM_STALE_ESCALATE_SECS=5
    afk_enter "$1"
    handle_wake "stale: thread-live" "$1"
    printf 1 > "$1/.subsuper-stale-worker"
    housekeeping "$1"
  ' "$state" || fail "unknown housekeeping failed"
  assert_contains "$(cat "$state/.subsuper-escalations")" 'stale persisted 999s (possible wedge): thread-live' \
    "the stall is reported once while T3's verdict is unknown"
  : > "$state/.subsuper-escalations"
  t3_world_set 'w.failTools = {}'
  t3_run '
    . "$0/bin/fm-supervise-daemon.sh"
    _now() { printf 1000; }
    LOG="$1/daemon.log"
    FM_STATE_OVERRIDE=$1 FM_ESCALATE_BATCH_SECS=999999 FM_STALE_ESCALATE_SECS=5
    housekeeping "$1"
  ' "$state" || fail "idle housekeeping failed"
  [ ! -s "$state/.subsuper-escalations" ] \
    || fail "a stall already reported while unknown must not be reported again once T3 reads idle, got '$(cat "$state/.subsuper-escalations")'"
  assert_absent "$marker" "the idle read settles the already-reported stall"
  pass "away daemon on T3: a stall reported while unknown is not reported again once T3 reads idle"
}

test_kill_interrupts_then_archives_and_tolerates_gone() {
  local archive down
  t3_case kill
  t3_run 'fm_backend_t3code_kill thread-live' || fail "kill of an idle thread should succeed"
  [ "$(t3_dispatch_types)" = t3_thread_organize ] || fail "kill of an idle thread must only archive, got '$(t3_dispatch_types)'"
  archive=$(t3_log_line_of 'r.tool === "t3_thread_organize"')
  [ "$(t3_request "$archive" 'r.arguments.action')" = archive ] || fail "kill must archive, never delete"
  [ "$(t3_log_line_of 'r.tool === "t3_thread_read" && r.arguments.threadId === "thread-live"')" -gt 0 ] || fail "kill must read the close back"
  t3_world "$(t3_thread_json thread-live running false)"
  : > "$LOG"
  t3_run 'fm_backend_t3code_kill thread-live' || fail "kill of a running thread should succeed"
  [ "$(t3_dispatch_types)" = "t3_thread_interrupt t3_thread_organize" ] || fail "kill must interrupt a running turn, then archive, got '$(t3_dispatch_types)'"
  : > "$LOG"
  t3_run 'fm_backend_t3code_kill thread-gone' || fail "kill of a thread the server lacks is success"
  [ -z "$(t3_dispatch_types)" ] || fail "a missing thread must call nothing"
  t3_world "$(t3_thread_json thread-live completed true)"
  : > "$LOG"
  t3_run 'fm_backend_t3code_kill thread-live' || fail "kill of an archived thread is success"
  [ -z "$(t3_dispatch_types)" ] || fail "an archived thread must call nothing"
  t3_world "$(t3_thread_json thread-live running false)"
  t3_world_set 'w.archiveKeepsRun = true; w.waitTimesOut = true'
  FM_T3CODE_ARCHIVE_TIMEOUT_MS=300 t3_run 'fm_backend_t3code_kill thread-live' >/dev/null 2>&1 && fail "an archive that leaves a run active must fail the kill"
  t3_world "$(t3_thread_json thread-live completed false)"
  t3_world_set 'w.failTools = { t3_thread_organize: { code: "boom", message: "archive failed" } }'
  t3_run 'fm_backend_t3code_kill thread-live' 2>/dev/null && fail "a failed archive must fail the kill"
  down=$(t3_down_config)
  FM_CONFIG_OVERRIDE="$down" bash -c '. "$0/bin/fm-backend.sh"; fm_backend_source t3code; fm_backend_t3code_kill thread-live' "$ROOT" 2>/dev/null \
    && fail "an unreachable server must fail the kill"
  pass "fm_backend_t3code_kill: interrupt then archive with a proven close, idempotent on archived and missing, loud on failure"
}

test_dispatcher_routes_and_validates_t3code_meta() {
  local state id out thread=mcp:1b6d0a1e-1e5a-4c2a-9c3b-0123456789ab
  t3_case dispatcher
  t3_world "$(t3_thread_json "$thread" completed false)"
  id=$(t3_uid t3taskz1)
  state="$CASE_DIR/state"; mkdir -p "$state"
  fm_write_meta "$state/$id.meta" \
    "window=fm-$id" "endpoint_task_id=$id" "worktree=$REPO" "project=$REPO" "harness=claude" "kind=scout" \
    "backend=t3code" "t3_thread_id=$thread" "t3_project_id=proj-1"
  out=$(t3_run 'fm_backend_capture t3code "$1" 1' "$thread") || fail "dispatcher capture failed"
  [ "$out" = 't3code: status=completed run=none' ] || fail "dispatcher must route capture to the adapter, got '$out'"
  t3_run 'fm_backend_target_exists t3code "$1"' "$thread" || fail "dispatcher target_exists must route to the adapter"
  [ "$(t3_run 'fm_backend_busy_state t3code "$1"' "$thread")" = idle ] || fail "dispatcher busy_state must route to the adapter"
  [ "$(t3_run 'fm_backend_agent_state t3code "$1"' "$thread")" = alive ] || fail "dispatcher agent_state must route to the adapter"
  [ "$(t3_run 'fm_backend_composer_state t3code "$1" fm-x' "$thread")" = empty ] || fail "dispatcher composer_state must route to the adapter"
  [ "$(t3_run 'fm_backend_send_text_submit t3code "$1" hi 1 0 0 fm-x' "$thread")" = empty ] || fail "dispatcher send_text_submit must route to the adapter"
  out=$(t3_run 'fm_backend_validate_task_endpoint "$1" "$2" && printf "%s %s" "$FM_BACKEND_VALIDATED_BACKEND" "$FM_BACKEND_VALIDATED_TARGET"' "$state/$id.meta" "$id") \
    || fail "a well-formed t3code record must validate: $out"
  [ "$out" = "t3code $thread" ] || fail "validation must bind the thread id as the target, got '$out'"
  [ "$(t3_run 'fm_backend_resolve_selector "$1" "$2"' "fm-$id" "$state")" = "$thread" ] || fail "fm-<id> must resolve to t3_thread_id"
  [ "$(t3_run 'fm_backend_of_selector "$1" "$1" "$2"' "$thread" "$state")" = t3code ] || fail "a raw thread id selector must inherit backend=t3code"
  fm_write_meta "$state/$id.meta" "window=fm-$id" "endpoint_task_id=$id" "worktree=$REPO" "project=$REPO" "backend=t3code"
  out=$(t3_run 'fm_backend_validate_task_endpoint "$1" "$2"' "$state/$id.meta" "$id" 2>&1) && fail "a record without t3_thread_id must refuse"
  assert_contains "$out" "missing t3_thread_id" "the refusal must name the missing field"
  fm_write_meta "$state/$id.meta" "window=fm-$id" "endpoint_task_id=$id" "worktree=$REPO" "project=$REPO" "backend=t3code" "t3_thread_id=thread;rm"
  t3_run 'fm_backend_validate_task_endpoint "$1" "$2"' "$state/$id.meta" "$id" 2>/dev/null && fail "a thread id outside the id charset must refuse"
  [ "$(t3_run 'fm_backend_required_tools t3code')" = 'node treehouse' ] || fail "t3code requires node and treehouse"
  t3_run 'fm_backend_has_push t3code' || fail "t3code pushes through its bounded t3_thread_wait event wait"
  [ "$(t3_run 'fm_backend_event_session t3code "$1"' "$thread")" = t3code ] || fail "every T3 thread shares the home's one event session"
  [ "$(t3_run 'fm_backend_transition_target t3code t3code "$1"' "$thread")" = "$thread" ] || fail "a T3 transition names the thread id itself"
  pass "fm-backend dispatcher: routes every t3code primitive, validates and resolves t3_thread_id records, and joins the push wait"
}

test_harness_admission_and_typing_refusals() {
  local op out
  t3_case shared-spawn
  : > "$LOG"
  if out=$(t3_run 'fm_backend_t3code_send_literal thread-live text' 2>&1); then
    fail 'launch-time typing must refuse on T3'
  fi
  [ "$out" = 'error: backend=t3code has no pane to type into' ] || fail "the typing refusal changed: $out"
  [ ! -s "$LOG" ] || fail 'refused typing must not dispatch or read a thread'
  t3_run 'fm_backend_send_key t3code thread-live Enter' || fail 'runtime Enter remains a no-op'
  t3_run 'fm_backend_validate_harness t3code claude; fm_backend_validate_harness t3code codex' || fail 'T3 supported harnesses changed'
  for op in opencode pi pi-signed grok kimi cursor gemini muse rovo omp agy devin; do
    if out=$(t3_run 'fm_backend_validate_harness t3code "$1"' "$op" 2>&1); then fail "T3 must refuse harness $op"; fi
    assert_contains "$out" "not '$op'" 'harness refusal must name the unsupported adapter'
  done
  pass 'T3 harness admission refuses every non-T3 adapter and launch-time typing refuses without a thread read'
}

test_busy_classify_trusts_native_idle_and_busy() {
  local state id out
  t3_case busy-classify running
  id=$(t3_uid t3busyz1)
  state="$CASE_DIR/state"; mkdir -p "$state"
  out=$(t3_run '. "$0/bin/fm-busy-lib.sh"; fm_busy_classify t3code thread-live claude "$1" "$2"' "$id" "$state")
  [ "$out" = "busy t3code-native" ] || fail "a running t3code thread with no record must classify busy t3code-native, got '$out'"
  t3_world "$(t3_thread_json thread-live completed false)"
  out=$(t3_run '. "$0/bin/fm-busy-lib.sh"; fm_busy_classify t3code thread-live claude "$1" "$2"' "$id" "$state")
  [ "$out" = "idle t3code-native" ] || fail "a finished t3code thread with no record must classify idle t3code-native, got '$out'"
  t3_world "$(t3_thread_json thread-live failed false)"
  out=$(t3_run '. "$0/bin/fm-busy-lib.sh"; fm_busy_classify t3code thread-live claude "$1" "$2"' "$id" "$state")
  [ "$out" = "unknown t3code-native" ] || fail "a failed run must preserve native uncertainty, got '$out'"
  pass "fm_busy_classify: t3code native busy, idle, and unknown are trusted without a record"
}

test_stale_classifier_resolves_t3_thread() {
  local state out declaration
  t3_case stale-task-mapping
  state="$CASE_DIR/state"; mkdir -p "$state"
  fm_write_meta "$state/worker.meta" "window=fm-worker" "backend=t3code" "t3_thread_id=thread-live"
  for declaration in 'paused: waiting for upstream release' 'captain-held: awaiting captain review'; do
    printf '%s\n' "$declaration" > "$state/worker.status"
    out=$(t3_run '. "$0/bin/fm-supervise-daemon.sh"; classify_stale thread-live "$1"' "$state")
    assert_contains "$out" "pause|" "a T3 thread must resolve its task's declared wait"
    assert_contains "$out" "$declaration" "stale classification must read the task status"
  done
  pass "T3 stale lookup honors paused and captain-held declarations"
}

test_native_restart_rearms_undelivered_stale_warning() {
  local session state home marker first out
  for session in completed failed; do
    t3_case "restart-unknown-$session" "$session"
    t3_unknown "$session"
    home="$CASE_DIR/home"; state="$home/state"
    mkdir -p "$state"
    marker="$state/.subsuper-stale-worker"
    fm_write_meta "$state/worker.meta" "window=fm-worker" "backend=t3code" \
      "t3_thread_id=thread-live" "harness=claude"
    printf 'working: waiting for results\n' > "$state/worker.status"
    (
      export FM_HOME="$home" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$CONFIG"
      export FM_TEST_HARNESS=grok
      export FM_ESCALATE_BATCH_SECS=999999 FM_STALE_ESCALATE_SECS=5 FM_MAX_DEFER_SECS=0
      "$ROOT/bin/fm-afk-launch.sh" enter --words 'supervise pending work' >/dev/null \
        && "$ROOT/bin/fm-afk-launch.sh" start-native || exit 1
      t3_run '
        . "$0/bin/fm-supervise-daemon.sh"
        _now() { printf 1000; }
        LOG="$1/daemon.log"
        handle_wake "stale: thread-live" "$1"
        printf 1 > "$1/.subsuper-stale-worker"
        housekeeping "$1"
      ' "$state" || exit 1
      [ -s "$state/.subsuper-escalations" ] || exit 1
      # The native daemon has stopped without delivering its buffer. Stop keeps
      # the delivery buffer for the return/catch-up path but ends the session's
      # per-task episode state: the stale clock and its report marker are gone.
      "$ROOT/bin/fm-afk-launch.sh" stop || exit 1
      [ -s "$state/.subsuper-escalations" ] || exit 1
      [ ! -e "$state/.subsuper-reported-stale-worker" ] || exit 1
      [ ! -e "$marker" ] || exit 1
      # A warning already delivered for another condition is the same
      # session-scoped episode state; the next entry clears it too.
      printf 900 > "$state/.subsuper-reported-stale-delivered"
      "$ROOT/bin/fm-afk-launch.sh" enter --words 'supervise pending work' >/dev/null || exit 1
      first=$(cat "$state/.subsuper-escalations")
      # Failed startup must restore both the queue and the markers it captured.
      bash -c '
        . "$0/bin/fm-afk-launch.sh"
        fm_afk_launch_record_write() { return 1; }
        ! fm_afk_launch_main start-native
      ' "$ROOT" || exit 1
      [ "$(cat "$state/.subsuper-escalations")" = "$first" ] || exit 1
      [ -f "$state/.subsuper-reported-stale-delivered" ] || exit 1
      "$ROOT/bin/fm-afk-launch.sh" start-native || exit 1
      assert_absent "$state/.subsuper-escalations" "fresh startup must discard the old queue"
      assert_absent "$state/.subsuper-reported-stale-worker" "discarding an undelivered warning must re-arm reporting"
      assert_absent "$state/.subsuper-reported-stale-delivered" "startup must drop the prior session's suppression markers"
      [ ! -e "$marker" ] || fail "restart must drop the prior session's stale clock"
      out=$(t3_run 'fm_backend_t3code_busy_state thread-live')
      [ "$out" = unknown ] || fail "the restarted thread must remain unknown"
      # The still-unknown thread is re-derived on THIS session's fresh clock: a
      # new stale wake opens a new episode at 1000, so the recheck reports its
      # own 100s, never the prior session's 999s.
      t3_run '
        . "$0/bin/fm-supervise-daemon.sh"
        _now() { printf 1000; }
        LOG="$1/daemon.log"
        handle_wake "stale: thread-live" "$1"
        housekeeping "$1"
        _now() { printf 1100; }
        housekeeping "$1"
        housekeeping "$1"
      ' "$state" || exit 1
      [ "$(cat "$marker")" = 1000 ] || fail "the new session must restart the stale clock"
      [ "$(wc -l < "$state/.subsuper-escalations" | tr -d "[:space:]")" = 1 ] \
        || fail "persistent uncertainty must queue exactly one replacement warning"
      assert_contains "$(cat "$state/.subsuper-escalations")" \
        'stale persisted 100s (possible wedge): thread-live' "restart must re-derive the stale condition on a fresh clock"
      # Once that replacement is delivered, uncertainty must not report again.
      t3_run '
        . "$0/bin/fm-supervise-daemon.sh"
        _now() { printf 1200; }
        LOG="$1/daemon.log"
        inject_msg() { printf "%s\n" "$1" >> "$2/delivered.log"; }
        escalate_flush "$1" || exit 1
        housekeeping "$1"
        housekeeping "$1"
      ' "$state" || exit 1
      [ ! -s "$state/.subsuper-escalations" ] || fail "a delivered warning must stay suppressed"
      [ "$(wc -l < "$state/delivered.log" | tr -d "[:space:]")" = 1 ] || exit 1
    ) || fail "$session restart lost or duplicated the stale warning"
  done
  pass "native restart clears session episode state and re-derives T3 stale warnings once on a fresh clock"
}

test_housekeeping_preserves_unknown_stale_recheck() {
  local session state marker out first
  for session in completed failed; do
    t3_case "housekeeping-unknown-$session" "$session"
    t3_unknown "$session"
    state="$CASE_DIR/state"; mkdir -p "$state"
    marker="$state/.subsuper-stale-worker"
    fm_write_meta "$state/worker.meta" "window=fm-worker" "backend=t3code" \
      "t3_thread_id=thread-live" "harness=claude"
    printf 'working: waiting for results\n' > "$state/worker.status"
    out=$(t3_run 'fm_backend_t3code_busy_state thread-live')
    [ "$out" = unknown ] || fail "$session fixture must have unknown busy state, got $out"
    t3_run '
      . "$0/bin/fm-supervise-daemon.sh"
      _now() { printf 1000; }
      LOG="$1/daemon.log"
      FM_STATE_OVERRIDE=$1 FM_ESCALATE_BATCH_SECS=999999 FM_STALE_ESCALATE_SECS=5
      afk_enter "$1"
      handle_wake "stale: thread-live" "$1"
      printf 1 > "$1/.subsuper-stale-worker"
      housekeeping "$1"
    ' "$state" || fail "$session housekeeping failed"
    assert_present "$marker" "$session uncertainty must preserve the pending stale recheck"
    [ "$(cat "$marker")" = 1 ] || fail "$session uncertainty must not reset stale aging"
    assert_contains "$(cat "$state/.subsuper-escalations")" \
      'stale persisted 999s (possible wedge): thread-live' \
      "$session uncertainty must report the overdue possible wedge"
    first=$(cat "$state/.subsuper-escalations")
    t3_run '
      . "$0/bin/fm-supervise-daemon.sh"
      _now() { printf 1000; }
      LOG="$1/daemon.log"
      FM_STATE_OVERRIDE=$1 FM_ESCALATE_BATCH_SECS=999999 FM_STALE_ESCALATE_SECS=5
      housekeeping "$1"
      housekeeping "$1"
    ' "$state" || fail "repeated $session housekeeping failed"
    [ "$(cat "$state/.subsuper-escalations")" = "$first" ] \
      || fail "$session uncertainty must not grow the escalation buffer on repeated passes"
    : > "$state/.subsuper-escalations"
    t3_run '
      . "$0/bin/fm-supervise-daemon.sh"
      _now() { printf 1000; }
      LOG="$1/daemon.log"
      FM_STATE_OVERRIDE=$1 FM_ESCALATE_BATCH_SECS=999999 FM_STALE_ESCALATE_SECS=5
      housekeeping "$1"
    ' "$state" || fail "post-delivery $session housekeeping failed"
    [ ! -s "$state/.subsuper-escalations" ] \
      || fail "$session uncertainty must not repeat the alert after the buffer is delivered"
    assert_present "$marker" "$session recheck must remain pending after reporting"

    # A transient read failure is uncertainty, not thread removal.
    t3_world_set 'w.failTools = { t3_thread_read: { code: "unavailable", message: "read unavailable" } }'
    t3_run '
      . "$0/bin/fm-supervise-daemon.sh"
      _now() { printf 1000; }
      LOG="$1/daemon.log"
      FM_STATE_OVERRIDE=$1 FM_ESCALATE_BATCH_SECS=999999 FM_STALE_ESCALATE_SECS=5
      housekeeping "$1"
      handle_wake "stale: thread-live" "$1"
    ' "$state" || fail "read-failure $session housekeeping failed"
    t3_unknown "$session"
    t3_run '
      . "$0/bin/fm-supervise-daemon.sh"
      _now() { printf 1000; }
      LOG="$1/daemon.log"
      FM_STATE_OVERRIDE=$1 FM_ESCALATE_BATCH_SECS=999999 FM_STALE_ESCALATE_SECS=5
      housekeeping "$1"
    ' "$state" || fail "post-read-failure $session housekeeping failed"
    assert_present "$marker" "a transient $session read failure must keep the stale recheck pending"
    assert_present "$state/.subsuper-reported-stale-worker" "a transient $session read failure must keep the report marker"
    [ ! -s "$state/.subsuper-escalations" ] \
      || fail "a transient $session read failure must not report the same wedge again"

    # Only positive resumed-work proof can clear the retained marker.
    t3_world_set 'w.failTools = {}; w.threads["thread-live"].status = "running"; w.threads["thread-live"].activeRunId = "run-1"'
    t3_run '
      . "$0/bin/fm-supervise-daemon.sh"
      _now() { printf 1000; }
      LOG="$1/daemon.log"
      FM_STATE_OVERRIDE=$1 FM_ESCALATE_BATCH_SECS=999999 FM_STALE_ESCALATE_SECS=5
      housekeeping "$1"
    ' "$state" || fail "resumed $session housekeeping failed"
    assert_absent "$marker" "a confirmed running thread must clear stale tracking"
    # A subsequent unknown condition must report again after resumed work.
    FM_T3_STATUS="$session" t3_world_set 'w.threads["thread-live"].status = process.env.FM_T3_STATUS; w.threads["thread-live"].activeRunId = null'
    t3_unknown "$session"
    printf 1 > "$marker"
    : > "$state/.subsuper-escalations"
    t3_run '
      . "$0/bin/fm-supervise-daemon.sh"
      _now() { printf 1000; }
      LOG="$1/daemon.log"
      FM_STATE_OVERRIDE=$1 FM_ESCALATE_BATCH_SECS=999999 FM_STALE_ESCALATE_SECS=5
      housekeeping "$1"
    ' "$state" || fail "rearmed $session housekeeping failed"
    assert_contains "$(cat "$state/.subsuper-escalations")" 'possible wedge' \
      "$session uncertainty after resumed work must re-arm reporting"
    t3_world_set 'w.failTools = {}; delete w.threads["thread-live"]'
    t3_run '
      . "$0/bin/fm-supervise-daemon.sh"
      _now() { printf 1000; }
      LOG="$1/daemon.log"
      FM_STATE_OVERRIDE=$1 FM_ESCALATE_BATCH_SECS=999999 FM_STALE_ESCALATE_SECS=5
      housekeeping "$1"
    ' "$state" || fail "gone $session housekeeping failed"
    assert_absent "$marker" "a gone thread must clear stale tracking"
    assert_absent "$state/.subsuper-reported-stale-worker" "a gone thread must re-arm reporting"
    t3_world "$(t3_thread_json thread-live "$session" true)"
    printf 1 > "$marker"
    : > "$state/.subsuper-escalations"
    t3_run '
      . "$0/bin/fm-supervise-daemon.sh"
      _now() { printf 1000; }
      LOG="$1/daemon.log"
      FM_STATE_OVERRIDE=$1 FM_ESCALATE_BATCH_SECS=999999 FM_STALE_ESCALATE_SECS=5
      housekeeping "$1"
    ' "$state" || fail "archived $session housekeeping failed"
    assert_absent "$marker" "an archived thread must clear stale tracking"
    [ ! -s "$state/.subsuper-escalations" ] || fail "an archived $session thread must not report a possible wedge"
    t3_world "$(t3_thread_json thread-live "$session" false)"
    t3_unknown "$session"
    printf 1 > "$marker"
    : > "$state/.subsuper-escalations"
    t3_run '
      . "$0/bin/fm-supervise-daemon.sh"
      _now() { printf 1000; }
      LOG="$1/daemon.log"
      FM_STATE_OVERRIDE=$1 FM_ESCALATE_BATCH_SECS=999999 FM_STALE_ESCALATE_SECS=5
      housekeeping "$1"
    ' "$state" || fail "recreated $session housekeeping failed"
    assert_contains "$(cat "$state/.subsuper-escalations")" 'possible wedge' \
      "$session uncertainty after a dead thread must re-arm reporting"
  done
  pass "away housekeeping preserves unknown stale rechecks and reports possible wedges until work resumes"
}

# Drive the real watcher with an unchanged transcript and an expired wedge
# timer. The pipeline fixture binds to a real repository's branch and HEAD,
# so fm-crew-state.sh performs its ordinary run attribution.
# [turn] is `hung` to age the latest turn boundary past the busy-turn bound.
test_t3_stale_watcher() {  # <thread-status> <absorb|surface|dead> [harness] [fresh] [turn]
  local session=$1 expected=$2 harness=${3:-codex} state fb hash out _
  local fresh=${4:-} turn=${5:-} busy_bound=3600 turn_at
  local thread=mcp:6a0e1f2b-3c4d-4a5b-8c6d-0123456789ab key
  key=$(window_key "$thread")
  t3_case "watch-$session-$harness-$fresh-$turn" "$session"
  t3_world "$(t3_thread_json "$thread" "$session" false)"
  # The spawn record below is aged past the bound, so only T3's own run
  # boundary can keep a running thread under it.
  turn_at=$(node -e 'process.stdout.write(new Date().toISOString())')
  [ "$turn" != hung ] || turn_at=2000-01-01T00:00:00.000Z
  FM_T3_TURN_AT="$turn_at" t3_world_set 'const run = Object.values(w.threads)[0].runs[0]; run.startedAt = process.env.FM_T3_TURN_AT; run.completedAt = Object.values(w.threads)[0].activeRunId ? null : process.env.FM_T3_TURN_AT'

  state="$CASE_DIR/state"; fb="$CASE_DIR/fakebin"; out="$CASE_DIR/watch.out"
  mkdir -p "$state" "$fb" "$CASE_DIR/data"
  fm_git_init_commit "$REPO"
  git -C "$REPO" checkout -qb fm/worker
  fm_write_meta "$state/worker.meta" "window=fm-worker" "backend=t3code" \
    "t3_thread_id=$thread" "worktree=$REPO" "project=$REPO" "harness=$harness" "kind=ship"
  if [ "$fresh" = fresh ]; then
    busy_bound=999999
  else
    touch -t 200001010000 "$state/worker.meta"
  fi
  # No validation run is attributed: the deferral reads the T3 thread alone.
  : > "$CASE_DIR/run.toon"
  cat > "$fb/no-mistakes" <<'SH'
#!/usr/bin/env bash
case "$*" in
  'axi status'*) cat "$FM_T3_TEST_RUN" ;;
  'daemon status') printf 'daemon running (pid 4242)\n' ;;
esac
SH
  chmod +x "$fb/no-mistakes"
  hash=$(t3_run 'fm_backend_capture t3code "$1" 40' "$thread")
  hash=$(printf '%s' "$hash" | { if command -v md5 >/dev/null 2>&1; then md5 -q; else md5sum | cut -d' ' -f1; fi; })
  printf '%s' "$hash" > "$state/.hash-$key"
  printf '%s' "$hash" > "$state/.stale-$key"
  printf '3\n' > "$state/.count-$key"
  printf '1\n' > "$state/.stale-since-$key"
  printf '3\n' > "$state/.wedge-escalations-$key"
  PATH="$fb:$PATH" FM_T3_TEST_RUN="$CASE_DIR/run.toon" \
    FM_CONFIG_OVERRIDE="$CONFIG" FM_HOME="$CASE_DIR" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$CASE_DIR/data" \
    FM_POLL=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 FM_BUSY_TURN_MAX_SECS="$busy_bound" \
    FM_STALE_ESCALATE_SECS=1 FM_WEDGE_DEMAND_INSPECT_COUNT=3 \
    "$ROOT/bin/fm-watch.sh" > "$out" 2>&1 &
  WATCH_PID=$!
  for _ in $(seq 1 600); do
    kill -0 "$WATCH_PID" 2>/dev/null || break
    if [ "$fresh" = fresh ] && [ ! -e "$state/.stale-since-$key" ]; then
      fail "an unknown busy verdict erased the errored thread's pending recheck"
    fi
    if [ "$expected" = absorb ] && [ "$(cat "$state/.stale-since-$key" 2>/dev/null)" != 1 ] \
        && [ -s "$state/.stale-since-$key" ]; then break; fi
    sleep 0.1
  done
  if [ "$expected" = absorb ]; then
    kill -0 "$WATCH_PID" 2>/dev/null || fail "a running T3 session woke firstmate: $(cat "$out")"
    [ "$(cat "$state/.stale-since-$key" 2>/dev/null)" != 1 ] || fail "watcher never reset the expired timer"
    # Like the other deferrals, the consult resets the idle timer and leaves
    # the escalation count to the next transcript change.
    assert_absent "$state/.wake-queue" "a running T3 session must not queue a wake"
    kill "$WATCH_PID" 2>/dev/null || true
  elif [ "$expected" = dead ]; then
    # A stopped or failed session is a dead agent: the shared dead-record probe
    # reports it once instead of aging it on the wedge ladder.
    assert_contains "$(cat "$out")" 'agent dead' "a stopped or failed T3 session must be reported as a dead agent"
  else
    assert_contains "$(cat "$out")" 'demand-deep-inspection' "a T3 thread that is not running must still escalate"
  fi
  wait "$WATCH_PID" 2>/dev/null || true
  WATCH_PID=
  pass "T3 stale watcher: harness=$harness status=$session turn=${turn:-fresh} -> $expected"
}

test_control_lib_tables() {
  bash -c '. "$0/bin/fm-control-lib.sh"; fm_control_backend_supports_key t3code Escape && fm_control_backend_supports_key t3code Enter && fm_control_backend_supports_key t3code C-c && ! fm_control_backend_supports_key t3code C-u && fm_control_backend_state_verified t3code' "$ROOT" \
    || fail "control-lib must accept Enter/Escape/C-c, refuse C-u, and treat t3code as state-verified"
  bash -c '. "$0/bin/fm-control-lib.sh"; ! fm_control_backend_exit_supported t3code && fm_control_backend_exit_supported tmux && fm_control_backend_exit_supported herdr' "$ROOT" \
    || fail "control-lib must refuse exit on t3code, and only on t3code"
  bash -c '. "$0/bin/fm-control-lib.sh"; fm_control_backend_relaunch_supported tmux && fm_control_backend_relaunch_supported herdr && ! fm_control_backend_relaunch_supported t3code' "$ROOT" \
    || fail "control-lib must keep replacement launches on tmux and herdr and refuse them on t3code"
  pass "fm-control-lib: t3code key set, state-verified, no-exit, and no-replacement membership"
}

# A recorded t3code scout for the control plane: the fake thread in the given
# V2 status, the ordinary meta lines, and a brief so relaunch's own checks are
# the ones that decide.
make_t3_control_task() {  # <case-name> <id> <thread-id> <thread-status>
  t3_case "$1" "$4"
  t3_world "$(t3_thread_json "$3" "$4" false)"
  CTRL_PROJ="$CASE_DIR/project"; CTRL_WT="$CASE_DIR/wt"; CTRL_DATA="$CASE_DIR/data"; CTRL_STATE="$CASE_DIR/state"
  fm_git_worktree "$CTRL_PROJ" "$CTRL_WT" "fm/$2"
  mkdir -p "$CTRL_DATA/$2" "$CTRL_STATE" "$CASE_DIR/home/state"
  write_spawn_brief "$CTRL_DATA" "$2"
  touch "$CTRL_STATE/.last-watcher-beat"
  fm_write_meta "$CTRL_STATE/$2.meta" \
    "window=fm-$2" "endpoint_task_id=$2" "worktree=$CTRL_WT" "project=$CTRL_PROJ" \
    "harness=claude" "kind=scout" "mode=no-mistakes" "yolo=off" \
    "backend=t3code" "t3_thread_id=$3" "t3_project_id=proj-1" \
    "decisions_reviewed=1" "decision_keys="
}

run_t3_control() {  # <id> <verb> [args...]
  FM_HOME="$CASE_DIR/home" FM_STATE_OVERRIDE="$CTRL_STATE" FM_DATA_OVERRIDE="$CTRL_DATA" FM_CONFIG_OVERRIDE="$CONFIG" \
    FM_CONTROL_POLL=0.05 FM_CONTROL_EXIT_WAIT=3 FM_CONTROL_LAUNCH_WAIT=1 \
    "$ROOT/bin/fm-control.sh" "$@" 2>&1
}

test_control_exit_refused_before_any_call() {
  local id out rc thread=mcp:7a1b2c3d-4e5f-4a6b-8c7d-0123456789ab
  id=$(t3_uid t3exitz1)
  make_t3_control_task control-exit "$id" "$thread" running
  out=$(run_t3_control "$id" exit); rc=$?
  expect_code 1 "$rc" "exit on a t3code task must refuse"$'\n'"$out"
  assert_contains "$out" "no session stop" "the refusal must name the missing session stop"
  assert_contains "$out" "'interrupt' ends the running turn" "the refusal must name the verb that works"
  [ -z "$(t3_dispatch_types)" ] || fail "a refused exit must send nothing to T3, not even an interrupt, got '$(t3_dispatch_types)'"
  assert_present "$CTRL_STATE/$id.meta" "a refused exit preserves the task record"
  [ "$(t3_run 'fm_backend_busy_state t3code "$1"' "$thread")" = busy ] || fail "the running turn must be untouched"
  out=$(run_t3_control "$id" interrupt); rc=$?
  expect_code 0 "$rc" "interrupt on a t3code task should succeed"$'\n'"$out"
  case "$(t3_dispatch_types)" in t3_thread_interrupt*) ;; *) fail "interrupt must call t3_thread_interrupt, got '$(t3_dispatch_types)'" ;; esac
  assert_contains "$out" "cancel=confirmed" "T3's own confirmation of the run's end must reach the interrupt verdict"
  [ "$(t3_run 'fm_backend_busy_state t3code "$1"' "$thread"):$(t3_run 'fm_backend_agent_state t3code "$1"' "$thread")" = idle:alive ] \
    || fail "an interrupted thread is idle and alive"
  pass "fm-control.sh backend=t3code: exit refuses before any call (V2 has no session stop); interrupt ends the turn natively"
}

test_control_relaunch_refused_before_any_dispatch() {
  local id out rc thread=mcp:8b2c3d4e-5f6a-4b7c-9d8e-123456789abc fb
  id=$(t3_uid t3relaunchz1)
  make_t3_control_task control-relaunch "$id" "$thread" running
  out=$(run_t3_control "$id" relaunch --note "why"); rc=$?
  expect_code 1 "$rc" "relaunch on a t3code task must refuse"$'\n'"$out"
  assert_contains "$out" "keeps its conversation" "the refusal must name why no fresh agent can replace it"
  [ -z "$(t3_dispatch_types)" ] || fail "a refused relaunch must send nothing to T3, got '$(t3_dispatch_types)'"
  assert_present "$CTRL_STATE/$id.meta" "a refused relaunch preserves the task record"
  assert_absent "$CTRL_STATE/$id.control-relaunch" "a refused relaunch opens no transaction journal"
  [ "$(t3_run 'fm_backend_agent_state t3code "$1"' "$thread")" = alive ] || fail "the running agent must be untouched"
  fb=$(make_treehouse_fakebin "$CASE_DIR")
  out=$( HOME="$SPAWN_HOME" PATH="$fb:$PATH" FM_T3_TREEHOUSE_LOG="$LOG" FM_T3_TREEHOUSE_WT="$CTRL_WT" \
    FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$CASE_DIR/home" FM_STATE_OVERRIDE="$CTRL_STATE" FM_DATA_OVERRIDE="$CTRL_DATA" FM_CONFIG_OVERRIDE="$CONFIG" \
    FM_PROJECTS_OVERRIDE="$CASE_DIR/unused-projects" FM_SPAWN_NO_GUARD=1 \
    "$ROOT/bin/fm-spawn.sh" "$id" --relaunch 2>&1 ); rc=$?
  expect_code 1 "$rc" "fm-spawn --relaunch on a t3code task must refuse on its own"$'\n'"$out"
  assert_contains "$out" "cannot launch a replacement agent" "the launch owner's refusal must name the missing replacement"
  [ -z "$(t3_dispatch_types)" ] || fail "the launch owner's refusal must send nothing to T3, got '$(t3_dispatch_types)'"
  pass "fm-control.sh relaunch backend=t3code: refused before anything is stopped, by the control plane and by the launch owner"
}

# t3_item_count <thread-id> <text>: how many items of the fake thread carry <text>.
t3_item_count() {
  node -e 'const w = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")); process.stdout.write(String((w.threads[process.argv[2]].items || []).filter((i) => i.text === process.argv[3]).length))' "$T3_FAKE_WORLD" "$1" "$2"
}

# A request id that may already be in flight stays unproven when the next
# attempt fails locally before its request goes out, so the logical delivery
# is retried under the same id instead of being rebuilt under a new one.
test_held_send_local_failure_stays_unconfirmed() {
  local thread=mcp:7e8f9a0b-2c3d-4e5f-9a0b-456789abcdef rc out
  t3_case send-held-local-failure
  t3_world "$(t3_thread_json "$thread" completed false)"
  t3_run 'FM_T3CODE_CLIENT_REQUEST_ID=req-held TMPDIR="$2/no-such-dir" fm_backend_t3code_turn_start "$1" "frozen digest"' \
    "$thread" "$CASE_DIR" 2>/dev/null; rc=$?
  expect_code 7 "$rc" "a caller-held request id must stay unconfirmed when the attempt fails before its request goes out"
  t3_run 'TMPDIR="$2/no-such-dir" fm_backend_t3code_turn_start "$1" "fresh text"' "$thread" "$CASE_DIR" 2>/dev/null; rc=$?
  expect_code 1 "$rc" "a fresh delivery that fails before its request goes out is proven non-delivery"
  [ -z "$(t3_dispatch_types)" ] || fail "no send may go out when the attempt fails locally, got '$(t3_dispatch_types)'"
  t3_world_set 'w.dropReplyTools = { t3_thread_send: 1 }'
  out=$(t3_run 'fm_backend_t3code_send_text_submit "$1" "deliver once" 3 0.01 0.01' "$thread" 2>/dev/null)
  [ "$out" = unconfirmed ] || fail "a reply lost after commit must read unconfirmed, got '$out'"
  out=$(t3_run 'TMPDIR="$2/no-such-dir" fm_backend_t3code_send_text_submit "$1" "deliver once" 3 0.01 0.01' "$thread" "$CASE_DIR" 2>/dev/null)
  [ "$out" = unconfirmed ] || fail "a retry of a recorded request id that fails locally must stay unconfirmed, got '$out'"
  out=$(t3_run 'fm_backend_t3code_send_text_submit "$1" "deliver once" 3 0.01 0.01' "$thread" 2>/dev/null)
  [ "$out" = empty ] || fail "the next retry under the recorded id must be accepted, got '$out'"
  [ "$(t3_item_count "$thread" "deliver once")" = 1 ] || fail "the retried logical delivery must land once"
  pass "t3code send: a held request id stays unconfirmed when the next attempt fails locally, and the retry lands once"
}

# T3 commits a send before replying. A reply lost after the request went out
# must read unconfirmed, through the adapter and through fm-send, and a resend
# must reuse the request id so the message lands once.
test_lost_send_reply_is_unconfirmed_and_resend_is_idempotent() {
  local id out rc sends accepted down thread=mcp:5c6d7e8f-0a1b-4c2d-9e3f-23456789abcd
  t3_case send-lost-reply
  t3_world "$(t3_thread_json "$thread" completed false)"
  t3_world_set 'w.dropReplyTools = { t3_thread_send: 1 }'
  out=$(t3_run 'fm_backend_t3code_send_text_submit "$1" "deliver once" 3 0.01 0.01' "$thread" 2>/dev/null)
  [ "$out" = unconfirmed ] || fail "a reply lost after commit must read unconfirmed, not a proven failure, got '$out'"
  # A retry that fails before its request goes out proves nothing about the
  # committed attempt: it stays unconfirmed and keeps the request id.
  down=$(t3_down_config)
  out=$(FM_CONFIG_OVERRIDE="$down" FM_STATE_OVERRIDE="$CASE_DIR/state" bash -c '. "$0/bin/fm-backend.sh"; fm_backend_source t3code; fm_backend_t3code_send_text_submit "$1" "deliver once" 3 0.01 0.01' "$ROOT" "$thread" 2>/dev/null)
  [ "$out" = unconfirmed ] || fail "a retry against an unreachable server must stay unconfirmed, got '$out'"
  t3_world_set 'w.failTools = { t3_environment_read: { code: "unavailable", message: "starting up" } }'
  out=$(t3_run 'fm_backend_t3code_send_text_submit "$1" "deliver once" 3 0.01 0.01' "$thread" 2>/dev/null)
  [ "$out" = unconfirmed ] || fail "a retry whose gate read fails must stay unconfirmed, got '$out'"
  t3_world_set 'w.failTools = {}'
  out=$(t3_run 'fm_backend_t3code_send_text_submit "$1" "deliver once" 3 0.01 0.01' "$thread" 2>/dev/null)
  [ "$out" = empty ] || fail "the resend must succeed, got '$out'"
  [ "$(t3_item_count "$thread" "deliver once")" = 1 ] || fail "the committed send and its resend must be one delivery"
  [ "$(t3_fake_calls t3_thread_send | node -e 'const ids=new Set(require("fs").readFileSync(0,"utf8").trim().split("\n").map((l)=>JSON.parse(l).clientRequestId)); process.stdout.write(String(ids.size))')" = 1 ] \
    || fail "the resend must reuse the logical delivery's request id"
  sends="$CASE_DIR/state/t3code-sends"
  accepted=$(find "$sends" -name '*.accepted')
  [ "$(printf '%s\n' "$accepted" | grep -c .)" = 1 ] || fail "the accepted delivery's outcome must be retained, got '$accepted'"
  node -e '
const o = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
const id = require("path").basename(process.argv[1], ".accepted");
if (o.clientRequestId !== id || !/^msg:/.test(o.messageId || "") || !o.runId || o.delivery !== "started") process.exit(1);
' "$accepted" || fail "the retained outcome must carry the request id, messageId, runId, and delivery, got '$(cat "$accepted")'"
  out=$(t3_run 'fm_backend_t3code_send_text_submit "$1" "deliver once" 3 0.01 0.01' "$thread" 2>/dev/null)
  [ "$(t3_item_count "$thread" "deliver once")" = 2 ] || fail "after a proven delivery the same text later is a new delivery"
  [ "$(find "$sends" -name '*.accepted' | grep -c .)" = 2 ] || fail "each accepted delivery keeps its own outcome"
  [ -z "$(find "$sends" -type f ! -name '*.accepted')" ] || fail "a proven delivery leaves no in-flight record behind"
  fm_touch_epoch "$(( $(date +%s) - 172800 ))" "$accepted"
  t3_run 'fm_backend_t3code_send_text_submit "$1" "another" 3 0.01 0.01' "$thread" >/dev/null 2>&1
  [ ! -e "$accepted" ] || fail "an accepted outcome older than a day is pruned"

  id=$(t3_uid t3sendlost1)
  make_t3_control_task send-lost-fm-send "$id" "$thread" completed
  t3_world_set 'w.dropReplyTools = { t3_thread_send: 1 }'
  out=$(FM_HOME="$CASE_DIR/home" FM_STATE_OVERRIDE="$CTRL_STATE" FM_DATA_OVERRIDE="$CTRL_DATA" FM_CONFIG_OVERRIDE="$CONFIG" \
    "$ROOT/bin/fm-send.sh" "$id" "/compact now" 2>&1); rc=$?
  expect_code 3 "$rc" "fm-send must report a lost T3 reply as delivered-unconfirmed (exit 3), never as not sent"$'\n'"$out"
  assert_contains "$out" "verdict=unconfirmed" "fm-send names the unconfirmed verdict"
  assert_not_contains "$out" "text not sent" "a possibly delivered message must never be reported as not sent"
  out=$(FM_HOME="$CASE_DIR/home" FM_STATE_OVERRIDE="$CTRL_STATE" FM_DATA_OVERRIDE="$CTRL_DATA" FM_CONFIG_OVERRIDE="$CONFIG" \
    "$ROOT/bin/fm-send.sh" "$id" "/compact now" 2>&1); rc=$?
  expect_code 0 "$rc" "the identical resend through fm-send succeeds"$'\n'"$out"
  [ "$(t3_item_count "$thread" "/compact now")" = 1 ] || fail "fm-send's resend after a lost reply must land as one delivery"
  pass "t3code send: a reply lost after commit is unconfirmed through the adapter and fm-send, and the resend lands once"
}

# A marked secondmate request on the typed plane (a slash command) carries a
# fresh correlation on every plain rerun, so a lost reply must never be
# answered with advice to resend the same text.
test_lost_send_reply_to_secondmate_names_armed_correlation() {
  local id out rc thread=mcp:1c2d3e4f-6a7b-4c8d-9e0f-89abcdef0123
  id=$(t3_uid t3smlost1)
  make_t3_control_task send-lost-secondmate "$id" "$thread" completed
  fm_write_meta "$CTRL_STATE/$id.meta" \
    "window=fm-$id" "endpoint_task_id=$id" "home=$CASE_DIR/sm-home" "project=$CTRL_PROJ" \
    "harness=claude" "kind=secondmate" "backend=t3code" "t3_thread_id=$thread" "t3_project_id=proj-1"
  t3_world_set 'w.dropReplyTools = { t3_thread_send: 1 }'
  out=$(FM_HOME="$CASE_DIR/home" FM_STATE_OVERRIDE="$CTRL_STATE" FM_DATA_OVERRIDE="$CTRL_DATA" FM_CONFIG_OVERRIDE="$CONFIG" \
    "$ROOT/bin/fm-send.sh" "$id" "/status" 2>&1); rc=$?
  expect_code 3 "$rc" "a lost reply to a typed secondmate request is delivered-unconfirmed (exit 3)"$'\n'"$out"
  assert_contains "$out" "verdict=unconfirmed" "fm-send names the unconfirmed verdict"
  assert_not_contains "$out" "resend only the identical text" "a marked request must not be told to resend: a rerun mints a new correlation"
  assert_contains "$out" "do not resend" "a marked request is told not to resend"
  assert_contains "$out" "stays armed" "the armed correlation is named"
  pass "t3code send: a lost reply to a secondmate names its armed correlation instead of advising a resend"
}

# t3_watch_cycles <state-dir> <n>: source the real watcher (its guard returns
# before the lock and loop) and run <n> of its event-wait cycles at a one-second
# interval, recording each wake reason in $CASE_DIR/wakes.
t3_watch_cycles() {
  FM_HOME="$(dirname "$1")" FM_STATE_OVERRIDE="$1" FM_CONFIG_OVERRIDE="$CONFIG" FM_ROOT_OVERRIDE="$ROOT" WAKES="$CASE_DIR/wakes" \
    bash -c '. "$0/bin/fm-watch.sh"; POLL=1; wake() { printf "%s\n" "$1" >> "$WAKES"; }; for _ in $(seq "$1"); do event_wait_or_sleep; done' "$ROOT" "$2"
}

# A pending question surfaces through the watcher's push splice at once, once
# per request, with the way to answer it; a run's end wakes the wait early.
test_push_wait_escalates_pending_question_once() {
  local thread=mcp:6d7e8f9a-1b2c-4d3e-8f4a-3456789abcde state
  t3_case push-pending running
  t3_world "$(t3_thread_json "$thread" running false)"
  FM_T3_T="$thread" t3_world_set 'w.threads[process.env.FM_T3_T].runtimeRequests = [{ id: "req-q1", kind: "user_input", status: "pending", questions: [{ id: "q1", header: "h", question: "Which?", options: [] }] }, { id: "req-perm", kind: "approval", status: "pending" }]'
  state="$CASE_DIR/state"
  mkdir -p "$state"
  fm_write_meta "$state/t3push1.meta" "window=fm-t3push1" "backend=t3code" "t3_thread_id=$thread" "kind=ship" "harness=claude"
  t3_watch_cycles "$state" 2 || fail "the watcher's event wait failed"
  [ "$(wc -l < "$CASE_DIR/wakes")" -eq 1 ] || fail "one pending request set must wake exactly once, got: $(cat "$CASE_DIR/wakes")"
  assert_grep "$thread (t3code: agent blocked - waiting on human" "$CASE_DIR/wakes" "the wake names the T3 worker and the blocked cause"
  assert_grep "T3 question req-q1 pending - read and answer with bin/fm-t3-answer.sh" "$CASE_DIR/wakes" "the wake names the question and how to answer it"
  assert_grep "1 T3 permission approval(s) pending - only T3 Code itself can approve" "$CASE_DIR/wakes" "the wake separates the approval the question tools cannot answer"
  assert_grep "$thread" "$state/.wake-queue" "the escalation is durably queued"
  assert_present "$state/.t3code-escalated-mcp_6d7e8f9a-1b2c-4d3e-8f4a-3456789abcde" "the escalated request set must be recorded"
  [ "$(t3_fake_calls t3_thread_wait | tail -1 | node -e 'process.stdout.write(JSON.parse(require("fs").readFileSync(0,"utf8")).runId||"")')" = run-1 ] \
    || fail "the event wait must wait on the exact active run"
  # Answering clears the escalation; the next distinct request escalates again.
  FM_T3_T="$thread" t3_world_set 'w.threads[process.env.FM_T3_T].runtimeRequests = []'
  t3_watch_cycles "$state" 1 || fail "the watcher's event wait failed after the answer"
  [ ! -e "$state/.t3code-escalated-mcp_6d7e8f9a-1b2c-4d3e-8f4a-3456789abcde" ] || fail "an answered request must clear its escalation marker"
  [ "$(wc -l < "$CASE_DIR/wakes")" -eq 1 ] || fail "with nothing pending there is no new wake"
  pass "t3code push wait: a pending question wakes the supervisor once with how to answer it, approvals are named apart, and answering clears it"
}

test_answer_script_reads_and_answers_questions() {
  local id thread=mcp:7e8f9a0b-2c3d-4e4f-9a5b-456789abcdef out rc
  id=$(t3_uid t3answer1)
  make_t3_control_task answer "$id" "$thread" running
  FM_T3_T="$thread" t3_world_set 'w.threads[process.env.FM_T3_T].runtimeRequests = [{ id: "req-q1", kind: "user_input", status: "pending", questions: [{ id: "q1", header: "h", question: "Ship it?", options: [{ label: "yes", description: "y" }] }] }]'
  run_answer() { FM_HOME="$CASE_DIR/home" FM_STATE_OVERRIDE="$CTRL_STATE" FM_CONFIG_OVERRIDE="$CONFIG" "$ROOT/bin/fm-t3-answer.sh" "$@" 2>&1; }
  out=$(run_answer "$id"); rc=$?
  expect_code 0 "$rc" "listing pending questions: $out"
  assert_contains "$out" '"requestId":"req-q1"' "the question id is listed"
  assert_contains "$out" "Ship it?" "the question's content is listed"
  out=$(run_answer "$id" req-q1 '{"q1":"yes"}'); rc=$?
  expect_code 0 "$rc" "answering: $out"
  [ "$(t3_fake_calls t3_pending_request_respond | tail -1)" = "{\"threadId\":\"$thread\",\"requestId\":\"req-q1\",\"answers\":{\"q1\":\"yes\"}}" ] \
    || fail "the answer must reach t3_pending_request_respond, got '$(t3_fake_calls t3_pending_request_respond)'"
  fm_write_meta "$CTRL_STATE/tmuxtask.meta" "window=s:w" "kind=ship"
  out=$(run_answer tmuxtask); rc=$?
  expect_code 1 "$rc" "a non-T3 task has no pending requests to answer"
  pass "fm-t3-answer.sh: lists a T3 worker's pending questions and answers one by request id"
}

# A secondmate whose last T3 run failed still has a readable thread; recovery
# continues it there instead of archiving it and launching a second thread.
test_failed_t3_secondmate_is_resumed_in_place() {
  local thread=mcp:8f9a0b1c-3d4e-4f5a-8b6c-56789abcdef0 state out
  t3_case secondmate-failed failed
  t3_world "$(t3_thread_json "$thread" failed false)"
  state="$CASE_DIR/state"
  mkdir -p "$state"
  fm_write_meta "$state/smfail.meta" "window=fm-smfail" "kind=secondmate" "harness=claude" "backend=t3code" "t3_thread_id=$thread" "home=$CASE_DIR/sm-home"
  out=$(STATE="$state" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$CONFIG" FM_HOME="$CASE_DIR/home" bash -c '
. "$0/bin/fm-secondmate-liveness-lib.sh"
fm_secondmate_liveness_probe "$1" smfail poll
printf "probe=%s resume=%s kill=%s\n" "$FM_SM_LIVE_STATUS" "$FM_SM_LIVE_RESUME" "$FM_SM_LIVE_KILL"
fm_secondmate_liveness_relaunch "$1" smfail && echo relaunched=yes || echo relaunched=no
' "$ROOT" "$state/smfail.meta" 2>&1)
  assert_contains "$out" "probe=relaunchable resume=1 kill=0" "a failed T3 run is resumed in place, never killed: $out"
  assert_contains "$out" "relaunched=yes" "the resume succeeds: $out"
  [ "$(t3_dispatch_types)" = t3_thread_send ] || fail "recovery must only send a resume turn to the existing thread (no archive, no launch), got '$(t3_dispatch_types)'"
  [ "$(t3_request "$(t3_log_line_of 'r.tool === "t3_thread_send"')" 'r.arguments.threadId')" = "$thread" ] || fail "the resume turn goes to the recorded thread"
  assert_contains "$(t3_request "$(t3_log_line_of 'r.tool === "t3_thread_send"')" 'r.arguments.message')" \
    "Re-read your AGENTS.md and your home's config first" "the resumed conversation is told to re-read, as a fresh launch would"
  assert_grep "t3_thread_id=$thread" "$state/smfail.meta" "the endpoint record is unchanged"
  assert_grep relaunched "$state/.secondmate-relaunch-smfail" "the resume is recorded in the relaunch ledger"
  pass "secondmate liveness backend=t3code: a failed run is resumed on its own thread, never archived and replaced"
}

# A secondmate whose thread was archived while its run still drains is not
# proven closed: recovery leaves it in place instead of launching a second
# supervisor beside the draining one.
test_draining_archived_t3_secondmate_is_not_relaunched() {
  local thread=mcp:0b1c2d3e-5f6a-4b7c-8d9e-789abcdef012 state out
  t3_case secondmate-draining running
  t3_world "$(t3_thread_json "$thread" running true)"
  state="$CASE_DIR/state"
  mkdir -p "$state"
  fm_write_meta "$state/smdrain.meta" "window=fm-smdrain" "kind=secondmate" "harness=claude" "backend=t3code" "t3_thread_id=$thread" "home=$CASE_DIR/sm-home"
  out=$(STATE="$state" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$CONFIG" FM_HOME="$CASE_DIR/home" bash -c '
. "$0/bin/fm-secondmate-liveness-lib.sh"
fm_secondmate_liveness_probe "$1" smdrain poll
printf "probe=%s state=%s\n" "$FM_SM_LIVE_STATUS" "$FM_SM_LIVE_STATE"
' "$ROOT" "$state/smdrain.meta" 2>&1)
  assert_not_contains "$out" "probe=relaunchable" "an archived thread with an active run must not be relaunchable: $out"
  assert_contains "$out" "state=unreadable" "an archived thread with an active run reads unreadable: $out"
  [ -z "$(t3_dispatch_types)" ] || fail "probing a draining thread must dispatch nothing, got '$(t3_dispatch_types)'"
  pass "secondmate liveness backend=t3code: an archived thread whose run still drains is left in place, not replaced"
}

# A T3 secondmate whose thread reads missing (archived) re-proves the close
# through the idempotent kill before any replacement thread is launched; when
# that proof fails, the thread and its record stay and nothing is spawned.
test_t3_secondmate_missing_thread_reproves_close_before_replacement() {
  local thread=mcp:0b1c2d3e-5f6a-4b7c-8d9e-789abcdef012 root state out
  t3_case secondmate-missing completed
  t3_world "$(t3_thread_json "$thread" completed true)"
  root="$CASE_DIR/fake-root"
  mkdir -p "$root/bin"
  printf '#!/usr/bin/env bash\nprintf "SPAWN %%s\\n" "$*" >> "%s"\n' "$CASE_DIR/spawns" > "$root/bin/fm-spawn.sh"
  chmod +x "$root/bin/fm-spawn.sh"
  run_relaunch() {  # <state-dir> <js run between probe and relaunch>
    mkdir -p "$1"
    fm_write_meta "$1/smgone.meta" "window=fm-smgone" "kind=secondmate" "harness=claude" "backend=t3code" "t3_thread_id=$thread" "home=$CASE_DIR/sm-home"
    STATE="$1" FM_STATE_OVERRIDE="$1" FM_CONFIG_OVERRIDE="$CONFIG" FM_HOME="$CASE_DIR/home" FM_ROOT_OVERRIDE="$root" \
      WORLD="$T3_FAKE_WORLD" BETWEEN="$2" bash -c '
. "$0/bin/fm-secondmate-liveness-lib.sh"
fm_secondmate_liveness_probe "$1" smgone poll
printf "probe=%s kill=%s\n" "$FM_SM_LIVE_STATUS" "$FM_SM_LIVE_KILL"
node -e "const fs=require(\"fs\"); let w=JSON.parse(fs.readFileSync(process.env.WORLD,\"utf8\")); eval(process.env.BETWEEN); fs.writeFileSync(process.env.WORLD, JSON.stringify(w))"
fm_secondmate_liveness_relaunch "$1" smgone && echo relaunched=yes || echo "relaunched=no status=$FM_SM_LIVE_STATUS reason=$FM_SM_LIVE_REASON"
' "$ROOT" "$1/smgone.meta" 2>&1
  }
  out=$(run_relaunch "$CASE_DIR/state-ok" '')
  assert_contains "$out" "probe=relaunchable kill=1" "a missing T3 thread must re-prove its close before replacement: $out"
  assert_contains "$out" "relaunched=yes" "a proven archive lets the replacement launch: $out"
  assert_grep "SPAWN smgone --secondmate" "$CASE_DIR/spawns" "the guarded secondmate spawn runs after the proven close"
  : > "$CASE_DIR/spawns"
  out=$(run_relaunch "$CASE_DIR/state-fail" 'w.failTools = { t3_thread_read: { code: "unavailable", message: "read unavailable" } }')
  assert_contains "$out" "relaunched=no status=skipped reason=could not prove the old t3code endpoint $thread closed" "an unproved close must stop recovery: $out"
  [ ! -s "$CASE_DIR/spawns" ] || fail "no replacement may be spawned after an unproved close, got $(cat "$CASE_DIR/spawns")"
  assert_grep "t3_thread_id=$thread" "$CASE_DIR/state-fail/smgone.meta" "the endpoint record is kept"
  assert_grep failed "$CASE_DIR/state-fail/.secondmate-relaunch-smgone" "the refused attempt is recorded in the relaunch ledger"
  pass "secondmate liveness backend=t3code: a missing thread re-proves its archive before replacement, and an unproved close spawns nothing"
}

# The watcher accepts a fractional poll interval, so the T3 event wait does too.
test_fractional_poll_event_wait() {
  local state rec rc budget
  t3_case push-fractional running
  state="$CASE_DIR/state"; mkdir -p "$state"
  rec=$(t3_run '. "$0/bin/fm-transition-lib.sh"; fm_backend_t3code_wait_transition sess 0.5 "$1" thread-live' "$state" 2>&1); rc=$?
  expect_code 1 "$rc" "a fractional poll must run a full event wait, got '$rec'"
  # The call is sent what is left of the 500 ms, so a slow machine sends less.
  # Seconds sent as milliseconds would be 1 at most, and scaled twice 500000.
  budget=$(field_of_last_wait_call)
  { [ "$budget" -gt 100 ] && [ "$budget" -le 500 ]; } 2>/dev/null \
    || fail "the wait budget is the poll in milliseconds: expected 101 to 500, got '$budget'"
  t3_world_set 'w.threads["thread-live"].runtimeRequests = [{ id: "req-q1", kind: "user_input", status: "pending", questions: [] }]'
  rec=$(t3_run '. "$0/bin/fm-transition-lib.sh"; fm_backend_t3code_wait_transition sess 0.5 "$1" thread-live' "$state" 2>&1); rc=$?
  expect_code 0 "$rc" "a fractional poll must still escalate a pending request, got '$rec'"
  assert_contains "$rec" "thread-live"$'\t'"q:req-q1;a:0" "the pending question is reported under a fractional poll"
  pass "t3code push wait: a fractional poll interval runs the event wait with its budget in milliseconds"
}

field_of_last_wait_call() {
  node -e '
let last = null;
for (const line of require("fs").readFileSync(process.argv[1], "utf8").split("\n")) {
  if (!line) continue;
  const e = JSON.parse(line);
  if (e.tool === "t3_thread_wait") last = e.arguments;
}
process.stdout.write(String(last?.timeoutMs ?? ""));
' "$LOG"
}

# Two task records that resolve the same endpoint: the stale recheck removes
# the marker it is iterating, not the one the endpoint maps back to.
test_housekeeping_removes_the_iterated_stale_marker() {
  local state
  t3_case housekeeping-shared-endpoint running
  state="$CASE_DIR/state"; mkdir -p "$state"
  fm_write_meta "$state/aworker.meta" "window=fm-aworker" "backend=t3code" "t3_thread_id=thread-live" "harness=claude"
  fm_write_meta "$state/worker.meta" "window=fm-worker" "backend=t3code" "t3_thread_id=thread-live" "harness=claude"
  printf 1 > "$state/.subsuper-stale-worker"
  t3_run '
    . "$0/bin/fm-supervise-daemon.sh"
    _now() { printf 1000; }
    LOG="$1/daemon.log"
    FM_STATE_OVERRIDE=$1 FM_ESCALATE_BATCH_SECS=999999 FM_STALE_ESCALATE_SECS=5
    housekeeping "$1"
  ' "$state" || fail "housekeeping failed"
  assert_absent "$state/.subsuper-stale-worker" "a busy endpoint must clear the very marker being rechecked"
  pass "away housekeeping clears the stale marker it rechecked when two records share an endpoint"
}

if [ -n "${FM_TEST_ONLY:-}" ]; then
  "$FM_TEST_ONLY"
  exit
fi

test_native_restart_rearms_undelivered_stale_warning
test_housekeeping_preserves_unknown_stale_recheck
test_reported_unknown_stall_is_not_escalated_again_when_idle
test_t3_stale_watcher failed dead codex fresh
test_unreadable_thread_defers_like_busy
test_stale_classifier_resolves_t3_thread
test_t3_stale_watcher running absorb
test_t3_stale_watcher running absorb claude
test_t3_stale_watcher waiting absorb
test_t3_stale_watcher starting surface
test_t3_stale_watcher completed surface
test_t3_stale_watcher failed dead
test_t3_stale_watcher running surface codex '' hung
test_missing_credential_names_signin
test_revoked_credential_names_signin
test_capability_gate_refuses_control
test_project_ensure_matches_realpath_or_creates
test_model_selection_table
test_thread_create_and_turn_start_payloads
test_thread_create_uncertain_and_refused_outcomes
test_thread_for_home_zero_one_and_ambiguous
test_explicit_t3_selection_and_precedence
test_capture_renders_activity_and_status
test_send_key_mapping
test_send_text_submit_verdicts
test_lost_send_reply_is_unconfirmed_and_resend_is_idempotent
test_held_send_local_failure_stays_unconfirmed
test_lost_send_reply_to_secondmate_names_armed_correlation
test_status_table
test_push_wait_escalates_pending_question_once
test_answer_script_reads_and_answers_questions
test_failed_t3_secondmate_is_resumed_in_place
test_t3_secondmate_missing_thread_reproves_close_before_replacement
test_daemon_unconfirmed_digest_is_frozen_and_retried_verbatim
test_frozen_flush_keeps_the_next_generation_arrival
test_daemon_defers_digest_while_supervisor_waits_on_request
test_helper_through_symlinked_root_reaches_t3_and_kill_fails_closed
test_draining_archived_t3_secondmate_is_not_relaunched
test_kill_interrupts_then_archives_and_tolerates_gone
test_dispatcher_routes_and_validates_t3code_meta
test_harness_admission_and_typing_refusals
test_busy_classify_trusts_native_idle_and_busy
test_control_lib_tables
test_control_exit_refused_before_any_call
test_control_relaunch_refused_before_any_dispatch
test_fractional_poll_event_wait
test_housekeeping_removes_the_iterated_stale_marker
