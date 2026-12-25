#!/usr/bin/env bash
# fm-deploy.sh - decide whether a project's merged work goes live by itself, and
# hand the deploy to the estate that owns the project.
#
# Usage:
#   fm-deploy.sh raise < signal.json
#   fm-deploy.sh run <project> [--event <event-id>]
#   fm-deploy.sh decline <deploy-id>
#   fm-deploy.sh open
#   fm-deploy.sh status [<project>]
#
# raise   The live checker's entry. It keeps the project's latest signal and
#         closes the deploys the checker has now seen live. Once the merges
#         have settled, when the project's switch is on it queues one
#         `check deploy-ready:<project>` wake; when the switch is off it
#         records the same decision `run` records and queues no wake, falling
#         back to the wake only if recording fails. The same merges under the
#         same switch state act again only after FM_DEPLOY_REPEAT_SECS (default
#         3600), while a switch change acts on the next pass without waiting.
# run     The dispatcher's entry (bin/fm-decision.sh). Decides from the latest
#         signal and prints one JSON object {verdict, summary, changed}. `changed`
#         is false when the project's last decision was the same one. A repeated
#         --event prints that event's own answer again and starts nothing.
#           held     something below forbids it; the summary says what
#           off      it would have been deployed, but the switch is off
#           started  the deploy was handed to the owning estate
#           nothing  nothing merged waits for a deploy
#         Exit 75 when another run holds the project, 1 when nothing could be
#         recorded.
# decline Closes a deploy the estate declined and never ran, by its deploy id.
#         Never for one that ran, failed, or may still be running. It no longer
#         holds its project, and its commit may be decided again under a new id.
#         Nothing else closes a job that is not seen live.
# open    One JSON line {id, project, commit, state} for each deploy not yet seen
#         live, for the live checker to look for.
# status  The last decision for each project, or for one.
#
# THE SWITCH. config/auto-deploy, one line for each project, `#` for comments:
#   <project> on|off [paused-with=<other project>]
# Without the file, without a line, or with a line that does not parse, the
# project is off. Off still decides and records what would have been deployed,
# directly from raise with no wake.
# paused-with holds this project while the other one is paused.
#
# NO DEPLOY NEEDED. When every merge changes only documents or CI files (a
# top-level README or .md, .rst or .adoc file, docs/, or .github/workflows/; never
# a changelog), the verdict is `nothing`. One other file in the burst and every
# rule below applies to the whole burst.
#
# WHAT MAY DEPLOY BY ITSELF. Every rule must hold, and whatever cannot be read
# counts against it. The settings are the Plan's own, read each time with
# `work-axi project show`; no copy is kept.
#   - deploy_how is `command`, with a command, an undo, and an ask of `never`.
#     An undo that starts "cannot be undone" always asks.
#   - The project is not paused: its ask is not `always`, its estate is not on
#     hold (bin/fm-estate-hold-lib.sh), and neither is true of paused-with.
#   - Exactly one second mate of data/secondmates.md, on this machine, lists it.
#   - The last merge is FM_DEPLOY_SETTLE_SECS (default 1800) old, unless a merged
#     task is an urgent fix.
#   - No merged task waits for something else to be live first.
#   - Every commit between the live one and the newest is a merged pull request
#     whose changed files are known, and none is on the always-ask list: a release
#     or version number, a data change, a hand-run repair or an operation, a live
#     setting or key, or live infrastructure (RISKS below).
#   - Every one of those pull requests has passed its checks, as follows.
#
# CHECKS PASSED. One pull request that is not proven holds the project's whole
# burst, and the evidence used is recorded for each.
#   1. When GitHub reports any check on the head, only GitHub counts: at least one
#      succeeded, and none failed or is still running.
#   2. Otherwise no-mistakes' own record of a finished run on that head decides:
#      Test and Lint both ran, exited 0, and left no finding, skip or override.
#   3. Only when no-mistakes' record was read and has no run for that pull
#      request, its section of the pull request text decides: both must say
#      "passed". A record for another head only shows that this head was never
#      checked, and a missing or unreadable database holds the project.
#
# ONE AT A TIME. state/deploy/<project>/ holds
#   signal.json       the checker's latest facts
#   raised            <epoch> <digest> of the last wake or off-switch decision
#   last.json         the last decision, with its reasons and evidence
#   jobs/<commit>.json  one deploy: {id, project, commit, estate, command, undo,
#                     items, state, at}. States: sending, sent, live, declined.
# A commit with a job that is not `declined` is never deployed again, and a
# project with a job that is `sending` or `sent` starts no other. A job is written
# before it is sent and is sent with the same delivery id every time, so a restart
# in between cannot send it twice. A job whose first send fm-send.sh refused
# before delivery (exit 1, or exit 6 when another actor holds the lease) is
# dropped; any other failure may have delivered it, so it stays.
#
# FAILURES ARE NOT HANDLED HERE. A deploy that never arrives stays `sent`, and so
# holds its project. Undoing, stopping the project and telling the captain attach
# there: `open` lists those jobs, each job holds the undo, and any state other
# than `live` or `declined` keeps the project held.
#
# Signal (stdin of raise), schema fm-deploy-ready.v1:
#   {schema, project, at: <epoch>, live: <commit>, commit: <newest commit>,
#    merges: null | [{commit, url: null|<pull request>, merged_at: null|<epoch>,
#                     files: null|[<path>], tasks: [{key, type, urgent, waits: [<key>]}]}],
#    arrived: [<deploy id>]}
#   null means it could not be read. A signal older than FM_DEPLOY_SIGNAL_MAX_AGE
#   (default 1800) decides nothing, because more may have merged since.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
export FM_HOME
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-estate-hold-lib.sh
. "$SCRIPT_DIR/fm-estate-hold-lib.sh"
# shellcheck source=bin/fm-secondmate-registry-lib.sh
. "$SCRIPT_DIR/fm-secondmate-registry-lib.sh"
# shellcheck source=bin/fm-nm-run-lib.sh
. "$SCRIPT_DIR/fm-nm-run-lib.sh"

