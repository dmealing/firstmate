#!/usr/bin/env bash
# jq programs below are single-quoted on purpose; their $names are jq variables.
# shellcheck disable=SC2016
# fm-fleet-read.sh - zero-token, read-only JSON reads of one firstmate home for
# outside tools: a worker's recent screen, a task's validation state, its
# commits, its PR checks, the home's gate runs over a window, and the home's
# explicit queue order.
#
# Usage (FM_HOME must be set explicitly; there is no default home):
#   fm-fleet-read.sh screen <task> [--lines N]       N: 1-200, default 40
#   fm-fleet-read.sh validation <task>
#   fm-fleet-read.sh commits <task> [--limit N]      N: 1-500, default 50
#   fm-fleet-read.sh checks <task> [--max-age SECS]  default 60; 0 skips the cache
#   fm-fleet-read.sh gate-runs [--days N | --since EPOCH]   default 7 days
#   fm-fleet-read.sh queue-order
#
# docs/fleet-reads.md is the contract: every subcommand's output members,
# sources, and limits. Each prints exactly one JSON object on stdout with
# `schema` "fm-fleet-read.<subcommand>.v1". When the home and task resolve but
# the source cannot answer, the object carries "available": false and a
# "reason" and the exit status is still 0, so a reader parses one shape.
# Exit 1: FM_HOME unset or not a directory, unknown or unsafe task id, or a
# missing tool (jq, python3). Exit 2: bad usage.
#
# Read-only guarantee. Nothing here writes to the home or to a task's local
# copy, starts or steers a worker, or sends keystrokes:
#   - screen calls only the runtime backend's capture adapter
#     (fm_backend_capture in bin/fm-backend.sh), never bin/fm-peek.sh, whose
#     supervision guard keeps episode state under state/. A remote second mate
#     reports available false rather than reaching over the network, and so
#     does a herdr task whose server is not running, since herdr's capture
#     would start it.
#   - validation and gate-runs open no-mistakes' local state database with
#     SQLite mode=ro (located by fm_nm_state_db in bin/fm-nm-run-lib.sh) and
#     never call the no-mistakes CLI or its daemon. validation locates it from
#     the task's local copy; gate-runs locates one database from FM_HOME.
#   - commits runs `git --no-optional-locks log` in the task's local copy.
#   - checks calls `gh-axi pr checks` for the task's recorded pr=. Its brief
#     cache is the one write, kept outside every home under
#     FM_FLEET_READ_CACHE (default ${XDG_CACHE_HOME:-~/.cache}/firstmate/fleet-read).
#   - queue-order reads data/queue-order and filters it against this home's
#     backlog through bin/fm-queue-order-lib.sh without writing anything.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

usage() {
  sed -n '/^# Usage/,/^#$/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

die_usage() { printf 'fm-fleet-read: %s\n' "$1" >&2; usage >&2; exit 2; }
die() { printf 'fm-fleet-read: %s\n' "$1" >&2; exit 1; }

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
  screen|validation|commits|checks|gate-runs|queue-order) SUB=$1; shift ;;
  '') die_usage "missing subcommand" ;;
  *) die_usage "unknown subcommand '$1'" ;;
esac

[ -n "${FM_HOME:-}" ] || die "FM_HOME must be set explicitly to the home to read"
[ -d "$FM_HOME" ] || die "FM_HOME is not a directory: $FM_HOME"
command -v jq >/dev/null 2>&1 || die "jq not found"
STATE="$FM_HOME/state"

# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-nm-run-lib.sh
. "$SCRIPT_DIR/fm-nm-run-lib.sh"
# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-queue-order-lib.sh
. "$SCRIPT_DIR/fm-queue-order-lib.sh"

TASK=
OPT_N=
OPT_SINCE=
OPT_DAYS=
if [ "$SUB" != gate-runs ] && [ "$SUB" != queue-order ]; then
  [ $# -gt 0 ] || die_usage "$SUB needs a task id"
  TASK=$1
  shift
fi
while [ $# -gt 0 ]; do
  case "$SUB:$1" in
    screen:--lines|commits:--limit|checks:--max-age)
      [ $# -ge 2 ] || die_usage "$1 needs a value"
      OPT_N=$2; shift 2 ;;
    gate-runs:--days) [ $# -ge 2 ] || die_usage "$1 needs a value"; OPT_DAYS=$2; shift 2 ;;
    gate-runs:--since) [ $# -ge 2 ] || die_usage "$1 needs a value"; OPT_SINCE=$2; shift 2 ;;
    *) die_usage "unknown argument '$1' for $SUB" ;;
  esac
done
num_or_die() {  # <value> <min> <max> <name>
  case "$1" in ''|*[!0-9]*) die_usage "$4 must be a whole number" ;; esac
  [ "$1" -ge "$2" ] && [ "$1" -le "$3" ] || die_usage "$4 must be between $2 and $3"
}

