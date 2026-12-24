#!/usr/bin/env bash
# tests/t3code-backend-helpers.sh - shared fixtures for the T3 Code backend
# suites, tests/fm-backend-t3code.test.sh, tests/fm-backend-t3code-spawn.test.sh,
# and tests/fm-backend-t3code-teardown.test.sh.
# The fake is tests/t3-fake-server.mjs, an Orchestrator V2 `/mcp` server on
# 127.0.0.1:0 answering from a per-case world.json and logging every request;
# each case's config/t3code-token is a credential for it, so no test ever
# reads ~/.t3 or reaches a live server.
# shellcheck disable=SC2016  # $1/$2 inside single quotes belong to the bash -c snippet t3_run forwards.
# shellcheck disable=SC2034  # The case variables are read by the suites that source this file.

# A fleet pane already carries GIT_CONFIG core.hooksPath. These cases set the
# Git config they assert on themselves, so drop the inherited one before any git command.
unset GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0 GIT_CONFIG_PARAMETERS

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=tests/t3-fake-lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/t3-fake-lib.sh"
. "$ROOT/bin/fm-watch-key-lib.sh"

command -v node >/dev/null 2>&1 || { echo "skip: node absent"; exit 0; }

TMP_ROOT=$(fm_test_tmproot fm-backend-t3code-tests)
FAKEBIN=$(fm_fakebin "$TMP_ROOT")
# Lifecycle cases install their own recording stub before this dependency stub.
fm_fake_exit0 "$FAKEBIN" treehouse
export PATH="$FAKEBIN:$PATH"
t3_fake_start "$TMP_ROOT/server"
# Every spawn asks lsof which process listens on the fake server's port, and lsof
# answers by scanning every process on the machine. That one question is answered
# here with the pid this suite started; every other call reaches the real lsof.
if T3_REAL_LSOF=$(command -v lsof); then
  cat > "$FAKEBIN/lsof" <<SH
#!/usr/bin/env bash
[ "\$*" != "-nP -iTCP:${T3_FAKE_URL##*:} -sTCP:LISTEN -t" ] || { printf '%s\n' $T3_FAKE_PID; exit 0; }
exec "$T3_REAL_LSOF" "\$@"
SH
  chmod +x "$FAKEBIN/lsof"
fi
WATCH_PID=
PROVIDER_PID=
# fm-spawn.sh creates each task's /tmp/fm-<id> outside TMP_ROOT, so every id a
# case spawns is recorded (t3_task_id) and its directory removed on exit.
T3_TASK_IDS="$TMP_ROOT/task-ids"
cleanup() {
  local pid id
  for pid in "$WATCH_PID" "$PROVIDER_PID"; do
    [ -n "$pid" ] || continue
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  done
  if [ -f "$T3_TASK_IDS" ]; then
    while IFS= read -r id; do
      [ -z "$id" ] || rm -rf "/tmp/fm-$id"
    done < "$T3_TASK_IDS"
  fi
  t3_fake_stop
  fm_test_cleanup
}
trap cleanup EXIT
t3_task_id() {  # <id>
  printf '%s\n' "$1" >> "$T3_TASK_IDS"
}
# Concurrent runs of this suite share /tmp, so every case id carries this
# run's tag; the EXIT cleanup then removes only directories this run created.
T3_RUN=$(printf '%05x%04x' "$(( $$ % 1048576 ))" "$RANDOM")
t3_uid() {  # <base> -> <base><run-tag>, recorded for cleanup
  t3_task_id "$1$T3_RUN"
  printf '%s' "$1$T3_RUN"
}
# A claude spawn writes workspace trust into the launching user's own store
# (${CLAUDE_CONFIG_DIR:-$HOME}), so both are pinned to a throwaway home.
SPAWN_HOME="$TMP_ROOT/user-home"
mkdir -p "$SPAWN_HOME"

# t3_case <name> [thread-status] -> sets CASE_DIR, CONFIG, LOG, REPO
# The default world has one project rooted at $REPO with a Claude default
# model, one thread `thread-live` in the given V2 status, and a credential.
t3_case() {
  local name=$1 status=${2:-completed}
  CASE_DIR="$TMP_ROOT/$name"
  CONFIG="$CASE_DIR/config"
  REPO="$CASE_DIR/repo"
  mkdir -p "$CONFIG" "$REPO"
  t3_fake_case "$CASE_DIR"
  LOG=$T3_FAKE_LOG
  t3_world "$(t3_thread_json thread-live "$status" false)"
  t3_fake_credential "$CONFIG/t3code-token"
}

