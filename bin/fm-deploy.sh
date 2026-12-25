#!/usr/bin/env bash
# fm-deploy.sh - decide whether a project's merged work goes live by itself, and
# hand the deploy to the estate that owns the project.
#
# Usage:
#   fm-deploy.sh raise < signal.json
#   fm-deploy.sh run <project> [--event <event-id>]
#   fm-deploy.sh decline <deploy-id>
#   fm-deploy.sh fail <deploy-id> [--reason <why>] [--data-changed | --data-change-unknown]
#   fm-deploy.sh undo-result <undo-id> ok|failed [--reason <why>]
#   fm-deploy.sh fixed <project>
#   fm-deploy.sh daily-card
#   fm-deploy.sh open
#   fm-deploy.sh status [<project>]
#
# raise   The live checker's entry. It keeps the project's latest signal,
#         withdraws an approval question for any other commit, closes the deploys
#         the checker has now seen live, hands over an undo still waiting, and
#         raises or refreshes an active failure's captain item. If
#         the signal names a deploy in `failed` that can still be failed, it
#         queues `check deploy-ready:<project>` at once regardless of switch or
#         repeat timing. Once the merges have settled (or, for `on_merge`, are
#         overdue), when the project's switch is on it queues one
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
#           failed   a deploy failed and the failure path ran
#           nothing  nothing merged waits for a deploy
#         Exit 75 when another run holds the project, 1 when nothing could be
#         recorded.
# decline Closes a deploy the estate declined and never ran, by its deploy id.
#         Never for one that ran, failed, or may still be running. It no longer
#         holds its project, and its commit may be decided again under a new id.
#         Nothing else closes a job that is not seen live.
# fail    Records that a deploy failed (called after the deploy's own check or
#         the live checker decides it failed), runs the failure path once, stops
#         further automatic deploys of that project, and raises one captain item.
#         A deploy seen live can still be failed until a newer one of its project
#         has started.
# undo-result
#         Records the final outcome (`ok` or `failed`) of the failure path's
#         undo; a failed undo is reported, never retried.
# fixed   Records that a project's active deploy failure is fixed, closes its
#         captain item as the supervisor, and lets future automatic deploys of
#         that project run. Refused while the undo has no recorded result.
# daily-card
#         Publishes at most one daily topic card per UTC day for all ordinary
#         releases waiting for a yes, with one question per project under topic
#         `deploy-daily-<YYYY-MM-DD>` and identical approve/hold options so one
#         answer can approve all of them.
# open    One JSON line {id, project, commit, state} for each deploy not yet seen
#         live, declined, or failed, for the live checker to look for.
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
#   failure.json      the active unfixed deploy failure, when one exists
#   failed/<commit>.json a fixed failure's release: {commit, failure_id, undo_tried}.
#                     It is never deployed, failed, undone or asked about again.
#   pending-ask.json  an ordinary release waiting for the next daily card
#   ask.json          the open captain ask for this project's current commit
#   approved/<commit>.json recorded captain yes for one exact commit
#   jobs/<commit>.json  one deploy: {id, project, commit, live, estate, command,
#                     undo, items, data_change, state, at}. States: sending,
#                     sent, live, declined, failed, fixed.
# state/deploy/daily-card-last holds the UTC date (YYYY-MM-DD) of the last daily
# card sent, enforcing at most one daily card per day.
#
# DAILY CARD AND APPROVALS. When a project's preconditions and checks pass but
# the release needs a yes (its deploy_ask is not `never`, its undo is unset or
# "cannot be undone", or a merge hits RISKS or has an operation/untyped task):
#   - Urgent or risky releases ask at once on their own card (`--unrelated`),
#     without waiting for the daily card.
#   - Ordinary releases record `pending-ask.json` and wait for `daily-card`
#     (run automatically by bin/fm-dispatcher.sh at or after FM_DEPLOY_DAILY_HOUR,
#     default 13 UTC, at most once per UTC day). All waiting ordinary projects
#     share one topic card (`deploy-daily-<YYYY-MM-DD>`) with one question per
#     project and identical options (`Yes, deploy` / `Not yet`), so one answer
#     can approve all of them.
#   - Approval is checked solely from recorded files and `fm-captain-hold.sh
#     answered-with` against exact `"Yes, deploy"` (never from prose). A recorded
#     yes holds for that exact commit until it is live and is never asked again;
#     it does not cover a different commit. Any other answer holds that commit
#     without re-asking; one that is not `"Not yet"` is reported as such. A
#     parked question is such an answer. A question closed without the captain's
#     answer holds that commit too, and is reported as such.
#   - A newer commit withdraws the question of an older one.
# A commit with a job that is not `declined` is never deployed again, and a
# project with a job that is `sending` or `sent` starts no other. A job is written
# before it is sent and is sent with the same delivery id every time, so a restart
# in between cannot send it twice. A job whose first send fm-send.sh refused
# before delivery (exit 1, or exit 6 when another actor holds the lease) is
# dropped; any other failure may have delivered it, so it stays.
#
# FAILURE PATH. A release fails when its own check reports `fail <deploy-id>`,
# when the live checker names a deploy in `signal.failed`, or, for a project
# with `deploy_how=on_merge`, when merged work is still not live
# FM_DEPLOY_MERGE_FAIL_SECS (default 1800) after the oldest unfailed merge that
# changes something other than documents or CI files (same rule as NO_DEPLOY).
# A deploy named in both `arrived` and `failed` has failed.
#   - Undo runs at most once, and only when the project's settings hold a usable
#     undo command, no data change rode along (`data_change == "none"`), and a
#     single local estate owns the project. If data changed, whether data
#     changed is not known, or no undo is written, nothing is undone and the
#     item says so.
#   - `failure.json` records that undo was tried before calling `fm-send.sh`, so
#     a restart or repeated signal never runs undo twice. A failed undo is
#     reported and never retried. An undo fm-send.sh refused before delivery
#     (exit 1 or 6) waits and is handed over at the next signal; after any other
#     failure its outcome is not known until `undo-result` records it.
#   - While `failure.json` exists, automatic deploys of that project are stopped
#     until `fm-deploy.sh fixed <project>` clears it; other projects continue.
#   - One captain hold item (via bin/fm-captain-hold.sh) is raised per failure,
#     naming what failed, whether it was undone, and the choice to fix forward
#     or leave it. Repeated failure signals keep that single item.
#
# Signal (stdin of raise), schema fm-deploy-ready.v1:
#   {schema, project, at: <epoch>, live: <commit>, commit: <newest commit>,
#    merges: null | [{commit, url: null|<pull request>, merged_at: null|<epoch>,
#                     files: null|[<path>], tasks: [{key, type, urgent, waits: [<key>]}]}],
#    arrived: [<deploy id>],
#    failed?: [<deploy id> | {id: <deploy id>, reason?: <string>}]}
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

# Shared rule for merges that change only documents or CI files (never a
# changelog), used by both NO_DEPLOY and merge_overdue.
# shellcheck disable=SC2016 # The $ are jq's patterns' own.
DOCUMENT_MERGE='
  def document:
    (test("(^|/)changelog(\\.[a-z]+)?$"; "i") | not)
    and test("^(readme(\\.txt)?|[^/]+\\.(md|rst|adoc))$|^docs/|^\\.github/workflows/[^/]+\\.ya?ml$"; "i");
  def docs_only: .files != null and all(.files[]; document);'