META=
if [ -n "$TASK" ]; then
  fm_task_id_path_safe "$TASK" || die "unsafe task id: $TASK"
  META="$STATE/$TASK.meta"
  [ -f "$META" ] || die "no task '$TASK' in $STATE"
fi
meta() { fm_meta_get "$META" "$1"; }

# emit <jq-args...> <filter>: print one compact object stamped with schema,
# task, and generation time.
NOW=$(date +%s)
emit() {
  jq -cn --arg schema "fm-fleet-read.$SUB.v1" --arg task "$TASK" --argjson now "$NOW" "$@"
}
unavailable() {  # <reason> [detail]
  emit --arg reason "$1" --arg detail "${2:-}" \
    '{schema:$schema, task:$task, generated:$now, available:false, reason:$reason}
     + (if $detail == "" then {} else {detail:$detail} end)'
  exit 0
}

need_python() { command -v python3 >/dev/null 2>&1 || die "python3 not found"; }

# --- screen ---------------------------------------------------------------
read_screen() {
  local lines=${OPT_N:-40} backend target text
  num_or_die "$lines" 1 200 --lines
  [ -z "$(meta remote_host)" ] || unavailable remote "the pane lives on $(meta remote_host)"
  backend=$(fm_backend_of_meta "$META")
  target=$(fm_backend_target_of_meta "$META")
  [ -n "$target" ] || unavailable no-endpoint "no runtime target recorded"
  if [ "$backend" = herdr ]; then
    { fm_backend_source herdr && fm_backend_herdr_target_observable "$target"; } 2>/dev/null \
      || unavailable capture-failed "the herdr server is not running"
  fi
  if ! text=$(fm_backend_on_meta_socket "$META" fm_backend_capture "$backend" "$target" "$lines" "fm-$TASK" 2>/dev/null); then
    unavailable capture-failed "the $backend endpoint could not be read"
  fi
  text=$(printf '%s\n' "$text" | tail -n "$lines")
  printf '%s' "$text" | emit -Rs --arg backend "$backend" --argjson requested "$lines" \
    'input as $text | {schema:$schema, task:$task, generated:$now, available:true, backend:$backend,
      lines_requested:$requested,
      lines:($text | split("\n")), text:$text}'
}

# --- commits --------------------------------------------------------------
read_commits() {
  local limit=${OPT_N:-50} wt branch base default base_ref head log total
  num_or_die "$limit" 1 500 --limit
  wt=$(meta worktree)
  [ -n "$wt" ] && [ -d "$wt" ] || unavailable no-worktree "the task has no local copy on this machine"
  g() { git -C "$wt" --no-optional-locks "$@"; }
  branch=$(meta branch)
  head=HEAD
  if [ -n "$branch" ] && g show-ref --verify --quiet "refs/heads/$branch"; then
    head="refs/heads/$branch"
  fi
  # shellcheck source=bin/fm-dod-lib.sh
  . "$SCRIPT_DIR/fm-dod-lib.sh"
  # shellcheck source=bin/fm-tangle-lib.sh
  . "$SCRIPT_DIR/fm-tangle-lib.sh"
  base=$(meta base_branch)
  default=$base
  [ -n "$default" ] || default=$(fm_default_branch "$wt") || unavailable no-base "no base branch found in the local copy"
  base_ref=
  if g rev-parse --verify --quiet "refs/remotes/origin/$default^{commit}" >/dev/null 2>&1; then
    base_ref=$(fm_review_base "$wt" "$default" "$head" "$(meta mode)" "$base" "$FM_HOME/config" 2>/dev/null)
  elif g rev-parse --verify --quiet "refs/heads/$default^{commit}" >/dev/null 2>&1; then
    base_ref="refs/heads/$default"
  fi
  [ -n "$base_ref" ] || unavailable no-base "no base branch found in the local copy"
  log=$(g log --no-color --max-count="$limit" \
    --format='%H%x1f%an%x1f%at%x1f%ct%x1f%s%x1e' "$base_ref..$head" 2>/dev/null) \
    || unavailable git-failed "git log failed in the local copy"
  total=$(g rev-list --count "$base_ref..$head" 2>/dev/null || echo 0)
  printf '%s' "$log" | emit -Rs --arg base "${base_ref#refs/heads/}" --arg head "$head" --arg branch "$branch" \
    --argjson total "${total:-0}" --argjson limit "$limit" \
    '{schema:$schema, task:$task, generated:$now, available:true,
      branch:(if $branch == "" then null else $branch end), base:$base, head:$head,
      total:$total, limit:$limit, truncated:($total > $limit),
      commits:[input | split("\u001e")[] | ltrimstr("\n") | select(length > 0)
        | split("\u001f")
        | {sha:.[0], author:.[1], authored_at:(.[2]|tonumber), committed_at:(.[3]|tonumber), subject:.[4]}]}'
}

