#!/usr/bin/env bash
# fm-progress-sweep.sh - which of this home's backlog items are orphaned, and
# (with --clear) model-free automatic clearing of paused, finished-kept, and
# merged-retry jobs through bin/fm-teardown.sh.
#
# Every backlog item that should be progressing - In flight, or Queued and
# dispatchable now - must at every moment carry exactly one typed reason it is
# not progressing. An item with none is an orphan, and firstmate must act on it.
# This command is the single owner of that predicate: the watcher's heartbeat
# (bin/fm-watch.sh) runs it with `--clear --defer-refusal-mark` in a home with
# the opt-in config/progress-sweep flag, clearing eligible paused, finished,
# and merged-retry jobs with no model call, reporting each refusal once as
# `check: auto-clear-refused <id>: <reason>`, and queueing remaining orphans as
# `check: progress-orphan <id> <reason>`.
#
# Without --clear it is a pure read of structured state only, writes nothing,
# and makes no network call:
#   - the local Plan's start answer for each dispatchable Queued row, in a home
#     that is in the Plan;
#   - this home's backlog rows, through bin/fm-tasks-axi.sh `list` and `ready`
#     (state, kind, repo, blocked, held, hold_kind, hold_until - never prose);
#   - state/<id>.meta (kind, yolo, remote_host, pr, review, cleanup_recovery,
#     and the recorded endpoint), including local ship/scout records that have
#     no backlog row;
#   - state/<id>.pr-poll-merge-notified and state/<id>.review-park-land for
#     merged jobs whose first cleanup did not complete;
#   - the current-state verb from bin/fm-crew-state.sh (FM_CREW_STATE_BIN
#     overrides it, as for bin/fm-classify-lib.sh);
#   - the status-log folds bin/fm-classify-lib.sh owns (the declared-wait line
#     and the folded current declaration, where a still-open needs-decision or
#     blocked outranks any later unrelated event);
#   - the backend's agent-state probe (fm_backend_agent_state, and tmux
#     list-panes for bare %pane targets): a failed read of live sessions
#     produces `endpoint-unreadable` and --clear does nothing;
#   - captain holds, which are backlog holds of kind captain;
#   - the project-capacity declaration (bin/fm-project-capacity-lib.sh), the
#     away-posture spend cap (bin/fm-afk-contract.sh), and, only when
#     config/lane-capacity exists, the lane count and host headroom from
#     bin/fm-capacity.sh's plain report. That report never reads the
#     quota-provider perspective, so the read-only sweep makes no network call;
#   - file modification times of the status log, task record, and steering
#     inbox, which bound the grace window.
#
# Typed reasons an In-flight row is progressing, checked in this order:
#   blocked-by      an open blocked-by edge on an open item
#   hold-<kind>     an active backlog hold (hold-captain for a captain hold;
#                   hold-parked/external/load/future while a live worker or
#                   active wait exclusion holds; plain hold for an untyped hold)
#   paused          the status log's current declared paused: wait while a live
#                   worker or active wait exclusion holds
#   captain-held    the status log's verified captain-held transfer
#   grace           under FM_PROGRESS_GRACE_SECS (default 600) since the newest
#                   of the status log, the task record, or a steering-inbox
#                   message - so a just-answered worker has time to restart
#   working         bin/fm-crew-state.sh reports the worker working from a
#                   run step or the pane (never from the status log alone)
#   paused          bin/fm-crew-state.sh reports a paused run step or pane
#   endpoint-unreadable
#                   the backend cannot answer the recorded endpoint's read
#                   (such as a failed tmux window or pane inventory), so the
#                   next sweep looks again rather than calling the worker dead
#                   or clearing the job
#   idle-watched    a live, idle worker whose current declaration is not
#                   terminal; stale-pane supervision in bin/fm-watch.sh owns it
# Orphan reasons for an In-flight row (or local task record with no backlog
# row), past every typed reason above:
#   merged-retry-cleanup
#                   a local ship whose PR merge was recorded
#                   (state/<id>.pr-poll-merge-notified or review-park-land) but
#                   whose earlier cleanup did not finish; `--clear` retries
#                   ordinary `bin/fm-teardown.sh <id>` (never --force)
#   no-task-record  the backlog says In flight but state/<id>.meta is absent
#   worker-dead     the recorded endpoint is gone, or none is recorded
#                   (worker-dead-after-done when its current declaration is
#                   done: finished work nobody has landed); also a pane that
#                   remains while the backend reports its agent dead or missing
#   ready-to-land   the finished work is within firstmate's merge authority
#                   (the task record says yolo=on)
#   finished-needs-landing-call
#                   finished work whose landing needs the captain's word
#   finished-kept   an In-flight ship job held as `parked` with no live
#                   session, whose worker finished (`done`) and is not awaiting
#                   PR review (`pr-poll`/`check.sh`/`review-park`/`review=`),
#                   validation, or an open decision; `--clear` retires it via
#                   `bin/fm-teardown.sh <id> --keep-branch --reason`
#   paused-no-session
#                   a ship or scout job with no live session that is paused
#                   (held as parked/external/load/future, declared non-job
#                   `paused:`, confirmed `idle-exit`, or a dead local record
#                   with no backlog item) for anything other than its own
#                   validation, an open PR about to land, or an open captain
#                   question; `--clear` retires it via
#                   `bin/fm-teardown.sh <id> --keep-branch --reason` (preserving
#                   its existing reason and any `--until` date, creating a
#                   parked backlog item when absent, saving detached-head
#                   commits on a kept branch, and preserving `status.log` and
#                   `resume.md` under `data/<id>/`)
#   terminal-<verb> the worker is idle on a done, blocked, needs-decision, or
#                   failed declaration that nobody answered within the grace
#                   window (an open keyed question or blocker counts even after
#                   a later unrelated event)
#   stopped-<verb>  bin/fm-crew-state.sh reports the worker parked, blocked,
#                   or failed
# A Queued row that `tasks-axi ready` lists (unblocked, unheld, no active date
# gate) is progressing while the Plan refuses its start, or else only while
# capacity is genuinely full:
#   waiting-approval       the start check bin/fm-spawn.sh runs
#                          (bin/fm-plan-start-lib.sh) refuses it, so it waits
#                          for the captain's approval. When the Plan cannot
#                          answer, the row is judged as if it were not asked,
#                          and after a failure that would repeat no further row
#                          is asked in that sweep
#   away-capacity-full     the away-posture spend cap is reached
#   lane-capacity-full     bin/fm-capacity.sh reports free_lanes=0: the
#                          config/lane-capacity cap is reached or a host
#                          headroom constraint holds
#   project-capacity-full  the project's declared capacity is reached (read
#                          once per project per sweep)
# otherwise it is the orphan queued-ready. A capacity read that fails or
# cannot be determined never counts as full.
#
# Rows owned by secondmate homes are out of scope: only this home's backlog is
# read, and a row or task record of kind secondmate, or a task record naming a
# remote_host, is skipped. A teardown or merge refusal is never an orphan to
# clear by force; `--clear` reports each distinct refusal once (tracked in
# state/.auto-clear-refused-<id>, cleared on success) and never forces,
# stashes, or discards.
#
# Home resolution: FM_STATE_OVERRIDE, else $FM_HOME/state. The data and config
# directories are FM_DATA_OVERRIDE and FM_CONFIG_OVERRIDE, else the state
# directory's siblings, so a caller that names only a state directory never
# reads another home's backlog. A home with no data directory, or whose
# config/backlog-backend selects manual editing, has no structured rows.
#
# Usage: fm-progress-sweep.sh [--all] [--clear] [--defer-refusal-mark]
# Output: one TAB-separated line per row: `orphan<TAB><id><TAB><reason>`; under
# --clear, newly refused auto-clears print `refused<TAB><id><TAB><reason>` and
# cleared items stay silent (or print `cleared<TAB><id><TAB><reason>` with
# --all); with --all, progressing rows also print
# `progressing<TAB><id><TAB><reason>`.
# Exit 0 when the sweep completed (orphans or not), 1 when a structured source
# could not be read (the reason is on stderr), 2 on bad usage.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
HOME_DIR=$(dirname "$STATE")
DATA="${FM_DATA_OVERRIDE:-$HOME_DIR/data}"
CONFIG="${FM_CONFIG_OVERRIDE:-$HOME_DIR/config}"
PROJECTS="${FM_PROJECTS_OVERRIDE:-$HOME_DIR/projects}"
TEARDOWN_BIN="${FM_PROGRESS_TEARDOWN_BIN:-$SCRIPT_DIR/fm-teardown.sh}"
GRACE=${FM_PROGRESS_GRACE_SECS:-600}
case "$GRACE" in ''|*[!0-9]*) GRACE=600 ;; esac
ALL=0
CLEAR=0
DEFER_REFUSAL_MARK=0

