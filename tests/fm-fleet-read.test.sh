#!/usr/bin/env bash
# Behavior tests for bin/fm-fleet-read.sh, the read-only JSON reads an outside
# tool calls against a firstmate home. Each case builds a private home with
# task metadata, a real git task copy, a SQLite state database shaped like
# no-mistakes' own under a private NM_HOME, and fake tmux and gh-axi tools that
# log every invocation, then reads only through the script's public commands.
# Every case also proves the home is byte-for-byte unchanged afterwards.
set -eu

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

fm_git_identity
TMP_ROOT=$(fm_test_tmproot fm-fleet-read)
READ="$ROOT/bin/fm-fleet-read.sh"
NOW=$(date +%s)

# make_case <name>: echo a case dir holding a home (fmhome/state, fmhome/data,
# fmhome/projects/app as the registered project clone), a task copy (wt) on
# branch fm/task with two commits past main, the task's meta, an empty NM_HOME
# (nm), a cache dir, and a fakebin with logging tmux and gh-axi stand-ins.
make_case() {
  local d=$TMP_ROOT/$1 fakebin
  mkdir -p "$d/fmhome/state" "$d/fmhome/data" "$d/fmhome/config" "$d/nm" "$d/cache"
  fm_git_init_commit "$d/fmhome/projects/app"
  git -C "$d/fmhome/projects/app" worktree add -q -b fm/task "$d/wt"
  printf 'one\n' > "$d/wt/one.txt"
  git -C "$d/wt" add one.txt && git -C "$d/wt" commit -qm 'first change'
  printf 'two\n' > "$d/wt/two.txt"
  git -C "$d/wt" add two.txt && git -C "$d/wt" commit -qm 'second change'
  fm_write_meta "$d/fmhome/state/task.meta" \
    "window=fmsess:fm-task" \
    "endpoint_task_id=task" \
    "worktree=$d/wt" \
    "project=$d/fmhome/projects/app" \
    "kind=ship" \
    "mode=no-mistakes" \
    "branch=fm/task"
  fakebin=$(fm_fakebin "$d")
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_LOG"
[ "$1" != -S ] || shift 2
case "$1" in
  capture-pane)
    case " $* " in
      *" -e "*)
        [ "${FAKE_TMUX_ANSI_FAIL:-0}" != 1 ] || exit 1
        for i in 1 2 3 4 5 6; do printf '\033[32mscreen line %s\033[0m\n' "$i"; done
        ;;
      *)
        for i in 1 2 3 4 5 6; do printf 'screen line %s\n' "$i"; done
        ;;
    esac
    ;;
  *) exit 1 ;;
esac
SH
  cat > "$fakebin/gh-axi" <<'SH'
#!/usr/bin/env bash
printf 'gh-axi %s\n' "$*" >> "$FAKE_LOG"
cat "$FAKE_CHECKS"
SH
  chmod +x "$fakebin/tmux" "$fakebin/gh-axi"
  : > "$d/log"
  printf '%s\n' "$d"
}

# rd <case-dir> <args...>: run the script against the case's home and tools.
rd() {
  local d=$1
  shift
  env -u FM_STATE_OVERRIDE -u FM_CONFIG_OVERRIDE -u TMUX FM_HOME="$d/fmhome" NM_HOME="$d/nm" \
    FM_FLEET_READ_CACHE="$d/cache" FAKE_LOG="$d/log" FAKE_CHECKS="$d/checks.toon" \
    PATH="$d/fakebin:$PATH" "$READ" "$@"
}

# home_digest <case-dir>: a fingerprint of every path, size, and mtime under
# the home and the task copy, so a case can prove the reads wrote nothing.
home_digest() {
  local format=(-c '%n %s %Y')
  stat -c '' "$1" >/dev/null 2>&1 || format=(-f '%N %z %m')
  find "$1/fmhome" "$1/wt" -exec stat "${format[@]}" {} + | sort | cksum
}