# --- validation and gate-runs (no-mistakes state, read-only) --------------
nm_db() {  # <dir>
  local db
  db=$(fm_nm_state_db "$1")
  [ -f "$db" ] && [ -r "$db" ] || return 1
  printf '%s\n' "$db"
}

read_validation() {
  local project branch wt db out
  need_python
  project=$(meta project)
  branch=$(meta branch)
  [ -n "$project" ] && [ -n "$branch" ] || unavailable no-branch "the task records no project and branch"
  wt=$(meta worktree)
  [ -d "$wt" ] || wt=$project
  db=$(nm_db "$wt") || unavailable no-state "no-mistakes state database not found"
  out=$(python3 - "$db" "$project" "$branch" <<'PY'
import json, os, sqlite3, sys
from contextlib import closing
from pathlib import Path
db_path, project, branch = sys.argv[1:]
paths = {project, os.path.realpath(project)}
def findings(raw):
    try:
        doc = json.loads(raw) if raw else None
    except ValueError:
        return []
    items = doc.get("findings") if isinstance(doc, dict) else None
    out = []
    for f in items or []:
        if isinstance(f, dict):
            out.append({k: f.get(k) for k in ("id", "severity", "file", "line", "description", "action")})
    return out
try:
    with closing(sqlite3.connect(Path(db_path).as_uri() + "?mode=ro", uri=True, timeout=10)) as db:
        db.row_factory = sqlite3.Row
        repo = [r["id"] for r in db.execute(
            "SELECT id FROM repos WHERE working_path IN (%s)" % ",".join("?" * len(paths)), list(paths))]
        if not repo:
            print(json.dumps({"available": False, "reason": "no-runs", "detail": "project is not a no-mistakes repository"}))
            sys.exit(0)
        rows = db.execute(
            "SELECT * FROM runs WHERE repo_id IN (%s) AND branch = ? ORDER BY created_at DESC, id DESC"
            % ",".join("?" * len(repo)), repo + [branch]).fetchall()
        if not rows:
            print(json.dumps({"available": False, "reason": "no-runs", "detail": "no run on the task branch"}))
            sys.exit(0)
        run = rows[0]
        steps, all_findings, gate = [], [], None
        for s in db.execute("SELECT * FROM step_results WHERE run_id = ? ORDER BY step_order", (run["id"],)):
            keys = s.keys()
            step = {"name": s["step_name"], "order": s["step_order"], "status": s["status"],
                    "exit_code": s["exit_code"], "duration_ms": s["duration_ms"],
                    "started_at": s["started_at"], "completed_at": s["completed_at"],
                    "error": s["error"], "skip_reason": s["skip_reason"] if "skip_reason" in keys else None}
            fs = findings(s["findings_json"])
            step["finding_count"] = len(fs)
            steps.append(step)
            for f in fs:
                all_findings.append(dict(step=s["step_name"], **f))
            if s["status"] in ("awaiting_approval", "fix_review") and gate is None:
                gate = s["step_name"]
        sev = {}
        for f in all_findings:
            sev[f["severity"] or "unknown"] = sev.get(f["severity"] or "unknown", 0) + 1
        print(json.dumps({
            "available": True,
            "run": {k: run[k] for k in ("id", "branch", "status", "head_sha", "base_sha", "pr_url",
                                         "error", "created_at", "updated_at")},
            "awaiting_step": gate,
            "runs_on_branch": len(rows),
            "steps": steps,
            "findings": all_findings,
            "findings_by_severity": sev,
        }))
except sqlite3.Error as e:
    print(json.dumps({"available": False, "reason": "state-unreadable", "detail": str(e)}))
PY
) || unavailable state-unreadable "the state database reader failed"
  printf '%s' "$out" | emit '{schema:$schema, task:$task, generated:$now} + input'
}