t3_thread_json() {  # <id> <status> <archived true|false>
  local id=$1 status=$2 archived=$3 run=null
  case "$status" in
    idle) ;;
    preparing|queued|starting|running|waiting) run='"run-1"' ;;
  esac
  printf '{"threadId":"%s","projectId":"proj-1","status":"%s","activeRunId":%s,"archived":%s,"worktreePath":null,"pendingRequestCount":0,"providerInstanceId":"claudeAgent","runtimeMode":"full-access","parentThreadId":null,"items":[{"type":"user_message","status":"completed","text":"do the thing"},{"type":"assistant_message","status":"completed","text":"done"}],"runs":[{"runId":"run-1","status":"%s","requestedAt":"2026-09-14T00:00:00.000Z","startedAt":"2026-09-14T00:00:00.000Z","completedAt":null}]}' \
    "$id" "$status" "$run" "$archived" "$status"
}

# t3_world <thread-json...>: a fresh world (each thread keyed by its id) that
# keeps the case's accepted credentials.
t3_world() {
  FM_T3_THREADS="[$(IFS=,; printf '%s' "$*")]" FM_T3_REPO="$REPO" t3_fake_set '
w = { tokens: w.tokens || [],
  projects: [{ id: "proj-1", title: "repo", workspaceRoot: process.env.FM_T3_REPO, deletedAt: null,
    defaultModelSelection: { instanceId: "claudeAgent", model: "claude-sonnet-5" } }],
  threads: Object.fromEntries(JSON.parse(process.env.FM_T3_THREADS).map((t) => [t.threadId, t])) };'
}

t3_world_set() {  # <js-mutation over `w`>
  t3_fake_set "$1"
}

# t3_down_config: a config dir whose credential names an unreachable server.
t3_down_config() {
  local dir="$CASE_DIR/config-down"
  t3_fake_credential "$dir/t3code-token" env-fake-1 "" 600 http://127.0.0.1:9
  printf '%s' "$dir"
}

# t3_unknown <status>: leave the busy state unknown for a thread in <status>:
# a failed run reads unknown on its own; any other thread's read fails.
t3_unknown() {
  if [ "$1" = failed ]; then
    t3_world_set 'w.failTools = {}'
  else
    t3_world_set 'w.failTools = { t3_thread_read: { code: "unavailable", message: "read unavailable" } }'
  fi
}

make_treehouse_fakebin() {  # <dir> -> echoes fakebin dir
  local fb="$1/fakebin"
  mkdir -p "$fb"
  cat > "$fb/treehouse" <<'SH'
#!/usr/bin/env bash
set -u
printf '{"tool":"treehouse","args":"%s","cwd":"%s"}\n' "$*" "$PWD" >> "${FM_T3_TREEHOUSE_LOG:?}"
case "${1:-}" in
  get)
    # FM_T3_TREEHOUSE_GET_WORLD changes the fake T3 world while the slot is
    # leased, the moment a real T3 could restart.
    if [ -n "${FM_T3_TREEHOUSE_GET_WORLD:-}" ]; then
      node -e 'const fs = require("fs"); let w = JSON.parse(fs.readFileSync(process.argv[1], "utf8")); eval(process.argv[2]); fs.writeFileSync(process.argv[1], JSON.stringify(w))' \
        "${T3_FAKE_WORLD:?}" "$FM_T3_TREEHOUSE_GET_WORLD"
    fi
    printf '%s\n' "${FM_T3_TREEHOUSE_WT:?}"
    ;;
esac
exit 0
SH
  chmod +x "$fb/treehouse"
  printf '%s\n' "$fb"
}

neutral_fm_root() {  # <dir> -> echoes a minimal root with a quiet guard
  local root="$1/root"
  mkdir -p "$root/bin"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$root/bin/fm-guard.sh"
  chmod +x "$root/bin/fm-guard.sh"
  printf '%s\n' "$root"
}

write_spawn_brief() {  # <data-dir> <id>
  cat > "$1/$2/brief.md" <<'EOF'
# Task
## Captain's intent
Exercise T3 dispatch.

## Firstmate spec
Verify the T3 lifecycle behavior under test.
EOF
}

t3_log_line_of() {  # <js predicate over r> -> 1-based line number of the first match
  node -e '
const lines = require("fs").readFileSync(process.argv[1], "utf8").trim().split("\n").filter(Boolean).map((l) => JSON.parse(l));
const i = lines.findIndex((r) => eval(process.argv[2]));
process.stdout.write(String(i + 1));
' "$LOG" "$1"
}

t3_run() {  # <bash snippet run after sourcing fm-backend.sh with t3code loaded> [positional args...]
  local snippet=$1
  shift
  FM_CONFIG_OVERRIDE="$CONFIG" FM_STATE_OVERRIDE="${FM_STATE_OVERRIDE:-$CASE_DIR/state}" \
    bash -c '. "$0/bin/fm-backend.sh"; fm_backend_source t3code || exit 1; '"$snippet" "$ROOT" "$@"
}