# True when no merge changes anything that needs a deploy.
NO_DEPLOY="$DOCUMENT_MERGE"'
  .merges != null and all(.merges[]; docs_only)'

# Classify whether a signal's merges carry a data change from recorded fields
# only: "none", "changed", or "unknown".
# shellcheck disable=SC2016 # The $ are jq's patterns' own.
DATA_CHANGE='
  def data_file:
    if test("\\.(md|rst|adoc)$|^tests?/"; "i") then false
    elif test("repair|backfill|one-?off|(^|/)fix-?data"; "i") then true
    elif test("migrat|(^|/|[_-])(alembic|seeds?|schemas?)([_.-]|/|$)|\\.sql$"; "i") then true
    else false end;
  if .merges == null or (.merges | length) == 0 then "unknown"
  elif any(.merges[]; .files == null) then "unknown"
  elif any(.merges[].tasks[]; .type == "operation" or .type == null) then "unknown"
  elif any(.merges[].files[]; data_file) then "changed"
  else "none" end'

usage() { sed -n '2,/^set -u$/p' "${BASH_SOURCE[0]}" | sed '$d; s/^# \{0,1\}//'; }
die() { printf 'fm-deploy: %s\n' "$1" >&2; exit "${2:-1}"; }
seconds() { case "$1" in ''|*[!0-9]*) printf '%s' "$2" ;; *) printf '%s' "$1" ;; esac; }
now() { seconds "${FM_DEPLOY_NOW:-}" "$(date +%s)"; }
fmt_utc() {  # <epoch>
  date -u -d "@$1" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null \
    || date -u -r "$1" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null \
    || date -u '+%Y-%m-%dT%H:%M:%SZ'
}
utc_date() {  # <epoch>
  date -u -d "@$1" '+%Y-%m-%d' 2>/dev/null \
    || date -u -r "$1" '+%Y-%m-%d' 2>/dev/null \
    || date -u '+%Y-%m-%d'
}
SETTLE=$(seconds "${FM_DEPLOY_SETTLE_SECS:-}" 1800)
MERGE_FAIL=$(seconds "${FM_DEPLOY_MERGE_FAIL_SECS:-}" 1800)
REPEAT=$(seconds "${FM_DEPLOY_REPEAT_SECS:-}" 3600)
MAX_AGE=$(seconds "${FM_DEPLOY_SIGNAL_MAX_AGE:-}" 1800)
APPROVE_TEXT='Yes, deploy'
DECLINE_TEXT='Not yet'
project_name() { case "$1" in ''|.*|-*|*[!A-Za-z0-9._-]*) return 1 ;; esac; }
put() {  # <file>, content on stdin
  if [ ! -d "$1" ] && cat > "$1.tmp" && [ -s "$1.tmp" ] && mv -f "$1.tmp" "$1"; then return 0; fi
  [ ! -f "$1.tmp" ] || rm -f "$1.tmp"
  return 1
}
sha256() { if command -v sha256sum >/dev/null 2>&1; then sha256sum; else shasum -a 256; fi | cut -d' ' -f1; }

LOCK='' DAILY_LOCK=''
release_locks() {
  [ -z "$LOCK" ] || { fm_lock_release "$LOCK"; LOCK=''; }
  [ -z "$DAILY_LOCK" ] || { fm_lock_release "$DAILY_LOCK"; DAILY_LOCK=''; }
}
trap release_locks EXIT
lock_project() {  # <project>: sets DIR, holds the project until exit or unlock_project
  DIR="$DEPLOYS/$1"
  mkdir -p "$DIR/jobs" || die "cannot write $DIR"
  fm_lock_acquire_wait_max "$DEPLOYS/.$1.lock" 10 || die "another run holds $1" 75
  LOCK="$DEPLOYS/.$1.lock"
}
unlock_project() {
  [ -z "$LOCK" ] || { fm_lock_release "$LOCK"; LOCK=''; }
}

signal_valid() {
  jq -e '.schema == "fm-deploy-ready.v1" and (.project | type == "string") and (.at | type == "number")
    and ([.commit, .live] | all(type == "string" and test("^[0-9a-f]{40}$")))
    and (.arrived | type == "array" and all(type == "string"))
    and (.failed == null or (.failed | type == "array" and all(
      (type == "string") or (type == "object" and (.id | type == "string")
        and (.reason == null or (.reason | type == "string"))))))
    and (.merges == null or (.merges | type == "array" and all(
      (.commit | type == "string" and test("^[0-9a-f]{40}$")) and (.url == null or (.url | type == "string"))
      and (.merged_at == null or (.merged_at | type == "number"))
      and (.files == null or (.files | type == "array" and all(type == "string")))
      and (.tasks | type == "array" and all((.key | type == "string") and (.urgent | type == "boolean") and (.waits | type == "array"))))))' >/dev/null 2>&1
}

release_failed() { [ -f "$DIR/failed/$1.json" ]; }  # <commit>