read_gate_runs() {
  local since db out
  need_python
  if [ -n "$OPT_SINCE" ]; then
    num_or_die "$OPT_SINCE" 0 99999999999 --since
    since=$OPT_SINCE
  else
    num_or_die "${OPT_DAYS:-7}" 1 3650 --days
    since=$((NOW - ${OPT_DAYS:-7} * 86400))
  fi
  if ! db=$(nm_db "$FM_HOME"); then
    emit --argjson since "$since" '{schema:$schema, generated:$now, since:$since, available:false, reason:"no-state", detail:"no-mistakes state database not found"}'
    return 0
  fi
  out=$(python3 - "$db" "$FM_HOME" "$since" <<'PY'
import glob, json, os, sqlite3, sys
from contextlib import closing
from pathlib import Path
db_path, home, since = sys.argv[1], sys.argv[2], int(sys.argv[3])
projects = os.path.join(home, "projects")
roots = {projects, os.path.realpath(projects)}
def meta(path):
    d = {}
    try:
        with open(path, encoding="utf-8", errors="replace") as fh:
            for line in fh:
                k, sep, v = line.rstrip("\n").partition("=")
                if sep:
                    d[k] = v
    except OSError:
        pass
    return d
# Branch -> task for live tasks, and run id -> task from the opt-in spend ledger
# for tasks already cleaned up.
by_branch = {}
for m in glob.glob(os.path.join(home, "state", "*.meta")):
    d = meta(m)
    if d.get("kind") != "secondmate" and d.get("branch") and d.get("project"):
        for p in {d["project"], os.path.realpath(d["project"])}:
            by_branch[(p, d["branch"])] = os.path.basename(m)[:-5]
by_run = {}
ledger = os.path.join(home, "data", "pipeline-spend.jsonl")
try:
    with open(ledger, encoding="utf-8", errors="replace") as fh:
        for line in fh:
            try:
                rec = json.loads(line)
            except ValueError:
                continue
            for r in rec.get("runs") or []:
                if isinstance(r, dict) and r.get("id"):
                    by_run[r["id"]] = rec.get("task")
except OSError:
    pass
try:
    with closing(sqlite3.connect(Path(db_path).as_uri() + "?mode=ro", uri=True, timeout=10)) as db:
        repos = {}
        for rid, wp in db.execute("SELECT id, working_path FROM repos"):
            if any(wp == r or wp.startswith(r + os.sep) for r in roots):
                repos[rid] = wp
        runs = []
        if repos:
            q = ("SELECT id, repo_id, branch, status, pr_url, created_at, updated_at FROM runs "
                 "WHERE repo_id IN (%s) AND created_at >= ? ORDER BY created_at DESC, id DESC"
                 % ",".join("?" * len(repos)))
            for rid, repo, br, st, pr, ca, ua in db.execute(q, list(repos) + [since]):
                wp = repos[repo]
                runs.append({"id": rid, "task": by_branch.get((wp, br)) or by_run.get(rid),
                             "project": os.path.basename(wp), "branch": br, "status": st,
                             "pr_url": pr, "created_at": ca, "updated_at": ua})
    by_status = {}
    for r in runs:
        by_status[r["status"]] = by_status.get(r["status"], 0) + 1
    print(json.dumps({"available": True, "count": len(runs), "by_status": by_status,
                      "projects": sorted(os.path.basename(p) for p in repos.values()), "runs": runs}))
except sqlite3.Error as e:
    print(json.dumps({"available": False, "reason": "state-unreadable", "detail": str(e)}))
PY
) || { emit --argjson since "$since" '{schema:$schema, generated:$now, since:$since, available:false, reason:"state-unreadable"}'; return 0; }
  printf '%s' "$out" | emit --argjson since "$since" '{schema:$schema, generated:$now, since:$since, until:$now} + input'
}