# seed_db <case-dir>: build nm/state.sqlite from stdin rows, times as offsets
# from NOW:
#   repo <id> <working_path>
#   run <id> <repo-id> <branch> <status> <created-offset>
#   step <run-id> <order> <name> <status> <findings-json|->
seed_db() {
  SEED_ROWS=$(cat) python3 - "$1/nm/state.sqlite" "$NOW" <<'PY'
import os, sqlite3, sys
db = sqlite3.connect(sys.argv[1]); now = int(sys.argv[2])
db.executescript("""
CREATE TABLE repos (id TEXT PRIMARY KEY, working_path TEXT NOT NULL UNIQUE);
CREATE TABLE runs (id TEXT PRIMARY KEY, repo_id TEXT, branch TEXT, head_sha TEXT, base_sha TEXT,
  status TEXT, pr_url TEXT, error TEXT, created_at INTEGER, updated_at INTEGER);
CREATE TABLE step_results (id TEXT PRIMARY KEY, run_id TEXT, step_name TEXT, step_order INTEGER,
  status TEXT, exit_code INTEGER, duration_ms INTEGER, log_path TEXT, findings_json TEXT, error TEXT,
  started_at INTEGER, completed_at INTEGER, skip_reason TEXT);
""")
for n, line in enumerate(os.environ["SEED_ROWS"].splitlines()):
    f = line.split(" ", 5)
    if f[0] == "repo":
        db.execute("INSERT INTO repos VALUES (?, ?)", (f[1], f[2]))
    elif f[0] == "run":
        t = now + int(f[5])
        db.execute("INSERT INTO runs VALUES (?,?,?,?,?,?,?,?,?,?)",
                   (f[1], f[2], f[3], "a" * 40, "b" * 40, f[4], None, None, t, t))
    elif f[0] == "step":
        db.execute("INSERT INTO step_results VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)",
                   ("s%d" % n, f[1], f[3], int(f[2]), f[4], 0, 10, None,
                    None if f[5] == "-" else f[5], None, now, now, None))
db.commit()
PY
}

field() { printf '%s\n' "$1" | jq -cS "$2"; }

test_screen_reads_the_backend_capture_and_sends_no_keys() {
  local d out before expected_log
  d=$(make_case screen)
  before=$(home_digest "$d")
  out=$(rd "$d" screen task --lines 4)
  assert_equals '"fm-fleet-read.screen.v1"' "$(field "$out" .schema)" 'schema'
  assert_equals '["screen line 3","screen line 4","screen line 5","screen line 6"]' "$(field "$out" .lines)" 'last N lines'
  assert_equals '"screen line 3\nscreen line 4\nscreen line 5\nscreen line 6"' "$(field "$out" .text)" 'plain text unchanged'
  assert_equals '["\u001b[32mscreen line 3\u001b[0m","\u001b[32mscreen line 4\u001b[0m","\u001b[32mscreen line 5\u001b[0m","\u001b[32mscreen line 6\u001b[0m"]' \
    "$(field "$out" .ansi_lines)" 'tmux ANSI lines'
  assert_equals '4' "$(field "$out" .lines_requested)" 'requested lines'
  expected_log=$(printf '%s\n%s' 'capture-pane -p -t fmsess:fm-task -S -4' 'capture-pane -p -e -t fmsess:fm-task -S -4')
  assert_equals "$expected_log" "$(cat "$d/log")" 'only plain and ansi captures reached tmux'
  assert_equals "$before" "$(home_digest "$d")" 'screen wrote to the home or task copy'
  fm_write_meta "$d/fmhome/state/mate.meta" "kind=secondmate" "remote_host=elsewhere" "window=x:y"
  out=$(rd "$d" screen mate)
  assert_equals '{"available":false,"reason":"remote"}' "$(field "$out" '{available,reason}')" 'remote mate'
  assert_equals "$expected_log" "$(cat "$d/log")" 'a remote mate was captured locally'
  : > "$d/log"
  printf 'tmux_socket=%s\n' "$d/sock" >> "$d/fmhome/state/task.meta"
  rd "$d" screen task --lines 4 >/dev/null
  expected_log=$(printf '%s\n%s' "-S $d/sock capture-pane -p -t fmsess:fm-task -S -4" "-S $d/sock capture-pane -p -e -t fmsess:fm-task -S -4")
  assert_equals "$expected_log" "$(cat "$d/log")" 'captures used the recorded tmux server'
  cat > "$d/fakebin/herdr" <<'SH'
#!/usr/bin/env bash
printf 'herdr %s\n' "$*" >> "$FAKE_LOG"
printf '{"server":{"running":false}}\n'
SH
  chmod +x "$d/fakebin/herdr"
  : > "$d/log"
  fm_write_meta "$d/fmhome/state/herd.meta" "backend=herdr" "window=sess:w1:p2"
  out=$(rd "$d" screen herd)
  assert_equals '{"available":false,"reason":"capture-failed"}' "$(field "$out" '{available,reason}')" 'stopped herdr'
  assert_equals 'herdr status --json --session sess' "$(cat "$d/log")" 'a stopped herdr server was only queried'
  pass 'screen returns bounded capture text and ansi_lines without steering'
}