DEPLOYS="$STATE/deploy"
READ_TIMEOUT=20

# The always-ask list as changed paths, matched without regard to case. Documents
# and top-level tests change nothing live, a changelog excepted.
# shellcheck disable=SC2016 # The $ are jq's and the patterns' own.
RISKS='
  def risk:
    if test("(^|/)(version|changelog)(\\.[a-z]+)?$|(^|/)(package\\.json|pyproject\\.toml|cargo\\.toml|pom\\.xml|setup\\.(py|cfg))$|\\.gemspec$|(^|/)\\.changeset/"; "i")
      then "a release or version number"
    elif test("\\.(md|rst|adoc)$|^tests?/"; "i") then empty
    elif test("repair|backfill|one-?off|(^|/)fix-?data"; "i") then "a hand-run repair"
    elif test("migrat|(^|/|[_-])(alembic|seeds?|schemas?)([_.-]|/|$)|\\.sql$"; "i") then "a data change"
    elif test("\\.env(\\.|$)|(^|/|[_-])(secrets?|credentials?)([_.-]|/|$)|infisical|\\.(pem|key|tfvars)$|(^|/)config/.*\\.(ya?ml|json|toml|conf|ini)$|(^|/)wrangler\\."; "i")
      then "a live setting or key"
    elif test("(^|/)(infra|terraform|ansible|k8s|kubernetes|helm|systemd|nginx|caddy|deploy|deployment|ops)/|\\.(tf|service|timer)$|(^|/)(dockerfile|caddyfile|procfile)|(^|/)(docker-)?compose[^/]*\\.ya?ml$|(^|/)deploy[^/]*$"; "i")
      then "live infrastructure"
    else empty end;'

# True when no merge changes anything that needs a deploy.
# shellcheck disable=SC2016 # The $ are jq's patterns' own.
NO_DEPLOY='
  def document:
    (test("(^|/)changelog(\\.[a-z]+)?$"; "i") | not)
    and test("^(readme(\\.txt)?|[^/]+\\.(md|rst|adoc))$|^docs/|^\\.github/workflows/[^/]+\\.ya?ml$"; "i");
  .merges != null and all(.merges[]; .files != null and all(.files[]; document))'