# --- checks ---------------------------------------------------------------
read_checks() {
  local max_age=${OPT_N:-60} pr cache_dir key cache raw parsed fetched cached=false
  num_or_die "$max_age" 0 86400 --max-age
  need_python
  pr=$(meta pr)
  [ -n "$pr" ] || unavailable no-pr "the task has no recorded PR"
  fm_pr_url_parse "$pr" || unavailable unsupported-pr "the recorded PR URL is not a recognised forge URL"
  [ "$FM_PR_PROVIDER" = github ] || unavailable unsupported-forge "PR checks are read only for GitHub"
  command -v gh-axi >/dev/null 2>&1 || unavailable no-gh-axi "gh-axi not found"
  cache_dir=${FM_FLEET_READ_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/firstmate/fleet-read}
  key=$(printf '%s' "$pr" | cksum | tr ' ' '-')
  cache="$cache_dir/checks-$key.json"
  parsed=
  if [ "$max_age" -gt 0 ] && [ -f "$cache" ] && [ ! -L "$cache" ]; then
    fetched=$(jq -r --arg pr "$pr" 'select(.pr == $pr) | .fetched_at' "$cache" 2>/dev/null || true)
    case "$fetched" in
      ''|*[!0-9]*) ;;
      *) if [ $((NOW - fetched)) -le "$max_age" ]; then
           parsed=$(jq -c '.body' "$cache" 2>/dev/null || true); cached=true
         fi ;;
    esac
  fi
  if [ -z "$parsed" ]; then
    cached=false
    fetched=$NOW
    raw=$(fm_pr_github_host_export "$FM_PR_HOST" && \
      gh-axi pr checks "$FM_PR_NUMBER" --repo "$FM_PR_OWNER/$FM_PR_REPO" 2>/dev/null) \
      || unavailable read-failed "gh-axi pr checks failed"
    parsed=$(printf '%s\n' "$raw" | python3 -c '
import json, sys
def fields(s):
    out, cur, q, esc = [], "", False, False
    for ch in s:
        if esc: cur += ch; esc = False
        elif q and ch == "\\": esc = True
        elif ch == "\"": q = not q
        elif not q and ch == ",": out.append(cur.strip()); cur = ""
        else: cur += ch
    out.append(cur.strip())
    return out
checks, inrows, none = [], False, False
for line in sys.stdin.read().splitlines():
    if line.startswith("checks:") and "no CI checks" in line:
        none = True
    elif line.startswith("checks[") and line.rstrip().endswith("{name,conclusion}:"):
        inrows = True
    elif inrows and line.startswith(("  ", "\t")):
        f = fields(line.strip())
        if len(f) == 2:
            checks.append({"name": f[0], "conclusion": f[1]})
    else:
        inrows = False
if not checks and not none:
    sys.exit(1)
counts = {}
for c in checks:
    counts[c["conclusion"]] = counts.get(c["conclusion"], 0) + 1
failing = {"fail", "failure", "cancel", "cancelled", "error", "timed_out", "action_required"}
pending = {"pending", "queued", "in_progress", "waiting", "expected"}
green = {"pass", "success", "skip", "skipping", "neutral"}
if not checks: state = "none"
elif failing & set(counts): state = "failing"
elif pending & set(counts): state = "pending"
elif set(counts) <= green: state = "passing"
else: state = "unknown"
print(json.dumps({"state": state, "total": len(checks), "counts": counts, "checks": checks}))
') || unavailable read-failed "gh-axi pr checks printed no readable checks table"
    if [ "$max_age" -gt 0 ] && mkdir -p "$cache_dir" 2>/dev/null; then
      if tmp=$(mktemp "$cache_dir/.checks.XXXXXX" 2>/dev/null); then
        if ! { printf '%s' "$parsed" | jq -cn --arg pr "$pr" --argjson at "$fetched" \
          '{pr:$pr, fetched_at:$at, body:input}' > "$tmp" && mv -f "$tmp" "$cache"; }; then
          rm -f "$tmp"
        fi
      fi
    fi
  fi
  printf '%s' "$parsed" | emit --arg pr "$pr" --argjson fetched "$fetched" --argjson cached "$cached" \
    '{schema:$schema, task:$task, generated:$now, available:true, pr:$pr,
      fetched_at:$fetched, cached:$cached} + input'
}

# --- queue-order ----------------------------------------------------------
read_queue_order() {
  local data="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
  local config="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
  local path present=false active
  path=$(fm_queue_order_path "$data")
  if [ -L "$path" ]; then
    emit --arg detail "data/queue-order is a symlink and cannot be read safely" \
      '{schema:$schema, generated:$now, available:false, reason:"unreadable", detail:$detail}'
    return 0
  fi
  if [ -e "$path" ]; then
    present=true
    if [ ! -f "$path" ] || [ ! -r "$path" ]; then
      emit --arg detail "data/queue-order cannot be read or is not a regular file" \
        '{schema:$schema, generated:$now, available:false, reason:"unreadable", detail:$detail}'
      return 0
    fi
  fi
  if ! active=$(fm_queue_order_active "$FM_HOME" "$data" "$config" 2>/dev/null); then
    emit --arg detail "data/queue-order or this home's backlog cannot be read" \
      '{schema:$schema, generated:$now, available:false, reason:"unreadable", detail:$detail}'
    return 0
  fi
  printf '%s' "$active" | emit -Rs --argjson present "$present" \
    '{schema:$schema, generated:$now, available:true, present:$present,
      order:(input | split("\n") | map(select(length > 0)))}'
}

case "$SUB" in
  screen) read_screen ;;
  commits) read_commits ;;
  validation) read_validation ;;
  gate-runs) read_gate_runs ;;
  checks) read_checks ;;
  queue-order) read_queue_order ;;
esac
