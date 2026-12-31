# shellcheck shell=bash
# fm-session-id-lib.sh - resolve worker session IDs and account folder names.
#
# Single owner of:
#   - generating RFC 4122 v4 UUIDs for tools that accept --session-id at launch
#     (Claude Code, Pi);
#   - resolving the safe account folder name recorded as session_account=
#     (never an email address, credential, API key, or absolute home path);
#   - reading a running or recently exited worker's session id from the tool's
#     own session files for Claude, Gemini (agy), and Pi, matched by process
#     and working folder (never by "newest file" alone).
#
# Sourced by bin/fm-spawn.sh and bin/fm-session-record.sh; no side effects on
# source. set -u safe.

if [ -n "${_FM_SESSION_ID_LIB_SOURCED:-}" ]; then
  return 0
fi
_FM_SESSION_ID_LIB_SOURCED=1

FM_SESSION_UNKNOWN="not known"

# fm_session_uuid: print one lowercase RFC 4122 v4 UUID.
fm_session_uuid() {
  local id=''
  if [ -r /proc/sys/kernel/random/uuid ]; then
    IFS= read -r id < /proc/sys/kernel/random/uuid 2>/dev/null || id=''
    id=$(printf '%s' "$id" | tr '[:upper:]' '[:lower:]')
  fi
  if [ -z "$id" ] && command -v uuidgen >/dev/null 2>&1; then
    id=$(uuidgen 2>/dev/null | tr '[:upper:]' '[:lower:]') || id=''
  fi
  if [ -z "$id" ] && command -v perl >/dev/null 2>&1; then
    id=$(perl -e '
      open(my $fh, "<:raw", "/dev/urandom") or exit 1;
      read($fh, my $b, 16) == 16 or exit 1;
      my @x = unpack("C16", $b);
      $x[6] = ($x[6] & 0x0f) | 0x40;
      $x[8] = ($x[8] & 0x3f) | 0x80;
      printf "%02x%02x%02x%02x-%02x%02x-%02x%02x-%02x%02x-%02x%02x%02x%02x%02x%02x\n", @x;
    ' 2>/dev/null) || id=''
  fi
  if [ -z "$id" ] && command -v python3 >/dev/null 2>&1; then
    id=$(python3 -c 'import uuid; print(uuid.uuid4())' 2>/dev/null) || id=''
  fi
  case "$id" in
    [0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]-[0-9a-f][0-9a-f][0-9a-f][0-9a-f]-[0-9a-f][0-9a-f][0-9a-f][0-9a-f]-[0-9a-f][0-9a-f][0-9a-f][0-9a-f]-[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f])
      printf '%s\n' "$id"
      return 0
      ;;
  esac
  return 1
}

# fm_session_id_valid <id>: 0 when <id> is a real session identifier token.
fm_session_id_valid() {
  local id=${1:-}
  case "$id" in
    ''|'.'|'..'|"$FM_SESSION_UNKNOWN"|*[!A-Za-z0-9._-]*) return 1 ;;
  esac
  return 0
}

# fm_session_started_epoch <spawn_gen>: print the epoch seconds from
# s<epoch>.<pid>.<rand>, or fail when malformed.
fm_session_started_epoch() {
  local gen=${1:-} ts
  case "$gen" in
    s[0-9]*)
      ts=${gen#s}
      ts=${ts%%.*}
      ;;
    *) return 1 ;;
  esac
  case "$ts" in
    ''|*[!0-9]*) return 1 ;;
  esac
  printf '%s\n' "$ts"
}

