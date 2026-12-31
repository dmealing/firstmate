#!/usr/bin/env bash
# tests/fm-session-record.test.sh - worker session id and account recording
# at spawn, relaunch, and delayed backfill (Claude, Pi, agy, Codex, others,
# local secondmates, PR metadata preservation, and opt-in fleet ledger).
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-backend.sh
. "$ROOT/bin/fm-backend.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$ROOT/bin/fm-wake-lib.sh"
# shellcheck source=bin/fm-pr-lib.sh
. "$ROOT/bin/fm-pr-lib.sh"
# shellcheck source=bin/fm-session-id-lib.sh
. "$ROOT/bin/fm-session-id-lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-session-record)

make_fakebin() {  # <dir> [pi-help-flags]
  local dir=$1 pi_flags=${2:---help --tui-mode <mode> --approve --session-id <id>} fakebin
  fakebin=$(fm_fakebin "$dir")
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
window_file="$(dirname "$0")/.spawn-window"
launch_log="$(dirname "$0")/.launch-log"
case "$*" in
  *"#{pane_current_path}"*) printf '%s\n' "${FM_FAKE_PANE_PATH:-}"; exit 0 ;;
  *"#{pane_current_command}"*) printf '%s\n' "${FM_FAKE_PANE_CMD:-bash}"; exit 0 ;;
  *"#{pane_tty}"*) printf '%s\n' ""; exit 0 ;;
  *"#{pane_pid}"*) printf '%s\n' ""; exit 0 ;;
esac
case "${1:-}" in
  display-message) printf 'firstmate\n' ;;
  list-windows) [ ! -s "$window_file" ] || cat "$window_file" ;;
  new-window)
    name=
    prev=
    for arg in "$@"; do
      [ "$prev" = -n ] && name=$arg
      prev=$arg
    done
    printf '%s\n' "$name" > "$window_file"
    ;;
  send-keys)
    printf '%s\n' "$*" >> "$launch_log"
    case "$*" in
      *" -l . '"*"'"*)
        staged=$(printf '%s' "$*" | sed -n "s/.* -l \. '\([^']*\)'.*/\1/p")
        [ -f "$staged" ] && cat "$staged" >> "$launch_log"
        ;;
    esac
    ;;
  load-buffer)
    shift
    while [ "$#" -gt 0 ]; do
      case "$1" in
        -b) shift 2 ;;
        *) cat "$1" >> "$launch_log"; printf '\n' >> "$launch_log"; shift ;;
      esac
    done
    ;;
  kill-window) : > "$window_file" ;;
esac
exit 0
SH
  chmod +x "$fakebin/tmux"
  cat > "$fakebin/pi" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = --help ]; then
  printf 'Pi 1.12.0\nOptions: %s\n' "$pi_flags"
fi
exit 0
SH
  chmod +x "$fakebin/pi"
  cp "$fakebin/pi" "$fakebin/pi-signed"
  chmod +x "$fakebin/pi-signed"
  fm_fake_exit0 "$fakebin" treehouse no-mistakes claude codex grok
  printf '%s\n' "$fakebin"
}

make_case() {  # <name> <harness> <ledger:on|off> [pi-help-flags]
  local dir="$TMP_ROOT/$1"
  HOME_DIR="$dir/home"
  PROJ_DIR="$dir/sample"
  TASK="$1-t1"
  WT_DIR="$dir/wt"
  mkdir -p "$HOME_DIR/data/$TASK" "$HOME_DIR/projects" "$HOME_DIR/state" "$HOME_DIR/config" "$HOME_DIR/user-home"
  printf '%s\n' "$2" > "$HOME_DIR/config/crew-harness"
  printf '%s\n' "$$" > "$HOME_DIR/state/.lock"
  touch "$HOME_DIR/state/.last-watcher-beat"
  [ "$3" = off ] || : > "$HOME_DIR/config/fleet-ledger"
  fm_git_worktree "$PROJ_DIR" "$WT_DIR" "fm/$TASK"
  cat > "$HOME_DIR/data/$TASK/brief.md" <<EOF
# Task
## Captain's intent
Verify session id recording for $TASK.

## Firstmate spec
Nothing to build.
EOF
  FAKEBIN=$(make_fakebin "$dir" "${4:---help --tui-mode <mode> --approve --session-id <id>}")
}

in_home() {
  env -u FM_TRACE_CONTEXT -u CLAUDE_CONFIG_DIR -u CODEX_HOME -u PI_CODING_AGENT_DIR \
    FM_ROOT_OVERRIDE='' FM_HOME="$HOME_DIR" \
    HOME="$HOME_DIR/user-home" \
    FM_STATE_OVERRIDE="$HOME_DIR/state" FM_DATA_OVERRIDE="$HOME_DIR/data" \
    FM_PROJECTS_OVERRIDE="$HOME_DIR/projects" FM_CONFIG_OVERRIDE="$HOME_DIR/config" \
    FM_SPAWN_NO_GUARD=1 FM_FAKE_PANE_PATH="$WT_DIR" TMUX="fake,1,0" \
    PATH="$FAKEBIN:$PATH" "$@"
}