newer_started() {  # <job-file>: 0 when a later deploy of this project has started
  jq -es --argjson at "$(jq .at "$1")" 'any(.[]; .state != "declined" and .at > $at)' "$DIR"/jobs/*.json >/dev/null 2>&1
}

failable() {  # <job-file>: 0 when this release can still be failed
  ! release_failed "$(jq -r .commit "$1" 2>/dev/null)" || return 1
  case "$(jq -r .state "$1" 2>/dev/null)" in
    sending|sent) ;;
    live) ! newer_started "$1" ;;
    *) return 1 ;;
  esac
}

# Print `<job-file>\t<deploy-id>\t<reason>` for the first failable job named in signal.failed.
signal_failed_job() {  # <signal-json>
  local signal=$1 job id reason
  for job in "$DIR"/jobs/*.json; do
    [ -f "$job" ] || continue
    failable "$job" || continue
    id=$(jq -r .id "$job" 2>/dev/null)
    [ -n "$id" ] || continue
    if reason=$(jq -re --arg id "$id" '
      (.failed // [])[]
      | if type == "string" then select(. == $id) | "the live checker reported the deploy failed"
        else select(.id == $id) | (.reason // "the live checker reported the deploy failed") end' <<< "$signal" 2>/dev/null | head -n 1) \
      && [ -n "$reason" ]; then
      printf '%s\t%s\t%s\n' "$job" "$id" "$reason"
      return 0
    fi
  done
  return 1
}

# The epoch from which the merges count as settled; 0 for an urgent fix.
# shellcheck disable=SC2016 # The $ is jq's.
SETTLED_AT='if any(.merges[]?.tasks[]; .urgent) then 0 else ([.merges[]?.merged_at // 0] | max // 0) + $settle end'

# True when the oldest unfailed merge that changes something other than
# documents or CI files (same rule as NO_DEPLOY) is MERGE_FAIL old.
merge_overdue() {  # <signal>: caller holds lock_project
  local commit at oldest=''
  while IFS=$'\t' read -r commit at; do
    ! release_failed "$commit" || continue
    [ -n "$oldest" ] && [ "$oldest" -le "$at" ] || oldest=$at
  done < <(jq -r "$DOCUMENT_MERGE"'
    .merges[]? | select(.merged_at != null and (docs_only | not)) | [.commit, (.merged_at | floor)] | @tsv' <<< "$1")
  [ -n "$oldest" ] && [ "$(now)" -ge $((oldest + MERGE_FAIL)) ]
}

raise() {
  local signal project digest last last_digest job time ask_state=none ask_task live_commit
  if ! signal=$(jq -c . 2>/dev/null) || ! signal_valid <<< "$signal"; then die "the signal is not a valid fm-deploy-ready.v1 object" 2; fi
  project=$(jq -r .project <<< "$signal")
  project_name "$project" || die "bad project name" 2
  lock_project "$project"
  put "$DIR/signal.json" <<< "$signal" || die "cannot write $DIR"
  drop_superseded_ask "$project" "$(jq -r .commit <<< "$signal")"
  if [ -f "$DIR/failure.json" ]; then
    [ "$(jq -r .undo_state "$DIR/failure.json" 2>/dev/null)" != pending ] || send_undo
    raise_failure_item "$project" refresh || true
  fi
  for job in "$DIR"/jobs/*.json; do
    [ -f "$job" ] || continue
    jq -e --argjson s "$signal" '(.state | IN("live", "failed", "fixed") | not) and (.id | IN($s.arrived[]))' "$job" >/dev/null 2>&1 || continue
    jq -c --argjson at "$(now)" '.state = "live" | .live_at = $at' "$job" | put "$job" || die "cannot write $job"
    live_commit=$(jq -r .commit "$job" 2>/dev/null)
    [ ! -f "$DIR/ask.json" ] || [ "$(jq -r .commit "$DIR/ask.json" 2>/dev/null)" != "$live_commit" ] || rm -f "$DIR/ask.json"
    [ ! -f "$DIR/pending-ask.json" ] || [ "$(jq -r .commit "$DIR/pending-ask.json" 2>/dev/null)" != "$live_commit" ] || rm -f "$DIR/pending-ask.json"
  done
  if [ ! -f "$DIR/failure.json" ] && signal_failed_job "$signal" >/dev/null; then
    fm_wake_append check "deploy-ready:$project" "check: $project has a failed deploy; bin/fm-deploy.sh run $project decides" \
      || die "cannot queue the wake"
    rm -f "$DIR/raised"
    return 0
  fi
  [ "$(jq "$NO_DEPLOY" <<< "$signal")" = false ] || return 0
  time=$(now)
  if [ "$time" -lt "$(jq --argjson settle "$SETTLE" "$SETTLED_AT" <<< "$signal")" ]; then
    merge_overdue "$signal" && settings "$project" && [ "$SETTING_HOW" = on_merge ] || return 0
  fi
  read_switch "$project"
  if [ -f "$DIR/ask.json" ]; then
    ask_task=$(jq -r '.task // ""' "$DIR/ask.json" 2>/dev/null)
    if [ -n "$ask_task" ] && hold_cmd open "$ask_task" >/dev/null 2>&1; then
      ask_state="open:$ask_task"
    else
      ask_state="closed:$ask_task"
    fi
  fi
  digest=$(jq -cS --arg sw "$SWITCH" --arg pw "$PAUSED_WITH" --arg err "$SWITCH_ERR" --arg ask "$ask_state" \
    '{signal: del(.at, .arrived), switch: $sw, paused_with: $pw, switch_err: $err, ask: $ask}' <<< "$signal" | sha256)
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

REASONS=() HARD_REASONS=() ASK_REASONS=() IS_URGENT=0 IS_RISKY=0
no() { REASONS+=("$1"); }
hard() { HARD_REASONS+=("$1"); }
ask_need() { ASK_REASONS+=("$1"); }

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

check_estate_hold() {  # <project>, whose owner is loaded
  fm_estate_hold_read "$OWNER_HOME/state"
  case $? in
    1) ;;
    0) hard "the estate that owns $1 is on hold" ;;
    *) hard "the hold record of the estate that owns $1 could not be read" ;;
  esac
}

check_paused() {  # <project>, whose settings and owner are loaded (for paused-with)
  [ "$SETTING_ASK" != always ] || hard "$1 is paused or always asks"
  check_estate_hold "$1"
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
  local signal=$1 kind line left
  if [ "$(jq '.merges == null' <<< "$signal")" = true ]; then hard 'the commits since the live one could not be read'; return; fi
  [ "$(jq 'any(.merges[]?.tasks[]; .urgent)' <<< "$signal")" = true ] && IS_URGENT=1
  left=$(($(jq --argjson settle "$SETTLE" "$SETTLED_AT" <<< "$signal") - $(now)))
  [ "$left" -le 0 ] || hard "the last merge is not $((SETTLE / 60)) minutes old yet"
  while IFS=$'\t' read -r kind line; do
    [ -n "$line" ] || continue
    if [ "$kind" = H ]; then
      hard "$line"
    else
      ask_need "$line"
      IS_RISKY=1
    fi
  done < <(jq -r "$RISKS"'
    (.merges[] | (.url // .commit[0:12]) as $it
      | if .url == null then "H\tcommit \($it) is not a known pull request"
        elif .files == null then "H\tthe files changed by \($it) could not be read"
        elif .merged_at == null then "H\tthe merge time of \($it) could not be read"
        else (([.files[] | risk] | unique | join(", ")) | select(. != "") | "R\t\($it) may change \(.)") end),
    (.merges[].tasks[] | select(.type == "operation" or .type == null) | "R\t\(.key) is an operation or has no type, so its risk is not known"),
    (.merges[].tasks[] | select(.waits != []) | "H\t\(.key) waits for \(.waits | join(", ")) to be live first")' <<< "$signal")
}

check_evidence() {  # <signal>: fills PROOFS
  local url commit
  while IFS=$'\t' read -r url commit; do
    if checks_passed "$url" "$commit"; then
      PROOFS=$(jq -c --arg u "$url" --arg e "$EVIDENCE" '. + [{url: $u, evidence: $e}]' <<< "$PROOFS")
    else
      PROOFS=$(jq -c --arg u "$url" --arg e "not proven: $WHY" '. + [{url: $u, evidence: $e}]' <<< "$PROOFS")
      hard "$url is not proven to have passed its checks: $WHY"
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
Run the command once, then its own check. If it fails or asks for anything, stop there, change nothing more, and report this deploy id as failed with what you saw, so that bin/fm-deploy.sh fail \(.id) handles it. Say in that report whether data changed or might have: add --data-changed when it changed, or --data-change-unknown when it might have. Do not run the undo yourself unless asked.
Deploy id: \(.id)"' <<< "$1"
}

undo_usable() {  # <undo-string>: 0 when non-empty and not "cannot be undone..."
  [ -n "$1" ] && ! printf '%s' "$1" | grep -Eiq '^cannot be undone'
}

undo_job_text() {  # <failure-json>
  jq -r '"Undo a failed deploy of \(.project) as an ordinary job.
Failed commit: \(.commit)
Previous live commit: \(if .live == "" then "unknown" else .live end)
Command, run from an up-to-date copy of the project: \(.undo_command)
Run the undo command once. Never retry it if it fails or asks for anything.
If it succeeds, report this undo id as succeeded so bin/fm-deploy.sh undo-result \(.undo_id) ok records it.
If it fails or stops for anything, stop there, change nothing more, and report it as failed so bin/fm-deploy.sh undo-result \(.undo_id) failed --reason \"<what you saw>\" records it.
Undo id: \(.undo_id)"' <<< "$1"
}

hold_cmd() {  # <args...>: invoke fm-captain-hold.sh with deterministic time when FM_DEPLOY_NOW is set
  local hold_now=${FM_CAPTAIN_HOLD_NOW:-}
  [ -n "$hold_now" ] || [ -z "${FM_DEPLOY_NOW:-}" ] || hold_now=$(fmt_utc "$(now)")
  if [ -n "$hold_now" ]; then
    FM_CAPTAIN_HOLD_NOW="$hold_now" "$SCRIPT_DIR/fm-captain-hold.sh" "$@"
  else
    "$SCRIPT_DIR/fm-captain-hold.sh" "$@"
  fi
}

failure_item_reason() {  # <failure-json>
  jq -r '
    (if .undo_state == "sent" then "Undo was handed to \(.estate) once (undo id \(.undo_id))."
     elif .undo_state == "sending" then "The outcome of the undo is not known: \(.estate) may or may not have it (undo id \(.undo_id)). It is not sent again."
     elif .undo_state == "pending" then "Undo is waiting and is tried again at the next signal: \(if .undo_reason == "" then "not handed to \(.estate) yet" else .undo_reason end) (undo id \(.undo_id))."
     elif .undo_state == "succeeded" then "Undo succeeded in \(.estate) (undo id \(.undo_id)); earlier version restored."
     elif .undo_state == "failed" then "Undo failed and was not retried: \(.undo_reason)."
     else "Nothing was undone: \(.undo_reason)." end) as $undo
    | "Deploy failed for \(.project) (\(.commit[0:12])): \(.reason).\n\n- \($undo)\n- Automatic deploys for \(.project) are stopped until this failure is marked fixed.\n- Fix forward or leave it?"' <<< "$1"
}

raise_failure_item() {  # <project> [refresh]: caller holds lock_project
  local project=$1 refresh=${2:-} failure task reason raised error=''
  [ -f "$DIR/failure.json" ] || return 1
  failure=$(cat "$DIR/failure.json") || return 1
  task=$(jq -r .hold_task <<< "$failure")
  raised=$(jq -r '.item_raised // false' <<< "$failure")
  if [ "$raised" = true ]; then
    [ "$refresh" = refresh ] && hold_cmd open "$task" >/dev/null 2>&1 || return 0
  fi
  if reason=$(failure_item_reason "$failure" | hold_cmd mask) \
    && error=$(hold_cmd hold "$task" \
      --title "Deploy failed for $project" \
      --repo "$project" \
      --reason "$reason" \
      --option "Fix it forward => Keep automatic deploys stopped until a fix is live and marked fixed" \
      --option "Leave it => Keep this version as-is and clear the failure hold when ready" \
      --recommend "Fix it forward" \
      --unrelated 2>&1 >/dev/null); then
    jq -c '.item_raised = true' <<< "$failure" | put "$DIR/failure.json" || return 1
    return 0
  fi
  printf 'fm-deploy: could not raise the captain item %s: %s\n' "$task" "$error" >&2
  return 1
}

# Mark the job failure.json names as failed, also after a crash cut that short.
mark_job_failed() {  # caller holds lock_project
  local job
  job="$DIR/jobs/$(jq -r .commit "$DIR/failure.json").json"
  [ -f "$job" ] || return 0
  jq -e --slurpfile f "$DIR/failure.json" '.id == $f[0].deploy_id and .state != "failed"' "$job" >/dev/null 2>&1 || return 0
  jq -c --slurpfile f "$DIR/failure.json" \
    '.state = "failed" | .failed_at = $f[0].detected_at | .failure_id = $f[0].id | .failure_reason = $f[0].reason' "$job" \
    | put "$job" || die "cannot write $job"
}

# Hand failure.json's waiting undo to its estate. It is recorded as tried first.
send_undo() {  # caller holds lock_project
  local failure rc=0 result
  failure=$(jq -c --argjson at "$(now)" '.undo_state = "sending" | .undo_tried_at = $at | .undo_reason = ""' "$DIR/failure.json") \
    || die "cannot read $DIR/failure.json"
  put "$DIR/failure.json" <<< "$failure" || die "cannot write $DIR/failure.json"
  crash_point undo-sending
  "$SCRIPT_DIR/fm-send.sh" "$(jq -r .estate <<< "$failure")" --fire-and-forget "$(jq -r .undo_id <<< "$failure")" \
    "$(undo_job_text "$failure")" >/dev/null 2>"$DIR/undo-send.err" || rc=$?
  # shellcheck disable=SC2016 # The $ are jq's.
  case "$rc" in
    0) result='.undo_state = "sent"' ;;
    1|6) result='.undo_state = "pending" | .undo_tried_at = null | .undo_reason = "it could not be handed to \(.estate) yet (exit \($rc))"' ;;
    *) result='.undo_reason = "handing it to \(.estate) ended with exit \($rc)"' ;;
  esac
  jq -c --argjson rc "$rc" "$result" <<< "$failure" | put "$DIR/failure.json" || die "cannot write $DIR/failure.json"
  crash_point undo-sent
}

# Handle a release failure for <project>. Caller holds lock_project.
# Sets VERDICT=failed, SUMMARY, FAILURE_JSON.
# Args: <project> <commit> <live> <deploy-id-or-empty> <reason> <data-change: none|changed|unknown> [<commits-json>]
handle_failure() {
  local project=$1 commit=$2 live=$3 deploy_id=$4 reason=$5 data_change=$6 releases=${7:-}
  local fail_id undo_id='' undo_cmd='' undo_state=none undo_reason='' estate='' at hold_task failure
  if [ -f "$DIR/failure.json" ]; then
    mark_job_failed
    raise_failure_item "$project" || true
    FAILURE_JSON=$(cat "$DIR/failure.json")
    fail_id=$(jq -r .id <<< "$FAILURE_JSON")
    VERDICT=held SUMMARY="$project is not deployed: $project has an unfixed deploy failure ($fail_id); automatic deploys are stopped until it is marked fixed"
    return 0
  fi
  [ -n "$releases" ] || releases="[\"$commit\"]"
  at=$(now)
  fail_id=$(printf '%s' "$project:$commit:$deploy_id" | sha256 | cut -c1-16)
  hold_task="deploy-fail-$project-$fail_id"

  local settings_ok=0 owner_ok=0
  if settings "$project"; then settings_ok=1; undo_cmd=$SETTING_UNDO; fi
  if owner "$project"; then owner_ok=1; estate=$OWNER; fi

  if [ "$data_change" = changed ]; then
    undo_reason="data changed in this release, so nothing was undone"
  elif [ "$data_change" = unknown ]; then
    undo_reason="whether data changed is not known, so nothing was undone"
  elif [ "$settings_ok" = 0 ]; then
    undo_reason="the deploy settings of $project could not be read, so nothing was undone"
  elif ! undo_usable "$undo_cmd"; then
    undo_reason="no undo is written for $project, so nothing was undone"
  elif [ "$owner_ok" = 0 ]; then
    undo_reason="no single estate on this machine owns $project, so nothing was undone"
  else
    undo_state=pending
    undo_id=$(printf '%s' "undo:$project:$commit:$fail_id" | sha256 | cut -c1-16)
  fi

  failure=$(jq -cn --arg id "$fail_id" --arg p "$project" --arg c "$commit" --arg l "$live" \
    --arg did "$deploy_id" --arg estate "$estate" --arg r "$reason" --argjson at "$at" \
    --arg dc "$data_change" --arg uc "$undo_cmd" --arg us "$undo_state" --arg uid "$undo_id" \
    --arg ur "$undo_reason" --arg ht "$hold_task" --argjson rel "$releases" \
    '{id: $id, project: $p, commit: $c, releases: $rel, live: $l, deploy_id: $did, estate: $estate, reason: $r,
      detected_at: $at, data_change: $dc, undo_command: $uc, undo_state: $us, undo_id: $uid,
      undo_tried_at: null, undo_reason: $ur, hold_task: $ht, item_raised: false}')
  put "$DIR/failure.json" <<< "$failure" || die "cannot write $DIR/failure.json"
  mark_job_failed
  [ "$undo_state" != pending ] || send_undo

  raise_failure_item "$project" || true
  FAILURE_JSON=$(cat "$DIR/failure.json")
  undo_state=$(jq -r .undo_state <<< "$FAILURE_JSON")
  VERDICT=failed
  case "$undo_state" in
    sent) undo_reason="undo handed to $estate once" ;;
    pending) undo_reason="undo is waiting and is tried again at the next signal" ;;
    sending) undo_reason="the outcome of the undo is not known and it is not sent again" ;;
  esac
  SUMMARY="$project ${commit:0:12} deploy failed ($reason); $undo_reason; automatic deploys stopped until fixed"
  [ "$(jq -r .item_raised <<< "$FAILURE_JSON")" = true ] || SUMMARY="$SUMMARY; the captain item could not be raised"
}

ask_task_id() { printf 'deploy-ask-%s-%s' "$1" "${2:0:12}"; }

# 0 = approved for this exact commit, 1 = settled without approval (sets NOT_APPROVED), 2 = not answered yet.
# Decides only from recorded approval files and fm-captain-hold.sh answered-with exit codes.
check_approval() {  # <project> <commit>: caller holds lock_project
  local project=$1 commit=$2 task rc=0 approved_file
  approved_file="$DIR/approved/$commit.json"
  if [ -f "$approved_file" ] && [ "$(jq -r .commit "$approved_file" 2>/dev/null)" = "$commit" ]; then
    return 0
  fi
  task=$(ask_task_id "$project" "$commit")
  hold_cmd answered-with "$task" "$APPROVE_TEXT" >/dev/null 2>&1 || rc=$?
  if [ "$rc" -eq 0 ]; then
    mkdir -p "$DIR/approved" || return 2
    jq -cn --arg p "$project" --arg c "$commit" --arg t "$task" --argjson at "$(now)" \
      '{project: $p, commit: $c, task: $t, approved_at: $at}' | put "$approved_file" || return 2
    [ ! -f "$DIR/ask.json" ] || [ "$(jq -r .commit "$DIR/ask.json" 2>/dev/null)" != "$commit" ] || rm -f "$DIR/ask.json"
    [ ! -f "$DIR/pending-ask.json" ] || [ "$(jq -r .commit "$DIR/pending-ask.json" 2>/dev/null)" != "$commit" ] || rm -f "$DIR/pending-ask.json"
    return 0
  fi
  [ "$rc" -eq 1 ] || return 2
  if hold_cmd answered-with "$task" "$DECLINE_TEXT" >/dev/null 2>&1; then
    NOT_APPROVED="was declined ($DECLINE_TEXT)"
  elif hold_cmd answered-with "$task" --any >/dev/null 2>&1; then
    NOT_APPROVED="was not approved: another answer than \"$APPROVE_TEXT\" was given on task $task, which holds it"
  elif hold_cmd answered-with "$task" --closed-unanswered >/dev/null 2>&1; then
    NOT_APPROVED="was not approved: task $task was closed without the captain's answer, which holds it"
  else
    return 2
  fi
  [ ! -f "$DIR/ask.json" ] || [ "$(jq -r .commit "$DIR/ask.json" 2>/dev/null)" != "$commit" ] || rm -f "$DIR/ask.json"
  [ ! -f "$DIR/pending-ask.json" ] || [ "$(jq -r .commit "$DIR/pending-ask.json" 2>/dev/null)" != "$commit" ] || rm -f "$DIR/pending-ask.json"
  return 1
}

# Close an open captain item as the supervisor, never as the captain.
close_item() {  # <task> <evidence sentence>: 0 when it is not open any more
  local tmp error='' rc=0
  hold_cmd open "$1" >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 1 ] || return 0
  if tmp=$(mktemp "${TMPDIR:-/tmp}/fm-deploy-close.XXXXXX"); then
    rc=0
    printf '%s\n' "$2" > "$tmp"
    error=$(hold_cmd reconcile close "$1" --evidence-file "$tmp" --by firstmate 2>&1 >/dev/null) || rc=$?
    rm -f "$tmp"
    [ "$rc" -ne 0 ] || return 0
  fi
  printf 'fm-deploy: could not close the captain item %s: %s\n' "$1" "$error" >&2
  return 1
}

# Withdraw the approval question of any commit but the newest.
drop_superseded_ask() {  # <project> <newest-commit>: caller holds lock_project
  local commit=$2 task
  [ ! -f "$DIR/pending-ask.json" ] || [ "$(jq -r .commit "$DIR/pending-ask.json" 2>/dev/null)" = "$commit" ] || rm -f "$DIR/pending-ask.json"
  [ -f "$DIR/ask.json" ] || return 0
  [ "$(jq -r '.commit // ""' "$DIR/ask.json" 2>/dev/null)" != "$commit" ] || return 0
  task=$(jq -r '.task // ""' "$DIR/ask.json" 2>/dev/null)
  [ -z "$task" ] || close_item "$task" "Superseded by newer commit ${commit:0:12} for $1." || return 0
  rm -f "$DIR/ask.json"
}

# Raise one captain hold question for <project> at <commit>. Caller holds lock_project.
# Args: <project> <commit> <items-text> <kind: daily|immediate> <topic> <topic-title> <reasons-text>
raise_ask_card() {
  local project=$1 commit=$2 items_text=$3 kind=$4 topic=$5 topic_title=$6 reasons_text=$7
  local task title reason error=''
  local -a extra=()
  task=$(ask_task_id "$project" "$commit")
  if hold_cmd open "$task" >/dev/null 2>&1; then
    jq -cn --arg p "$project" --arg c "$commit" --arg t "$task" --arg k "$kind" --arg top "$topic" --argjson at "$(now)" \
      '{project: $p, commit: $c, task: $t, kind: $k, topic: $top, at: $at}' | put "$DIR/ask.json" || true
    rm -f "$DIR/pending-ask.json"
    return 0
  fi
  title="Deploy $project (${commit:0:12})?"
  if [ "$kind" = immediate ]; then
    reason=$(printf 'Urgent or risky deploy for %s (%s)?\n\n- Why it asks: %s\n- Tasks: %s\n- Answer "%s" to approve this release, or "%s" to hold it.' \
      "$project" "${commit:0:12}" "$reasons_text" "$items_text" "$APPROVE_TEXT" "$DECLINE_TEXT")
    extra=(--unrelated)
  else
    reason=$(printf 'Deploy %s (%s)?\n\n- Why it asks: %s\n- Tasks: %s\n- Answer "%s" to approve (or reply "%s" to all on this card).' \
      "$project" "${commit:0:12}" "$reasons_text" "$items_text" "$APPROVE_TEXT" "$APPROVE_TEXT")
    extra=(--topic "$topic" --topic-title "$topic_title")
  fi
  if reason=$(hold_cmd mask <<< "$reason") \
    && error=$(hold_cmd hold "$task" \
      --title "$title" \
      --repo "$project" \
      --reason "$reason" \
      --option "$APPROVE_TEXT => Hand this release to the owning estate" \
      --option "$DECLINE_TEXT => Hold this release for now" \
      --recommend "$APPROVE_TEXT" \
      "${extra[@]}" 2>&1 >/dev/null); then
    jq -cn --arg p "$project" --arg c "$commit" --arg t "$task" --arg k "$kind" --arg top "$topic" --argjson at "$(now)" \
      '{project: $p, commit: $c, task: $t, kind: $k, topic: $top, at: $at}' | put "$DIR/ask.json" || return 1
    rm -f "$DIR/pending-ask.json"
    return 0
  fi
  printf 'fm-deploy: could not raise the captain item %s: %s\n' "$task" "$error" >&2
  return 1
}

queue_pending_ask() {  # <project> <commit> <items-text> <reasons-text>: caller holds lock_project
  local project=$1 commit=$2 items_text=$3 reasons_text=$4 task
  task=$(ask_task_id "$project" "$commit")
  if [ -f "$DIR/ask.json" ] && [ "$(jq -r .commit "$DIR/ask.json" 2>/dev/null)" = "$commit" ] \
    && hold_cmd open "$task" >/dev/null 2>&1; then
    return 0
  fi
  jq -cn --arg p "$project" --arg c "$commit" --arg items "$items_text" --arg reasons "$reasons_text" --argjson at "$(now)" \
    '{project: $p, commit: $c, items: $items, reasons: $reasons, at: $at}' | put "$DIR/pending-ask.json"
}

decide() {  # <project> [keep-switch]: sets VERDICT, SUMMARY, COMMIT, PROOFS, SIGNAL_STALE
  local project=$1 keep_switch=${2:-} signal job state commands undo from='' id file prior='' fresh=1 sent=0
  local fail_info fail_job fail_id fail_reason fail_commit fail_live fail_dc
  local approval_rc=0 items_text reasons_text r
  REASONS=() HARD_REASONS=() ASK_REASONS=() IS_URGENT=0 IS_RISKY=0
  VERDICT=held SUMMARY='' COMMIT='' PROOFS='[]' SIGNAL_STALE=0
  if ! signal=$(jq -c . "$DIR/signal.json" 2>/dev/null) || ! signal_valid <<< "$signal"; then
    no 'the ready signal could not be read'; return
  fi
  COMMIT=$(jq -r .commit <<< "$signal")
  if [ -f "$DIR/failure.json" ]; then
    mark_job_failed
    raise_failure_item "$project" || true
    fail_id=$(jq -r .id "$DIR/failure.json" 2>/dev/null)
    no "$project has an unfixed deploy failure ($fail_id); automatic deploys are stopped until it is marked fixed"
    return
  fi
  if fail_info=$(signal_failed_job "$signal"); then
    IFS=$'\t' read -r fail_job fail_id fail_reason <<< "$fail_info"
    fail_commit=$(jq -r .commit "$fail_job" 2>/dev/null)
    fail_live=$(jq -r '.live // ""' "$fail_job" 2>/dev/null)
    fail_dc=$(jq -r '.data_change // "unknown"' "$fail_job" 2>/dev/null)
    handle_failure "$project" "$fail_commit" "$fail_live" "$fail_id" "$fail_reason" "$fail_dc"
    return
  fi
  if [ "$(jq "$NO_DEPLOY" <<< "$signal")" = true ]; then VERDICT=nothing SUMMARY="$project has nothing waiting that needs a deploy"; return; fi
  if [ "$(now)" -gt $(($(jq '.at | floor' <<< "$signal") + MAX_AGE)) ]; then
    rm -f "$DIR/raised"
    SIGNAL_STALE=1
    no 'the ready signal is too old; the next one decides'; return
  fi
  [ "$keep_switch" = keep-switch ] || read_switch "$project"
  [ -z "$SWITCH_ERR" ] || hard "$SWITCH_ERR"

  for job in "$DIR"/jobs/*.json; do
    [ -f "$job" ] || continue
    state=$(jq -r .state "$job" 2>/dev/null)
    [ "$state" != declined ] || continue
    if [ "$job" = "$DIR/jobs/$COMMIT.json" ]; then
      [ "$state" = sending ] || { no "commit ${COMMIT:0:12} was already handed over for a deploy"; return; }
    elif [ "$state" != live ] && [ "$state" != fixed ]; then
      no "the deploy of $(basename "$job" .json | cut -c1-12) is not live yet"; return
    fi
  done
  if release_failed "$COMMIT"; then
    no "commit ${COMMIT:0:12} already failed as a release; a later merge is a new one"
    return
  fi

  owner "$project" || hard "no single estate on this machine owns $project"
  if ! settings "$project"; then
    hard "the deploy settings of $project could not be read"
  else
    commands=$SETTING_COMMAND undo=$SETTING_UNDO
    if [ "$SETTING_HOW" = on_merge ]; then
      if [ "$(jq '.merges == null or (.merges | length) == 0 or any(.merges[]; .merged_at == null)' <<< "$signal")" = true ]; then
        no 'the merge time could not be read'
        return
      fi
      if ! merge_overdue "$signal"; then
        rm -f "$DIR/raised"
        no "$project releases on merge and is not $((MERGE_FAIL / 60)) minutes past its oldest merge that needs a deploy yet"
        return
      fi
      if [ "$SWITCH" != on ]; then
        VERDICT=off SUMMARY="$project ${COMMIT:0:12} has been not live for over $((MERGE_FAIL / 60)) minutes after merge, but its switch is off"
        return
      fi
      fail_dc=$(jq -r "$DATA_CHANGE" <<< "$signal")
      fail_live=$(jq -r .live <<< "$signal")
      handle_failure "$project" "$COMMIT" "$fail_live" "" "not live $((MERGE_FAIL / 60)) minutes after merge" "$fail_dc" \
        "$(jq -c '[.merges[].commit]' <<< "$signal")"
      return
    fi
    case "$SETTING_HOW" in
      command) [ -n "$commands" ] || hard 'no deploy command is written down' ;;
      '') hard 'how it deploys is not written down' ;;
      *) hard "it does not deploy by command ($SETTING_HOW)" ;;
    esac
    case "$undo" in
      '') ask_need 'no undo is written down' ;;
      [Cc]annot\ be\ undone*) ask_need 'its deploy cannot be undone' ;;
    esac
    case "$SETTING_ASK" in
      never) ;;
      always) ask_need "$project is paused or always asks" ;;
      '') ask_need 'whether to ask is not written down' ;;
      *) ask_need "it asks first ($SETTING_ASK)" ;;
    esac
    [ -z "$OWNER_HOME" ] || check_estate_hold "$project"
  fi
  id=$OWNER
  if [ -n "$PAUSED_WITH" ]; then
    if owner "$PAUSED_WITH" && settings "$PAUSED_WITH"; then check_paused "$PAUSED_WITH"; else hard "whether $PAUSED_WITH is paused could not be read"; fi
  fi
  check_merges "$signal"
  if [ "${#HARD_REASONS[@]}" -gt 0 ]; then
    REASONS=("${HARD_REASONS[@]}" ${ASK_REASONS[@]+"${ASK_REASONS[@]}"})
    return
  fi
  check_evidence "$signal"
  if [ "${#HARD_REASONS[@]}" -gt 0 ]; then
    REASONS=("${HARD_REASONS[@]}" ${ASK_REASONS[@]+"${ASK_REASONS[@]}"})
    return
  fi
  if [ "${#ASK_REASONS[@]}" -gt 0 ]; then
    check_approval "$project" "$COMMIT" || approval_rc=$?
    if [ "$approval_rc" -eq 0 ]; then
      : # Captain approved this exact commit; proceed without asking again.
    elif [ "$approval_rc" -eq 1 ]; then
      REASONS=("${ASK_REASONS[@]}" "deploy of ${COMMIT:0:12} $NOT_APPROVED")
      return
    else
      if [ "$SWITCH" = on ]; then
        items_text=$(jq -r '([.merges[].tasks[].key] | unique) | if . == [] then "none on record" else join(", ") end' <<< "$signal")
        reasons_text=''
        for r in "${ASK_REASONS[@]}"; do reasons_text="${reasons_text:+$reasons_text; }$r"; done
        if [ "$IS_URGENT" = 1 ] || [ "$IS_RISKY" = 1 ]; then
          raise_ask_card "$project" "$COMMIT" "$items_text" immediate "" "" "$reasons_text" || true
        else
          queue_pending_ask "$project" "$COMMIT" "$items_text" "$reasons_text" || true
        fi
      fi
      REASONS=("${ASK_REASONS[@]}")
      return
    fi
  fi

  from=$(jq -r '[.[].evidence | sub(" run .*"; " record")] | unique | join(", ")' <<< "$PROOFS")
  if [ "$SWITCH" != on ]; then
    VERDICT=off SUMMARY="$project ${COMMIT:0:12} would be deployed now, but its switch is off (checks: $from)"
    return
  fi
  file="$DIR/jobs/$COMMIT.json"
  [ ! -f "$file" ] || prior=$(cat "$file")
  fail_dc=$(jq -r "$DATA_CHANGE" <<< "$signal")
  job=$(jq -cn --argjson s "$signal" --arg id "$(printf '%s' "$project:$COMMIT:$(jq -r .id <<< "$prior")" | sha256 | cut -c1-16)" --arg estate "$id" \
    --arg command "$commands" --arg undo "$undo" --arg dc "$fail_dc" --argjson at "$(now)" --argjson proofs "$PROOFS" \
    '{id: $id, project: $s.project, commit: $s.commit, live: $s.live, estate: $estate, command: $command, undo: $undo,
      data_change: $dc, items: ([$s.merges[].tasks[].key] | unique), checks: $proofs, state: "sending", at: $at}')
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
    jq -ce --arg id "$1" --argjson at "$(now)" 'select(.id == $id and (.state == "sending" or .state == "sent")) | .state = "declined" | .declined_at = $at' "$job" \
      | put "$job" || die "deploy $1 cannot be declined (it is live, failed, or already closed)"
    return 0
  done
  die "no deploy has the id $1"
}

cmd_fail() {  # <deploy-id> [--reason <why>] [--data-changed | --data-change-unknown]
  local id=${1:-} reason='the deploy check failed' dc_override='' job project state commit live dc decision
  [ -n "$id" ] || die 'usage: fm-deploy.sh fail <deploy-id> [--reason <why>] [--data-changed | --data-change-unknown]' 2
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --reason) [ "$#" -ge 2 ] || die 'usage: fm-deploy.sh fail <deploy-id> [--reason <why>] [--data-changed | --data-change-unknown]' 2; reason=$2; shift 2 ;;
      --data-changed) [ -z "$dc_override" ] || die 'choose at most one of --data-changed or --data-change-unknown' 2; dc_override=changed; shift ;;
      --data-change-unknown) [ -z "$dc_override" ] || die 'choose at most one of --data-changed or --data-change-unknown' 2; dc_override=unknown; shift ;;
      *) die 'usage: fm-deploy.sh fail <deploy-id> [--reason <why>] [--data-changed | --data-change-unknown]' 2 ;;
    esac
  done
  for job in "$DEPLOYS"/*/jobs/*.json; do
    [ -f "$job" ] && [ "$(jq -r .id "$job" 2>/dev/null)" = "$id" ] || continue
    project=$(basename "${job%/jobs/*}")
    lock_project "$project"
    state=$(jq -r .state "$job" 2>/dev/null)
    commit=$(jq -r .commit "$job")
    [ "$state" != declined ] || die "deploy $id was declined and never ran"
    ! release_failed "$commit" || die "deploy $id already failed and was marked fixed"
    [ "$state" != live ] || ! newer_started "$job" || die "deploy $id is live and a newer deploy of $project has started"
    live=$(jq -r '.live // ""' "$job")
    dc=${dc_override:-$(jq -r '.data_change // "unknown"' "$job")}
    handle_failure "$project" "$commit" "$live" "$id" "$reason" "$dc"
    decision=$(jq -cn --arg p "$project" --arg v "$VERDICT" --arg s "$SUMMARY" --arg c "$commit" --argjson at "$(now)" \
      '{project: $p, at: $at, event: "", verdict: $v, commit: $c, summary: $s, reasons: [], checks: [], changed: true}')
    put "$DIR/last.json" <<< "$decision" || die "cannot write $DIR/last.json"
    jq -c --arg v "$VERDICT" --arg s "$SUMMARY" \
      '{verdict: $v, summary: $s, failure_id: .id, undo_state, hold_task}' <<< "$FAILURE_JSON"
    return 0
  done
  die "no deploy has the id $id"
}

cmd_undo_result() {  # <undo-id> ok|failed [--reason <why>]
  local uid=${1:-} outcome=${2:-} reason='undo failed' ffile project cur_state new_state
  case "$outcome" in ok|failed) ;; *) die 'usage: fm-deploy.sh undo-result <undo-id> ok|failed [--reason <why>]' 2 ;; esac
  [ -n "$uid" ] || die 'usage: fm-deploy.sh undo-result <undo-id> ok|failed [--reason <why>]' 2
  shift 2
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --reason) [ "$#" -ge 2 ] || die 'usage: fm-deploy.sh undo-result <undo-id> ok|failed [--reason <why>]' 2; reason=$2; shift 2 ;;
      *) die 'usage: fm-deploy.sh undo-result <undo-id> ok|failed [--reason <why>]' 2 ;;
    esac
  done
  [ "$outcome" = ok ] && new_state=succeeded || new_state=failed
  for ffile in "$DEPLOYS"/*/failure.json; do
    [ -f "$ffile" ] && [ "$(jq -r .undo_id "$ffile" 2>/dev/null)" = "$uid" ] || continue
    project=$(basename "${ffile%/failure.json}")
    lock_project "$project"
    cur_state=$(jq -r .undo_state "$DIR/failure.json" 2>/dev/null)
    if [ "$cur_state" = "$new_state" ]; then
      jq -c '{project, failure_id: .id, undo_id, undo_state}' "$DIR/failure.json"
      return 0
    fi
    case "$cur_state" in
      pending|sending|sent) ;;
      *) die "undo $uid is already $cur_state" ;;
    esac
    if [ "$new_state" = succeeded ]; then
      jq -c --argjson at "$(now)" '.undo_state = "succeeded" | .undo_tried_at //= $at | .undo_finished_at = $at | .undo_reason = ""' "$DIR/failure.json" \
        | put "$DIR/failure.json" || die "cannot write $DIR/failure.json"
    else
      jq -c --arg r "$reason" --argjson at "$(now)" '.undo_state = "failed" | .undo_tried_at //= $at | .undo_finished_at = $at | .undo_reason = $r' "$DIR/failure.json" \
        | put "$DIR/failure.json" || die "cannot write $DIR/failure.json"
    fi
    raise_failure_item "$project" refresh || true
    jq -c '{project, failure_id: .id, undo_id, undo_state}' "$DIR/failure.json"
    return 0
  done
  die "no active undo has the id $uid"
}