test_screen_ansi_lines_for_herdr_failure_and_unsupported_runtime() {
  local d out before htag
  d=$(make_case screen-ansi)
  fm_write_meta "$d/fmhome/state/herd.meta" "backend=herdr" "window=sess:w1:p2"
  fm_write_meta "$d/fmhome/state/hctask.meta" "backend=hc" "window=hcsess:t1"
  before=$(home_digest "$d")

  # 1. tmux ANSI capture failure omits ansi_lines while keeping lines and text intact.
  out=$(FAKE_TMUX_ANSI_FAIL=1 rd "$d" screen task --lines 3)
  assert_equals 'true' "$(field "$out" .available)" 'tmux fallback available'
  assert_equals '["screen line 4","screen line 5","screen line 6"]' "$(field "$out" .lines)" 'tmux fallback lines'
  assert_equals '"screen line 4\nscreen line 5\nscreen line 6"' "$(field "$out" .text)" 'tmux fallback text'
  assert_equals 'false' "$(field "$out" 'has("ansi_lines")')" 'ansi_lines omitted when tmux -e fails'

  # 2. Stub herdr returns ansi_lines via `pane read ... --format ansi` and keeps lines/text plain.
  cat > "$d/fakebin/herdr" <<'SH'
#!/usr/bin/env bash
printf 'herdr %s\n' "$*" >> "$FAKE_LOG"
case "$1 ${2:-}" in
  "status --json")
    printf '{"client":{"protocol":19},"server":{"running":true,"compatible":true,"protocol":19}}\n'
    ;;
  "pane get")
    printf '{"result":{"pane":{"scroll":{"viewport_rows":10}}}}\n'
    ;;
  "pane read")
    case " $* " in
      *" --format ansi "*)
        [ "${FAKE_HERDR_ANSI_FAIL:-0}" != 1 ] || exit 1
        printf '\033[31mherdr 1\033[0m\n\033[33mherdr 2\033[0m\n\033[34mherdr 3\033[0m\n'
        ;;
      *)
        printf 'herdr 1\nherdr 2\nherdr 3\n'
        ;;
    esac
    ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$d/fakebin/herdr"
  : > "$d/log"
  out=$(rd "$d" screen herd --lines 2)
  assert_equals 'true' "$(field "$out" .available)" 'herdr screen available'
  assert_equals '["herdr 2","herdr 3"]' "$(field "$out" .lines)" 'herdr plain lines'
  assert_equals '"herdr 2\nherdr 3"' "$(field "$out" .text)" 'herdr plain text'
  assert_equals '["\u001b[33mherdr 2\u001b[0m","\u001b[34mherdr 3\u001b[0m"]' \
    "$(field "$out" .ansi_lines)" 'herdr ansi_lines'
  assert_grep 'herdr pane read w1:p2 --source recent --lines 10 --format ansi' "$d/log" \
    'herdr ansi capture did not request --format ansi'

  # 3. Stub herdr ANSI capture failure omits ansi_lines while keeping lines and text intact.
  out=$(FAKE_HERDR_ANSI_FAIL=1 rd "$d" screen herd --lines 2)
  assert_equals 'true' "$(field "$out" .available)" 'herdr fallback available'
  assert_equals '["herdr 2","herdr 3"]' "$(field "$out" .lines)" 'herdr fallback lines'
  assert_equals '"herdr 2\nherdr 3"' "$(field "$out" .text)" 'herdr fallback text'
  assert_equals 'false' "$(field "$out" 'has("ansi_lines")')" 'ansi_lines omitted when herdr --format ansi fails'

  # 4. Runtime backend without formatted capture support omits ansi_lines.
  htag=$(FM_HOME="$d/fmhome" bash -c '. "$1/bin/fm-backend-hometag-lib.sh"; fm_backend_hometag' _ "$ROOT")
  cat > "$d/fakebin/hc" <<SH
#!/usr/bin/env bash
case "\$1" in
  get) printf '{"state":"live","labels":{"firstmate.task":"fm-hctask","firstmate.home":"%s"}}\n' "$htag" ;;
  read) printf 'hc line 1\nhc line 2\n' ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$d/fakebin/hc"
  ln -sf hc "$d/fakebin/herdr-core"
  out=$(FM_HC_BIN="$d/fakebin/hc" rd "$d" screen hctask --lines 2)
  assert_equals 'true' "$(field "$out" .available)" 'hc screen available'
  assert_equals '["hc line 1","hc line 2"]' "$(field "$out" .lines)" 'hc plain lines'
  assert_equals '"hc line 1\nhc line 2"' "$(field "$out" .text)" 'hc plain text'
  assert_equals 'false' "$(field "$out" 'has("ansi_lines")')" 'ansi_lines omitted for unsupported runtime'

  assert_equals "$before" "$(home_digest "$d")" 'ansi screen reads wrote to the home or task copy'
  pass 'screen supplies ansi_lines for herdr and omits it on failure or unsupported runtimes'
}