create_agy_db() {  # <db-path>
  python3 - "$1" <<'PY'
import sqlite3, sys
conn = sqlite3.connect(sys.argv[1])
conn.execute("""
CREATE TABLE conversation_summaries (
  conversation_id TEXT PRIMARY KEY,
  workspace_uris TEXT NOT NULL,
  last_modified_time TEXT NOT NULL,
  last_user_input_time TEXT NOT NULL,
  non_top_level INTEGER NOT NULL DEFAULT 0,
  parent_conversation_id TEXT NOT NULL DEFAULT ''
)
""")
conn.commit()
conn.close()
PY
}

insert_agy_row() {  # <db> <cid> <wt> <iso-ts> [non-top-level] [parent]
  python3 - "$1" "$2" "$3" "$4" "${5:-0}" "${6:-}" <<'PY'
import json, sqlite3, sys
from pathlib import Path
db, cid, wt, ts, ntl, parent = sys.argv[1:7]
conn = sqlite3.connect(db)
conn.execute(
    "INSERT INTO conversation_summaries VALUES (?, ?, ?, ?, ?, ?)",
    (cid, json.dumps([Path(wt).as_uri()]), ts, ts, int(ntl), parent),
)
conn.commit()
conn.close()
PY
}

test_account_folder_sanitization() {
  assert_equals ".claude" "$(fm_session_account_folder_name "/home/alice/.claude")" "default claude folder"
  assert_equals ".claude-alt" "$(fm_session_account_folder_name "/home/alice/.claude-alt///")" "trimmed trailing slashes"
  assert_equals ".pi/agent" "$(fm_session_account_folder_name "/home/alice/.pi/agent")" "default pi folder preserves parent"
  assert_equals ".pi-work/agent" "$(fm_session_account_folder_name "/home/alice/.pi-work/agent")" "custom pi/agent preserves parent"
  assert_equals ".pi-local" "$(fm_session_account_folder_name "/home/alice/.pi-local")" "custom flat pi folder"
  assert_equals "antigravity-cli" "$(fm_session_account_folder_name "/home/alice/.gemini/antigravity-cli")" "agy folder name"
  assert_equals "not known" "$(fm_session_account_folder_name "user@example.com")" "email rejected"
  assert_equals "not known" "$(fm_session_account_folder_name "/home/alice/user@example.com")" "email folder rejected"
  assert_equals "not known" "$(fm_session_account_folder_name "/")" "root rejected"
  assert_equals "not known" "$(fm_session_account_folder_name "")" "empty rejected"
  assert_equals "not known" "$(fm_session_account_resolve claude '' '' t3code)" "t3code account is not known"
  assert_equals ".codex-team" "$(fm_session_account_resolve codex '' '' herdr '' '' CODEX_HOME=/home/alice/.codex-team)" "codex launch-env folder"
  assert_equals ".codex" "$(CODEX_HOME=/home/alice/.codex-team fm_session_account_resolve codex '' '' herdr)" "spawner-only CODEX_HOME never reaches the pane"
  assert_equals ".claude-work" "$(CLAUDE_CONFIG_DIR=/home/alice/.claude-work fm_session_account_resolve claude '' '' herdr '' '' CLAUDE_CONFIG_DIR=/home/alice/.claude-alt)" "forwarded claude store wins over launch-env"
  pass "account folder resolution keeps safe folder names and rejects emails, keys, and absolute paths"
}

test_claude_spawn_and_relaunch_record_session_and_ledger() {
  local out sid1 sid2 meta launch count_sessions
  make_case claude-life claude on
  mkdir -p "$HOME_DIR/user-home/.claude-work"
  out=$(in_home env CLAUDE_CONFIG_DIR="$HOME_DIR/user-home/.claude-work" \
    "$ROOT/bin/fm-spawn.sh" "$TASK" "$PROJ_DIR" --mode direct-PR --yolo off 2>&1) \
    || fail "claude spawn failed: $out"
  meta="$HOME_DIR/state/$TASK.meta"
  sid1=$(fm_meta_get "$meta" session_id)
  fm_session_id_valid "$sid1" || fail "claude spawn did not record valid session_id: '$sid1'"
  assert_equals ".claude-work" "$(fm_meta_get "$meta" session_account)" "claude session_account folder name"
  assert_not_contains "$(fm_meta_get "$meta" session_account)" "/" "session_account must not be an absolute path"
  launch=$(cat "$FAKEBIN/.launch-log")
  assert_contains "$launch" "claude --dangerously-skip-permissions" "claude launch kept expected prefix"
  assert_contains "$launch" "--session-id '$sid1'" "claude launch passed the recorded --session-id"

  # Attach a PR and verify relaunch creates a new session_id, preserves PR
  # metadata validity, and appends a second task.session while keeping the first.
  printf 'pr=https://github.com/acme/sample/pull/42\n' >> "$meta"
  fm_pr_metadata_identity_parse "$meta" || fail "PR metadata invalid before relaunch"
  : > "$FAKEBIN/.launch-log"
  out=$(in_home env CLAUDE_CONFIG_DIR="$HOME_DIR/user-home/.claude-work" \
    "$ROOT/bin/fm-spawn.sh" "$TASK" --relaunch --harness claude 2>&1) \
    || fail "claude relaunch failed: $out"
  sid2=$(fm_meta_get "$meta" session_id)
  fm_session_id_valid "$sid2" || fail "claude relaunch did not record valid session_id: '$sid2'"
  [ "$sid1" != "$sid2" ] || fail "claude relaunch reused old session_id '$sid1'"
  fm_pr_metadata_identity_parse "$meta" || fail "PR metadata invalid after relaunch"
  assert_equals "https://github.com/acme/sample/pull/42" "$FM_PR_META_URL" "PR URL preserved across relaunch"

  count_sessions=$(jq -s '[.[] | select(.event == "task.session")] | length' "$HOME_DIR/state/fleet-ledger.jsonl")
  assert_equals "2" "$count_sessions" "ledger must hold both start and restart task.session rows"
  assert_equals "$(cat <<EOF
["task.session","$TASK",false,"claude","$sid1",".claude-work"]
["task.session","$TASK",true,"claude","$sid2",".claude-work"]
EOF
)" "$(jq -c 'select(.event == "task.session") | [.event, .task, .relaunch, .harness, .session_id, .session_account]' "$HOME_DIR/state/fleet-ledger.jsonl")" \
    "task.session rows across start and restart"
  assert_equals "1" "$(jq -s '[.[] | select(.event == "task.dispatched")] | length' "$HOME_DIR/state/fleet-ledger.jsonl")" \
    "task.dispatched remains fresh-only"
  assert_absent "$HOME_DIR/state/.$TASK.session-pending" "claude with --session-id leaves no pending marker"
  pass "claude: fresh start and relaunch pass --session-id, record session_id/session_account, preserve PR validity, and append a new ledger line while keeping the old one"
}

