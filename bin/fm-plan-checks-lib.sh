# shellcheck shell=bash
# fm-plan-checks-lib.sh - carry a task's numbered Plan checks to its worker and
# the worker's answers back to the Plan.
#
# LAUNCH. bin/fm-spawn.sh calls fm_plan_checks_section while it renders the
# launch brief of every ship or scout, relaunches included, so the numbers come
# from the Plan as it stands at that launch.
#
# ANSWERS. The worker writes <data-dir>/<id>/checks.tsv, one line per check it
# saw decided: the check's number, `met` or `not-met`, and one line of proof or
# reason, separated by tabs. The last line for a number wins. A line with
# another shape, or with no proof or reason, answers nothing.
#
# FINISH. Every path that closes a task's backlog row calls
# fm_plan_checks_finish afterwards: the close transition in
# bin/fm-backlog-transition-lib.sh (cleanup of ships and scouts, and its replay
# at session start), `done` in bin/fm-tasks-axi.sh, and a row closed by
# bin/fm-captain-hold.sh. Only finished work reaches the Plan. A discarded,
# declined or superseded task (FM_BACKLOG_CLOSE_DISCARDED=1, or closed with
# `--note discarded`), and a task with neither a launch brief nor an answer file
# (no worker was started on it), pass no answers and send no notice; their checks
# stay open. For finished work it makes one
# `work-axi stage <id> accepted|live --evidence ... [--met "<n>=<proof>"]...
# [--not-met "<n>=<reason>"]... [--not-confirmed "<n>"]...` call. The stage is
# `accepted`, or `live` for an item already there, so a finish never moves an
# item backwards. An open check the worker did not answer is named
# `--not-confirmed "<n>"` when `work-axi stage --help` offers `--not-confirmed`
# (so it stays open with no stored reason and does not hold the task open), or
# `--not-met "<n>=the worker gave no answer for this check"` with an older
# work-axi that lacks `--not-confirmed`, since the Plan refuses the whole call
# while an open check is unnamed.
#
# PARK. Cleanup that keeps a job for later (fm-teardown.sh --keep-branch) calls
# fm_plan_checks_park from the park transition instead, its replay included. It
# marks each check the worker answered `met`, and puts the item back to
# `planned`, so a parked job no longer reads as under way or ready for review.
# The hold itself reaches the Plan through the import of the backlog. The stage
# stays when the item has an open or merged pull request, when it already is
# past review, or when it changed after the job was parked. The answer is
# written once into data/<id>/resume.md as `- plan_stage: planned|kept`, which
# the next park rewrites. Without that line, because the Plan could not be
# reached or the job was parked by an older version, bin/fm-progress-sweep.sh
# --clear asks again. A finished job with an open check gets the notice below.
#
# NOTICE. When a check is still open afterwards, the finished task lacks a
# document its project asks for (the Plan then keeps it at `merged`), or the Plan could not be read
# or written, the reason goes to stderr and one durable `check` wake is queued
# per task. <state-dir>/plan-checks-notices holds one line per task already told
# about; cleanup leaves it alone, so neither a retry nor removal of the task
# record repeats the notice.
#
# PULL REQUEST. bin/fm-pr-check.sh calls fm_plan_checks_pull_request when it
# records a task's pull request, again just before the merge. It gives the Plan
# the pull request with the commits it carries, so a job that waits for this
# work to merge is found in it by its own commit; the import of this home's
# records knows no commits, and would send that job back to be done again. The
# Plan adds the commits to the ones it has and keeps the pull request's state,
# so a repeat changes nothing. A work-axi whose `pr record --help` lacks
# --commits, and a Plan that refuses or cannot be reached, get one line on
# stderr.
#
# NEVER BLOCKS. No caller fails on the Plan: the functions return 0, and
# fm_plan_checks_park returns 2 only to say the Plan could not be reached. A home outside
# the Plan (bin/fm-plan-parent-lib.sh owns that test, a missing work-axi
# included), an item the Plan does not hold as this home's open task, and a task
# with no open check and no missing document get nothing: no section, no write,
# no message. A work-axi
# whose `stage --help` lacks the two options is never asked to take them; the
# finish stays as it was before this library and says so once per home.
#
# set -u / set -e safe.

# How long one Plan call may take before it counts as failed.
FM_PLAN_CHECKS_TIMEOUT=30