cmd_fixed() {  # <project>
  local project=${1:-} at fail_id commit deploy_id job task undo_id
  project_name "$project" || die 'usage: fm-deploy.sh fixed <project>' 2
  lock_project "$project"
  [ -f "$DIR/failure.json" ] || die "no unfixed deploy failure for $project"
  case "$(jq -r .undo_state "$DIR/failure.json")" in
    pending|sending|sent)
      undo_id=$(jq -r .undo_id "$DIR/failure.json")
      die "the undo of $project has no recorded result; record it first: bin/fm-deploy.sh undo-result $undo_id ok|failed" ;;
  esac
  at=$(now)
  fail_id=$(jq -r .id "$DIR/failure.json")
  commit=$(jq -r .commit "$DIR/failure.json")
  deploy_id=$(jq -r '.deploy_id // ""' "$DIR/failure.json")
  task=$(jq -r .hold_task "$DIR/failure.json")
  mkdir -p "$DIR/failed" || die "cannot write $DIR/failed"
  while IFS= read -r job; do
    jq -c --arg c "$job" '{commit: $c, failure_id: .id, undo_tried: (.undo_tried_at != null)}' "$DIR/failure.json" \
      | put "$DIR/failed/$job.json" || die "cannot write $DIR/failed"
  done < <(jq -r '.releases[]' "$DIR/failure.json")
  job="$DIR/jobs/$commit.json"
  if [ -n "$deploy_id" ] && [ -f "$job" ] && [ "$(jq -r .id "$job" 2>/dev/null)" = "$deploy_id" ]; then
    jq -c --argjson at "$at" '.state = "fixed" | .fixed_at = $at' "$job" | put "$job" || die "cannot write $job"
  fi
  close_item "$task" "The deploy failure of $project at ${commit:0:12} was marked fixed." || true
  rm -f "$DIR/failure.json" "$DIR/raised"
  jq -cn --arg p "$project" --arg fid "$fail_id" --argjson at "$at" '{project: $p, failure_id: $fid, fixed_at: $at}'
}