usage() {
  sed -n '2,/^set -u$/{/^set -u$/d;s/^# \{0,1\}//;p;}' "$0"
}

for arg in "$@"; do
  case "$arg" in
    --all) ALL=1 ;;
    --clear) CLEAR=1 ;;
    --defer-refusal-mark) DEFER_REFUSAL_MARK=1 ;;
    -h|--help) usage; exit 0 ;;
    *) printf 'usage: %s [--all] [--clear] [--defer-refusal-mark]\n' "$(basename "$0")" >&2; exit 2 ;;
  esac
done

# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$SCRIPT_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-secondmate-registry-lib.sh
. "$SCRIPT_DIR/fm-secondmate-registry-lib.sh"
# shellcheck source=bin/fm-project-capacity-lib.sh
. "$SCRIPT_DIR/fm-project-capacity-lib.sh"
# shellcheck source=bin/fm-tasks-axi-lib.sh
. "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
# shellcheck source=bin/fm-backlog-transition-lib.sh
. "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
# shellcheck source=bin/fm-hold-reason-lib.sh
. "$SCRIPT_DIR/fm-hold-reason-lib.sh"
# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-agent-process-lib.sh
. "$SCRIPT_DIR/fm-agent-process-lib.sh"
# shellcheck source=bin/fm-plan-start-lib.sh
. "$SCRIPT_DIR/fm-plan-start-lib.sh"
# Shorter than a spawn's bound: the heartbeat bounds the whole sweep.
FM_PLAN_START_TIMEOUT=5