t3_request() {  # <line-number> <js expression over `r`>
  sed -n "${1}p" "$LOG" | node -e '
const r = JSON.parse(require("fs").readFileSync(0, "utf8"));
const v = eval(process.argv[1]);
process.stdout.write(typeof v === "string" ? v : String(JSON.stringify(v)));
' "$2"
}

# t3_dispatch_types: the mutating T3 tool calls in order (a dropped call ends
# in `!`).
t3_dispatch_types() {
  t3_fake_mutations
}

# t3_excluded <dir> <relative path>: the path is in <dir>'s git info/exclude.
t3_excluded() {
  local excl
  excl=$(git -C "$1" rev-parse --git-path info/exclude)
  case "$excl" in /*) ;; *) excl="$1/$excl" ;; esac
  grep -qxF "$2" "$excl"
}

t3_json_field() {  # <file> <js expression over the parsed document d>
  node -e '
const d = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
const v = eval(process.argv[2]);
process.stdout.write(v === undefined ? "undefined" : typeof v === "string" ? v : JSON.stringify(v));
' "$1" "$2"
}

# The TOML cases need a Python with tomllib (3.11+), chosen the way
# bin/fm-t3code-codex-env.sh chooses it; a case that needs one and finds none
# reports itself skipped instead of passing vacuously.
T3_PYTHON=
for t3_python_candidate in python3 python3.14 python3.13 python3.12 python3.11; do
  if command -v "$t3_python_candidate" >/dev/null 2>&1 && "$t3_python_candidate" -c 'import tomllib' >/dev/null 2>&1; then
    T3_PYTHON=$t3_python_candidate
    break
  fi
done
t3_require_tomllib() {  # <case-name>
  [ -z "$T3_PYTHON" ] || return 0
  printf 'note: %s skipped: no Python 3.11+ (tomllib) interpreter on PATH\n' "$1"
  return 1
}

# Parse the emitted configuration as TOML, as Codex does.
t3_toml_env() {  # <file> <NAME>
  "$T3_PYTHON" - "$1" "$2" <<'PYTHON'
import sys, tomllib
with open(sys.argv[1], "rb") as stream:
    env = tomllib.load(stream)["shell_environment_policy"]["set"]
print(env.get(sys.argv[2], "undefined"), end="")
PYTHON
}

# A token-free guard against changes in Codex's real project config loader and
# shell environment. The subshell confines fm_live_gate's capability skip.
t3_verify_live_codex_env() (  # <worktree> <task-id> <isolated-codex-home>
  fm_live_gate default-on FM_T3_CODEX_CONFIG_LIVE codex "$T3_PYTHON"
  "$T3_PYTHON" - "$1" "$2" "$3" <<'PYTHON'
import json, os, pathlib, selectors, subprocess, sys
worktree, task, home = sys.argv[1:]
home = pathlib.Path(home)
home.mkdir()
(home / "config.toml").write_text(f"[projects.{json.dumps(worktree)}]\ntrust_level = \"trusted\"\n")
version = subprocess.check_output(["codex", "--version"], text=True).strip()
with (home / "stderr.log").open("w") as errors:
    server = subprocess.Popen(["codex", "app-server", "--stdio"], cwd=worktree,
        env=dict(os.environ, CODEX_HOME=str(home)), stdin=subprocess.PIPE,
        stdout=subprocess.PIPE, stderr=errors, text=True)
    try:
        def request(number, method, params):
            server.stdin.write(json.dumps(dict(id=number, method=method, params=params)) + "\n")
            server.stdin.flush()
            with selectors.DefaultSelector() as selector:
                selector.register(server.stdout, selectors.EVENT_READ)
                while selector.select(20):
                    response = json.loads(server.stdout.readline())
                    if response.get("id") == number:
                        assert "error" not in response, (version, response)
                        return response["result"]
            raise TimeoutError(f"{version}: {method}")
        request(1, "initialize", {"clientInfo": {"name": "fm-config-test", "version": "1"}})
        result = request(2, "config/read", {"cwd": worktree, "includeLayers": True})
        assert result["config"]["model"] == "gpt-5.6-sol", (version, result)
        assert result["config"]["shell_environment_policy"]["set"]["FM_TASK_ID"] == task, version
        result = request(3, "command/exec", {"cwd": worktree,
            "command": ["/usr/bin/printenv", "FM_TASK_ID"], "timeoutMs": 10000,
            "sandboxPolicy": {"type": "dangerFullAccess"}})
        assert result == {"exitCode": 0, "stdout": task + "\n", "stderr": ""}, (version, result)
        print(f"ok - {version}: project config retained; shell FM_TASK_ID={task}")
    finally:
        server.terminate()
        server.wait(timeout=10)
PYTHON
)