test_pi_spawn_with_session_id_flag() {
  local out sid meta launch
  make_case pi-direct pi on
  mkdir -p "$HOME_DIR/user-home/.pi-local/agent"
  out=$(in_home "$ROOT/bin/fm-spawn.sh" "$TASK" "$PROJ_DIR" --mode local-only --yolo off \
    --launch-env PI_CODING_AGENT_DIR="$HOME_DIR/user-home/.pi-local/agent" 2>&1) \
    || fail "pi spawn failed: $out"
  meta="$HOME_DIR/state/$TASK.meta"
  sid=$(fm_meta_get "$meta" session_id)
  fm_session_id_valid "$sid" || fail "pi spawn did not record valid session_id: '$sid'"
  assert_equals ".pi-local/agent" "$(fm_meta_get "$meta" session_account)" "pi session_account folder name"
  launch=$(cat "$FAKEBIN/.launch-log")
  assert_contains "$launch" "--session-id '$sid'" "pi launch passed --session-id"
  assert_equals "[\"$sid\",\".pi-local/agent\"]" \
    "$(jq -c 'select(.event == "task.session") | [.session_id, .session_account]' "$HOME_DIR/state/fleet-ledger.jsonl")" \
    "pi ledger task.session"
  assert_absent "$HOME_DIR/state/.$TASK.session-pending" "pi with --session-id leaves no pending marker"
  pass "pi: passes --session-id when advertised and records session_id and session_account at start"
}

test_pi_legacy_lookup_and_ambiguity_refusal() {
  local out meta pi_root sdir proc_dir fake_pid=77123 now_iso s1 s2 got rc=0
  make_case pi-legacy pi off "--help --tui-mode <mode> --approve"
  pi_root="$HOME_DIR/user-home/.pi/agent"
  out=$(in_home "$ROOT/bin/fm-spawn.sh" "$TASK" "$PROJ_DIR" --mode local-only --yolo off 2>&1) \
    || fail "legacy pi spawn failed: $out"
  meta="$HOME_DIR/state/$TASK.meta"
  assert_equals "not known" "$(fm_meta_get "$meta" session_id)" "legacy pi starts with session_id=not known"
  assert_equals ".pi/agent" "$(fm_meta_get "$meta" session_account)" "legacy pi records session_account"
  assert_present "$HOME_DIR/state/.$TASK.session-pending" "legacy pi creates pending marker"

  sdir="$pi_root/sessions/--$(printf '%s' "$WT_DIR" | sed 's|^/||; s|/|-|g')--"
  mkdir -p "$sdir"
  now_iso=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
  s1="11111111-1111-4111-8111-111111111111"
  s2="22222222-2222-4222-8222-222222222222"
  printf '{"type":"session","version":3,"id":"%s","timestamp":"%s","cwd":"%s"}\n' "$s1" "$now_iso" "$WT_DIR" > "$sdir/a.jsonl"

  proc_dir="$TMP_ROOT/pi-proc"
  mkdir -p "$proc_dir/$fake_pid/fd"
  printf 'pi\n' > "$proc_dir/$fake_pid/comm"
  printf 'pi\0--tui-mode\0regular\0' > "$proc_dir/$fake_pid/cmdline"
  ln -s "$WT_DIR" "$proc_dir/$fake_pid/cwd"

  got=$(FM_PROC_ROOT_OVERRIDE="$proc_dir" \
    fm_session_lookup_pi "$pi_root" "$WT_DIR" "$(($(date +%s) - 5))" '' 0 "$fake_pid") \
    || fail "legacy pi lookup failed"
  assert_equals "$s1" "$got" "legacy pi lookup found unique session matching cwd and live pi process"

  # Adding a second matching session in the same window makes file-only lookup
  # ambiguous; it must refuse rather than guess the newest file.
  printf '{"type":"session","version":3,"id":"%s","timestamp":"%s","cwd":"%s"}\n' "$s2" "$now_iso" "$WT_DIR" > "$sdir/b.jsonl"
  FM_PROC_ROOT_OVERRIDE="$proc_dir" \
    fm_session_lookup_pi "$pi_root" "$WT_DIR" "$(($(date +%s) - 5))" '' 0 "$fake_pid" >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "ambiguous pi sessions must not guess newest file"

  # Holding an open fd to b.jsonl disambiguates by process.
  ln -s "$sdir/b.jsonl" "$proc_dir/$fake_pid/fd/9"
  got=$(FM_PROC_ROOT_OVERRIDE="$proc_dir" \
    fm_session_lookup_pi "$pi_root" "$WT_DIR" "$(($(date +%s) - 5))" '' 0 "$fake_pid") \
    || fail "process fd disambiguation for pi failed"
  assert_equals "$s2" "$got" "open fd disambiguates concurrent pi sessions"
  pass "pi fallback: matches by process and cwd, refuses ambiguous newest-file guesses, and disambiguates via open fd"
}