cmd_daily_card() {
  local today topic topic_title pending project commit items_text reasons_text job state busy approval_rc
  local -a published=()
  today=$(utc_date "$(now)")
  topic="deploy-daily-$today"
  topic_title="Deploys waiting for approval ($today)"
  mkdir -p "$DEPLOYS" || die "cannot write $DEPLOYS"
  fm_lock_acquire_wait_max "$DEPLOYS/.daily-card.lock" 10 || die "another daily-card run is active" 75
  DAILY_LOCK="$DEPLOYS/.daily-card.lock"
  if [ "$(cat "$DEPLOYS/daily-card-last" 2>/dev/null)" = "$today" ]; then
    jq -cn --arg d "$today" --arg t "$topic" '{date: $d, sent: false, reason: "already sent today", topic: $t, count: 0, projects: []}'
    return 0
  fi
  for pending in "$DEPLOYS"/*/pending-ask.json; do
    [ -f "$pending" ] || continue
    project=$(basename "${pending%/pending-ask.json}")
    project_name "$project" || continue
    lock_project "$project"
    if [ ! -f "$DIR/pending-ask.json" ]; then unlock_project; continue; fi
    read_switch "$project"
    if [ "$SWITCH" != on ] || [ -f "$DIR/failure.json" ]; then
      rm -f "$DIR/pending-ask.json"
      unlock_project
      continue
    fi
    commit=$(jq -r '.commit // ""' "$DIR/pending-ask.json" 2>/dev/null)
    items_text=$(jq -r '.items // "none on record"' "$DIR/pending-ask.json" 2>/dev/null)
    reasons_text=$(jq -r '.reasons // ""' "$DIR/pending-ask.json" 2>/dev/null)
    if [ -z "$commit" ]; then rm -f "$DIR/pending-ask.json"; unlock_project; continue; fi
    busy=0
    for job in "$DIR"/jobs/*.json; do
      [ -f "$job" ] || continue
      state=$(jq -r .state "$job" 2>/dev/null)
      case "$state" in
        sending|sent) busy=1; break ;;
        live|failed|fixed) [ "$job" != "$DIR/jobs/$commit.json" ] || { busy=1; break; } ;;
      esac
    done
    if [ "$busy" = 1 ]; then rm -f "$DIR/pending-ask.json"; unlock_project; continue; fi
    approval_rc=0
    check_approval "$project" "$commit" || approval_rc=$?
    if [ "$approval_rc" -ne 2 ]; then
      unlock_project
      continue
    fi
    if raise_ask_card "$project" "$commit" "$items_text" daily "$topic" "$topic_title" "$reasons_text"; then
      published+=("$project")
    fi
    unlock_project
  done
  if [ "${#published[@]}" -gt 0 ]; then
    printf '%s\n' "$today" | put "$DEPLOYS/daily-card-last" || die "cannot write $DEPLOYS/daily-card-last"
    jq -cn --arg d "$today" --arg t "$topic" --argjson count "${#published[@]}" \
      '{date: $d, sent: true, topic: $t, count: $count, projects: $ARGS.positional}' --args "${published[@]}"
  else
    jq -cn --arg d "$today" --arg t "$topic" '{date: $d, sent: false, reason: "nothing waiting", topic: $t, count: 0, projects: []}'
  fi
}

case "${1:-}" in
  raise) [ "$#" -eq 1 ] || die 'usage: fm-deploy.sh raise < signal.json' 2; raise ;;
  run) shift; run "$@" ;;
  decline) [ "$#" -eq 2 ] || die 'usage: fm-deploy.sh decline <deploy-id>' 2; decline "$2" ;;
  fail) shift; cmd_fail "$@" ;;
  undo-result) shift; cmd_undo_result "$@" ;;
  fixed) [ "$#" -eq 2 ] || die 'usage: fm-deploy.sh fixed <project>' 2; cmd_fixed "$2" ;;
  daily-card) [ "$#" -eq 1 ] || die 'usage: fm-deploy.sh daily-card' 2; cmd_daily_card ;;
  open)
    for job in "$DEPLOYS"/*/jobs/*.json; do
      [ ! -f "$job" ] || jq -c 'select(.state == "sending" or .state == "sent") | {id, project, commit, state}' "$job"
    done ;;
  status)
    for last in "$DEPLOYS"/${2:-*}/last.json; do
      [ ! -f "$last" ] || jq -r '"\(.at | todate)  \(.verdict)  \(.summary)"' "$last"
    done ;;
  -h|--help) usage ;;
  *) usage >&2; exit 2 ;;
esac
