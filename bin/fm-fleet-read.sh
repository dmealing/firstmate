#!/usr/bin/env bash
# jq programs below are single-quoted on purpose; their $names are jq variables.
# shellcheck disable=SC2016
# fm-fleet-read.sh - zero-token, read-only JSON reads of one firstmate home for
# outside tools: a worker's recent screen, a task's validation state, its
# commits, its PR checks, its change digest, the home's gate runs and change
# digests over a window, the home's explicit queue order, and the
# home's estate hold status.
#
# Usage (FM_HOME must be set explicitly; there is no default home):
#   fm-fleet-read.sh screen <task> [--lines N]       N: 1-200, default 40
#   fm-fleet-read.sh validation <task>
#   fm-fleet-read.sh commits <task> [--limit N]      N: 1-500, default 50
#   fm-fleet-read.sh checks <task> [--max-age SECS]  default 60; 0 skips the cache
#   fm-fleet-read.sh gate-runs [--days N | --since EPOCH]   default 7 days
#   fm-fleet-read.sh digest <task>
#   fm-fleet-read.sh digests [--days N | --since EPOCH]     default 30 days
#   fm-fleet-read.sh queue-order
#   fm-fleet-read.sh hold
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
#   - screen calls only the runtime backend's capture adapters
#     (fm_backend_capture and optional fm_backend_capture_ansi in
#     bin/fm-backend.sh), never bin/fm-peek.sh, whose
#     supervision guard keeps episode state under state/. A remote second mate
#     reports available false rather than reaching over the network, and so
#     does a herdr task whose server is not running, since herdr's capture
#     would start it.
#   - validation and gate-runs open no-mistakes' local state database with
#     SQLite mode=ro (located by fm_nm_state_db in bin/fm-nm-run-lib.sh) and
#     never call the no-mistakes CLI or its daemon. validation locates it from
#     the task's local copy; gate-runs locates one database from FM_HOME.
#   - commits runs `git --no-optional-locks log` in the task's local copy.
#   - digest and digests read the change digest files under data/<task>/
#     (bin/fm-change-digest-lib.sh owns them). digest accepts a task whose
#     metadata is gone; for a live task it measures provenance and line counts
#     read-only from task metadata and the local copy, and uses the recorded file
#     instead when that measurement finds no changed file.
#   - checks calls `gh-axi pr checks` for the task's recorded pr=. Its brief
#     cache is the one write, kept outside every home under
#     FM_FLEET_READ_CACHE (default ${XDG_CACHE_HOME:-~/.cache}/firstmate/fleet-read).
#   - queue-order reads data/queue-order and filters it against this home's
#     backlog through bin/fm-queue-order-lib.sh without writing anything.
#   - hold reads state/estate-hold.json (bin/fm-estate-hold-lib.sh) and counts
#     running ship/scout workers in this home without starting any backend
#     server.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

usage() {
  sed -n '/^# Usage/,/^#$/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

die_usage() { printf 'fm-fleet-read: %s\n' "$1" >&2; usage >&2; exit 2; }
die() { printf 'fm-fleet-read: %s\n' "$1" >&2; exit 1; }

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
  screen|validation|commits|checks|gate-runs|digest|digests|queue-order|hold) SUB=$1; shift ;;
  '') die_usage "missing subcommand" ;;
  *) die_usage "unknown subcommand '$1'" ;;
esac

[ -n "${FM_HOME:-}" ] || die "FM_HOME must be set explicitly to the home to read"
[ -d "$FM_HOME" ] || die "FM_HOME is not a directory: $FM_HOME"
command -v jq >/dev/null 2>&1 || die "jq not found"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="$FM_HOME/data"

# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-nm-run-lib.sh
. "$SCRIPT_DIR/fm-nm-run-lib.sh"
# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-change-digest-lib.sh
. "$SCRIPT_DIR/fm-change-digest-lib.sh"
# shellcheck source=bin/fm-queue-order-lib.sh
. "$SCRIPT_DIR/fm-queue-order-lib.sh"
# shellcheck source=bin/fm-estate-hold-lib.sh
. "$SCRIPT_DIR/fm-estate-hold-lib.sh"