test_claude_raw_session_file_lookup() {
  local dir root wt1 wt2 got rc=0
  dir="$TMP_ROOT/claude-lookup"
  root="$dir/claude-root"
  wt1="$dir/wt1"
  wt2="$dir/wt2"
  mkdir -p "$root/sessions" "$wt1" "$wt2"
  printf '{"pid":4100,"sessionId":"aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa","cwd":"%s"}\n' "$wt2" > "$root/sessions/4100.json"
  printf '{"pid":4101,"sessionId":"bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb","cwd":"%s"}\n' "$wt1" > "$root/sessions/4101.json"

  got=$(fm_session_lookup_claude "$root" "$wt1" 4100 4101) \
    || fail "claude session lookup failed"
  assert_equals "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb" "$got" "claude lookup matched exact pid and cwd"

  fm_session_lookup_claude "$root" "$wt1" 4100 >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "claude lookup must reject wrong cwd"
  pass "claude fallback: reads sessions/<pid>.json matched by both pid and cwd"
}

test_raw_launch_account_override_records_not_known() {
  local out
  make_case raw-account claude on
  out=$(in_home "$ROOT/bin/fm-spawn.sh" "$TASK" "$PROJ_DIR" \
    "CLAUDE_CONFIG_DIR=$HOME_DIR/user-home/.claude-alt claude" --mode direct-PR --yolo off 2>&1) \
    || fail "raw claude spawn failed: $out"
  assert_equals "not known" "$(fm_meta_get "$HOME_DIR/state/$TASK.meta" session_account)" \
    "a raw command's own account folder must not be recorded as the default"
  assert_equals '"not known"' \
    "$(jq -c 'select(.event == "task.session") | .session_account' "$HOME_DIR/state/fleet-ledger.jsonl")" \
    "raw launch ledger account"
  pass "raw launch: a command that sets the account folder records session_account=not known"
}

test_failed_launch_gate_still_records_session() {
  local out
  make_case gate-fail rovo on
  fm_fake_exit0 "$FAKEBIN" rovo
  out=$(in_home env FM_ROVO_READY_POLLS=1 FM_ROVO_POLL_INTERVAL=0 \
    "$ROOT/bin/fm-spawn.sh" "$TASK" "$PROJ_DIR" --mode direct-PR --yolo off 2>&1) \
    && fail "rovo spawn without a ready signal should fail: $out"
  assert_equals "[\"$TASK\",\"rovo\",\"not known\"]" \
    "$(jq -c 'select(.event == "task.session") | [.task, .harness, .session_id]' "$HOME_DIR/state/fleet-ledger.jsonl")" \
    "a launched worker is recorded once even when the spawn then fails: $out"
  pass "a spawn that fails after launch still appends task.session"
}