test_commits_lists_the_task_branch_since_its_base() {
  local d out before
  d=$(make_case commits)
  before=$(home_digest "$d")
  out=$(rd "$d" commits task)
  assert_equals '["second change","first change"]' "$(field "$out" '[.commits[].subject]')" 'newest first'
  assert_equals '{"base":"main","total":2,"truncated":false}' "$(field "$out" '{base,total,truncated}')" 'base and count'
  assert_equals "\"$(git -C "$d/wt" rev-parse HEAD)\"" "$(field "$out" '.commits[0].sha')" 'sha'
  out=$(rd "$d" commits task --limit 1)
  assert_equals '{"n":1,"total":2,"truncated":true}' "$(field "$out" '{n:(.commits|length),total,truncated}')" 'limit'
  assert_equals "$before" "$(home_digest "$d")" 'commits wrote to the home or task copy'
  git -C "$d/fmhome/projects/app" update-ref refs/remotes/origin/main main
  git -C "$d/fmhome/projects/app" commit -q --allow-empty -m 'another task landed'
  git -C "$d/wt" rebase -q main
  printf 'mode=local-only\n' >> "$d/fmhome/state/task.meta"
  : > "$d/fmhome/config/spawn-base-primary-checkout"
  out=$(rd "$d" commits task)
  assert_equals '["second change","first change"]' "$(field "$out" '[.commits[].subject]')" 'local landing listed as task work'
  assert_equals '"main"' "$(field "$out" .base)" 'local base'
  printf 'mode=no-mistakes\n' >> "$d/fmhome/state/task.meta"
  out=$(rd "$d" commits task)
  assert_equals '{"base":"origin/main","total":3}' "$(field "$out" '{base,total}')" 'publishing mode base'
  pass 'commits reads the branch range without touching the copy'
}

test_validation_reports_the_newest_run_steps_and_findings() {
  local d out before
  d=$(make_case validation)
  seed_db "$d" <<EOF
repo r1 $d/fmhome/projects/app
run old r1 fm/task failed -500
run new r1 fm/task running -100
run other r1 fm/other completed -50
step new 1 intent completed -
step new 2 review fix_review {"findings":[{"id":"f1","severity":"error","file":"a.sh","line":3,"description":"bad","action":"auto-fix"},{"id":"f2","severity":"info","file":"b.sh","line":null,"description":"note","action":"no-op"}],"risk_level":"low"}
step new 3 test pending -
step old 1 intent failed -
EOF
  before=$(home_digest "$d")
  out=$(rd "$d" validation task)
  assert_equals '{"id":"new","status":"running"}' "$(field "$out" '.run|{id,status}')" 'newest run on the branch'
  assert_equals '["intent:completed","review:fix_review","test:pending"]' "$(field "$out" '[.steps[]|.name+":"+.status]')" 'steps'
  assert_equals '"review"' "$(field "$out" .awaiting_step)" 'awaiting gate'
  assert_equals '[null,"low",null]' "$(field "$out" '[.steps[].risk_level]')" 'step risk levels'
  assert_equals '[["review","f1","error","a.sh",3],["review","f2","info","b.sh",null]]' \
    "$(field "$out" '[.findings[]|[.step,.id,.severity,.file,.line]]')" 'findings'
  assert_equals '{"error":1,"info":1}' "$(field "$out" .findings_by_severity)" 'severity counts'
  assert_equals '2' "$(field "$out" .runs_on_branch)" 'runs on branch'
  assert_equals "$before" "$(home_digest "$d")" 'validation wrote to the home'
  python3 - "$d/nm/state.sqlite" <<'PY'
import json, sqlite3, sys
db = sqlite3.connect(sys.argv[1])
db.execute("UPDATE step_results SET status = 'awaiting_approval', findings_json = ? WHERE run_id = 'new' AND step_name = 'review'",
           (json.dumps({"findings": [{"id": "big", "severity": "error", "description": "x" * 200000}]}),))
db.commit()
PY
  out=$(rd "$d" validation task)
  assert_equals '"review"' "$(field "$out" .awaiting_step)" 'first gate'
  assert_equals '200000' "$(field "$out" '.findings[0].description|length')" 'findings past the argument limit'
  mkdir -p "$d/workspace-nm"
  mv "$d/nm/state.sqlite" "$d/workspace-nm/state.sqlite"
  # shellcheck disable=SC2016
  printf '#!/usr/bin/env bash\n[ "$1" = "%s" ] && printf "%%s\\n" "%s"\n' "$d/wt" "$d/workspace-nm" > "$d/resolver"
  chmod +x "$d/resolver"
  printf '%s\n' "$d/resolver" > "$d/fmhome/config/nm-home-resolver"
  out=$(env -u NM_HOME -u FM_CONFIG_OVERRIDE HOME="$d" FM_HOME="$d/fmhome" "$READ" validation task)
  assert_equals '"new"' "$(field "$out" .run.id)" 'database resolved from the task copy'
  rm "$d/fmhome/config/nm-home-resolver"
  mv "$d/workspace-nm/state.sqlite" "$d/nm/state.sqlite"
  fm_write_meta "$d/fmhome/state/idle.meta" "project=$d/fmhome/projects/app" "branch=fm/idle" "worktree=$d/wt"
  out=$(rd "$d" validation idle)
  assert_equals '{"available":false,"reason":"no-runs"}' "$(field "$out" '{available,reason}')" 'no run'
  pass 'validation reads structured run state read-only'
}