emit() {  # <orphan|progressing|refused|cleared> <id> <reason>
  case "$1" in
    orphan|refused) ;;
    *) [ "$ALL" -eq 1 ] || return 0 ;;
  esac
  printf '%s\t%s\t%s\n' "$1" "$2" "$3"
}

# Seconds since the newest grace anchor: the status log, the task record, or
# any steering-inbox message (pending or handled). 999999 when none exists.
newest_anchor_age() {  # <id>
  local id=$1 path age best=999999
  for path in "$STATE/$id.status" "$STATE/$id.meta" "$STATE/$id.inbox"/*.msg "$STATE/$id.inbox"/handled/*.msg; do
    [ -e "$path" ] || continue
    age=$(fm_path_age "$path")
    [ "$age" -lt "$best" ] && best=$age
  done
  printf '%s\n' "$best"
}

# The current-state verb from bin/fm-crew-state.sh, or unknown. Only the
# leading `state: <verb> · source: <source>` tokens are read; the detail prose
# never is. working and paused count only from a live source (run-step or
# pane): a status-log working or paused is the last event, not the current
# state.
crew_state_verb() {  # <id>
  local line verb src
  line=$(FM_STATE_OVERRIDE="$STATE" FM_CREW_STATE_NO_FORGE=1 "${FM_CREW_STATE_BIN:-$SCRIPT_DIR/fm-crew-state.sh}" "$1" 2>/dev/null) || true
  case "$line" in state:\ *) ;; *) printf 'unknown\n'; return ;; esac
  verb=${line#state: }; verb=${verb%% *}
  src=${line#* · source: }; src=${src%% *}
  case "$verb:$src" in
    working:run-step|working:pane|paused:run-step|paused:pane) printf '%s\n' "$verb" ;;
    working:*|paused:*) printf 'unknown\n' ;;
    parked:*|done:*|blocked:*|failed:*|unknown:*) printf '%s\n' "$verb" ;;
    *) printf 'unknown\n' ;;
  esac
}

# Live-session probe: prints `alive`, `dead`, or `unreadable`. A failed read
# of live sessions (such as an unreachable tmux server or backend error)
# returns `unreadable` so callers do nothing rather than falsely treating a
# live worker as gone.
session_liveness() {  # <meta>
  local meta=$1 backend target id panes panes_rc=0 cmd st
  backend=$(fm_backend_of_meta "$meta")
  target=$(fm_backend_target_of_meta "$meta")
  [ -n "$target" ] || { printf 'dead\n'; return 0; }
  id=$(basename "$meta" .meta)
  if [ "$backend" = tmux ]; then
    case "$target" in
      %*)
        panes=$(LC_ALL=C tmux list-panes -a -F '#{pane_id}' 2>&1) || panes_rc=$?
        if [ "$panes_rc" -ne 0 ]; then
          case "$panes" in
            *"can't find session:"*|*"no server running on "*|*"error connecting to "*" (No such file or directory)"|*"error connecting to "*" (Connection refused)")
              printf 'dead\n'
              return 0
              ;;
            *)
              printf 'unreadable\n'
              return 0
              ;;
          esac
        fi
        if ! printf '%s\n' "$panes" | grep -Fqx -- "$target"; then
          printf 'dead\n'
          return 0
        fi
        cmd=$(tmux display-message -p -t "$target" '#{pane_current_command}' 2>/dev/null || true)
        if [ -n "$cmd" ] && [ "$(fm_agent_process_classify_name "$cmd")" = shell ]; then
          printf 'dead\n'
        else
          printf 'alive\n'
        fi
        return 0
        ;;
    esac
  fi
  st=$(fm_backend_agent_state "$backend" "$target")
  case "$st" in
    alive) printf 'alive\n' ;;
    dead|missing) printf 'dead\n' ;;
    unverified)
      if fm_backend_target_exists "$backend" "$target" "fm-$id" >/dev/null 2>&1; then
        printf 'alive\n'
      else
        printf 'unreadable\n'
      fi
      ;;
    *) printf 'unreadable\n' ;;
  esac
}

# Pure local check: true when a ship record has a recorded PR whose merge was
# already reported (`state/<id>.pr-poll-merge-notified` or `review-park-land`),
# meaning an earlier cleanup refused or did not finish and ordinary teardown
# should be retried once the merged proof holds.
is_merged_cleanup_pending() {  # <id> <meta>
  local id=$1 meta=$2 pr
  pr=$(fm_meta_get "$meta" pr)
  [ -n "$pr" ] || return 1
  if fm_pr_url_parse "$pr" \
     && fm_pr_poll_merge_already_notified "$STATE" "$id" \
        "$FM_PR_PROVIDER" "$FM_PR_HOST" "$FM_PR_PATH" "$FM_PR_NUMBER"; then
    return 0
  fi
  if [ -f "$STATE/$id.review-park-land" ] && [ ! -L "$STATE/$id.review-park-land" ] \
     && [ "$(fm_meta_get "$STATE/$id.review-park-land" pr)" = "$pr" ]; then
    return 0
  fi
  return 1
}

# True (0) when a job with no live session is excluded from automatic
# keep-branch clearing because it is waiting on its own validation, an open PR
# about to land, an open captain question, or an in-flight lifecycle action.
paused_job_excluded() {  # <id> <meta> <meta-kind> <wait-line>
  local id=$1 meta=$2 meta_kind=$3 wait_line=$4 verb
  [ ! -e "$STATE/$id.control-relaunch" ] || return 0
  [ ! -e "$STATE/$id.review-park" ] || return 0
  if [ -f "$STATE/$id.idle-exit" ] && [ -n "$(fm_meta_get "$STATE/$id.idle-exit" pending)" ]; then
    return 0
  fi
  if [ -e "$STATE/$id.pr-poll" ] || [ -e "$STATE/$id.check.sh" ] \
     || [ -n "$(fm_meta_get "$meta" review)" ]; then
    return 0
  fi
  if status_is_captain_held "$wait_line" || status_is_job_wait "$wait_line"; then
    return 0
  fi
  if [ -n "$(status_open_decisions "$STATE/$id.status" "$meta_kind")" ]; then
    return 0
  fi
  verb=$(crew_state_verb "$id")
  case "$verb" in
    working|paused|parked) return 0 ;;
  esac
  return 1
}

# Extract a plain reason for --keep-branch --reason from structured records:
# existing backlog hold_reason (decoded), else declared paused: text, else
# idle-exit wait text, else done: text, else a plain fallback.
decode_shown_scalar() {  # <raw-value>
  local value=$1
  case "$value" in
    \"*\")
      printf '%s' "$value" | LC_ALL=C perl -MJSON::PP -e '
        local $/;
        my $s = <STDIN>;
        $s =~ s/\s+\z//;
        my $v = JSON::PP->new->utf8->allow_nonref->decode($s);
        binmode STDOUT, ":raw";
        utf8::encode($v) if utf8::is_utf8($v);
        print $v;
      ' 2>/dev/null || printf '%s' "$value"
      ;;
    *) printf '%s' "$value" ;;
  esac
}

status_line_message() {  # <line>
  local line=$1 msg
  case "$line" in
    *:*) msg=${line#*:} ;;
    *) msg= ;;
  esac
  msg=$(printf '%s' "$msg" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
  printf '%s' "$msg"
}

extract_pause_reason() {  # <id> <has-row:0|1> <wait-line> <last-line>
  local id=$1 has_row=$2 wait_line=$3 last_line=$4 show raw decoded msg idle_wait
  if [ "$has_row" = 1 ]; then
    show=$(tasks_axi show "$id" --full 2>/dev/null || true)
    raw=$(printf '%s\n' "$show" | sed -n 's/^  hold_reason: //p' | head -1)
    if [ -n "$raw" ] && [ "$raw" != "-" ] && [ "$raw" != '"-"' ]; then
      decoded=$(decode_shown_scalar "$raw")
      if [ -n "$decoded" ] && [ "$decoded" != "-" ]; then
        decoded=$(fm_hold_reason_decode "$decoded" 2>/dev/null || printf '%s' "$decoded")
        decoded=$(printf '%s' "$decoded" | tr '\r\n' '  ' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
        if [ -n "$decoded" ]; then
          printf '%s' "${decoded:0:1900}"
          return 0
        fi
      fi
    fi
  fi
  if status_is_paused "$wait_line" && ! status_is_job_wait "$wait_line"; then
    msg=$(status_line_message "$wait_line")
    if [ -n "$msg" ]; then
      printf '%s' "${msg:0:1900}"
      return 0
    fi
  fi
  if [ -f "$STATE/$id.idle-exit" ] && [ ! -L "$STATE/$id.idle-exit" ]; then
    idle_wait=$(fm_meta_get "$STATE/$id.idle-exit" wait)
    msg=$(status_line_message "$idle_wait")
    if [ -n "$msg" ]; then
      printf '%s' "${msg:0:1900}"
      return 0
    fi
  fi
  if [ "$(status_line_verb "$last_line")" = "done" ]; then
    msg=$(status_line_message "$last_line")
    if [ -n "$msg" ]; then
      printf '%s' "${msg:0:1900}"
      return 0
    fi
  fi
  printf 'paused with no live session'
}

teardown_needs_legacy_flag() {  # <meta>
  local meta=$1 count gen
  count=$(LC_ALL=C awk -F= '$1 == "spawn_gen" { c++ } END { print c + 0 }' "$meta" 2>/dev/null || printf '0')
  [ "$count" -eq 0 ] && return 0
  if [ "$count" -eq 1 ]; then
    gen=$(fm_meta_get "$meta" spawn_gen)
    case "$gen" in legacy-*) return 0 ;; esac
  fi
  return 1
}

refusal_one_line() {  # <output>
  local line
  line=$(printf '%s\n' "$1" | grep -m1 -E 'REFUSED:|^error:' || printf '%s\n' "$1" | tail -1)
  line=$(printf '%s' "$line" | tr '\t\r\n' '   ' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
  [ -n "$line" ] || line="teardown refused"
  printf '%s' "${line:0:240}"
}

report_clear_refusal_once() {  # <id> <reason>
  local id=$1 reason=$2 marker="$STATE/.auto-clear-refused-$1" prev='' tmp
  if [ -f "$marker" ] && [ ! -L "$marker" ]; then
    prev=$(cat -- "$marker" 2>/dev/null || true)
    [ "$prev" != "$reason" ] || return 0
  fi
  emit refused "$id" "$reason"
  if [ "$DEFER_REFUSAL_MARK" != 1 ]; then
    tmp=$(mktemp "$STATE/.auto-clear-refused.XXXXXX" 2>/dev/null) || return 0
    if printf '%s\n' "$reason" > "$tmp" && mv -f -- "$tmp" "$marker"; then
      :
    else
      rm -f -- "$tmp"
    fi
  fi
}

clear_merged_job() {  # <id> <meta>
  local id=$1 meta=$2 out rc=0 why
  local -a td_args=("$id")
  teardown_needs_legacy_flag "$meta" && td_args+=(--legacy-record)
  out=$(FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" \
    FM_CONFIG_OVERRIDE="$CONFIG" "$TEARDOWN_BIN" "${td_args[@]}" 2>&1) || rc=$?
  case "$rc" in
    0)
      rm -f -- "$STATE/.auto-clear-refused-$id" 2>/dev/null || true
      emit cleared "$id" merged-retry-cleanup
      return 0
      ;;
    4)
      rm -f -- "$STATE/.auto-clear-refused-$id" 2>/dev/null || true
      report_clear_refusal_once "$id" "cleaned up merged job, but returned pool slot was lost"
      return 0
      ;;
  esac
  case "$out" in
    *"another lifecycle action is already running"*|*"another Treehouse slot allocation or return is in progress"*)
      return 0
      ;;
  esac
  why=$(refusal_one_line "$out")
  report_clear_refusal_once "$id" "$why"
}

clear_paused_job() {  # <id> <meta> <has-row:0|1> <wait-line> <last-line> <hold-until> <reason-token>
  local id=$1 meta=$2 has_row=$3 wait_line=$4 last_line=$5 hold_until=$6 token=$7
  local reason out rc=0 why
  local -a td_args=("$id" --keep-branch)
  reason=$(extract_pause_reason "$id" "$has_row" "$wait_line" "$last_line")
  td_args+=(--reason "$reason")
  case "$hold_until" in
    [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]) td_args+=(--until "$hold_until") ;;
  esac
  teardown_needs_legacy_flag "$meta" && td_args+=(--legacy-record)
  out=$(FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" \
    FM_CONFIG_OVERRIDE="$CONFIG" "$TEARDOWN_BIN" "${td_args[@]}" 2>&1) || rc=$?
  case "$rc" in
    0)
      rm -f -- "$STATE/.auto-clear-refused-$id" 2>/dev/null || true
      emit cleared "$id" "$token"
      return 0
      ;;
    4)
      rm -f -- "$STATE/.auto-clear-refused-$id" 2>/dev/null || true
      report_clear_refusal_once "$id" "retired paused job, but returned pool slot was lost"
      return 0
      ;;
  esac
  case "$out" in
    *"is already merged"*)
      clear_merged_job "$id" "$meta"
      return 0
      ;;
    *"is still awaiting review"*|*"cannot read the forge state"*|*"active review watch or review park"*)
      return 0
      ;;
    *"running no-mistakes validation"*|*"parked at a gate"*|*"cannot confirm no running validation"*)
      return 0
      ;;
    *"open captain decision"*|*"open decision or blocker"*)
      return 0
      ;;
    *"still has a live worker"*|*"cannot be proved agent-less"*|*"cannot be proved to have no live worker"*|*"could not be inspected"*)
      return 0
      ;;
    *"another lifecycle action is already running"*|*"another Treehouse slot allocation or return is in progress"*)
      return 0
      ;;
  esac
  why=$(refusal_one_line "$out")
  report_clear_refusal_once "$id" "$why"
}

# Read the rows of the one tasks-axi table labelled <label>; any other table in
# the listing (such as `ready`'s never-dispatchable ready_public_followups) is
# skipped. Prints `<id>\t<kind>\t<repo>\t<tail...>` where <tail> is the last
# <n> comma-separated fields; the title in between is never read. A field the
# listing quotes (a repo or title holding a comma, as in "demo,tools") is one
# field: commas inside its quotes do not split it, and a backslash escapes the
# next character inside the quotes.
listing_rows() {  # <label> <tail-field-count>
  awk -v label="$1" -v n="$2" '
    function split_fields(s, out,    i, ch, cur, q, k) {
      k = 0; cur = ""; q = 0
      for (i = 1; i <= length(s); i++) {
        ch = substr(s, i, 1)
        if (q && ch == "\\") { i++; cur = cur substr(s, i, 1); continue }
        if (ch == "\"") { q = !q; continue }
        if (!q && ch == ",") { out[++k] = cur; cur = ""; continue }
        cur = cur ch
      }
      out[++k] = cur
      return k
    }
    index($0, label "[") == 1 { inrows = 1; next }
    inrows && /^  [^ ]/ {
      line = substr($0, 3)
      c = split_fields(line, f)
      if (c < 4 + n) next
      out = f[1] "\t" f[3] "\t" f[4]
      for (i = c - n + 1; i <= c; i++) out = out "\t" f[i]
      print out
      next
    }
    { inrows = 0 }
  '
}

tasks_axi() {
  FM_DATA_OVERRIDE="$DATA" FM_HOME="$HOME_DIR" "$SCRIPT_DIR/fm-tasks-axi.sh" "$@"
}

[ -d "$DATA" ] || exit 0
fm_backlog_backend_manual "$CONFIG" && exit 0

if ! inflight_out=$(tasks_axi list --state in_flight --fields blocked,held,hold_kind,hold_until --limit 100000 2>&1); then
  printf 'fm-progress-sweep: cannot read In-flight backlog rows: %s\n' "$(printf '%s\n' "$inflight_out" | sed -n '1p')" >&2
  exit 1
fi
if ! ready_out=$(tasks_axi ready 2>&1); then
  printf 'fm-progress-sweep: cannot read dispatchable Queued rows: %s\n' "$(printf '%s\n' "$ready_out" | sed -n '1p')" >&2
  exit 1
fi

# --- In flight ----------------------------------------------------------------
SEEN_META_IDS=$'\n'
while IFS=$'\t' read -r id kind _repo blocked held hold_kind hold_until; do
  [ -n "$id" ] || continue
  [ "$kind" != secondmate ] || continue
  SEEN_META_IDS="${SEEN_META_IDS}${id}"$'\n'
  meta="$STATE/$id.meta"
  meta_kind=$kind
  if [ -f "$meta" ]; then
    meta_kind=$(fm_meta_get "$meta" kind)
    [ -n "$meta_kind" ] || meta_kind=$kind
    [ "$meta_kind" != secondmate ] || continue
    [ -z "$(fm_meta_get "$meta" remote_host)" ] || continue
    # Gap 5: a merged ship whose earlier cleanup refused or did not finish.
    if [ "$meta_kind" = ship ] && is_merged_cleanup_pending "$id" "$meta"; then
      liveness=$(session_liveness "$meta")
      if [ "$liveness" = unreadable ]; then
        emit progressing "$id" endpoint-unreadable
        continue
      fi
      if [ "$CLEAR" -eq 1 ]; then
        clear_merged_job "$id" "$meta"
      else
        emit orphan "$id" merged-retry-cleanup
      fi
      continue
    fi
  fi
  if [ "$blocked" = yes ]; then emit progressing "$id" blocked-by; continue; fi
  if [ "$held" = yes ]; then
    if [ "$hold_kind" != captain ] && [ -f "$meta" ] \
       && { [ "$meta_kind" = ship ] || [ "$meta_kind" = scout ]; } \
       && [ "$(fm_meta_get "$meta" cleanup_recovery)" != orca ] \
       && [ "$(newest_anchor_age "$id")" -ge "$GRACE" ]; then
      liveness=$(session_liveness "$meta")
      if [ "$liveness" = unreadable ]; then
        emit progressing "$id" endpoint-unreadable
        continue
      fi
      if [ "$liveness" = dead ]; then
        wait_line=$(status_declared_wait_line "$STATE/$id.status")
        if ! paused_job_excluded "$id" "$meta" "$meta_kind" "$wait_line"; then
          last=$(status_current_line "$STATE/$id.status" "$meta_kind")
          if [ "$hold_kind" = parked ] && [ "$(status_line_verb "$last")" = "done" ]; then
            clear_token=finished-kept
          else
            clear_token=paused-no-session
          fi
          if [ "$CLEAR" -eq 1 ]; then
            clear_paused_job "$id" "$meta" 1 "$wait_line" "$last" "$hold_until" "$clear_token"
          else
            emit orphan "$id" "$clear_token"
          fi
          continue
        fi
      fi
    fi
    case "$hold_kind" in ''|-) emit progressing "$id" hold ;; *) emit progressing "$id" "hold-$hold_kind" ;; esac
    continue
  fi
  wait_line=$(status_declared_wait_line "$STATE/$id.status")
  if status_is_captain_held "$wait_line"; then emit progressing "$id" captain-held; continue; fi
  if status_is_paused "$wait_line"; then
    if [ -f "$meta" ] \
       && { [ "$meta_kind" = ship ] || [ "$meta_kind" = scout ]; } \
       && [ "$(fm_meta_get "$meta" cleanup_recovery)" != orca ] \
       && [ "$(newest_anchor_age "$id")" -ge "$GRACE" ] \
       && ! status_is_job_wait "$wait_line"; then
      liveness=$(session_liveness "$meta")
      if [ "$liveness" = unreadable ]; then
        emit progressing "$id" endpoint-unreadable
        continue
      fi
      if [ "$liveness" = dead ] && ! paused_job_excluded "$id" "$meta" "$meta_kind" "$wait_line"; then
        last=$(status_current_line "$STATE/$id.status" "$meta_kind")
        if [ "$CLEAR" -eq 1 ]; then
          clear_paused_job "$id" "$meta" 1 "$wait_line" "$last" "" paused-no-session
        else
          emit orphan "$id" paused-no-session
        fi
        continue
      fi
    fi
    emit progressing "$id" paused
    continue
  fi
  if [ "$(newest_anchor_age "$id")" -lt "$GRACE" ]; then emit progressing "$id" grace; continue; fi
  if [ ! -f "$meta" ]; then emit orphan "$id" no-task-record; continue; fi
  verb=$(crew_state_verb "$id")
  case "$verb" in
    working) emit progressing "$id" working; continue ;;
    paused) emit progressing "$id" paused; continue ;;
  esac
  last=$(status_current_line "$STATE/$id.status" "$meta_kind")
  liveness=$(session_liveness "$meta")
  if [ "$liveness" = unreadable ]; then
    emit progressing "$id" endpoint-unreadable
    continue
  fi
  if [ "$liveness" = dead ]; then
    if [ -f "$STATE/$id.idle-exit" ] && [ -z "$(fm_meta_get "$STATE/$id.idle-exit" pending)" ] \
       && { [ "$meta_kind" = ship ] || [ "$meta_kind" = scout ]; } \
       && [ "$(fm_meta_get "$meta" cleanup_recovery)" != orca ] \
       && ! paused_job_excluded "$id" "$meta" "$meta_kind" "$wait_line"; then
      if [ "$CLEAR" -eq 1 ]; then
        clear_paused_job "$id" "$meta" 1 "$wait_line" "$last" "" paused-no-session
      else
        emit orphan "$id" paused-no-session
      fi
      continue
    fi
    if [ "$(status_line_verb "$last")" = "done" ]; then
      emit orphan "$id" worker-dead-after-done
    else
      emit orphan "$id" worker-dead
    fi
    continue
  fi
  if [ "$verb" = "done" ]; then
    if [ "$(fm_meta_get "$meta" yolo)" = on ]; then
      emit orphan "$id" ready-to-land
    else
      emit orphan "$id" finished-needs-landing-call
    fi
    continue
  fi
  if status_is_terminal_verb "$last"; then
    emit orphan "$id" "terminal-$(status_line_verb "$last")"
    continue
  fi
  case "$verb" in
    parked|blocked|failed) emit orphan "$id" "stopped-$verb"; continue ;;
  esac
  emit progressing "$id" idle-watched
done < <(printf '%s\n' "$inflight_out" | listing_rows tasks 4)

# --- Local task records not in In-flight (Gap 4: missing backlog item,
#     leftover meta on Queued/Done rows, and Gap 5 merged retries) -------------
for meta in "$STATE"/*.meta; do
  [ -f "$meta" ] && [ ! -L "$meta" ] || continue
  id=$(basename "$meta" .meta)
  case "$SEEN_META_IDS" in *$'\n'"$id"$'\n'*) continue ;; esac
  meta_kind=$(fm_meta_get "$meta" kind)
  [ -n "$meta_kind" ] || meta_kind=ship
  case "$meta_kind" in ship|scout) ;; *) continue ;; esac
  [ -z "$(fm_meta_get "$meta" remote_host)" ] || continue
  [ "$(fm_meta_get "$meta" cleanup_recovery)" != orca ] || continue
  if [ "$meta_kind" = ship ] && is_merged_cleanup_pending "$id" "$meta"; then
    liveness=$(session_liveness "$meta")
    if [ "$liveness" = unreadable ]; then
      emit progressing "$id" endpoint-unreadable
      continue
    fi
    if [ "$CLEAR" -eq 1 ]; then
      clear_merged_job "$id" "$meta"
    else
      emit orphan "$id" merged-retry-cleanup
    fi
    continue
  fi
  [ "$(newest_anchor_age "$id")" -ge "$GRACE" ] || continue
  liveness=$(session_liveness "$meta")
  if [ "$liveness" = unreadable ]; then
    emit progressing "$id" endpoint-unreadable
    continue
  fi
  [ "$liveness" = dead ] || continue
  has_row=0
  row_hold_until=
  if fm_backlog_row_probe "$DATA" "$id"; then
    has_row=1
    [ "${FM_BACKLOG_ROW_STATE%% *}" != "done" ] || continue
    [ "$FM_BACKLOG_ROW_HOLD_KIND" != captain ] || continue
    row_hold_until=$FM_BACKLOG_ROW_HOLD_UNTIL
  elif [ "$FM_BACKLOG_ROW_RESULT" != not_found ]; then
    continue
  fi
  wait_line=$(status_declared_wait_line "$STATE/$id.status")
  if paused_job_excluded "$id" "$meta" "$meta_kind" "$wait_line"; then
    continue
  fi
  last=$(status_current_line "$STATE/$id.status" "$meta_kind")
  if [ "$CLEAR" -eq 1 ]; then
    clear_paused_job "$id" "$meta" "$has_row" "$wait_line" "$last" "$row_hold_until" paused-no-session
  else
    emit orphan "$id" paused-no-session
  fi
done

# --- Queued and dispatchable now ------------------------------------------------
away_full=0
if [ -f "$STATE/.afk-contract" ] \
  && FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-afk-contract.sh" validate >/dev/null 2>&1 \
  && [ "$(FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-afk-contract.sh" mode 2>/dev/null)" = away ]; then
  cap=$(FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-afk-contract.sh" field spend_max_concurrent_workers 2>/dev/null || true)
  live=$(FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-afk-contract.sh" live-workers 2>/dev/null || true)
  case "$cap:$live" in
    *[!0-9:]*|:*|*:) ;;
    *) [ "$cap" -gt 0 ] && [ "$live" -ge "$cap" ] && away_full=1 ;;
  esac
fi

lane_full=0
if [ -e "$CONFIG/lane-capacity" ] \
  && cap_out=$(FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG" \
    FM_PROJECTS_OVERRIDE="$PROJECTS" "$SCRIPT_DIR/fm-capacity.sh" 2>/dev/null); then
  case "${cap_out%%$'\n'*}" in "capacity: free_lanes=0 "*) lane_full=1 ;; esac
fi

# 0 when <repo>'s declared machine capacity is reached. An undeclared,
# unreadable, or unmatched declaration is not "full": an unreadable one refuses
# every spawn, which firstmate must hear about rather than have masked here.
project_full_read() {  # <repo>
  local repo=$1 cfg dir lock
  [ -n "$repo" ] && [ "$repo" != - ] || return 1
  cfg=$(fm_project_capacity_config_dir "$HOME_DIR" "$CONFIG" 2>/dev/null) || return 1
  fm_project_capacity_lookup "$cfg" "$repo" || return 1
  [ -n "$FM_PROJECT_CAPACITY" ] || return 1
  dir="$PROJECTS/$repo"
  [ -d "$dir" ] || return 1
  dir=$(CDPATH='' cd -- "$dir" && pwd -P) || return 1
  lock=$(fm_treehouse_project_lock_path "$dir" 2>/dev/null) || return 1
  fm_project_capacity_occupants "$lock" "$dir" "$STATE" "" || return 1
  [ "$FM_PROJECT_CAPACITY_OCCUPANTS" -ge "$FM_PROJECT_CAPACITY" ]
}

# project_full_read answered once per project per sweep: it walks every local
# home's task records and probes their endpoints, so repeating it for each
# Queued row makes the sweep cost rows times records.
PROJECT_FULL_REPOS=()
PROJECT_FULL_VERDICTS=()
project_full() {  # <repo>
  local repo=$1 i=0 verdict=0
  while [ "$i" -lt "${#PROJECT_FULL_REPOS[@]}" ]; do
    [ "${PROJECT_FULL_REPOS[$i]}" != "$repo" ] || return "${PROJECT_FULL_VERDICTS[$i]}"
    i=$((i + 1))
  done
  project_full_read "$repo" || verdict=1
  PROJECT_FULL_REPOS+=("$repo")
  PROJECT_FULL_VERDICTS+=("$verdict")
  return "$verdict"
}

plan_unavailable=0
while IFS=$'\t' read -r id kind repo _title; do
  [ -n "$id" ] || continue
  [ "$kind" != secondmate ] || continue
  if [ "$plan_unavailable" -eq 0 ]; then
    if ! FM_PLAN_START_NO_RECORD=1 fm_plan_start_check "$HOME_DIR" "$DATA" "$STATE" "$id" </dev/null; then
      emit progressing "$id" waiting-approval
      continue
    fi
    plan_unavailable=$FM_PLAN_START_UNAVAILABLE
  fi
  if [ "$away_full" -eq 1 ]; then emit progressing "$id" away-capacity-full; continue; fi
  if [ "$lane_full" -eq 1 ]; then emit progressing "$id" lane-capacity-full; continue; fi
  if project_full "$repo"; then emit progressing "$id" project-capacity-full; continue; fi
  emit orphan "$id" queued-ready
done < <(printf '%s\n' "$ready_out" | listing_rows ready 1)

exit 0