test_agy_process_fd_db_and_periodic_backfill() {
  local dir agy_dir proc_dir fake_pid=88442 now_epoch now_iso cid1 cid2 got rc=0 meta out
  make_case agy-backfill agy on
  dir="$TMP_ROOT/agy-backfill"
  agy_dir="$HOME_DIR/user-home/.gemini/antigravity-cli"
  mkdir -p "$agy_dir/presence" "$agy_dir/conversations"
  create_agy_db "$agy_dir/conversation_summaries.db"

  now_epoch=$(date +%s)
  now_iso=$(date -u '+%Y-%m-%d %H:%M:%S.000+00:00')
  cid1="33333333-3333-4333-8333-333333333333"
  cid2="44444444-4444-4444-8444-444444444444"

  # Two rows for the same worktree -> DB-only lookup must refuse (never guess newest).
  insert_agy_row "$agy_dir/conversation_summaries.db" "$cid1" "$WT_DIR" "$now_iso" 0 ""
  insert_agy_row "$agy_dir/conversation_summaries.db" "$cid2" "$WT_DIR" "$now_iso" 0 ""
  fm_session_lookup_agy "$agy_dir" "$WT_DIR" "$((now_epoch - 5))" '' 1 >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "agy DB lookup must refuse when two conversations match the same worktree"

  # Process + fd + cwd match disambiguates even when two DB rows exist.
  proc_dir="$dir/proc"
  mkdir -p "$proc_dir/$fake_pid/fd"
  printf 'agy\n' > "$proc_dir/$fake_pid/comm"
  printf '/usr/local/bin/agy\0--prompt-interactive\0' > "$proc_dir/$fake_pid/cmdline"
  ln -s "$WT_DIR" "$proc_dir/$fake_pid/cwd"
  : > "$agy_dir/presence/$cid2.lock"
  ln -s "$agy_dir/presence/$cid2.lock" "$proc_dir/$fake_pid/fd/7"

  got=$(FM_PROC_ROOT_OVERRIDE="$proc_dir" \
    fm_session_lookup_agy "$agy_dir" "$WT_DIR" "$((now_epoch - 5))" '' 0 "$fake_pid") \
    || fail "agy process+fd lookup failed"
  assert_equals "$cid2" "$got" "agy process+fd lookup resolved exact conversation id"

  # Now test delayed backfill triggered by fm-fleet-ledger.sh capture (watcher
  # backstop) with PR already attached to meta.
  meta="$HOME_DIR/state/$TASK.meta"
  cat > "$meta" <<EOF
window=firstmate:fm-$TASK
endpoint_task_id=$TASK
worktree=$WT_DIR
project=$PROJ_DIR
harness=agy
kind=ship
mode=direct-PR
yolo=off
model=default
effort=default
spawn_gen=s${now_epoch}.100.1
session_id=not known
session_account=antigravity-cli
pr=https://github.com/acme/sample/pull/99
EOF
  # Simulate on-spawn before DB has the unique row (empty DB first).
  rm -f "$agy_dir/conversation_summaries.db"
  create_agy_db "$agy_dir/conversation_summaries.db"
  out=$(in_home \
    "$ROOT/bin/fm-session-record.sh" on-spawn "$TASK" 2>&1) || fail "agy on-spawn failed: $out"
  assert_equals "not known" "$(fm_meta_get "$meta" session_id)" "meta starts not known while agy is still starting"
  assert_present "$HOME_DIR/state/.$TASK.session-pending" "pending marker created for delayed agy lookup"
  assert_equals "1" "$(jq -s '[.[] | select(.event == "task.session" and .session_id == "not known")] | length' "$HOME_DIR/state/fleet-ledger.jsonl")" \
    "initial task.session recorded before discovery"

  # Seconds later agy writes its unique conversation row; fm-fleet-ledger.sh
  # capture runs on the watcher poll and backfills both meta and ledger.
  insert_agy_row "$agy_dir/conversation_summaries.db" "$cid1" "$WT_DIR" "$now_iso" 0 ""
  # Also add a subagent row (non_top_level=1) to prove subagents are ignored.
  insert_agy_row "$agy_dir/conversation_summaries.db" "sub-999" "$WT_DIR" "$now_iso" 1 "$cid1"
  out=$(in_home env FM_FAKE_PANE_CMD=agy \
    "$ROOT/bin/fm-fleet-ledger.sh" capture 2>&1) || fail "ledger capture backfill failed: $out"
  assert_equals "$cid1" "$(fm_meta_get "$meta" session_id)" "backfill updated meta session_id"
  assert_absent "$HOME_DIR/state/.$TASK.session-pending" "backfill cleared pending marker"
  fm_pr_metadata_identity_parse "$meta" || fail "backfill broke PR metadata validity"
  assert_equals "https://github.com/acme/sample/pull/99" "$FM_PR_META_URL" "PR URL stayed valid after backfill"
  assert_equals "1" "$(jq -s --arg cid "$cid1" '[.[] | select(.event == "task.session" and .session_id == $cid and .session_account == "antigravity-cli")] | length' "$HOME_DIR/state/fleet-ledger.jsonl")" \
    "backfill appended resolved task.session to ledger"
  pass "agy: process+fd disambiguates, DB fallback refuses ambiguity, ignores subagents, and ledger capture backfills meta + ledger while keeping PR validity"
}