test_checks_summarize_and_cache_the_recorded_pr() {
  local d out
  d=$(make_case checks)
  printf 'pr=https://github.com/acme/app/pull/7\n' >> "$d/fmhome/state/task.meta"
  cat > "$d/checks.toon" <<'EOF'
summary: "2 passed, 1 failed, 4 total"
checks[4]{name,conclusion}:
  Lint,pass
  "Unit, fast",fail
  Docs,skip
  Build,pass
EOF
  out=$(rd "$d" checks task)
  assert_equals '{"cached":false,"state":"failing","total":4}' "$(field "$out" '{cached,state,total}')" 'summary'
  assert_equals '{"fail":1,"pass":2,"skip":1}' "$(field "$out" .counts)" 'counts'
  assert_equals '"Unit, fast"' "$(field "$out" '.checks[1].name')" 'quoted name'
  assert_equals 'gh-axi pr checks 7 --repo acme/app' "$(cat "$d/log")" 'one gh-axi read'
  out=$(rd "$d" checks task)
  assert_equals 'true' "$(field "$out" .cached)" 'second read is cached'
  assert_equals '1' "$(grep -c '^gh-axi' "$d/log")" 'cache avoided a second read'
  out=$(rd "$d" checks task --max-age 0)
  assert_equals '2' "$(grep -c '^gh-axi' "$d/log")" '--max-age 0 reads again'
  printf 'checks: "0 passed, 0 failed - this PR has no CI checks configured"\n' > "$d/checks.toon"
  out=$(rd "$d" checks task --max-age 0)
  assert_equals '{"state":"none","total":0}' "$(field "$out" '{state,total}')" 'no checks'
  fm_write_meta "$d/fmhome/state/gl.meta" "pr=https://gitlab.example.com/g/p/-/merge_requests/3"
  out=$(rd "$d" checks gl)
  assert_equals '"unsupported-forge"' "$(field "$out" .reason)" 'gitlab'
  out=$(rd "$d" checks validationless 2>/dev/null) && fail 'unknown task accepted' || true
  fm_write_meta "$d/fmhome/state/nopr.meta" "kind=ship"
  out=$(rd "$d" checks nopr)
  assert_equals '"no-pr"' "$(field "$out" .reason)" 'no pr'
  assert_absent "$d/fmhome/cache" 'cache landed in the home'
  pass 'checks summarize the PR through gh-axi with a brief outside cache'
}

test_gate_runs_cover_this_home_within_the_window() {
  local d out before
  d=$(make_case gates)
  mkdir -p "$d/fmhome/projects/lib"
  seed_db "$d" <<EOF
repo r1 $d/fmhome/projects/app
repo r2 $d/fmhome/projects/lib
repo r3 $d/elsewhere/app
run live r1 fm/task completed -100
run gone r2 fm/gone failed -200
run stale r1 fm/task completed -900000
run foreign r3 fm/task completed -100
EOF
  printf '{"task":"gone","runs":[{"id":"gone","status":"failed"}]}\n' > "$d/fmhome/data/pipeline-spend.jsonl"
  before=$(home_digest "$d")
  out=$(rd "$d" gate-runs)
  assert_equals '[["live","task","app"],["gone","gone","lib"]]' "$(field "$out" '[.runs[]|[.id,.task,.project]]')" 'runs and tasks'
  assert_equals '{"completed":1,"failed":1}' "$(field "$out" .by_status)" 'status counts'
  out=$(rd "$d" gate-runs --days 30)
  assert_equals '3' "$(field "$out" .count)" 'wider window'
  out=$(rd "$d" gate-runs --since "$((NOW - 150))")
  assert_equals '["live"]' "$(field "$out" '[.runs[].id]')" 'since'
  assert_equals "$before" "$(home_digest "$d")" 'gate-runs wrote to the home'
  pass 'gate runs count this home only, attributed to tasks'
}

# write_digest <case-dir> <task> <flags-json>: a worker's change digest naming
# one.txt in a mechanics group and leaving two.txt unlisted.
write_digest() {
  mkdir -p "$1/fmhome/data/$2"
  cat > "$1/fmhome/data/$2/change-digest.json" <<JSON
{"schema":"fm-change-digest.v1","task":"$2","pr_url":"https://gitea.example/team/app/pulls/4","forge":"gitea",
 "summary":["Adds one file.","Adds another."],
 "groups":[{"type":"mechanics","why":"engine change","files":["one.txt"],"size":"small","risk":"high","confidence":"medium"}],
 "absent_expected":["prompt"],"flags":$3}
JSON
}