_FM_PLAN_CHECKS_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=bin/fm-timeout-lib.sh disable=SC1091
. "$_FM_PLAN_CHECKS_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-plan-parent-lib.sh disable=SC1091
. "$_FM_PLAN_CHECKS_DIR/fm-plan-parent-lib.sh"

# Read this home's open Plan task <id> into FM_PLAN_CHECKS_ITEM. Returns 1 when
# there is none, and 2 when the Plan could not be read.
fm_plan_checks_read() {  # <data-dir> <id>
  local label home
  FM_PLAN_CHECKS_ITEM=
  home=$(dirname "$1")
  label=$(fm_plan_home_label "$home" "$1") || return 1
  if ! FM_PLAN_CHECKS_ITEM=$(fm_run_timed "$FM_PLAN_CHECKS_TIMEOUT" work-axi show "$2" --json 2>&1); then
    case "$FM_PLAN_CHECKS_ITEM" in *'unknown work item'*) return 1 ;; esac
    return 2
  fi
  jq -e '.item | type == "object"' >/dev/null 2>&1 <<<"$FM_PLAN_CHECKS_ITEM" || return 2
  jq -e --arg name "$label" \
    '.home.name == $name and .item.level == "task" and .item.closed_as == null' \
    >/dev/null 2>&1 <<<"$FM_PLAN_CHECKS_ITEM" || return 1
}

# Print the open checks of FM_PLAN_CHECKS_ITEM, one "<n>. <text>" per line.
fm_plan_checks_open() {
  jq -r '.criteria[]? | select(.met_at == null)
    | "\(.position). \(.text | gsub("\\s+"; " "))"' <<<"$FM_PLAN_CHECKS_ITEM" 2>/dev/null
}

# Record task <id>'s pull request in the Plan with its commits.
fm_plan_checks_pull_request() {  # <data-dir> <id> <url> <comma-separated-commits>
  local rc=0 project help out
  [ -n "$4" ] || return 0
  fm_plan_checks_read "$1" "$2" || rc=$?
  [ "$rc" -ne 1 ] || return 0
  if [ "$rc" -ne 0 ]; then
    printf 'plan-checks: %s: the Plan could not be read, so it does not know the commits of %s\n' "$2" "$3" >&2
    return 0
  fi
  project=$(jq -r '.project.name // empty' <<<"$FM_PLAN_CHECKS_ITEM")
  [ -n "$project" ] || project=$(sed -E 's#^https?://[^/]+/##; s#/(-/)?(pull|merge_requests)/.*##' <<<"$3")
  help=$(fm_run_timed "$FM_PLAN_CHECKS_TIMEOUT" work-axi pr record --help 2>&1) || help=
  case "$help" in
    *--commits*) ;;
    *)
      printf 'plan-checks: %s: this work-axi cannot record the commits of a pull request; update Quarterdeck, or a job waiting for %s is sent back when it merges\n' "$2" "$3" >&2
      return 0
      ;;
  esac
  out=$(fm_run_timed "$FM_PLAN_CHECKS_TIMEOUT" work-axi pr record "$2" --project "$project" --url "$3" --commits "$4" --json 2>&1) \
    || printf 'plan-checks: %s: the Plan did not take the commits of %s: %s\n' "$2" "$3" "$(tr '\n' ' ' <<<"$out" | cut -c1-300)" >&2
  return 0
}