test_home_summary_backfills_without_fleet_ledger() {
  local agy_dir now_epoch now_iso cid meta out
  make_case agy-no-ledger agy off
  agy_dir="$HOME_DIR/user-home/.gemini/antigravity-cli"
  mkdir -p "$agy_dir"
  create_agy_db "$agy_dir/conversation_summaries.db"
  now_epoch=$(date +%s)
  now_iso=$(date -u '+%Y-%m-%d %H:%M:%S.000+00:00')
  cid="55555555-5555-4555-8555-555555555555"
  meta="$HOME_DIR/state/$TASK.meta"
  cat > "$meta" <<EOF
window=firstmate:fm-$TASK
endpoint_task_id=$TASK
worktree=$WT_DIR
project=$PROJ_DIR
harness=agy
kind=ship
mode=local-only
yolo=off
model=default
effort=default
spawn_gen=s${now_epoch}.200.2
session_id=not known
session_account=antigravity-cli
EOF
  printf 'spawn_gen=s%s.200.2\nrelaunch=0\n' "$now_epoch" > "$HOME_DIR/state/.$TASK.session-pending"
  insert_agy_row "$agy_dir/conversation_summaries.db" "$cid" "$WT_DIR" "$now_iso" 0 ""

  out=$(in_home env FM_FAKE_PANE_CMD=agy \
    "$ROOT/bin/fm-home-summary-refresh.sh" --best-effort 2>&1) || fail "home-summary-refresh failed: $out"
  assert_equals "$cid" "$(fm_meta_get "$meta" session_id)" "home-summary-refresh backfilled session_id even with fleet-ledger off"
  assert_absent "$HOME_DIR/state/.$TASK.session-pending" "pending marker removed"
  assert_absent "$HOME_DIR/state/fleet-ledger.jsonl" "ledger stayed off when config/fleet-ledger is absent"
  pass "home-summary-refresh backfills delayed session_id even when config/fleet-ledger is off"
}

test_codex_and_other_tools_record_not_known() {
  local out meta
  make_case codex-unk codex on
  mkdir -p "$HOME_DIR/user-home/.codex-alt"
  out=$(in_home "$ROOT/bin/fm-spawn.sh" "$TASK" "$PROJ_DIR" --mode local-only --yolo off \
    --launch-env CODEX_HOME="$HOME_DIR/user-home/.codex-alt" 2>&1) \
    || fail "codex spawn failed: $out"
  meta="$HOME_DIR/state/$TASK.meta"
  assert_equals "not known" "$(fm_meta_get "$meta" session_id)" "codex session_id is not known"
  assert_equals ".codex-alt" "$(fm_meta_get "$meta" session_account)" "codex session_account is folder name"
  assert_absent "$HOME_DIR/state/.$TASK.session-pending" "codex creates no pending marker"
  assert_equals '["not known",".codex-alt"]' \
    "$(jq -c 'select(.event == "task.session") | [.session_id, .session_account]' "$HOME_DIR/state/fleet-ledger.jsonl")" \
    "codex ledger task.session"

  make_case grok-unk grok on
  out=$(in_home "$ROOT/bin/fm-spawn.sh" "$TASK" "$PROJ_DIR" --mode local-only --yolo off 2>&1) \
    || fail "grok spawn failed: $out"
  meta="$HOME_DIR/state/$TASK.meta"
  assert_equals "not known" "$(fm_meta_get "$meta" session_id)" "grok session_id is not known"
  assert_equals ".grok" "$(fm_meta_get "$meta" session_account)" "grok session_account is folder name"
  assert_absent "$HOME_DIR/state/.$TASK.session-pending" "grok creates no pending marker"
  pass "codex and other uncovered harnesses record session_id=not known and safe session_account"
}

test_teardown_runs_final_backfill_and_cleans_pending() {
  local agy_dir now_epoch now_iso cid meta out
  make_case agy-teardown agy on
  agy_dir="$HOME_DIR/user-home/.gemini/antigravity-cli"
  mkdir -p "$agy_dir"
  create_agy_db "$agy_dir/conversation_summaries.db"
  now_epoch=$(date +%s)
  now_iso=$(date -u '+%Y-%m-%d %H:%M:%S.000+00:00')
  cid="66666666-6666-4666-8666-666666666666"
  meta="$HOME_DIR/state/$TASK.meta"
  cat > "$meta" <<EOF
window=firstmate:fm-$TASK
endpoint_task_id=$TASK
worktree=$WT_DIR
project=$PROJ_DIR
harness=agy
kind=ship
mode=local-only
yolo=off
branch=fm/$TASK
model=default
effort=default
spawn_gen=s${now_epoch}.300.3
session_id=not known
session_account=antigravity-cli
EOF
  printf 'spawn_gen=s%s.300.3\nrelaunch=0\n' "$now_epoch" > "$HOME_DIR/state/.$TASK.session-pending"
  insert_agy_row "$agy_dir/conversation_summaries.db" "$cid" "$WT_DIR" "$now_iso" 0 ""

  out=$(timeout 30 env -u FM_TRACE_CONTEXT -u CLAUDE_CONFIG_DIR -u CODEX_HOME -u PI_CODING_AGENT_DIR \
    FM_ROOT_OVERRIDE='' FM_HOME="$HOME_DIR" HOME="$HOME_DIR/user-home" \
    FM_STATE_OVERRIDE="$HOME_DIR/state" FM_DATA_OVERRIDE="$HOME_DIR/data" \
    FM_PROJECTS_OVERRIDE="$HOME_DIR/projects" FM_CONFIG_OVERRIDE="$HOME_DIR/config" \
    FM_SPAWN_NO_GUARD=1 FM_FAKE_PANE_PATH="$WT_DIR" TMUX="fake,1,0" \
    PATH="$FAKEBIN:$PATH" \
    "$ROOT/bin/fm-teardown.sh" "$TASK" --force 2>&1) || fail "teardown failed or hung: $out"
  assert_absent "$HOME_DIR/state/.$TASK.session-pending" "teardown removed pending marker"
  assert_equals "$(cat <<EOF
["task.session","$cid","antigravity-cli"]
["task.cleaned_up",null,null]
EOF
)" "$(jq -c '[.event, (.session_id // null), (.session_account // null)]' "$HOME_DIR/state/fleet-ledger.jsonl")" \
    "teardown recorded final agy session_id before task.cleaned_up"
  pass "teardown runs final backfill under its held meta lock without deadlocking and removes pending marker"
}