# fm_session_account_folder_name <dir>: print the safe account folder name
# (basename, or <parent>/<leaf> when leaf is `agent` under a `.pi*` parent so
# distinct Pi homes do not collapse to bare `agent`). Never prints an absolute
# path, an email address, a key, or control characters; prints "not known" when
# the input cannot yield a safe folder name.
fm_session_account_folder_name() {
  local path=${1:-} leaf parent parent_leaf candidate
  while [ "${#path}" -gt 1 ] && [ "${path%/}" != "$path" ]; do
    path=${path%/}
  done
  case "$path" in
    ''|'/'|'.'|'..')
      printf '%s\n' "$FM_SESSION_UNKNOWN"
      return 0
      ;;
  esac
  leaf=${path##*/}
  candidate=$leaf
  if [ "$leaf" = agent ] && [ "$path" != "$leaf" ]; then
    parent=${path%/*}
    parent_leaf=${parent##*/}
    case "$parent_leaf" in
      .pi|.pi-*) candidate="$parent_leaf/$leaf" ;;
    esac
  fi
  case "$candidate" in
    ''|'.'|'..'|/*|*@*|*:*|*'..'*|*[[:space:][:cntrl:]]*)
      printf '%s\n' "$FM_SESSION_UNKNOWN"
      return 0
      ;;
  esac
  printf '%s\n' "$candidate"
}

# _fm_session_launch_env_value <name> [<KEY=VAL>...]: print the last value for
# <name> in the launch_env list, or return 1 if absent.
_fm_session_launch_env_value() {
  local want=$1 pair found=0 val=''
  shift
  for pair in "$@"; do
    case "$pair" in
      "$want="*)
        val=${pair#*=}
        found=1
        ;;
    esac
  done
  [ "$found" -eq 1 ] || return 1
  printf '%s' "$val"
}

# fm_session_account_resolve <harness> <worker_account_declared>
#   <worker_account_root> <backend> [<hermes_home>] [<omp_profile>]
#   [<launch_env_pair>...]
# Prints the safe folder name for session_account= (never an email, key, or
# absolute home path), or "not known" when none applies.
fm_session_account_resolve() {
  local harness=${1:-} declared=${2:-} root=${3:-} backend=${4:-}
  local hermes_home=${5:-} omp_profile=${6:-} val=''
  shift 6 2>/dev/null || shift "$#"
  if [ "$backend" = t3code ]; then
    printf '%s\n' "$FM_SESSION_UNKNOWN"
    return 0
  fi
  case "$harness" in
    claude)
      if [ -n "$declared" ]; then
        if [ "$declared" = ordinary ] || [ -z "$root" ]; then
          printf '.claude\n'
        else
          fm_session_account_folder_name "$root"
        fi
        return 0
      fi
      if val=$(_fm_session_launch_env_value CLAUDE_CONFIG_DIR "$@") && [ -n "$val" ]; then
        fm_session_account_folder_name "$val"
      elif [ -n "${CLAUDE_CONFIG_DIR:-}" ]; then
        fm_session_account_folder_name "$CLAUDE_CONFIG_DIR"
      else
        printf '.claude\n'
      fi
      ;;
    codex)
      if [ -n "$declared" ]; then
        if [ "$declared" = ordinary ] || [ -z "$root" ]; then
          printf '.codex\n'
        else
          fm_session_account_folder_name "$root"
        fi
        return 0
      fi
      if val=$(_fm_session_launch_env_value CODEX_HOME "$@") && [ -n "$val" ]; then
        fm_session_account_folder_name "$val"
      elif [ -n "${CODEX_HOME:-}" ]; then
        fm_session_account_folder_name "$CODEX_HOME"
      else
        printf '.codex\n'
      fi
      ;;
    pi|pi-signed)
      if [ -n "$declared" ]; then
        if [ "$declared" = ordinary ]; then
          printf '.pi/agent\n'
        elif [ -n "$root" ]; then
          fm_session_account_folder_name "$root"
        else
          printf '.pi/agent\n'
        fi
        return 0
      fi
      if val=$(_fm_session_launch_env_value PI_CODING_AGENT_DIR "$@") && [ -n "$val" ]; then
        fm_session_account_folder_name "$val"
      elif [ -n "${PI_CODING_AGENT_DIR:-}" ]; then
        fm_session_account_folder_name "$PI_CODING_AGENT_DIR"
      else
        printf '.pi/agent\n'
      fi
      ;;
    agy)
      if [ -n "${FM_AGY_DIR_OVERRIDE:-}" ]; then
        fm_session_account_folder_name "$FM_AGY_DIR_OVERRIDE"
      else
        printf 'antigravity-cli\n'
      fi
      ;;
    gemini)
      if val=$(_fm_session_launch_env_value GEMINI_CLI_HOME "$@") && [ -n "$val" ]; then
        fm_session_account_folder_name "$val"
      elif [ -n "${GEMINI_CLI_HOME:-}" ]; then
        fm_session_account_folder_name "$GEMINI_CLI_HOME"
      else
        printf '.gemini\n'
      fi
      ;;
    hermes)
      if [ -n "$hermes_home" ]; then
        fm_session_account_folder_name "$hermes_home"
      else
        printf '.hermes\n'
      fi
      ;;
    omp)
      if [ -n "$omp_profile" ]; then
        fm_session_account_folder_name "$omp_profile"
      else
        printf '.omp\n'
      fi
      ;;
    opencode)
      if val=$(_fm_session_launch_env_value XDG_CONFIG_HOME "$@") && [ -n "$val" ]; then
        fm_session_account_folder_name "$val/opencode"
      else
        printf 'opencode\n'
      fi
      ;;
    grok)
      if val=$(_fm_session_launch_env_value GROK_HOME "$@") && [ -n "$val" ]; then
        fm_session_account_folder_name "$val"
      elif [ -n "${GROK_HOME:-}" ]; then
        fm_session_account_folder_name "$GROK_HOME"
      else
        printf '.grok\n'
      fi
      ;;
    *)
      printf '%s\n' "$FM_SESSION_UNKNOWN"
      ;;
  esac
}

# fm_session_account_root_dir <harness> <recorded_account> [<launch_env_pair>...]
# Prints the local store directory where <harness> writes its session files,
# for process+cwd lookup. Prints nothing for harnesses without local lookup.
fm_session_account_root_dir() {
  local harness=${1:-} account=${2:-} val=''
  shift 2 2>/dev/null || shift "$#"
  case "$harness" in
    claude)
      if [ "$account" = ordinary ]; then
        printf '%s\n' "${HOME:-}/.claude"
      elif [ -n "$account" ]; then
        printf '%s\n' "$account"
      elif val=$(_fm_session_launch_env_value CLAUDE_CONFIG_DIR "$@") && [ -n "$val" ]; then
        printf '%s\n' "$val"
      else
        printf '%s\n' "${CLAUDE_CONFIG_DIR:-${HOME:-}/.claude}"
      fi
      ;;
    pi|pi-signed)
      if [ "$account" = ordinary ]; then
        printf '%s\n' "${HOME:-}/.pi/agent"
      elif [ -n "$account" ]; then
        printf '%s\n' "$account"
      elif val=$(_fm_session_launch_env_value PI_CODING_AGENT_DIR "$@") && [ -n "$val" ]; then
        printf '%s\n' "$val"
      else
        printf '%s\n' "${PI_CODING_AGENT_DIR:-${HOME:-}/.pi/agent}"
      fi
      ;;
    agy)
      printf '%s\n' "${FM_AGY_DIR_OVERRIDE:-${HOME:-}/.gemini/antigravity-cli}"
      ;;
  esac
}

# fm_session_extract_pi_ref <ref>: given a Pi --session path or id, print its
# session id if valid, or fail.
fm_session_extract_pi_ref() {
  local ref=${1:-} id='' first_line=''
  [ -n "$ref" ] || return 1
  if [ -f "$ref" ] && [ -r "$ref" ]; then
    if command -v jq >/dev/null 2>&1; then
      id=$(head -n 1 "$ref" 2>/dev/null | jq -r 'select(.type == "session") | .id // empty' 2>/dev/null) || id=''
    elif command -v python3 >/dev/null 2>&1; then
      id=$(python3 -c '
import json, sys
with open(sys.argv[1], "r", encoding="utf-8", errors="replace") as f:
    obj = json.loads(f.readline())
if isinstance(obj, dict) and obj.get("type") == "session" and isinstance(obj.get("id"), str):
    print(obj["id"])
' "$ref" 2>/dev/null) || id=''
    else
      IFS= read -r first_line < "$ref" 2>/dev/null || first_line=''
      id=$(printf '%s' "$first_line" | sed -n 's/.*"id"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
    fi
    fm_session_id_valid "$id" || return 1
    printf '%s\n' "$id"
    return 0
  fi
  fm_session_id_valid "$ref" || return 1
  printf '%s\n' "$ref"
}

# _fm_session_descendant_pids <root-pid> [<fg-pgid>]: print numeric pids in
# <root-pid>'s descendant tree (plus any in <fg-pgid>), excluding <root-pid>
# itself if others exist, or including it otherwise.
_fm_session_descendant_pids() {
  local root_pid=$1 fg_pgid=${2:-}
  case "$root_pid" in ''|*[!0-9]*) return 0 ;; esac
  command -v python3 >/dev/null 2>&1 || return 0
  python3 - "$root_pid" "$fg_pgid" <<'PY' 2>/dev/null
import subprocess, sys
root = int(sys.argv[1])
fg = int(sys.argv[2]) if len(sys.argv) > 2 and sys.argv[2].isdigit() else None
out = subprocess.check_output(["ps", "-eo", "pid=,ppid=,pgid="], text=True, stderr=subprocess.DEVNULL)
children = {}
pgids = {}
for line in out.splitlines():
    parts = line.split()
    if len(parts) < 3:
        continue
    try:
        p, pp, pg = int(parts[0]), int(parts[1]), int(parts[2])
    except ValueError:
        continue
    children.setdefault(pp, []).append(p)
    pgids[p] = pg

found = []
seen = {root}
stack = [root]
while stack:
    cur = stack.pop()
    for ch in children.get(cur, ()):
        if ch not in seen:
            seen.add(ch)
            found.append(ch)
            stack.append(ch)

if fg is not None:
    for p, pg in pgids.items():
        if pg == fg and p not in seen:
            seen.add(p)
            found.append(p)

for p in found:
    print(p)
PY
}

# fm_session_endpoint_pids <meta>: print candidate live PIDs belonging to the
# task's recorded endpoint (one per line). Best effort; prints nothing when the
# backend does not expose process IDs or the endpoint is gone.
fm_session_endpoint_pids() {
  local meta=$1 backend target info shell_pid fg_pgid pane_pid
  [ -f "$meta" ] || return 0
  declare -F fm_backend_of_meta >/dev/null 2>&1 || return 0
  backend=$(fm_backend_of_meta "$meta")
  target=$(fm_backend_target_of_meta "$meta")
  [ -n "$target" ] || return 0
  case "$backend" in
    herdr)
      if fm_backend_herdr_parse_target "$target"; then
        info=$(fm_backend_herdr_cli "$FM_BACKEND_HERDR_SESSION" pane process-info --pane "$FM_BACKEND_HERDR_PANE" 2>/dev/null) || return 0
        shell_pid=$(printf '%s' "$info" | jq -er '.result.process_info.shell_pid | select(type == "number" and . > 1) | floor' 2>/dev/null) || return 0
        fg_pgid=$(printf '%s' "$info" | jq -er '.result.process_info.foreground_process_group_id | select(type == "number" and . > 1) | floor' 2>/dev/null) || fg_pgid=''
        _fm_session_descendant_pids "$shell_pid" "$fg_pgid"
      fi
      ;;
    tmux)
      fm_backend_on_meta_socket "$meta" fm_backend_tmux_foreground_pids "$target" 2>/dev/null || true
      pane_pid=$(fm_backend_on_meta_socket "$meta" tmux display-message -p -t "$target" '#{pane_pid}' 2>/dev/null) || pane_pid=''
      [ -z "$pane_pid" ] || _fm_session_descendant_pids "$pane_pid" ""
      ;;
    rex)
      fm_backend_rex_live_pids "$target" 2>/dev/null | jq -r '.[]' 2>/dev/null || true
      ;;
  esac
}

# fm_session_lookup_claude <claude-root> <worktree> [<pid>...]
# Read Claude's own sessions/<pid>.json for the given live PIDs, requiring cwd
# to match <worktree> (raw or realpath). Never picks by "newest file".
fm_session_lookup_claude() {
  local root=${1:-} wt=${2:-}
  shift 2 || return 1
  [ -n "$root" ] && [ -n "$wt" ] && [ "$#" -gt 0 ] || return 1
  command -v python3 >/dev/null 2>&1 || return 1
  python3 - "$root" "$wt" "$@" <<'PY' 2>/dev/null
import json, os, re, sys

root, wt = sys.argv[1], sys.argv[2]
pids = sys.argv[3:]
uuid_re = re.compile(r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")

def norm(p):
    return p.rstrip("/") or "/"

wanted = {norm(wt), norm(os.path.realpath(wt))}
seen = set()
for pid in pids:
    if not pid.isdigit() or pid in seen:
        continue
    seen.add(pid)
    path = os.path.join(root, "sessions", f"{pid}.json")
    if not os.path.isfile(path):
        continue
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as f:
            obj = json.load(f)
    except (OSError, ValueError):
        continue
    if not isinstance(obj, dict):
        continue
    cwd = obj.get("cwd")
    sid = obj.get("sessionId")
    if not isinstance(cwd, str) or not isinstance(sid, str):
        continue
    if norm(cwd) not in wanted and norm(os.path.realpath(cwd)) not in wanted:
        continue
    if uuid_re.fullmatch(sid):
        print(sid)
        sys.exit(0)
sys.exit(1)
PY
}

# fm_session_lookup_agy <agy-dir> <worktree> <started-epoch> <prior-ids-csv>
#   <allow-exited> [<pid>...]
# Resolve an agy (Antigravity CLI) worker's conversation id:
#   1. Process + open-fd + working-folder match: a live agy process in <pids>
#      whose cwd equals <worktree> holding open <agy-dir>/presence/<cid>.lock
#      or <agy-dir>/conversations/<cid>.db (cross-checked against
#      conversation_summaries.db when present).
#   2. Unambiguous DB match fallback (when fd is held by a shared server, on
#      platforms without /proc fd inspection, or at final teardown after exit):
#      conversation_summaries.db filtered to top-level conversations whose
#      workspace_uris match <worktree>, modified at or after <started-epoch>-2,
#      excluding <prior-ids-csv>, accepted ONLY when exactly one matches
#      (never "newest file" alone).
fm_session_lookup_agy() {
  local agy_dir=${1:-} wt=${2:-} started=${3:-0} prior_csv=${4:-} allow_exited=${5:-0}
  shift 5 2>/dev/null || return 1
  [ -n "$agy_dir" ] && [ -n "$wt" ] || return 1
  command -v python3 >/dev/null 2>&1 || return 1
  FM_PROC_ROOT_OVERRIDE="${FM_PROC_ROOT_OVERRIDE:-/proc}" \
  python3 - "$agy_dir" "$wt" "$started" "$prior_csv" "$allow_exited" "$@" <<'PY' 2>/dev/null
import json, os, re, sqlite3, subprocess, sys
from contextlib import closing
from datetime import datetime
from pathlib import Path

agy_dir, wt, started_raw, prior_csv, allow_exited_raw = sys.argv[1:6]
pids = [p for p in dict.fromkeys(sys.argv[6:]) if p.isdigit()]
proc_root = os.environ.get("FM_PROC_ROOT_OVERRIDE", "/proc")
started = int(started_raw) if started_raw.isdigit() else 0
allow_exited = allow_exited_raw == "1"
prior_ids = {x for x in prior_csv.split(",") if x and x != "not known"}
id_re = re.compile(r"^[A-Za-z0-9._-]+$")

def norm_path(p):
    return p.rstrip("/") or "/"

wt_norm = norm_path(wt)
wt_real = norm_path(os.path.realpath(wt))
wanted_cwds = {wt_norm, wt_real}
wanted_uris = {
    f"file://{wt_norm}",
    f"file://{wt_real}",
    Path(wt_norm).as_uri(),
    Path(wt_real).as_uri(),
}
agy_norm = norm_path(agy_dir)
agy_real = norm_path(os.path.realpath(agy_dir))
agy_prefixes = {agy_norm + "/", agy_real + "/"}

def valid_cid(cid):
    return isinstance(cid, str) and cid not in (".", "..") and bool(id_re.fullmatch(cid)) and cid not in prior_ids

def parse_ts(val):
    if not isinstance(val, str):
        return None
    s = val.strip()
    if s.endswith("Z"):
        s = s[:-1] + "+00:00"
    m = re.fullmatch(r"(\d{4}-\d{2}-\d{2}[ T]\d{2}:\d{2}:\d{2})(?:\.(\d+))?([+-]\d{2}:\d{2})", s)
    if not m:
        return None
    base = m.group(1).replace(" ", "T") + m.group(3)
    frac = float("0." + m.group(2)) if m.group(2) else 0.0
    try:
        return datetime.fromisoformat(base).timestamp() + frac
    except ValueError:
        return None

def is_agy_pid(pid):
    p = Path(proc_root) / pid
    if p.is_dir():
        try:
            comm = (p / "comm").read_text(encoding="utf-8", errors="replace").strip().lower()
        except OSError:
            comm = ""
        if comm in ("agy", "antigravity"):
            return True
        try:
            raw = (p / "cmdline").read_bytes()
            argv0 = raw.split(b"\0", 1)[0].decode("utf-8", errors="replace")
        except OSError:
            argv0 = ""
        base = os.path.basename(argv0).lower()
        if base in ("agy", "antigravity") or "/antigravity-cli/" in argv0:
            return True
        return False
    # Non-procfs fallback (e.g. macOS)
    try:
        out = subprocess.check_output(["ps", "-p", pid, "-o", "comm=,args="], text=True, stderr=subprocess.DEVNULL).strip()
    except (OSError, subprocess.SubprocessError):
        return False
    if not out:
        return False
    parts = out.split(None, 1)
    comm = os.path.basename(parts[0]).lower()
    args = parts[1] if len(parts) > 1 else ""
    argv0 = args.split(None, 1)[0] if args else ""
    return comm in ("agy", "antigravity") or "/antigravity-cli/" in argv0

def pid_cwd_matches(pid):
    p = Path(proc_root) / pid / "cwd"
    if p.exists() or p.is_symlink():
        try:
            c = os.readlink(p)
            return norm_path(c) in wanted_cwds or norm_path(os.path.realpath(c)) in wanted_cwds
        except OSError:
            return False
    try:
        out = subprocess.check_output(["lsof", "-a", "-p", pid, "-d", "cwd", "-Fn"], text=True, stderr=subprocess.DEVNULL)
        for line in out.splitlines():
            if line.startswith("n"):
                c = line[1:]
                if norm_path(c) in wanted_cwds or norm_path(os.path.realpath(c)) in wanted_cwds:
                    return True
    except (OSError, subprocess.SubprocessError):
        pass
    return False

def pid_open_paths(pid):
    paths = []
    fd_dir = Path(proc_root) / pid / "fd"
    if fd_dir.is_dir():
        try:
            for entry in fd_dir.iterdir():
                try:
                    paths.append(os.readlink(entry))
                except OSError:
                    pass
        except OSError:
            pass
        return paths
    try:
        out = subprocess.check_output(["lsof", "-p", pid, "-Fn"], text=True, stderr=subprocess.DEVNULL)
        for line in out.splitlines():
            if line.startswith("n"):
                paths.append(line[1:])
    except (OSError, subprocess.SubprocessError):
        pass
    return paths

def load_db_rows():
    db_path = Path(agy_dir) / "conversation_summaries.db"
    if not db_path.is_file() or not os.access(db_path, os.R_OK):
        return None
    rows = {}
    try:
        uri = db_path.resolve().as_uri() + "?mode=ro"
        with closing(sqlite3.connect(uri, uri=True, timeout=5)) as conn:
            cols = {row[1] for row in conn.execute("PRAGMA table_info(conversation_summaries)")}
            has_ntl = "non_top_level" in cols
            has_parent = "parent_conversation_id" in cols
            has_spawner = "spawner_conversation_id" in cols
            has_depth = "nesting_depth" in cols
            has_lui = "last_user_input_time" in cols
            select_cols = [
                "conversation_id",
                "workspace_uris",
                "last_modified_time",
                "last_user_input_time" if has_lui else "''",
                "non_top_level" if has_ntl else "0",
                "parent_conversation_id" if has_parent else "''",
                "spawner_conversation_id" if has_spawner else "''",
                "nesting_depth" if has_depth else "0",
            ]
            sql = "SELECT " + ", ".join(select_cols) + " FROM conversation_summaries"
            for cid, uris_raw, lmt, luit, ntl, parent_cid, spawner_cid, depth in conn.execute(sql):
                if not isinstance(cid, str):
                    continue
                try:
                    uris = json.loads(uris_raw)
                except (TypeError, ValueError):
                    uris = []
                if not isinstance(uris, list):
                    uris = []
                is_subagent = bool(parent_cid) or bool(spawner_cid) or (isinstance(depth, (int, float)) and depth > 0)
                rows[cid] = {
                    "uris": uris,
                    "lmt": parse_ts(lmt),
                    "luit": parse_ts(luit),
                    "interactive_top": (ntl in (0, False, None, "0")) and not is_subagent,
                    "root_session": not is_subagent,
                }
    except (OSError, sqlite3.Error, ValueError):
        return None
    return rows

def uris_match_wt(uris):
    return any(
        isinstance(u, str) and (u if u == "file:///" else u.rstrip("/")) in wanted_uris
        for u in uris
    )

db_rows = load_db_rows()

# 1. Process + open-fd + working-folder match.
matched_live_agy_pids = []
presence_cids = set()
conv_cids = set()
for pid in pids:
    if not is_agy_pid(pid):
        continue
    if not pid_cwd_matches(pid):
        continue
    matched_live_agy_pids.append(pid)
    for target in pid_open_paths(pid):
        rel = None
        for pref in agy_prefixes:
            if target.startswith(pref):
                rel = target[len(pref):]
                break
        if rel is None:
            continue
        m = re.fullmatch(r"presence/([^/]+)\.lock", rel)
        if m and valid_cid(m.group(1)):
            presence_cids.add(m.group(1))
            continue
        m = re.fullmatch(r"conversations/([^/]+)\.db(?:-wal|-shm)?", rel)
        if m and valid_cid(m.group(1)):
            conv_cids.add(m.group(1))

def filter_fd_cids(cids):
    if db_rows is None:
        return cids
    kept = set()
    for cid in cids:
        row = db_rows.get(cid)
        if row is None:
            # Conversation not yet flushed into conversation_summaries.db; the
            # live agy process cwd + open presence/conversation fd still binds it.
            kept.add(cid)
        elif row["root_session"] and uris_match_wt(row["uris"]):
            kept.add(cid)
    return kept

fd_candidates = filter_fd_cids(presence_cids) or filter_fd_cids(conv_cids)
if len(fd_candidates) == 1:
    print(next(iter(fd_candidates)))
    sys.exit(0)
if len(fd_candidates) > 1:
    sys.exit(1)

# 2. Unambiguous DB match fallback when fd inspection could not bind the id
#    (shared server, platform without /proc fd, or final check after exit).
if db_rows is None:
    sys.exit(1)
if not allow_exited and pids and not matched_live_agy_pids:
    sys.exit(1)

interactive_candidates = []
headless_candidates = []
for cid, row in db_rows.items():
    if not valid_cid(cid):
        continue
    if not row["root_session"]:
        continue
    if not uris_match_wt(row["uris"]):
        continue
    ts = row["luit"] if row["luit"] is not None else row["lmt"]
    lmt = row["lmt"]
    if started > 0:
        if (ts is None or ts < started - 2) and (lmt is None or lmt < started - 2):
            continue
    if row["interactive_top"]:
        interactive_candidates.append(cid)
    else:
        headless_candidates.append(cid)

db_candidates = interactive_candidates if interactive_candidates else headless_candidates
if len(db_candidates) == 1:
    print(db_candidates[0])
    sys.exit(0)
sys.exit(1)
PY
}

# fm_session_lookup_pi <pi-root> <worktree> <started-epoch> <prior-ids-csv>
#   <allow-exited> [<pid>...]
# Resolve a Pi worker's session id when --session-id was not passed at launch
# (raw launch or older Pi): checks open fds on matching live Pi PIDs first,
# then unique session-header match (cwd + timestamp >= started - 2 + not in
# prior_ids). Never picks blindly among multiple candidates.
fm_session_lookup_pi() {
  local pi_root=${1:-} wt=${2:-} started=${3:-0} prior_csv=${4:-} allow_exited=${5:-0}
  shift 5 2>/dev/null || return 1
  [ -n "$pi_root" ] && [ -n "$wt" ] || return 1
  command -v python3 >/dev/null 2>&1 || return 1
  FM_PROC_ROOT_OVERRIDE="${FM_PROC_ROOT_OVERRIDE:-/proc}" \
  python3 - "$pi_root" "$wt" "$started" "$prior_csv" "$allow_exited" "$@" <<'PY' 2>/dev/null
import json, os, re, subprocess, sys
from datetime import datetime
from pathlib import Path

pi_root, wt, started_raw, prior_csv, allow_exited_raw = sys.argv[1:6]
pids = [p for p in dict.fromkeys(sys.argv[6:]) if p.isdigit()]
proc_root = os.environ.get("FM_PROC_ROOT_OVERRIDE", "/proc")
started = int(started_raw) if started_raw.isdigit() else 0
allow_exited = allow_exited_raw == "1"
prior_ids = {x for x in prior_csv.split(",") if x and x != "not known"}
id_re = re.compile(r"^[A-Za-z0-9._-]+$")

def norm_path(p):
    return p.rstrip("/") or "/"

wt_norm = norm_path(wt)
wt_real = norm_path(os.path.realpath(wt))
wanted_cwds = {wt_norm, wt_real}
sessions_root = Path(pi_root) / "sessions"
if not sessions_root.is_dir():
    sys.exit(1)

def valid_id(sid):
    return isinstance(sid, str) and sid not in (".", "..") and bool(id_re.fullmatch(sid)) and sid not in prior_ids

def parse_ts(val):
    if not isinstance(val, str):
        return None
    s = val.strip()
    if s.endswith("Z"):
        s = s[:-1] + "+00:00"
    try:
        return datetime.fromisoformat(s).timestamp()
    except ValueError:
        return None

def is_pi_pid(pid):
    p = Path(proc_root) / pid
    if p.is_dir():
        try:
            comm = (p / "comm").read_text(encoding="utf-8", errors="replace").strip().lower()
        except OSError:
            comm = ""
        if comm in ("pi", "pi-signed"):
            return True
        try:
            args = (p / "cmdline").read_bytes().decode("utf-8", errors="replace")
        except OSError:
            args = ""
        tokens = [os.path.basename(t).lower() for t in args.split("\0") if t]
        return any(t in ("pi", "pi-signed") for t in tokens[:3])
    try:
        out = subprocess.check_output(["ps", "-p", pid, "-o", "comm=,args="], text=True, stderr=subprocess.DEVNULL).strip()
    except (OSError, subprocess.SubprocessError):
        return False
    tokens = [os.path.basename(t).lower() for t in out.split()[:3]]
    return any(t in ("pi", "pi-signed") for t in tokens)

def pid_cwd_matches(pid):
    p = Path(proc_root) / pid / "cwd"
    if p.exists() or p.is_symlink():
        try:
            c = os.readlink(p)
            return norm_path(c) in wanted_cwds or norm_path(os.path.realpath(c)) in wanted_cwds
        except OSError:
            return False
    try:
        out = subprocess.check_output(["lsof", "-a", "-p", pid, "-d", "cwd", "-Fn"], text=True, stderr=subprocess.DEVNULL)
        for line in out.splitlines():
            if line.startswith("n"):
                c = line[1:]
                if norm_path(c) in wanted_cwds or norm_path(os.path.realpath(c)) in wanted_cwds:
                    return True
    except (OSError, subprocess.SubprocessError):
        pass
    return False

def read_header(path):
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as f:
            line = f.readline()
        obj = json.loads(line)
    except (OSError, ValueError):
        return None
    if not isinstance(obj, dict) or obj.get("type") != "session":
        return None
    sid = obj.get("id")
    cwd = obj.get("cwd")
    ts = parse_ts(obj.get("timestamp"))
    if not valid_id(sid) or not isinstance(cwd, str):
        return None
    if norm_path(cwd) not in wanted_cwds and norm_path(os.path.realpath(cwd)) not in wanted_cwds:
        return None
    return sid, ts

matched_live_pi_pids = []
fd_ids = set()
sr_norm = norm_path(str(sessions_root)) + "/"
sr_real = norm_path(os.path.realpath(str(sessions_root))) + "/"
for pid in pids:
    if not is_pi_pid(pid) or not pid_cwd_matches(pid):
        continue
    matched_live_pi_pids.append(pid)
    fd_dir = Path(proc_root) / pid / "fd"
    if fd_dir.is_dir():
        try:
            for entry in fd_dir.iterdir():
                try:
                    t = os.readlink(entry)
                except OSError:
                    continue
                if t.endswith(".jsonl") and (t.startswith(sr_norm) or t.startswith(sr_real)):
                    hdr = read_header(t)
                    if hdr:
                        fd_ids.add(hdr[0])
        except OSError:
            pass

if len(fd_ids) == 1:
    print(next(iter(fd_ids)))
    sys.exit(0)
if len(fd_ids) > 1:
    sys.exit(1)

if not allow_exited and pids and not matched_live_pi_pids:
    sys.exit(1)

def encode_dir(p):
    return "--" + p.lstrip("/").replace("/", "-").replace(":", "-") + "--"

candidate_dirs = []
for c in (wt_norm, wt_real):
    d = sessions_root / encode_dir(c)
    if d.is_dir() and d not in candidate_dirs:
        candidate_dirs.append(d)

def collect_from_dirs(dirs, require_recent_mtime=False):
    ids = set()
    for d in dirs:
        try:
            entries = list(d.iterdir())
        except OSError:
            continue
        for f in entries:
            if not f.name.endswith(".jsonl") or not f.is_file():
                continue
            if require_recent_mtime and started > 0:
                try:
                    if f.stat().st_mtime < started - 5:
                        continue
                except OSError:
                    continue
            hdr = read_header(str(f))
            if hdr is None:
                continue
            sid, ts = hdr
            if started > 0:
                if ts is not None and ts < started - 2:
                    continue
                if ts is None:
                    try:
                        if f.stat().st_mtime < started - 2:
                            continue
                    except OSError:
                        continue
            ids.add(sid)
    return ids

found = collect_from_dirs(candidate_dirs) if candidate_dirs else set()
if not found:
    all_dirs = [d for d in sessions_root.iterdir() if d.is_dir() and d not in candidate_dirs]
    found = collect_from_dirs(all_dirs, require_recent_mtime=True)

if len(found) == 1:
    print(next(iter(found)))
    sys.exit(0)
sys.exit(1)
PY
}