test_digest_shows_one_task_with_measured_lines() {
  local d out before
  d=$(make_case digest)
  printf '%s\n' harness=claude model=opus effort=high >> "$d/fmhome/state/task.meta"
  out=$(rd "$d" digest task)
  assert_equals '{"available":false,"reason":"no-digest"}' "$(field "$out" '{available,reason}')" 'no digest yet'
  write_digest "$d" task '[{"rule":"Mechanics without a prompt change","reason":"engine only"}]'
  before=$(home_digest "$d")
  out=$(rd "$d" digest task)
  assert_equals '"fm-fleet-read.digest.v1"' "$(field "$out" .schema)" 'schema'
  assert_equals '{"flagged":true,"schema_ok":true,"source":"live"}' \
    "$(field "$out" '{flagged,schema_ok,source:.provenance_source}')" 'flagged digest with live provenance'
  assert_equals '"https://gitea.example/team/app/pulls/4"' "$(field "$out" .digest.pr_url)" 'forge URL as given'
  assert_equals '{"effort":"high","harness":"claude","model":"opus"}' \
    "$(field "$out" '.provenance | {harness,model,effort}')" 'provenance from the task record'
  assert_equals '{"added":2,"files":2,"removed":0}' "$(field "$out" .provenance.lines)" 'measured branch lines'
  assert_equals '[{"added":1,"removed":0,"type":"mechanics"}]' \
    "$(field "$out" '[.group_lines[] | {type,added,removed}]')" 'lines per group'
  assert_equals '["two.txt"]' "$(field "$out" .unlisted_files)" 'a changed file no group lists'
  assert_equals "$before" "$(home_digest "$d")" 'digest wrote to the home or task copy'
  # After cleanup only the data directory is left: the recorded provenance answers.
  rm -f "$d/fmhome/state/task.meta"
  printf '%s\n' '{"task":"task","model":"sonnet","lines":{"files":1,"added":1,"removed":0},"files":[{"path":"one.txt","added":1,"removed":0,"binary":false}]}' \
    > "$d/fmhome/data/task/change-digest.provenance.json"
  out=$(rd "$d" digest task)
  assert_equals '{"model":"sonnet","source":"recorded"}' \
    "$(field "$out" '{model:.provenance.model,source:.provenance_source}')" 'recorded provenance after cleanup'
  # A live task whose local copy is gone falls back to the recorded counts.
  printf '%s\n' kind=ship "worktree=$d/gone" > "$d/fmhome/state/task.meta"
  out=$(rd "$d" digest task)
  assert_equals '{"files":1,"source":"recorded"}' \
    "$(field "$out" '{files:.provenance.lines.files,source:.provenance_source}')" 'unmeasurable live task'
  rm -f "$d/fmhome/state/task.meta"
  # Worker-written members of the wrong type are ignored, and unreadable flags show as flagged.
  printf '%s\n' '{"schema":"fm-change-digest.v1","groups":[{"type":"mechanics","files":["one.txt",7,{}],"size":["small"],"risk":{}}],"flags":"oops"}' \
    > "$d/fmhome/data/task/change-digest.json"
  out=$(rd "$d" digest task)
  assert_equals '{"added":1,"flagged":true}' "$(field "$out" '{flagged,added:.group_lines[0].added}')" 'mistyped members'
  out=$(rd "$d" digests)
  assert_equals '{"flagged":true,"risk":null,"size":null}' \
    "$(field "$out" '.digests[0] | {flagged,size,risk}')" 'mistyped members in the listing'
  : > "$d/fmhome/data/task/change-digest.json"
  out=$(rd "$d" digest task)
  assert_equals '{"available":false,"reason":"digest-unreadable"}' "$(field "$out" '{available,reason}')" 'empty digest'
  printf 'not json\n' > "$d/fmhome/data/task/change-digest.json"
  out=$(rd "$d" digest task)
  assert_equals '{"available":false,"reason":"digest-unreadable"}' "$(field "$out" '{available,reason}')" 'unreadable digest'
  pass 'digest shows the worker digest with firstmate-measured provenance and line counts'
}