test_bounded_lock_wait_does_not_hang() {
  local agy_dir now_epoch now_iso cid meta lock out
  make_case bounded-lock agy off
  agy_dir="$HOME_DIR/user-home/.gemini/antigravity-cli"
  mkdir -p "$agy_dir"
  create_agy_db "$agy_dir/conversation_summaries.db"
  now_epoch=$(date +%s)
  now_iso=$(date -u '+%Y-%m-%d %H:%M:%S.000+00:00')
  cid="77777777-7777-4777-8777-777777777777"
  meta="$HOME_DIR/state/$TASK.meta"
  cat > "$meta" <<EOF
window=firstmate:fm-$TASK
endpoint_task_id=$TASK
worktree=$WT_DIR
project=$PROJ_DIR
harness=agy
kind=ship
mode=local-only
yolo=off
model=default
effort=default
spawn_gen=s${now_epoch}.400.4
session_id=not known
session_account=antigravity-cli
EOF
  printf 'spawn_gen=s%s.400.4\nrelaunch=0\n' "$now_epoch" > "$HOME_DIR/state/.$TASK.session-pending"
  insert_agy_row "$agy_dir/conversation_summaries.db" "$cid" "$WT_DIR" "$now_iso" 0 ""
  # Hold the meta lock with this live shell's pid so backfill hits the bound.
  lock=$(fm_meta_lock_path "$meta")
  mkdir -p "$lock"
  printf '%s\n' "$$" > "$lock/pid"
  out=$(timeout 15 env -u FM_TRACE_CONTEXT FM_ROOT_OVERRIDE='' FM_HOME="$HOME_DIR" \
    HOME="$HOME_DIR/user-home" FM_STATE_OVERRIDE="$HOME_DIR/state" \
    FM_DATA_OVERRIDE="$HOME_DIR/data" FM_PROJECTS_OVERRIDE="$HOME_DIR/projects" \
    FM_CONFIG_OVERRIDE="$HOME_DIR/config" FM_FAKE_PANE_PATH="$WT_DIR" \
    FM_FAKE_PANE_CMD=agy TMUX="fake,1,0" \
    PATH="$FAKEBIN:$PATH" \
    "$ROOT/bin/fm-session-record.sh" backfill "$TASK" 2>&1) || fail "bounded backfill failed or hung: $out"
  rm -rf "$lock"
  assert_equals "not known" "$(fm_meta_get "$meta" session_id)" "meta untouched while lock held"
  assert_present "$HOME_DIR/state/.$TASK.session-pending" "lock timeout keeps the pending marker for a later backfill"
  pass "backfill bounds meta-lock waits instead of hanging when another caller holds the lock"
}

test_local_secondmate_covered_by_same_spawn_path() {
  local sm out meta sid
  make_case sm-claude claude on
  sm="$TMP_ROOT/sm-claude/mate-home"
  mkdir -p "$sm/state" "$sm/data" "$sm/config" "$sm/projects" "$sm/bin" "$HOME_DIR/data/mate1"
  printf '%s\n' "mate1" > "$sm/.fm-secondmate-home"
  printf '# Firstmate\n' > "$sm/AGENTS.md"
  printf 'charter for mate1\n' > "$sm/data/charter.md"
  printf '%s\n' 'projects/' 'state/' 'data/' 'config/' '.no-mistakes/' > "$sm/.gitignore"
  git -C "$sm" init -q -b main
  cat > "$HOME_DIR/data/secondmates.md" <<EOF
- mate1 - Test mate (home: $sm; scope: test scope; projects: sample; added 2026-12-31)
EOF
  cat > "$HOME_DIR/data/mate1/brief.md" <<'EOF'
# Secondmate charter
Test charter.
EOF
  out=$(in_home env FM_FAKE_PANE_PATH="$sm" "$ROOT/bin/fm-spawn.sh" mate1 "$sm" --secondmate 2>&1) \
    || fail "local secondmate spawn failed: $out"
  meta="$HOME_DIR/state/mate1.meta"
  sid=$(fm_meta_get "$meta" session_id)
  fm_session_id_valid "$sid" || fail "local secondmate did not get valid session_id: '$sid'"
  assert_equals ".claude" "$(fm_meta_get "$meta" session_account)" "local secondmate session_account"
  assert_equals "[\"task.session\",\"mate1\",\"secondmate\",\"$sid\",\".claude\"]" \
    "$(jq -c 'select(.event == "task.session") | [.event, .task, .kind, .session_id, .session_account]' "$HOME_DIR/state/fleet-ledger.jsonl")" \
    "local secondmate task.session ledger record"
  pass "local secondmate uses the same spawn path and records session_id and session_account"
}