# Print the launch-brief section for task <id>, or nothing.
fm_plan_checks_section() {  # <data-dir> <id>
  local open
  fm_plan_checks_read "$1" "$2" || return 0
  open=$(fm_plan_checks_open) || return 0
  [ -n "$open" ] || return 0
  cat <<SECTION

# Checks to prove
The Plan counts this task as finished only when each of these checks is met.
The numbers are the Plan's own.

$open

Before you report the work finished, write your answers to \`$1/$2/checks.tsv\`, one line per check, with a tab between the three parts:
the check's number, \`met\` or \`not-met\`, and one line of proof (what you ran or saw) or the reason it is not met.
Mark a check \`met\` only when you saw it hold yourself.
Leave out a check that can only be seen once the work is live; it stays open.
A later line for the same number replaces an earlier one.
SECTION
}

# Record one durable wake notice for <subject> in <state-dir>. Runs without a
# subshell so sourcing bin/fm-wake-lib.sh does not mark its globals modified in
# a subshell for callers (SC2031); local bindings keep the caller's home and
# queue globals unchanged and aim fm_wake_append at <state-dir>.
_fm_plan_checks_record_notice() {  # <state-dir> <subject> <message>
  local state=$1 subject=$2 message=$3 told status=0
  local FM_ROOT=${FM_ROOT:-} FM_HOME=${FM_HOME:-}
  local FM_STATE_OVERRIDE=$state STATE=$state
  local FM_WAKE_QUEUE="$state/.wake-queue" FM_WAKE_QUEUE_LOCK="$state/.wake-queue.lock"
  # shellcheck source=bin/fm-wake-lib.sh disable=SC1091
  declare -F fm_wake_append >/dev/null || . "$_FM_PLAN_CHECKS_DIR/fm-wake-lib.sh" || return 1
  [ -d "$state" ] || mkdir -p "$state" || return 1
  told="$state/plan-checks-notices"
  [ ! -L "$told" ] || return 1
  fm_lock_acquire_wait "$told.lock" || return 1
  if ! grep -Fxq -- "$subject" "$told" 2>/dev/null; then
    { fm_wake_append check "plan-checks-$subject" "check: plan-checks $subject: $message" \
      && printf '%s\n' "$subject" >> "$told"; } || status=1
  fi
  fm_lock_release "$told.lock"
  return "$status"
}

# Tell firstmate once per <subject> (a task id, or the tool itself).
fm_plan_checks_notice() {  # <state-dir> <subject> <message>
  _fm_plan_checks_record_notice "$1" "$2" "$3" \
    || printf 'warning: the Plan checks notice for %s could not be recorded\n' "$2" >&2
  return 0
}

# Print the worker's answer for check <number> as "met|not-met<TAB>text", or nothing.
_fm_plan_checks_answer() {  # <checks.tsv> <number>
  [ -f "$1" ] || return 0
  awk -F '\t' -v n="$2" '
    { sub(/\r$/, "") }
    $1 == n && ($2 == "met" || $2 == "not-met") {
      text = $0
      sub(/^[^\t]*\t[^\t]*\t?/, "", text)
      gsub(/[[:space:]]+/, " ", text)
      gsub(/^ | $/, "", text)
      if (text != "") found = $2 "\t" text
    }
    END { if (found != "") print found }' "$1"
}

# What can be done with each open check of <id>, as one line.
_fm_plan_checks_choices() {  # <id>
  printf 'For each one: it is met (work-axi criterion meet %s <n> --evidence "<what you saw>"), it moves to another open task (work-axi stage %s <stage> --evidence "<proof>" --hand-over "<n>=<task>"), the job goes back to planned (work-axi stage %s planned), or the job waits (work-axi hold %s future --reason "<why>" --until <YYYY-MM-DD>, or work-axi needs %s <other task>)' \
    "$1" "$1" "$1" "$1" "$1"
}

# FM_PLAN_CHECKS_ITEM's open checks on one short line.
_fm_plan_checks_open_line() {
  fm_plan_checks_open | cut -c1-200 | awk '{ printf "%s%s", sep, $0; sep = "; " }'
}

# The documents FM_PLAN_CHECKS_ITEM lacks, as the reason of a notice, or nothing.
_fm_plan_checks_documents() {  # <id>
  local kinds
  kinds=$(jq -r '[.missingDocuments[]?.kind | gsub("_"; " ")] | join(", ")' <<<"$FM_PLAN_CHECKS_ITEM" 2>/dev/null) || return 0
  [ -z "$kinds" ] || printf 'it is finished without an approved document (%s), so the Plan does not count it as live; see work-axi document list %s' "$kinds" "$1"
}

# The key of the Plan item's unanswered approval question, or nothing.
fm_plan_checks_approval_question() {  # <item-json>
  jq -r '[.decisions[]? | select(.needs == "approval" and (.state == "open" or .state == "deferred"))
    | .public_key // .key] | last // empty' <<<"$1" 2>/dev/null
}

# What the approval of the Plan item <id> still waits for, as one line, or
# nothing when it waits for none. Only the captain's press on the approval
# question gives one.
fm_plan_checks_approval_gap() {  # <id> <item-json>
  local question
  question=$(fm_plan_checks_approval_question "$2") || question=
  if [ -n "$question" ]; then
    printf "its approval question %s is still open, and only the captain's own press on that question approves it" "$question"
  elif jq -e '(.item.needs_approval | . == 1 or . == true)
      and ([.decisions[]? | select(.needs == "approval" and .state == "answered")]
        | sort_by(.answered_at) | last | .approval) != "approved"' <<<"$2" >/dev/null 2>&1; then
    printf 'it needs an approval and has none; ask for it with work-axi ask %s --key <new-key> --needs approval --question "<what to approve>"' "$1"
  fi
}

# Settle the parked task <id> in the Plan (PARK above). <quiet> sends no notice.
# Returns 2 when the Plan could not be reached and should be asked again.
fm_plan_checks_park() {  # <data-dir> <state-dir> <id> [quiet]
  local data=$1 state=$2 id=$3 quiet=${4:-} read_rc=0 resume parked_at finished=0 settled=kept reason='' open number answer line
  resume="$data/$id/resume.md"
  [ -f "$resume" ] && [ ! -L "$resume" ] || return 0
  ! grep -q '^- plan_stage: ' "$resume" || return 0
  case "$(sed -n 's/^- last_status: //p' "$resume" | head -1)" in done:*|done\ *) finished=1 ;; esac
  fm_plan_checks_read "$data" "$id" || read_rc=$?
  [ "$read_rc" -ne 1 ] || return 0
  if [ "$read_rc" -eq 0 ]; then
    open=$(fm_plan_checks_open) || open=
    while IFS= read -r line; do
      number=${line%%.*}
      answer=$(_fm_plan_checks_answer "$data/$id/checks.tsv" "$number") || answer=
      case "$answer" in met$'\t'*) ;; *) continue ;; esac
      fm_run_timed "$FM_PLAN_CHECKS_TIMEOUT" work-axi criterion meet "$id" "$number" \
        --evidence "${answer#*$'\t'}" --by worker </dev/null >/dev/null 2>&1 || read_rc=2
    done <<<"$open"
    parked_at=$(sed -n 's/^- parked_at: //p' "$resume" | head -1)
    if jq -e --arg parked "$parked_at" '
        (.item.stage | IN("building", "validating", "review", "failed"))
        and ((.item.stage_since // "") <= $parked)
        and ([.pullRequests[]? | select(.state != "closed")] | length == 0)' \
        >/dev/null 2>&1 <<<"$FM_PLAN_CHECKS_ITEM"; then
      settled=planned
      fm_run_timed "$FM_PLAN_CHECKS_TIMEOUT" work-axi stage "$id" planned \
        --evidence "parked: $(sed -n 's/^- reason: //p' "$resume" | head -1)" </dev/null >/dev/null 2>&1 || read_rc=2
    fi
  fi
  if [ "$read_rc" -eq 0 ]; then
    printf -- '- plan_stage: %s\n' "$settled" >> "$resume" || read_rc=2
  else
    printf 'plan-checks: %s: the Plan could not be told that this job is parked; the next progress sweep asks again\n' "$id" >&2
  fi
  [ -z "$quiet" ] && [ "$finished" = 1 ] || return "$read_rc"
  if [ "$read_rc" -ne 0 ]; then
    reason="its work is finished and kept for later, but the Plan could not take the worker's answers"
  elif fm_plan_checks_read "$data" "$id" && open=$(_fm_plan_checks_open_line) && [ -n "$open" ]; then
    reason="its work is finished and kept for later, with checks still open in the Plan: $open"
  fi
  [ -n "$reason" ] || return "$read_rc"
  reason="$reason. $(_fm_plan_checks_choices "$id")"
  printf 'plan-checks: %s: %s\n' "$id" "$reason" >&2
  fm_plan_checks_notice "$state" "$id" "$reason"
  return "$read_rc"
}

# Pass the worker's answers for the finished task <id> to the Plan. The flags
# are the ones its backlog row was closed with and supply the evidence.
fm_plan_checks_finish() {  # <data-dir> <state-dir> <id> [--pr <url>|--report <path>|--note <text>]...
  local data=$1 state=$2 id=$3 read_rc=0 help open documents='' stage evidence='' number answer text line out reason='' has_not_confirmed=0 gap
  local -a args=()
  shift 3
  [ "${FM_BACKLOG_CLOSE_DISCARDED:-0}" != 1 ] || return 0
  case " $* " in *' --note discarded '*|*' --note=discarded '*) return 0 ;; esac
  [ -f "$data/$id/launch-brief.md" ] || [ -f "$data/$id/checks.tsv" ] || return 0
  fm_plan_checks_read "$data" "$id" || read_rc=$?
  [ "$read_rc" -ne 1 ] || return 0
  if [ "$read_rc" -ne 0 ]; then
    reason="the Plan could not be read, so the worker's answers were not passed on"
  else
    open=$(fm_plan_checks_open) || open=
    documents=$(_fm_plan_checks_documents "$id")
    if [ -z "$open" ]; then
      [ -n "$documents" ] || return 0
      printf 'plan-checks: %s: %s\n' "$id" "$documents" >&2
      fm_plan_checks_notice "$state" "$id" "$documents"
      return 0
    fi
    help=$(fm_run_timed "$FM_PLAN_CHECKS_TIMEOUT" work-axi stage --help 2>&1) || help=
    if [[ "$help" != *--met* ]] || [[ "$help" != *--not-met* ]]; then
      fm_plan_checks_notice "$state" work-axi \
        "this work-axi cannot take a worker's answers (stage has no --met and --not-met), so finished tasks keep their checks open until it is updated"
      return 0
    fi
    if [[ "$help" == *--not-confirmed* ]]; then
      has_not_confirmed=1
    fi
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --pr|--report|--note) [ -n "$evidence" ] || evidence=${2:-}; [ "$#" -lt 2 ] || shift ;;
        --pr=*|--report=*|--note=*) [ -n "$evidence" ] || evidence=${1#*=} ;;
      esac
      shift
    done
    if [ -z "$evidence" ]; then
      evidence="backlog item closed"
      [ ! -f "$data/$id/report.md" ] || evidence="data/$id/report.md"
    fi
    stage=$(jq -r 'if .item.stage == "live" then "live" else "accepted" end' <<<"$FM_PLAN_CHECKS_ITEM")
    while IFS= read -r line; do
      number=${line%%.*}
      answer=$(_fm_plan_checks_answer "$data/$id/checks.tsv" "$number") || answer=
      text=${answer#*$'\t'}
      case "$answer" in
        met$'\t'*) args+=(--met "$number=$text") ;;
        not-met$'\t'*) args+=(--not-met "$number=$text") ;;
        *)
          if [ "$has_not_confirmed" -eq 1 ]; then
            args+=(--not-confirmed "$number")
          else
            args+=(--not-met "$number=the worker gave no answer for this check")
          fi
          ;;
      esac
    done <<<"$open"
    out=$(fm_run_timed "$FM_PLAN_CHECKS_TIMEOUT" work-axi stage "$id" "$stage" \
      --evidence "$evidence" "${args[@]}" 2>&1) \
      || reason="the Plan refused the finish ($(printf '%s\n' "$out" | sed -n '/[^[:space:]]/{p;q;}' | cut -c1-200))"
    if [ -n "$reason" ]; then
      gap=$(fm_plan_checks_approval_gap "$id" "$FM_PLAN_CHECKS_ITEM")
      reason="$reason${gap:+; $gap}"
    fi
    # The Plan's own record says what is still open; without it, what was open
    # before the call is.
    if fm_plan_checks_read "$data" "$id"; then
      open=$(fm_plan_checks_open) || open=
      documents=$(_fm_plan_checks_documents "$id")
    elif [ -z "$reason" ]; then
      return 0
    fi
    [ -n "$open$documents" ] || return 0
    [ -n "$open" ] || reason=$documents
    [ -z "$open" ] || reason="${reason:+$reason; }still open in the Plan: $(_fm_plan_checks_open_line)${documents:+; $documents}"
  fi
  [ "$reason" = "$documents" ] || reason="$reason. Correct data/$id/checks.tsv and run bin/fm-tasks-axi.sh done $id again, or settle the check in the Plan. $(_fm_plan_checks_choices "$id")"
  printf 'plan-checks: %s: %s\n' "$id" "$reason" >&2
  fm_plan_checks_notice "$state" "$id" "$reason"
}