test_digest_handles_large_provenance_over_380kb() {
  local d out before ppath bytes
  d=$(make_case digest-large-prov)
  rm -f "$d/fmhome/state/task.meta"
  mkdir -p "$d/fmhome/data/task"
  cat > "$d/fmhome/data/task/change-digest.json" <<'JSON'
{"schema":"fm-change-digest.v1","task":"task","pr_url":null,"forge":"none",
 "summary":["Large file list."],
 "groups":[{"type":"mechanics","why":"bulk update","files":["dir/sub/file_00000.txt"],"size":"large","risk":"low","confidence":"high"}],
 "absent_expected":[],"flags":[]}
JSON
  ppath="$d/fmhome/data/task/change-digest.provenance.json"
  python3 - "$ppath" <<'PY'
import json, sys
files = [{"path": f"dir/sub/file_{i:05d}.txt", "added": 1, "removed": 0, "binary": False} for i in range(5500)]
prov = {"schema": "fm-change-digest-provenance.v1", "task": "task", "model": "opus",
        "lines": {"files": len(files), "added": len(files), "removed": 0}, "files": files}
with open(sys.argv[1], "w", encoding="utf-8") as fh:
    json.dump(prov, fh)
PY
  bytes=$(wc -c < "$ppath" | tr -d ' ')
  [ "$bytes" -gt 389120 ] || fail "test fixture must exceed 380 KB, got $bytes bytes"
  before=$(home_digest "$d")
  out=$(rd "$d" digest task)
  assert_equals '{"available":true,"files":5500,"group_added":1,"source":"recorded","unlisted":5499}' \
    "$(field "$out" '{available,source:.provenance_source,files:.provenance.lines.files,group_added:.group_lines[0].added,unlisted:(.unlisted_files|length)}')" \
    'large provenance digest'
  assert_equals "$before" "$(home_digest "$d")" 'large digest wrote to the home or task copy'
  pass 'digest answers for a provenance record larger than 380 KB'
}

test_digests_list_recent_digests() {
  local d out before
  d=$(make_case digests)
  printf '%s\n' model=opus >> "$d/fmhome/state/task.meta"
  write_digest "$d" task '[{"rule":"r","reason":"q"}]'
  write_digest "$d" quiet '[]'
  touch -d '@'$((NOW - 40 * 86400)) "$d/fmhome/data/quiet/change-digest.json" 2>/dev/null \
    || touch -t "$(date -r $((NOW - 40 * 86400)) +%Y%m%d%H%M.%S)" "$d/fmhome/data/quiet/change-digest.json"
  mkdir -p "$d/fmhome/data/broken" && printf '[1]\n' > "$d/fmhome/data/broken/change-digest.json"
  before=$(home_digest "$d")
  out=$(rd "$d" digests)
  assert_equals '"fm-fleet-read.digests.v1"' "$(field "$out" .schema)" 'schema'
  assert_equals '{"count":2,"flagged":1}' "$(field "$out" '{count,flagged}')" 'default window skips the old digest'
  assert_equals '{"flagged":true,"forge":"gitea","live":true,"model":"opus","risk":"high","types":["mechanics"]}' \
    "$(field "$out" '.digests[] | select(.task == "task") | {flagged,forge,live,model,risk,types}')" 'one listed digest'
  assert_equals '{"valid":false}' "$(field "$out" '.digests[] | select(.task == "broken") | {valid}')" 'a broken digest is listed as invalid'
  out=$(rd "$d" digests --days 60)
  assert_equals '3' "$(field "$out" .count)" 'a wider window'
  assert_equals "$before" "$(home_digest "$d")" 'digests wrote to the home'
  pass 'digests lists recent change digests across the home'
}

test_refusals() {
  local d rc
  d=$(make_case refusals)
  set +e
  env -u FM_HOME "$READ" screen task >/dev/null 2>&1; rc=$?
  set -e
  expect_code 1 "$rc" 'FM_HOME unset'
  set +e
  rd "$d" screen ../task >/dev/null 2>&1; rc=$?
  set -e
  expect_code 1 "$rc" 'unsafe task id'
  set +e
  rd "$d" screen task --lines 999 >/dev/null 2>&1; rc=$?
  set -e
  expect_code 2 "$rc" 'lines out of range'
  set +e
  rd "$d" steer task >/dev/null 2>&1; rc=$?
  set -e
  expect_code 2 "$rc" 'unknown subcommand'
  out=$(rd "$d" validation task)
  assert_equals '"no-state"' "$(field "$out" .reason)" 'no database'
  assert_absent "$d/nm/state.sqlite" 'a missing database was created'
  pass 'bad input is refused and missing sources report unavailable'
}