usage() { sed -n '2,/^set -u$/p' "${BASH_SOURCE[0]}" | sed '$d; s/^# \{0,1\}//'; }
die() { printf 'fm-deploy: %s\n' "$1" >&2; exit "${2:-1}"; }
seconds() { case "$1" in ''|*[!0-9]*) printf '%s' "$2" ;; *) printf '%s' "$1" ;; esac; }
now() { seconds "${FM_DEPLOY_NOW:-}" "$(date +%s)"; }
SETTLE=$(seconds "${FM_DEPLOY_SETTLE_SECS:-}" 1800)
REPEAT=$(seconds "${FM_DEPLOY_REPEAT_SECS:-}" 3600)
MAX_AGE=$(seconds "${FM_DEPLOY_SIGNAL_MAX_AGE:-}" 1800)
project_name() { case "$1" in ''|.*|-*|*[!A-Za-z0-9._-]*) return 1 ;; esac; }
put() {  # <file>, content on stdin
  if [ ! -d "$1" ] && cat > "$1.tmp" && [ -s "$1.tmp" ] && mv -f "$1.tmp" "$1"; then return 0; fi
  [ ! -f "$1.tmp" ] || rm -f "$1.tmp"
  return 1
}
sha256() { if command -v sha256sum >/dev/null 2>&1; then sha256sum; else shasum -a 256; fi | cut -d' ' -f1; }

LOCK=''
trap '[ -z "$LOCK" ] || fm_lock_release "$LOCK"' EXIT
lock_project() {  # <project>: sets DIR, holds the project until exit
  DIR="$DEPLOYS/$1"
  mkdir -p "$DIR/jobs" || die "cannot write $DIR"
  fm_lock_acquire_wait_max "$DEPLOYS/.$1.lock" 10 || die "another run holds $1" 75
  LOCK="$DEPLOYS/.$1.lock"
}

signal_valid() {
  jq -e '.schema == "fm-deploy-ready.v1" and (.project | type == "string") and (.at | type == "number")
    and ([.commit, .live] | all(type == "string" and test("^[0-9a-f]{40}$")))
    and (.arrived | type == "array" and all(type == "string"))
    and (.merges == null or (.merges | type == "array" and all(
      (.commit | type == "string") and (.url == null or (.url | type == "string"))
      and (.merged_at == null or (.merged_at | type == "number"))
      and (.files == null or (.files | type == "array" and all(type == "string")))
      and (.tasks | type == "array" and all((.key | type == "string") and (.urgent | type == "boolean") and (.waits | type == "array"))))))' >/dev/null 2>&1
}

# The epoch from which the merges count as settled; 0 for an urgent fix.
# shellcheck disable=SC2016 # The $ is jq's.
SETTLED_AT='if any(.merges[]?.tasks[]; .urgent) then 0 else ([.merges[]?.merged_at // 0] | max // 0) + $settle end'