TASK=
OPT_N=
OPT_SINCE=
OPT_DAYS=
if [ "$SUB" != gate-runs ] && [ "$SUB" != digests ] && [ "$SUB" != queue-order ] && [ "$SUB" != hold ]; then
  [ $# -gt 0 ] || die_usage "$SUB needs a task id"
  TASK=$1
  shift
fi
while [ $# -gt 0 ]; do
  case "$SUB:$1" in
    screen:--lines|commits:--limit|checks:--max-age)
      [ $# -ge 2 ] || die_usage "$1 needs a value"
      OPT_N=$2; shift 2 ;;
    gate-runs:--days|digests:--days) [ $# -ge 2 ] || die_usage "$1 needs a value"; OPT_DAYS=$2; shift 2 ;;
    gate-runs:--since|digests:--since) [ $# -ge 2 ] || die_usage "$1 needs a value"; OPT_SINCE=$2; shift 2 ;;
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
  # A change digest outlives its task's metadata, so digest also accepts a
  # task that has only a data directory left.
  if [ ! -f "$META" ] && { [ "$SUB" != digest ] || [ ! -d "$DATA/$TASK" ]; }; then
    die "no task '$TASK' in $STATE"
  fi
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
  local lines=${OPT_N:-40} backend target text ansi_text has_ansi=0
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
  ansi_text=
  if ansi_text=$(fm_backend_on_meta_socket "$META" fm_backend_capture_ansi "$backend" "$target" "$lines" "fm-$TASK" 2>/dev/null); then
    ansi_text=$(printf '%s\n' "$ansi_text" | tail -n "$lines")
    has_ansi=1
  fi
  if [ "$has_ansi" -eq 1 ]; then
    printf '%s\0%s' "$text" "$ansi_text" | emit -Rs --arg backend "$backend" --argjson requested "$lines" \
      'input | split("\u0000") | .[0] as $text | .[1] as $ansi
       | {schema:$schema, task:$task, generated:$now, available:true, backend:$backend,
          lines_requested:$requested,
          lines:($text | split("\n")), ansi_lines:($ansi | split("\n")), text:$text}'
  else
    printf '%s' "$text" | emit -Rs --arg backend "$backend" --argjson requested "$lines" \
      'input as $text | {schema:$schema, task:$task, generated:$now, available:true, backend:$backend,
        lines_requested:$requested,
        lines:($text | split("\n")), text:$text}'
  fi
}