test_queue_order_reads_active_order_without_writing() {
  local d out before
  d=$(make_case queue-order)
  cat > "$d/fmhome/data/backlog.md" <<'EOF'
# Backlog

## In flight
- [ ] live-run - Running ship (repo: app) (since 2026-12-20)
- [ ] live-held - Running held task (repo: app) (since 2026-12-20) (hold: decide) (hold-kind: captain)

## Queued
- [ ] q-1 - First queued (repo: app) (since 2026-12-20)
- [ ] q-2 - Second queued (repo: app) (since 2026-12-20)
- [ ] h-1 - Held queued (repo: app) (since 2026-12-20) (hold: confirm) (hold-kind: captain)

## Done
- [x] closed-1 - Finished (done 2026-12-20)
EOF
  before=$(home_digest "$d")
  out=$(rd "$d" queue-order)
  assert_equals '"fm-fleet-read.queue-order.v1"' "$(field "$out" .schema)" 'schema'
  assert_equals '{"available":true,"order":[],"present":false}' "$(field "$out" '{available,present,order}')" 'absent queue-order'
  assert_equals "$before" "$(home_digest "$d")" 'absent read wrote nothing'

  cat > "$d/fmhome/data/queue-order" <<'EOF'
# explicit order
closed-1
vanished
live-run
q-2
h-1
live-held
q-2
q-1
EOF
  before=$(home_digest "$d")
  out=$(rd "$d" queue-order)
  assert_equals '{"available":true,"order":["q-2","h-1","live-held","q-1"],"present":true}' \
    "$(field "$out" '{available,present,order}')" 'active queue-order filtered'
  assert_equals "$before" "$(home_digest "$d")" 'present read wrote nothing'

  rm -f "$d/fmhome/data/queue-order"
  ln -s "$d/fmhome/data/backlog.md" "$d/fmhome/data/queue-order"
  out=$(rd "$d" queue-order)
  assert_equals '{"available":false,"reason":"unreadable"}' "$(field "$out" '{available,reason}')" 'symlink unavailable'
  pass 'queue-order returns active queued and held ids read-only and marks symlinks unreadable'
}

test_hold_reads_estate_hold_record_and_running_count() {
  local d out before
  d=$(make_case hold)
  # Extend fake tmux so hold's read-only liveness probe sees task running.
  cat > "$d/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_LOG"
[ "$1" != -S ] || shift 2
case "$1" in
  display-message)
    case "$*" in
      *"#{pane_current_command}"*) printf 'codex\n' ;;
      *) printf 'fmsess\n' ;;
    esac
    ;;
  list-windows) printf 'fm-task\n' ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$d/fakebin/tmux"
  before=$(home_digest "$d")
  out=$(rd "$d" hold)
  assert_equals '"fm-fleet-read.hold.v1"' "$(field "$out" .schema)" 'hold schema'
  assert_equals '{"available":true,"held":false,"mode":null,"running":1,"running_workers":["task"],"stopped_validations":[],"stopped_workers":[]}' \
    "$(field "$out" '{available,held,mode,running,running_workers,stopped_validations,stopped_workers}')" 'no hold record'
  assert_equals "$before" "$(home_digest "$d")" 'hold read wrote to the home'

  cat > "$d/fmhome/state/estate-hold.json" <<'EOF'
{"schema":"fm-estate-hold.v1","mode":"finish","actor":"captain","set_at":"2026-12-22T18:00:00Z","set_at_epoch":1797962400,"reason":"pause queue","stopped_workers":["old-task"],"stopped_validations":[{"task":"old-task","run_id":"run-9"}]}
EOF
  before=$(home_digest "$d")
  out=$(rd "$d" hold)
  assert_equals '{"actor":"captain","available":true,"held":true,"mode":"finish","reason":"pause queue","running":1,"running_workers":["task"],"set_at":"2026-12-22T18:00:00Z","stopped_validations":[{"run_id":"run-9","task":"old-task"}],"stopped_workers":["old-task"]}' \
    "$(field "$out" '{actor,available,held,mode,reason,running,running_workers,set_at,stopped_validations,stopped_workers}')" 'active hold record'
  assert_equals "$before" "$(home_digest "$d")" 'active hold read wrote to the home'

  printf 'not json\n' > "$d/fmhome/state/estate-hold.json"
  out=$(rd "$d" hold)
  assert_equals '{"available":false,"reason":"hold-unreadable"}' \
    "$(field "$out" '{available,reason}')" 'malformed hold record'
  pass 'hold reports estate hold state, running count, and unreadable records without writing'
}

fm_test_run \
  test_screen_reads_the_backend_capture_and_sends_no_keys \
  test_screen_ansi_lines_for_herdr_failure_and_unsupported_runtime \
  test_commits_lists_the_task_branch_since_its_base \
  test_validation_reports_the_newest_run_steps_and_findings \
  test_checks_summarize_and_cache_the_recorded_pr \
  test_gate_runs_cover_this_home_within_the_window \
  test_digest_shows_one_task_with_measured_lines \
  test_digest_handles_large_provenance_over_380kb \
  test_digests_list_recent_digests \
  test_refusals \
  test_queue_order_reads_active_order_without_writing \
  test_hold_reads_estate_hold_record_and_running_count