raise() {
  local signal project digest last last_digest job time
  if ! signal=$(jq -c . 2>/dev/null) || ! signal_valid <<< "$signal"; then die "the signal is not a valid fm-deploy-ready.v1 object" 2; fi
  project=$(jq -r .project <<< "$signal")
  project_name "$project" || die "bad project name" 2
  lock_project "$project"
  put "$DIR/signal.json" <<< "$signal" || die "cannot write $DIR"
  for job in "$DIR"/jobs/*.json; do
    [ -f "$job" ] || continue
    jq -e --argjson s "$signal" '.state != "live" and (.id | IN($s.arrived[]))' "$job" >/dev/null 2>&1 || continue
    jq -c --argjson at "$(now)" '.state = "live" | .live_at = $at' "$job" | put "$job" || die "cannot write $job"
  done
  [ "$(jq "$NO_DEPLOY" <<< "$signal")" = false ] || return 0
  time=$(now)
  [ "$time" -ge "$(jq --argjson settle "$SETTLE" "$SETTLED_AT" <<< "$signal")" ] || return 0
  read_switch "$project"
  digest=$(jq -cS --arg sw "$SWITCH" --arg pw "$PAUSED_WITH" --arg err "$SWITCH_ERR" \
    '{signal: del(.at, .arrived), switch: $sw, paused_with: $pw, switch_err: $err}' <<< "$signal" | sha256)
  last='' last_digest=''
  [ ! -f "$DIR/raised" ] || read -r last last_digest < "$DIR/raised" || true
  if [ "$last_digest" = "$digest" ] && [ "$time" -lt $(($(seconds "$last" 0) + REPEAT)) ]; then return 0; fi
  if [ "$SWITCH" != on ]; then
    if record_decision "$project" '' keep-switch; then
      [ "$SIGNAL_STALE" = 1 ] || printf '%s %s\n' "$time" "$digest" | put "$DIR/raised"
      return
    fi
    printf 'fm-deploy: cannot record decision for %s; queueing wake\n' "$project" >&2
  fi
  fm_wake_append check "deploy-ready:$project" "check: $project has merged work that is not live; bin/fm-deploy.sh run $project decides" \
    || die "cannot queue the wake"
  printf '%s %s\n' "$time" "$digest" | put "$DIR/raised"
}

REASONS=()
no() { REASONS+=("$1"); }

# SETTING_* of one project from the Plan, or status 1 when they cannot be read.
settings() {  # <project>
  local json
  json=$(fm_nm_bounded "$FM_HOME" "$READ_TIMEOUT" work-axi project show "$1" --json 2>/dev/null) || return 1
  json=$(jq -ce --arg p "$1" '.project + {applies: (.deploy_ask_applies.ask // "")} | select(.name == $p)
    | [.deploy_how, .deploy_command, .deploy_undo, .deploy_ask, .applies] | map(. // "")
    | select(all(type == "string"))' <<< "$json" 2>/dev/null) || return 1
  SETTING_HOW=$(jq -r '.[0]' <<< "$json"); SETTING_COMMAND=$(jq -r '.[1]' <<< "$json"); SETTING_UNDO=$(jq -r '.[2]' <<< "$json")
  SETTING_ASK=$(jq -r '.[3]' <<< "$json")
  # The Plan can answer that a stored `never` does not apply.
  [ -z "$SETTING_ASK" ] || [ "$(jq -r '.[4]' <<< "$json")" = "" ] || SETTING_ASK=$(jq -r '.[4]' <<< "$json")
}

# OWNER and OWNER_HOME: the one second mate on this machine that lists the project.
owner() {  # <project>
  local line count=0
  OWNER='' OWNER_HOME=''
  [ -f "$DATA/secondmates.md" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    secondmate_registry_parse_line "$line" || continue
    case ",${SECONDMATE_REGISTRY_PROJECTS//[[:space:]]/}," in *",$1,"*) ;; *) continue ;; esac
    count=$((count + 1))
    [ "$SECONDMATE_REGISTRY_REMOTE" = 0 ] || return 1
    OWNER=$SECONDMATE_REGISTRY_ID OWNER_HOME=$SECONDMATE_REGISTRY_HOME
  done < "$DATA/secondmates.md"
  [ "$count" = 1 ] && [ -d "$OWNER_HOME/state" ]
}

check_paused() {  # <project>, whose settings and owner are loaded
  [ "$SETTING_ASK" != always ] || no "$1 is paused or always asks"
  fm_estate_hold_read "$OWNER_HOME/state"
  case $? in
    1) ;;
    0) no "the estate that owns $1 is on hold" ;;
    *) no "the hold record of the estate that owns $1 could not be read" ;;
  esac
}

SWITCH=off PAUSED_WITH='' SWITCH_ERR=''
read_switch() {  # <project>
  local name value more extra count=0
  SWITCH=off PAUSED_WITH='' SWITCH_ERR=''
  [ -e "$CONFIG/auto-deploy" ] || return 0
  [ -r "$CONFIG/auto-deploy" ] || { SWITCH_ERR="config/auto-deploy could not be read"; return 0; }
  while read -r name value more extra || [ -n "$name" ]; do
    [ "$name" = "$1" ] || continue
    count=$((count + 1))
    case "$value" in on|off) ;; *) count=2 ;; esac
    case "$more" in ''|'#'*) ;; paused-with=?*) PAUSED_WITH=${more#paused-with=} ;; *) count=2 ;; esac
    case "$extra" in ''|'#'*) ;; *) [ "${more#\#}" != "$more" ] || count=2 ;; esac
    SWITCH=$value
  done < "$CONFIG/auto-deploy"
  [ "$count" -le 1 ] || { SWITCH=off PAUSED_WITH=''; SWITCH_ERR="the config/auto-deploy line of $1 is not valid"; }
}

# What no-mistakes' own record says of a pull request's head, in one line:
# passed <run>, failed <why>, other (only other heads), or none (no record).
gate_record() {  # <pr-url> <head>
  local db
  db=$(fm_nm_state_db "$FM_ROOT")
  fm_nm_bounded "$FM_HOME" "$READ_TIMEOUT" python3 -I - "$db" "$1" "$2" 2>/dev/null <<'PY'
import json, sqlite3, sys
from contextlib import closing
from pathlib import Path

database, url, head = sys.argv[1:]
with closing(sqlite3.connect(Path(database).as_uri() + "?mode=ro", uri=True, timeout=10)) as db:
    runs = db.execute("SELECT id, status, head_sha, last_pushed_sha FROM runs WHERE pr_url = ? "
                      "ORDER BY created_at DESC, id DESC", (url,)).fetchall()
    mine = [r for r in runs if head in (r[2], r[3])]
    if not mine:
        print("other" if runs else "none")
        sys.exit()
    run, status = mine[0][:2]
    if status != "completed":
        print("failed its run is", status)
        sys.exit()
    for step in ("test", "lint"):
        rows = db.execute("SELECT status, exit_code, findings_json, skip_reason, approval_reason, override_reason "
                          "FROM step_results WHERE run_id = ? AND step_name = ?", (run, step)).fetchall()
        if len(rows) != 1:
            print("failed no result for", step)
            sys.exit()
        state, code, found, *excused = rows[0]
        if state != "completed":
            print("failed %s is %s" % (step, state))
            sys.exit()
        if code != 0 or any(excused) or json.loads(found or "{}").get("findings"):
            print("failed %s did not pass cleanly" % step)
            sys.exit()
    print("passed", run)
PY
}

# Set EVIDENCE to what proves the pull request's checks passed, or WHY not.
checks_passed() {  # <pr-url> <merge-commit>
  local pr head github record text='' step
  EVIDENCE='' WHY=''
  case "$1" in https://github.com/*) ;; *) WHY='its checks cannot be read from this forge'; return 1 ;; esac
  if ! pr=$(fm_nm_bounded "$FM_HOME" "$READ_TIMEOUT" gh pr view "$1" --json state,headRefOid,mergeCommit,statusCheckRollup,body 2>/dev/null) \
    || ! jq -e '(.headRefOid | type == "string" and length == 40) and (.statusCheckRollup | type == "array") and (.body | type == "string")' <<< "$pr" >/dev/null 2>&1; then
    WHY='its checks could not be read'; return 1
  fi
  jq -e --arg c "$2" '.state == "MERGED" and .mergeCommit.oid == $c' <<< "$pr" >/dev/null || { WHY='GitHub does not show it merged as that commit'; return 1; }
  head=$(jq -r .headRefOid <<< "$pr")
  github=$(jq -r '[.statusCheckRollup[] | if .status != null and .status != "COMPLETED" then "PENDING" else (.conclusion // .state // "" | ascii_upcase) end]
    | if . == [] then "none"
      elif any(IN("SUCCESS", "NEUTRAL", "SKIPPED") | not) then "bad"
      elif any(. == "SUCCESS") then "good" else "bad" end' <<< "$pr")
  case "$github" in
    good) EVIDENCE='GitHub checks'; return 0 ;;
    none) ;;
    *) WHY='a GitHub check failed, is still running, or none succeeded'; return 1 ;;
  esac
  record=$(gate_record "$1" "$head") || record=''
  case "$record" in
    'passed '*) EVIDENCE="no-mistakes run ${record#passed }"; return 0 ;;
    'failed '*) WHY="no GitHub check, and no-mistakes says ${record#failed }"; return 1 ;;
    other) WHY='no GitHub check, and no-mistakes checked only an earlier head'; return 1 ;;
    none) ;;
    *) WHY="no GitHub check, and no-mistakes' record could not be read"; return 1 ;;
  esac
  text=$(jq -r .body <<< "$pr")
  for step in Test Lint; do
    grep -Eq "^<summary>✅ \*\*$step\*\* - passed</summary>[[:space:]]*$" <<< "$text" \
      || { WHY="no GitHub check, no no-mistakes run, and its text does not say $step passed"; return 1; }
  done
  EVIDENCE='pull request text'
}

check_merges() {  # <signal>
  local signal=$1 line left
  if [ "$(jq '.merges == null' <<< "$signal")" = true ]; then no 'the commits since the live one could not be read'; return; fi
  left=$(($(jq --argjson settle "$SETTLE" "$SETTLED_AT" <<< "$signal") - $(now)))
  [ "$left" -le 0 ] || no "the last merge is not $((SETTLE / 60)) minutes old yet"
  while IFS= read -r line; do no "$line"; done < <(jq -r "$RISKS"'
    (.merges[] | (.url // .commit[0:12]) as $it
      | if .url == null then "commit \($it) is not a known pull request"
        elif .files == null then "the files changed by \($it) could not be read"
        elif .merged_at == null then "the merge time of \($it) could not be read"
        else (([.files[] | risk] | unique | join(", ")) | select(. != "") | "\($it) may change \(.)") end),
    (.merges[].tasks[] | select(.type == "operation" or .type == null) | "\(.key) is an operation or has no type, so its risk is not known"),
    (.merges[].tasks[] | select(.waits != []) | "\(.key) waits for \(.waits | join(", ")) to be live first")' <<< "$signal")
}

check_evidence() {  # <signal>: fills PROOFS
  local url commit
  while IFS=$'\t' read -r url commit; do
    if checks_passed "$url" "$commit"; then
      PROOFS=$(jq -c --arg u "$url" --arg e "$EVIDENCE" '. + [{url: $u, evidence: $e}]' <<< "$PROOFS")
    else
      PROOFS=$(jq -c --arg u "$url" --arg e "not proven: $WHY" '. + [{url: $u, evidence: $e}]' <<< "$PROOFS")
      no "$url is not proven to have passed its checks: $WHY"
      return
    fi
  done < <(jq -r '.merges[] | [.url, .commit] | @tsv' <<< "$signal")
}

job_text() {  # <job-json>
  jq -r '"Deploy \(.project) as an ordinary job: merged work that passed its checks is not live yet.
Commit: \(.commit)
Command, run from an up-to-date copy of the project at exactly that commit: \(.command)
Tasks it takes live: \(if .items == [] then "none on record" else .items | join(", ") end)
Before running it, confirm that the default branch still ends at that commit and that nothing is on hold. If either is not so, do not deploy.
If you do not run the command at all, report this deploy id as declined, so that bin/fm-deploy.sh decline \(.id) closes it. Never report a command that started as declined.
Run the command once, then its own check. If it fails or asks for anything, stop there, change nothing more, and report it as blocked with what you saw. The recorded undo is: \(.undo)
Deploy id: \(.id)"' <<< "$1"
}

decide() {  # <project> [keep-switch]: sets VERDICT, SUMMARY, COMMIT, PROOFS, SIGNAL_STALE
  local project=$1 keep_switch=${2:-} signal job state commands undo from='' id file prior='' fresh=1 sent=0
  REASONS=() VERDICT=held SUMMARY='' COMMIT='' PROOFS='[]' SIGNAL_STALE=0
  if ! signal=$(jq -c . "$DIR/signal.json" 2>/dev/null) || ! signal_valid <<< "$signal"; then
    no 'the ready signal could not be read'; return
  fi
  COMMIT=$(jq -r .commit <<< "$signal")
  if [ "$(jq "$NO_DEPLOY" <<< "$signal")" = true ]; then VERDICT=nothing SUMMARY="$project has nothing waiting that needs a deploy"; return; fi
  if [ "$(now)" -gt $(($(jq '.at | floor' <<< "$signal") + MAX_AGE)) ]; then
    rm -f "$DIR/raised"
    SIGNAL_STALE=1
    no 'the ready signal is too old; the next one decides'; return
  fi
  [ "$keep_switch" = keep-switch ] || read_switch "$project"
  [ -z "$SWITCH_ERR" ] || no "$SWITCH_ERR"

  for job in "$DIR"/jobs/*.json; do
    [ -f "$job" ] || continue
    state=$(jq -r .state "$job" 2>/dev/null)
    [ "$state" != declined ] || continue
    if [ "$job" = "$DIR/jobs/$COMMIT.json" ]; then
      [ "$state" = sending ] || { no "commit ${COMMIT:0:12} was already handed over for a deploy"; return; }
    elif [ "$state" != live ]; then
      no "the deploy of $(basename "$job" .json | cut -c1-12) is not live yet"; return
    fi
  done

  owner "$project" || no "no single estate on this machine owns $project"
  if ! settings "$project"; then
    no "the deploy settings of $project could not be read"
  else
    commands=$SETTING_COMMAND undo=$SETTING_UNDO
    case "$SETTING_HOW" in
      command) [ -n "$commands" ] || no 'no deploy command is written down' ;;
      '') no 'how it deploys is not written down' ;;
      *) no "it does not deploy by command ($SETTING_HOW)" ;;
    esac
    case "$undo" in
      '') no 'no undo is written down' ;;
      [Cc]annot\ be\ undone*) no 'its deploy cannot be undone' ;;
    esac
    case "$SETTING_ASK" in never|always) ;; '') no 'whether to ask is not written down' ;; *) no "it asks first ($SETTING_ASK)" ;; esac
    [ -z "$OWNER_HOME" ] || check_paused "$project"
  fi
  id=$OWNER
  if [ -n "$PAUSED_WITH" ]; then
    if owner "$PAUSED_WITH" && settings "$PAUSED_WITH"; then check_paused "$PAUSED_WITH"; else no "whether $PAUSED_WITH is paused could not be read"; fi
  fi
  check_merges "$signal"
  [ "${#REASONS[@]}" -gt 0 ] || check_evidence "$signal"
  [ "${#REASONS[@]}" -eq 0 ] || return

  from=$(jq -r '[.[].evidence | sub(" run .*"; " record")] | unique | join(", ")' <<< "$PROOFS")
  if [ "$SWITCH" != on ]; then
    VERDICT=off SUMMARY="$project ${COMMIT:0:12} would be deployed now, but its switch is off (checks: $from)"
    return
  fi
  file="$DIR/jobs/$COMMIT.json"
  [ ! -f "$file" ] || prior=$(cat "$file")
  job=$(jq -cn --argjson s "$signal" --arg id "$(printf '%s' "$project:$COMMIT:$(jq -r .id <<< "$prior")" | sha256 | cut -c1-16)" --arg estate "$id" \
    --arg command "$commands" --arg undo "$undo" --argjson at "$(now)" --argjson proofs "$PROOFS" \
    '{id: $id, project: $s.project, commit: $s.commit, estate: $estate, command: $command, undo: $undo,
      items: ([$s.merges[].tasks[].key] | unique), checks: $proofs, state: "sending", at: $at}')
  # A job already written may already have been sent: only the same one may go again.
  if [ "$(jq -r .state <<< "$prior")" = sending ]; then
    fresh=0
    job=$(jq -ce --argjson new "$job" 'select([.estate, .command, .undo] == ($new | [.estate, .command, .undo]))' <<< "$prior") \
      || { no 'its settings changed while it was being handed over'; return; }
  fi
  put "$file" <<< "$job" || die "cannot write $DIR/jobs"
  crash_point sending
  "$SCRIPT_DIR/fm-send.sh" "$id" --fire-and-forget "$(jq -r .id <<< "$job")" "$(job_text "$job")" >/dev/null 2>"$DIR/send.err" || sent=$?
  if [ "$sent" -ne 0 ]; then
    rm -f "$DIR/raised"
    if { [ "$sent" -eq 1 ] || [ "$sent" -eq 6 ]; } && [ "$fresh" -eq 1 ]; then
      if [ -n "$prior" ]; then put "$file" <<< "$prior" || die "cannot write $DIR/jobs"; else rm -f "$file"; fi
    fi
    no "it could not be handed to $id; it will be tried again"
    return
  fi
  crash_point sent
  jq -c '.state = "sent"' <<< "$job" | put "$file" || die "cannot write $DIR/jobs"
  VERDICT=started SUMMARY="$project ${COMMIT:0:12} was handed to $id to deploy (checks: $from)"
}

crash_point() { [ "${FM_TEST_SEAM:-}" != 1 ] || [ "${FM_DEPLOY_CRASH_AFTER:-}" != "$1" ] || kill -KILL $$; }

record_decision() {  # <project> [<event-id>] [keep-switch]: caller holds lock_project; sets DECISION
  local project=$1 event=${2:-} keep_switch=${3:-} reason changed=true
  DECISION=''
  decide "$project" "$keep_switch"
  if [ "${#REASONS[@]}" -gt 0 ]; then
    VERDICT=held SUMMARY="$project is not deployed:"
    for reason in "${REASONS[@]}"; do SUMMARY="$SUMMARY $reason;"; done
    SUMMARY=${SUMMARY%;}
  fi
  [ "$VERDICT" != started ] && jq -e --arg v "$VERDICT" --arg s "$SUMMARY" --arg c "$COMMIT" --arg e "$event" \
    '.verdict == $v and .summary == $s and .commit == $c and ($e == "" or .event != "")' \
    "$DIR/last.json" >/dev/null 2>&1 && changed=false
  DECISION=$(jq -cn --arg p "$project" --arg v "$VERDICT" --arg s "$SUMMARY" --arg c "$COMMIT" --arg e "$event" --argjson at "$(now)" \
    --argjson changed "$changed" --argjson checks "$PROOFS" \
    '{project: $p, at: $at, event: $e, verdict: $v, commit: $c, summary: $s, reasons: $ARGS.positional, checks: $checks, changed: $changed}' \
    --args ${REASONS[@]+"${REASONS[@]}"}) || return 1
  put "$DIR/last.json" <<< "$DECISION" || return 1
}

run() {
  local project=${1:-} event=''
  project_name "$project" || die 'usage: fm-deploy.sh run <project> [--event <event-id>]' 2
  case "$#:${2:-}" in 1:) ;; 3:--event) event=$3 ;; *) die 'usage: fm-deploy.sh run <project> [--event <event-id>]' 2 ;; esac
  lock_project "$project"
  if [ -n "$event" ] && jq -ce --arg e "$event" 'select(.event == $e) | {verdict, summary, changed}' "$DIR/last.json" 2>/dev/null; then return 0; fi
  record_decision "$project" "$event" || die "cannot record the decision for $project"
  jq -c '{verdict, summary, changed}' <<< "$DECISION"
}

decline() {  # <deploy-id>
  local job
  for job in "$DEPLOYS"/*/jobs/*.json; do
    [ -f "$job" ] && [ "$(jq -r .id "$job" 2>/dev/null)" = "$1" ] || continue
    lock_project "$(basename "${job%/jobs/*}")"
    jq -ce --arg id "$1" --argjson at "$(now)" 'select(.id == $id and .state != "live") | .state = "declined" | .declined_at = $at' "$job" \
      | put "$job" || die "deploy $1 is live, or could not be closed"
    return 0
  done
  die "no deploy has the id $1"
}

case "${1:-}" in
  raise) [ "$#" -eq 1 ] || die 'usage: fm-deploy.sh raise < signal.json' 2; raise ;;
  run) shift; run "$@" ;;
  decline) [ "$#" -eq 2 ] || die 'usage: fm-deploy.sh decline <deploy-id>' 2; decline "$2" ;;
  open)
    for job in "$DEPLOYS"/*/jobs/*.json; do
      [ ! -f "$job" ] || jq -c 'select(.state != "live" and .state != "declined") | {id, project, commit, state}' "$job"
    done ;;
  status)
    for last in "$DEPLOYS"/${2:-*}/last.json; do
      [ ! -f "$last" ] || jq -r '"\(.at | todate)  \(.verdict)  \(.summary)"' "$last"
    done ;;
  -h|--help) usage ;;
  *) usage >&2; exit 2 ;;
esac