# --- commits --------------------------------------------------------------
read_commits() {
  local limit=${OPT_N:-50} wt branch base_ref head log total
  num_or_die "$limit" 1 500 --limit
  wt=$(meta worktree)
  [ -n "$wt" ] && [ -d "$wt" ] || unavailable no-worktree "the task has no local copy on this machine"
  g() { git -C "$wt" --no-optional-locks "$@"; }
  branch=$(meta branch)
  head=HEAD
  if [ -n "$branch" ] && g show-ref --verify --quiet "refs/heads/$branch"; then
    head="refs/heads/$branch"
  fi
  base_ref=$(fm_task_base_ref "$META" "$wt" "$head" "$FM_HOME/config") \
    || unavailable no-base "no base branch found in the local copy"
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
def document(raw):
    try:
        doc = json.loads(raw) if raw else None
    except ValueError:
        return {}
    return doc if isinstance(doc, dict) else {}
def findings(doc):
    items = doc.get("findings")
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
            doc = document(s["findings_json"])
            fs = findings(doc)
            step["finding_count"] = len(fs)
            step["risk_level"] = doc.get("risk_level") or None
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

# --- digest and digests (change digests, read-only) -----------------------
read_digest() {
  local path prov=null live=null recorded=null source=null
  path=$(fm_change_digest_path "$DATA" "$TASK")
  [ -f "$path" ] && [ ! -L "$path" ] || unavailable no-digest "the task has no change digest"
  jq -es 'length == 1 and (.[0] | type == "object")' "$path" >/dev/null 2>&1 \
    || unavailable digest-unreadable "the change digest is not a JSON object"
  if [ -f "$META" ]; then
    live=$(fm_change_digest_provenance "$META" "$FM_HOME/config" 2>/dev/null) || live=null
  fi
  path=$(fm_change_digest_provenance_path "$DATA" "$TASK")
  if [ -f "$path" ] && [ ! -L "$path" ]; then
    recorded=$(jq -cs 'if length == 1 and (.[0] | type) == "object" then .[0] else null end' "$path" 2>/dev/null) \
      || recorded=null
  fi
  if printf '%s' "$live" | jq -e '(.files // []) | length > 0' >/dev/null 2>&1; then
    prov=$live source='"live"'
  elif [ "$recorded" != null ]; then
    prov=$recorded source='"recorded"'
  elif [ "$live" != null ]; then
    prov=$live source='"live"'
  fi
  printf '%s\n' "$prov" | emit --slurpfile d "$(fm_change_digest_path "$DATA" "$TASK")" \
    --argjson source "$source" \
    --arg want "$FM_CHANGE_DIGEST_SCHEMA" '
    input as $prov
    | $d[0] as $dg
    | (($prov.files // null) | if . == null then null else map({key: .path, value: .}) | from_entries end) as $byfile
    | def paths: [(.files // [])[]? | strings];
      ([$dg.groups // [] | .[]? | select(type == "object") | paths[]]) as $listed
    | {schema:$schema, task:$task, generated:$now, available:true,
       schema_ok: ($dg.schema == $want),
       flagged: (($dg.flags // []) | if type == "array" then length > 0 else true end),
       digest: $dg,
       provenance: $prov, provenance_source: $source,
       group_lines: (if $byfile == null then null else
         [$dg.groups // [] | .[]? | select(type == "object")
          | {type, files: paths,
             added: ([paths[] | $byfile[.].added // 0] | add // 0),
             removed: ([paths[] | $byfile[.].removed // 0] | add // 0)}] end),
       unlisted_files: (if $byfile == null then null else
         [($byfile | keys[]) | select(. as $f | $listed | index($f) | not)] end)}'
}

read_digests() {
  local since out
  need_python
  if [ -n "$OPT_SINCE" ]; then
    num_or_die "$OPT_SINCE" 0 99999999999 --since
    since=$OPT_SINCE
  else
    num_or_die "${OPT_DAYS:-30}" 1 3650 --days
    since=$((NOW - ${OPT_DAYS:-30} * 86400))
  fi
  out=$(python3 - "$FM_HOME" "$since" "$FM_CHANGE_DIGEST_SCHEMA" <<'PY'
import glob, json, os, sys
home, since, want = sys.argv[1], int(sys.argv[2]), sys.argv[3]
rank = {"low": 0, "small": 0, "medium": 1, "high": 2, "large": 2}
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
def highest(groups, key):
    vals = [g[key] for g in groups if isinstance(g, dict) and isinstance(g.get(key), str) and g[key] in rank]
    return max(vals, key=lambda v: rank[v]) if vals else None
rows = []
for path in glob.glob(os.path.join(home, "data", "*", "change-digest.json")):
    if os.path.islink(path) or not os.path.isfile(path):
        continue
    mtime = int(os.path.getmtime(path))
    if mtime < since:
        continue
    task = os.path.basename(os.path.dirname(path))
    row = {"task": task, "written_at": mtime}
    try:
        with open(path, encoding="utf-8") as fh:
            d = json.load(fh)
        if not isinstance(d, dict):
            raise ValueError("not an object")
    except (OSError, ValueError):
        row["valid"] = False
        rows.append(row)
        continue
    groups = d.get("groups") if isinstance(d.get("groups"), list) else []
    raw = d.get("flags")
    flags = raw if isinstance(raw, list) else []
    unchecked = not (raw is None or raw is False or isinstance(raw, list))
    prov = {}
    ppath = os.path.join(os.path.dirname(path), "change-digest.provenance.json")
    try:
        with open(ppath, encoding="utf-8") as fh:
            p = json.load(fh)
        if isinstance(p, dict):
            prov = p
    except (OSError, ValueError):
        pass
    m = meta(os.path.join(home, "state", task + ".meta"))
    row.update({
        "valid": d.get("schema") == want,
        "live": bool(m),
        "pr_url": d.get("pr_url"),
        "forge": d.get("forge"),
        "summary": d.get("summary"),
        "types": sorted({g.get("type") for g in groups if isinstance(g, dict) and isinstance(g.get("type"), str)}),
        "groups": len(groups),
        "flags": len(flags),
        "flagged": unchecked or len(flags) > 0,
        "size": highest(groups, "size"),
        "risk": highest(groups, "risk"),
        "harness": prov.get("harness") or m.get("harness") or None,
        "model": prov.get("model") or m.get("model") or None,
        "effort": prov.get("effort") or m.get("effort") or None,
        "lines": prov.get("lines"),
    })
    rows.append(row)
rows.sort(key=lambda r: (-r["written_at"], r["task"]))
print(json.dumps({"available": True, "count": len(rows),
                  "flagged": sum(1 for r in rows if r.get("flagged")), "digests": rows}))
PY
) || { emit --argjson since "$since" '{schema:$schema, generated:$now, since:$since, available:false, reason:"read-failed"}'; return 0; }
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

# --- hold (estate hold record and running worker count, read-only) --------
read_hold() {
  local rc=0
  fm_estate_hold_read "$STATE" || rc=$?
  case "$rc" in
    0)
      fm_estate_hold_running_workers "$STATE"
      emit \
        --arg mode "$FM_ESTATE_HOLD_MODE" \
        --arg actor "$FM_ESTATE_HOLD_ACTOR" \
        --arg set_at "$FM_ESTATE_HOLD_SET_AT" \
        --argjson set_at_epoch "$FM_ESTATE_HOLD_SET_AT_EPOCH" \
        --arg has_reason "$FM_ESTATE_HOLD_HAS_REASON" \
        --arg reason "$FM_ESTATE_HOLD_REASON" \
        --argjson running "$FM_ESTATE_HOLD_RUNNING_COUNT" \
        --argjson running_workers "$FM_ESTATE_HOLD_RUNNING_JSON" \
        --argjson stopped_workers "$FM_ESTATE_HOLD_STOPPED_JSON" \
        --argjson stopped_validations "$FM_ESTATE_HOLD_STOPPED_VALIDATIONS_JSON" \
        '{schema:$schema, generated:$now, available:true, held:true,
          mode:$mode, actor:$actor, set_at:$set_at, set_at_epoch:$set_at_epoch,
          reason:(if $has_reason == "1" then $reason else null end),
          running:$running, running_workers:$running_workers,
          stopped_workers:$stopped_workers, stopped_validations:$stopped_validations}'
      ;;
    1)
      fm_estate_hold_running_workers "$STATE"
      emit \
        --argjson running "$FM_ESTATE_HOLD_RUNNING_COUNT" \
        --argjson running_workers "$FM_ESTATE_HOLD_RUNNING_JSON" \
        '{schema:$schema, generated:$now, available:true, held:false,
          mode:null, actor:null, set_at:null, set_at_epoch:null, reason:null,
          running:$running, running_workers:$running_workers,
          stopped_workers:[], stopped_validations:[]}'
      ;;
    *)
      emit --arg detail "$FM_ESTATE_HOLD_ERROR" \
        '{schema:$schema, generated:$now, available:false, reason:"hold-unreadable", detail:$detail}'
      ;;
  esac
}

case "$SUB" in
  screen) read_screen ;;
  commits) read_commits ;;
  validation) read_validation ;;
  gate-runs) read_gate_runs ;;
  checks) read_checks ;;
  queue-order) read_queue_order ;;
  digest) read_digest ;;
  digests) read_digests ;;
  hold) read_hold ;;
esac