test_herdr_backfill_loads_adapter_and_writes_once() {
  local meta sid="99999999-9999-4999-8999-999999999999" other="88888888-8888-4888-8888-888888888888"
  local pi_sid="abababab-abab-4bab-8bab-abababababab" real_ps
  make_case herdr-adapter claude on
  meta="$HOME_DIR/state/$TASK.meta"
  real_ps=$(command -v ps)
  cat > "$FAKEBIN/ps" <<SH
#!/usr/bin/env bash
[ "\$*" != "-eo pid=,ppid=,pgid=" ] || { printf '4200 1 4200\n4201 4200 4201\n'; exit 0; }
exec "$real_ps" "\$@"
SH
  cat > "$FAKEBIN/herdr" <<SH
#!/usr/bin/env bash
case "\$1 \$2" in
  "pane process-info")
    [ -z "\${FM_FAKE_RACE_META:-}" ] || sed -i.bak 's/^session_id=.*/session_id=$other/' "\$FM_FAKE_RACE_META"
    printf '{"result":{"process_info":{"shell_pid":4200,"foreground_process_group_id":4201}}}\n' ;;
  "agent get")
    printf '{"result":{"agent":{"agent":"pi","agent_session":{"kind":"id","value":"$pi_sid"}}}}\n' ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$FAKEBIN/ps" "$FAKEBIN/herdr"
  mkdir -p "$HOME_DIR/user-home/.claude/sessions"
  printf '{"pid":4201,"sessionId":"%s","cwd":"%s"}\n' "$sid" "$WT_DIR" > "$HOME_DIR/user-home/.claude/sessions/4201.json"
  write_herdr_pending() {  # <harness>
    printf '%s\n' "window=default:w1:p1" "backend=herdr" "worktree=$WT_DIR" "project=$PROJ_DIR" \
      "harness=$1" "kind=ship" "spawn_gen=s1.1.1" "session_id=not known" > "$meta"
    printf 'spawn_gen=s1.1.1\nrelaunch=0\n' > "$HOME_DIR/state/.$TASK.session-pending"
  }

  write_herdr_pending claude
  in_home "$ROOT/bin/fm-session-record.sh" backfill "$TASK" || fail "herdr claude backfill failed"
  assert_equals "$sid" "$(fm_meta_get "$meta" session_id)" "herdr process lookup resolved the claude session"

  write_herdr_pending pi
  in_home "$ROOT/bin/fm-session-record.sh" backfill "$TASK" || fail "herdr pi backfill failed"
  assert_equals "$pi_sid" "$(fm_meta_get "$meta" session_id)" "herdr pane registration resolved the pi session"

  : > "$HOME_DIR/state/fleet-ledger.jsonl"
  write_herdr_pending claude
  in_home env FM_FAKE_RACE_META="$meta" "$ROOT/bin/fm-session-record.sh" backfill "$TASK" \
    || fail "herdr racing backfill failed"
  assert_equals "$other" "$(fm_meta_get "$meta" session_id)" "the first writer's session id is kept"
  [ ! -s "$HOME_DIR/state/fleet-ledger.jsonl" ] || fail "a losing backfill appended a second task.session row"
  pass "backfill loads the herdr adapter itself and records a resolved session id only once"
}

test_relaunch_records_pending_previous_session() {
  local out sdir s1="12121212-1212-4212-8212-121212121212"
  make_case pi-relaunch pi on "--help --tui-mode <mode> --approve"
  out=$(in_home "$ROOT/bin/fm-spawn.sh" "$TASK" "$PROJ_DIR" --mode local-only --yolo off 2>&1) \
    || fail "pi spawn failed: $out"
  sdir="$HOME_DIR/user-home/.pi/agent/sessions/--$(printf '%s' "$WT_DIR" | sed 's|^/||; s|/|-|g')--"
  mkdir -p "$sdir"
  printf '{"type":"session","version":3,"id":"%s","timestamp":"%s","cwd":"%s"}\n' \
    "$s1" "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$WT_DIR" > "$sdir/a.jsonl"
  out=$(in_home "$ROOT/bin/fm-spawn.sh" "$TASK" --relaunch --harness pi 2>&1) \
    || fail "pi relaunch failed: $out"
  assert_equals "1" "$(jq -s --arg sid "$s1" '[.[] | select(.event == "task.session" and .session_id == $sid and .relaunch == false)] | length' "$HOME_DIR/state/fleet-ledger.jsonl")" \
    "relaunch recorded the previous incarnation's session id before replacing its record"
  pass "relaunch runs a final lookup for the previous incarnation"
}

test_account_folder_sanitization
test_herdr_backfill_loads_adapter_and_writes_once
test_relaunch_records_pending_previous_session
test_claude_spawn_and_relaunch_record_session_and_ledger
test_pi_spawn_with_session_id_flag
test_pi_legacy_lookup_and_ambiguity_refusal
test_claude_raw_session_file_lookup
test_raw_launch_account_override_records_not_known
test_failed_launch_gate_still_records_session
test_agy_process_fd_db_and_periodic_backfill
test_home_summary_backfills_without_fleet_ledger
test_codex_and_other_tools_record_not_known
test_teardown_runs_final_backfill_and_cleans_pending
test_bounded_lock_wait_does_not_hang
test_local_secondmate_covered_by_same_spawn_path
