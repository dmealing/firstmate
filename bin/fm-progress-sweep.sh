#!/usr/bin/env bash
# fm-progress-sweep.sh - which of this home's backlog items are orphaned, and
# (with --clear) model-free automatic clearing of paused, finished-kept, and
# merged jobs through bin/fm-teardown.sh.
#
# Every backlog item that should be progressing - In flight, or Queued and
# dispatchable now - must at every moment carry exactly one typed reason it is
# not progressing. An item with none is an orphan, and firstmate must act on it.
# This command is the single owner of that predicate: the watcher's heartbeat
# (bin/fm-watch.sh) runs it with `--clear --defer-refusal-mark` in a home with
# the opt-in config/progress-sweep flag, clearing eligible paused, finished,
# and merged jobs (first removal or retry; live working ones are left alone)
# with no model call, reporting each removal as one line
# `check: auto-cleared <id>: <reason>`, reporting each refusal once as
# `check: auto-clear-refused <id>: <reason>`, and queueing remaining orphans as
# `check: progress-orphan <id> <reason>`.
#
# Without --clear it is a pure read of structured state only, writes nothing,
# and makes no network call:
#   - the local Plan's start answer for each dispatchable Queued row, in a home
#     that is in the Plan, from one task list where it answers the row;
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
#   estate-hold     this home is on a stop hold (bin/fm-estate-hold-lib.sh) and
#                   the task is a local ship or scout that is not finished or
#                   merged, so `--clear` and stall recovery leave it alone too.
#                   After the hold, `--clear` still keeps a task whose worker
#                   the hold ended or tried to exit without confirmation, or
#                   whose validation it aborted (hold=estate in
#                   state/<id>.control-parked), until a relaunch or teardown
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
#   merged-cleanup / merged-retry-cleanup / merged-done / merged-session-ended
#                   a local ship whose PR merge was recorded
#                   (state/<id>.pr-poll-merge-notified or review-park-land) and
#                   that passes the shared post-merge cleanup check
#                   (fm_merged_cleanup_check in bin/fm-merge-outcome-lib.sh)
#                   (grace included); `--clear`
#                   cleans it up through ordinary `bin/fm-teardown.sh <id>`
#                   (never --force) and prints one `cleared` line
#   worker-dead-post-merge
#                   a merged ship whose worker session died in the middle of
#                   post-merge work (or with an open decision); reported as an
#                   orphan, never cleaned up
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
# Rows a closed worker left (`--clear` only, no output line). For each Queued
# ship or scout row with no task record:
#   - a `parked` hold with no date whose reason is exactly the words of the
#     worker's own last pause (data/<id>/status.log) ends, because nobody is
#     waiting any more, and the next sweep offers the job as startable. When
#     that pause named a time still ahead (`until`), the hold gets that date
#     instead. Any other hold stays: one a lead or the
#     captain set, a kept branch with its own reason, every dated one, and the
#     hold on a row that cleanup itself had to file, which nobody approved;
#   - a `ref=<path>` pointer is taken out of the reason of a hold that stays;
#   - a job its cleanup parked while the Plan was away, or before cleanup told
#     the Plan, goes back to `planned` there (bin/fm-plan-checks-lib.sh PARK).
# A Queued row that `tasks-axi ready` lists (unblocked, unheld, no active date
# gate) is progressing while this home is on hold, while the Plan refuses its
# start, or else only while capacity is genuinely full:
#   estate-hold            a valid hold record defers every new start; an
#                          unreadable record never counts as a hold
#   waiting-approval       the start check bin/fm-spawn.sh runs
#                          (bin/fm-plan-start-lib.sh) refuses it, so it waits
#                          for the captain's approval. When the Plan cannot
#                          answer, the row is judged as if it were not asked,
#                          and after a failure that would repeat no further row
#                          is asked in that sweep
#   usage-limit            the Plan lists it as Throttled and waiting for
#                          nothing else, so it starts by itself (read once per
#                          sweep; a Plan without that list changes nothing)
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
# Stall recovery (--recover, --recover-tick)
# This is a separate pass over this home's local ship and scout task records,
# run in every home with no model call: it relaunches a stalled worker once
# through bin/fm-control.sh and records it as stalled when that does not get it
# moving. The watcher runs `--recover-tick` on each check sweep; the tick
# queues one `check: stalled <id>` wake per newly stalled worker, prints that
# wake, and starts `--recover` detached. state/.stall-recover.lock keeps one
# pass running at a time.
#
# A worker is stalled when, on two passes in a row, one of these holds:
#   session-gone  its session is dead, and its status log, task record, and
#                 inbox are all older than the grace window
#   no-progress   its session is alive, but for FM_STALL_SECS nothing advanced
#                 its status log, inbox, completed turns, tool or model
#                 progress, session transcript, or worktree files, and no
#                 process it started is using CPU or changing between the two
#                 passes
#   wait-ended    as no-progress, but its latest status declares a wait for its
#                 own job and nothing it started is still running
# These are never stalls, and drop a record that has not been acted on:
#   - a done, failed, blocked, or needs-decision status, an open captain call,
#     a backlog hold or open blocker, or a backlog row that is not In flight;
#   - a deliberate stop: idle exit, control exit, review park, merged cleanup,
#     or a stop hold on this home;
#   - an attributed validation run that is executing or parked at a gate;
#   - a declared wait that still holds: a pause with a future `until` time, a
#     live worker's pause for something outside its own session, or a job wait
#     while something the worker started is still running;
#   - a live worker running one of FM_STALL_WAIT_COMMANDS (a queue or pipeline
#     client that waits without using CPU);
#   - a live worker whose recorded GitHub PR has a check still running.
# A failed read of a session, backlog row, or PR leaves the task untouched.
# A dead session behind a declared pause with no `until` time is not restarted:
# it is recorded stalled with that outcome and reported once. In a home with
# config/progress-sweep, any dead session behind a declared pause belongs to
# `--clear`, not to this pass.
#
# The record, state/<id>.stall, is key=value lines published by rename:
#   phase         watching | deferred | restarting | restarted | stalled
#   reason        one of the three reasons above
#   since         epoch of the last progress seen before the stall
#   restarted_at  epoch of the automatic relaunch, absent when none was made
#   outcome       stalled only: restart-failed, no-progress-after-restart,
#                 restart-unsupported (the runtime cannot be relaunched
#                 safely), or restart-unsafe (it cannot be proved that the
#                 worker is silent: its processes or validation run cannot be
#                 read, or it is mid-turn on a harness that records nothing
#                 during a turn), or not-restarted-declared-wait (its session is
#                 gone behind a declared pause with no `until` time)
#   sample, notified   this script's own bookkeeping
# deferred means the relaunch was refused by a capacity or session limit,
# estate hold, or the Plan's Later line: that is not a failed restart, and the
# next pass tries again. A restarted or
# stalled record is removed by new progress (a status line, a report, or a
# worktree write newer than the record) or with the task at teardown; until
# then the worker is not relaunched again. bin/fm-fleet-snapshot.sh publishes
# the record. FM_STALL_SECS (default FM_BUSY_TURN_MAX_SECS, else 3600) of 0
# turns stall recovery off. FM_STALL_INLINE=1 runs the tick's pass in the
# foreground, for tests.
#
# Usage: fm-progress-sweep.sh [--all] [--clear] [--defer-refusal-mark]
#        fm-progress-sweep.sh --recover | --recover-tick
# Output: one TAB-separated line per row: `orphan<TAB><id><TAB><reason>`; under
# --clear, every removal prints `cleared<TAB><id><TAB><reason>` and newly
# refused auto-clears print `refused<TAB><id><TAB><reason>`; with --all,
# progressing rows also print `progressing<TAB><id><TAB><reason>`.
# state/.auto-cleared-<id> holds a removal's reason from before teardown starts,
# so the next --clear reports a removal whose sweep was cut off. With
# --defer-refusal-mark the caller deletes it once its wake is queued.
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
RECOVER=
STALL_SECS=${FM_STALL_SECS:-${FM_BUSY_TURN_MAX_SECS:-3600}}
case "$STALL_SECS" in ''|*[!0-9]*) STALL_SECS=3600 ;; esac
STALL_WAIT_COMMANDS=${FM_STALL_WAIT_COMMANDS-no-mistakes fm-validation-admit.sh}
STALL_ACTION_SECS=${FM_STALL_ACTION_SECS:-900}
case "$STALL_ACTION_SECS" in ''|*[!0-9]*|0) STALL_ACTION_SECS=900 ;; esac
CONTROL_BIN="${FM_STALL_CONTROL_BIN:-$SCRIPT_DIR/fm-control.sh}"
IDLE_EXIT_BIN="${FM_STALL_IDLE_EXIT_BIN:-$SCRIPT_DIR/fm-idle-exit.sh}"

usage() {
  sed -n '2,/^set -u$/{/^set -u$/d;s/^# \{0,1\}//;p;}' "$0"
}

for arg in "$@"; do
  case "$arg" in
    --all) ALL=1 ;;
    --clear) CLEAR=1 ;;
    --defer-refusal-mark) DEFER_REFUSAL_MARK=1 ;;
    --recover) RECOVER=run ;;
    --recover-tick) RECOVER=tick ;;
    -h|--help) usage; exit 0 ;;
    *) printf 'usage: %s [--all] [--clear] [--defer-refusal-mark] | --recover | --recover-tick\n' "$(basename "$0")" >&2; exit 2 ;;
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
# shellcheck source=bin/fm-merge-outcome-lib.sh
. "$SCRIPT_DIR/fm-merge-outcome-lib.sh"
# shellcheck source=bin/fm-agent-process-lib.sh
. "$SCRIPT_DIR/fm-agent-process-lib.sh"
# shellcheck source=bin/fm-plan-start-lib.sh
. "$SCRIPT_DIR/fm-plan-start-lib.sh"
# shellcheck source=bin/fm-plan-checks-lib.sh
. "$SCRIPT_DIR/fm-plan-checks-lib.sh"
# Shorter than a spawn's bound: the heartbeat bounds the whole sweep.
FM_PLAN_START_TIMEOUT=5
export FM_PLAN_READY_TIMEOUT=10
# shellcheck source=bin/fm-estate-hold-lib.sh
. "$SCRIPT_DIR/fm-estate-hold-lib.sh"
# shellcheck source=bin/fm-control-lib.sh
. "$SCRIPT_DIR/fm-control-lib.sh"
# shellcheck source=bin/fm-busy-lib.sh
. "$SCRIPT_DIR/fm-busy-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-gh-budget-lib.sh
. "$SCRIPT_DIR/fm-gh-budget-lib.sh"

emit() {  # <orphan|progressing|refused|cleared> <id> <reason>
  case "$1" in
    orphan|refused|cleared) ;;
    *) [ "$ALL" -eq 1 ] || return 0 ;;
  esac
  printf '%s\t%s\t%s\n' "$1" "$2" "$3"
}

newest_anchor_age() {  # <id>
  fm_merged_anchor_age "$STATE" "$1"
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

# Live-session probe: delegated to bin/fm-merge-outcome-lib.sh so every
# automatic cleaner shares one implementation.
session_liveness() {  # <meta>
  fm_merged_session_liveness "$1"
}

# Pure local check: true when a ship record has a recorded PR whose merge was
# already reported (`state/<id>.pr-poll-merge-notified` or `review-park-land`).
is_merged_cleanup_pending() {  # <id> <meta>
  fm_merged_cleanup_marker "$STATE" "$1"
}

estate_held=0
fm_estate_hold_read "$STATE" && estate_held=1

# 0 when this home's stop hold covers the task: local ship or scout work that is
# neither finished nor merged. The sweep, --clear, and stall recovery share it.
estate_hold_covers() {  # <id> <meta>
  local kind
  [ "$estate_held" -eq 1 ] && [ "$FM_ESTATE_HOLD_MODE" = stop ] && [ -f "$2" ] || return 1
  kind=$(fm_meta_get "$2" kind)
  kind=${kind:-ship}
  case "$kind" in ship|scout) ;; *) return 1 ;; esac
  [ -z "$(fm_meta_get "$2" remote_host)" ] || return 1
  ! is_merged_cleanup_pending "$1" "$2" || return 1
  [ "$(status_line_verb "$(status_current_line "$STATE/$1.status" "$kind")")" != "done" ]
}

# True (0) when a job with no live session is excluded from automatic
# keep-branch clearing because it is waiting on its own validation, an open PR
# about to land, an open captain question, or an in-flight lifecycle action.
paused_job_excluded() {  # <id> <meta> <meta-kind> <wait-line>
  local id=$1 meta=$2 meta_kind=$3 wait_line=$4 verb
  [ ! -e "$STATE/$id.control-relaunch" ] || return 0
  [ ! -e "$STATE/$id.review-park" ] || return 0
  case " $(cat -- "$STATE/$id.control-parked" 2>/dev/null) " in *' hold=estate '*) return 0 ;; esac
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

# Drop `ref=<path>` pointers: they name a file for firstmate, not a reason.
without_refs() { sed -E 's/[[:space:]]*[(]?ref=[^[:space:])]*[)]?//g; s/^[[:space:]]*//; s/[[:space:]]*$//'; }

# Extract a plain reason for --keep-branch --reason from structured records:
# existing backlog hold_reason (decoded), else declared paused: text, else
# idle-exit wait text, else done: text, else a plain fallback. Callers pass the
# result through without_refs.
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

record_removal() {  # <id> <reason>
  printf '%s\n' "$2" > "$STATE/.auto-cleared-$1"
}

drop_removal_record() {  # <id>
  rm -f -- "$STATE/.auto-cleared-${1:?}"
}

emit_removal() {  # <cleared|refused> <id> <reason>
  emit "$1" "$2" "$3"
  [ "$DEFER_REFUSAL_MARK" = 1 ] || drop_removal_record "$2"
}

clear_merged_job() {  # <id> <meta> <reason>
  local id=$1 meta=$2 reason=$3 out rc=0 why
  local -a td_args=("$id")
  teardown_needs_legacy_flag "$meta" && td_args+=(--legacy-record)
  record_removal "$id" "$reason" || return 0
  out=$(FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" \
    FM_CONFIG_OVERRIDE="$CONFIG" "$TEARDOWN_BIN" "${td_args[@]}" 2>&1) || rc=$?
  case "$rc" in
    0)
      rm -f -- "$STATE/.auto-clear-refused-$id" 2>/dev/null || true
      emit_removal cleared "$id" "$reason"
      return 0
      ;;
    4)
      rm -f -- "$STATE/.auto-clear-refused-$id" 2>/dev/null || true
      report_clear_refusal_once "$id" "cleaned up merged job, but returned pool slot was lost"
      [ "$DEFER_REFUSAL_MARK" = 1 ] || drop_removal_record "$id"
      return 0
      ;;
  esac
  [ ! -f "$meta" ] || drop_removal_record "$id"
  case "$out" in
    *"another lifecycle action is already running"*|*"another Treehouse slot allocation or return is in progress"*)
      return 0
      ;;
  esac
  why=$(refusal_one_line "$out")
  report_clear_refusal_once "$id" "$why"
}

# Handle a merged ship record (shared by the In-flight and non-In-flight loops).
# Returns 0 when handled (caller continues), 1 to fall through to ordinary
# non-merged supervision in the In-flight loop, leaving MERGED_ACTIVE_DETAIL set
# so that path never offers the merged work for landing.
handle_merged_cleanup() {  # <id> <meta> <in_flight:0|1>
  local id=$1 meta=$2 in_flight=$3 liveness verdict detail reason is_retry=0
  liveness=$(session_liveness "$meta")
  fm_merged_cleanup_check "$STATE" "$id" "$liveness"
  verdict=$FM_MERGED_CLEANUP_VERDICT
  detail=$FM_MERGED_CLEANUP_DETAIL
  case "$verdict" in
    unreadable)
      emit progressing "$id" endpoint-unreadable
      return 0
      ;;
    active)
      case "$detail" in
        grace) emit progressing "$id" grace; return 0 ;;
        busy|pending-inbox) ;;
        *)
          if [ "$in_flight" -eq 1 ] && [ "$liveness" = alive ]; then
            MERGED_ACTIVE_DETAIL=$detail
            return 1
          fi
          ;;
      esac
      emit progressing "$id" "post-merge-$detail"
      return 0
      ;;
    dead-mid-work)
      if [ -e "$STATE/$id.control-relaunch" ]; then
        emit progressing "$id" relaunching
        return 0
      fi
      emit orphan "$id" worker-dead-post-merge
      return 0
      ;;
  esac

  [ ! -f "$STATE/.auto-clear-refused-$id" ] || is_retry=1

  if [ "$is_retry" -eq 1 ]; then
    reason=merged-retry-cleanup
  elif [ "$verdict" = eligible-post-merge-done ]; then
    reason=merged-done
  elif [ "$liveness" = dead ]; then
    reason=merged-session-ended
  else
    reason=merged-cleanup
  fi

  if [ "$CLEAR" -eq 1 ]; then
    clear_merged_job "$id" "$meta" "$reason"
  else
    emit orphan "$id" "$reason"
  fi
  return 0
}

clear_paused_job() {  # <id> <meta> <has-row:0|1> <wait-line> <last-line> <hold-until> <reason-token>
  local id=$1 meta=$2 has_row=$3 wait_line=$4 last_line=$5 hold_until=$6 token=$7
  local reason out rc=0 why
  local -a td_args=("$id" --keep-branch)
  reason=$(extract_pause_reason "$id" "$has_row" "$wait_line" "$last_line" | without_refs)
  [ -n "$reason" ] || reason='paused with no live session'
  td_args+=(--reason "$reason")
  case "$hold_until" in
    [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]) td_args+=(--until "$hold_until") ;;
  esac
  teardown_needs_legacy_flag "$meta" && td_args+=(--legacy-record)
  record_removal "$id" "$token" || return 0
  out=$(FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" \
    FM_CONFIG_OVERRIDE="$CONFIG" "$TEARDOWN_BIN" "${td_args[@]}" 2>&1) || rc=$?
  case "$rc" in
    0)
      rm -f -- "$STATE/.auto-clear-refused-$id" 2>/dev/null || true
      emit_removal cleared "$id" "$token"
      return 0
      ;;
    4)
      rm -f -- "$STATE/.auto-clear-refused-$id" 2>/dev/null || true
      report_clear_refusal_once "$id" "retired paused job, but returned pool slot was lost"
      [ "$DEFER_REFUSAL_MARK" = 1 ] || drop_removal_record "$id"
      return 0
      ;;
  esac
  [ ! -f "$meta" ] || drop_removal_record "$id"
  case "$out" in
    *"is already merged"*)
      fm_merged_cleanup_check "$STATE" "$id" dead
      case "$FM_MERGED_CLEANUP_VERDICT" in
        eligible|eligible-post-merge-done) clear_merged_job "$id" "$meta" merged-cleanup ;;
        dead-mid-work) emit orphan "$id" worker-dead-post-merge ;;
      esac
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

# The worker's own last declared wait in its newest archived status log.
archived_wait_line() {  # <id>
  local log n newest=0
  for log in "$DATA/$1"/status.*.log; do
    n=${log##*/status.}
    n=${n%.log}
    case "$n" in ''|*[!0-9]*) continue ;; esac
    [ "$n" -le "$newest" ] || newest=$n
  done
  log="$DATA/$1/status.log"
  [ "$newest" -eq 0 ] || log="$DATA/$1/status.$newest.log"
  [ -f "$log" ] && [ ! -L "$log" ] || return 0
  status_declared_wait_line "$log"
}

# Settle Queued rows whose worker is gone ("Rows a closed worker left" in the
# header). Repeat-safe: each step acts only on what is still wrong.
settle_parked_rows() {
  local rows label stages='' id kind held hold_kind hold_until hold_reason reason clean wait_line said until flags rewritten=0
  rows=$(tasks_axi list --state queued --fields held,hold_kind,hold_until,hold_reason --limit 100000 2>/dev/null) || return 0
  if label=$(FM_PLAN_HOME_LABEL_TIMEOUT=5 fm_plan_home_label "$HOME_DIR" "$DATA" 2>/dev/null); then
    stages=$(fm_run_timed "$FM_PLAN_READY_TIMEOUT" work-axi list --home "$label" --level task --json 2>/dev/null </dev/null \
      | jq -r '.items[]? | select(.stage | IN("building", "validating", "review", "failed")) | .key' 2>/dev/null) || stages=''
  fi
  while IFS=$'\t' read -r id kind _repo held hold_kind hold_until hold_reason; do
    case "$kind" in ship|scout) ;; *) continue ;; esac
    fm_task_id_path_safe "$id" && [ ! -e "$STATE/$id.meta" ] && [ ! -e "$STATE/$id.backlog-close" ] || continue
    if [ "$held" = yes ] && [ "$hold_kind" = parked ] && [[ $rows != *",Parked $kind $id,"* ]]; then
      reason=$(fm_hold_reason_decode "$hold_reason" 2>/dev/null || printf '%s' "$hold_reason")
      clean=$(printf '%s' "$reason" | tr '\r\n' '  ' | without_refs)
      wait_line=$(archived_wait_line "$id")
      said=
      if status_is_paused "$wait_line" && ! status_is_job_wait "$wait_line"; then
        said=$(status_line_message "$wait_line")
        said=$(printf '%s' "${said:0:1900}" | without_refs)
      fi
      case "$hold_until" in ''|-) until= ;; *) until=$hold_until ;; esac
      flags=
      if [ -z "$until" ] && [ -n "$said" ] && [ "$clean" = "$said" ]; then
        # The first day on which the worker's own dated wait is over.
        if until=$(status_paused_until "$wait_line") && [ "$until" -gt "$(date +%s)" ]; then
          until=$(perl -MPOSIX=strftime -e 'print strftime("%Y-%m-%d", gmtime($ARGV[0] + 86399))' "$until")
          flags=rewrite
        elif tasks_axi unhold "$id" >/dev/null 2>&1; then
          printf 'fm-progress-sweep: %s: its closed worker'"'"'s own pause ended\n' "$id" >&2
        fi
      elif [ "$clean" != "$reason" ] && [ -n "$clean" ]; then
        flags=rewrite
      fi
      if [ -n "$flags" ] && clean=$(fm_hold_reason_encode "$clean"); then
        ! fm_backlog_mutate "$DATA" hold "$id" --kind parked --reason "$clean" ${until:+--until "$until"} || rewritten=1
      fi
    fi
    if [ -n "$stages" ] && grep -Fxq -- "$id" <<<"$stages"; then
      fm_plan_checks_park "$DATA" "$STATE" "$id" quiet || stages=
    fi
  done < <(printf '%s\n' "$rows" | listing_rows tasks 4)
  [ "$rewritten" = 0 ] || FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" "$SCRIPT_DIR/fm-plan-refresh.sh" || true
}

# --- stall recovery (contract in the header) -----------------------------------
stall_get() { fm_meta_get "$STATE/$1.stall" "$2" 2>/dev/null; }

stall_write() {  # <id> <key=value>...
  local id=$1 tmp
  shift
  tmp=$(mktemp "$STATE/.stall.XXXXXX") || return 1
  if printf '%s\n' "$@" > "$tmp" && mv -f -- "$tmp" "$STATE/$id.stall"; then return 0; fi
  rm -f -- "$tmp"
  return 1
}

stall_drop() { rm -f -- "$STATE/${1:?}.stall"; }

# Epoch of the newest sign of activity this home records for the worker.
stall_last_activity() {  # <id> <meta>
  local id=$1 best path m
  best=$(( $(date +%s) - $(newest_anchor_age "$id") ))
  for path in "$STATE/$id.turn-ended" "$STATE/$id.progress"; do
    [ -e "$path" ] || continue
    m=$(fm_path_mtime "$path")
    case "$m" in ''|*[!0-9]*) continue ;; esac
    [ "$m" -le "$best" ] || best=$m
  done
  if m=$(fm_busy_model_progress_ts "$STATE" "$id" "$(fm_meta_get "$2" harness)"); then
    [ "$m" -le "$best" ] || best=$m
  fi
  printf '%s\n' "$best"
}

# 0 when the worker produced something after its record was last written.
stall_progressed() {  # <id>
  local rec="$STATE/$1.stall"
  [ "$STATE/$1.status" -nt "$rec" ] || [ "$DATA/$1/report.md" -nt "$rec" ] \
    || crew_worktree_written_since "$1" "$STATE" "$rec"
}

# 0 when a worktree file changed within the last <seconds>.
stall_worktree_recent() {  # <id> <seconds>
  local anchor rc=0
  anchor=$(mktemp "$STATE/.stall-anchor.XXXXXX") || return 0
  perl -e 'my $t = time - $ARGV[0]; utime $t, $t, $ARGV[1] or exit 1' "$2" "$anchor" \
    && crew_worktree_written_since "$1" "$STATE" "$anchor" || rc=1
  rm -f -- "$anchor"
  return "$rc"
}

# 0 when a transcript, subagents included, was written in the last <seconds>,
# or that cannot be told.
stall_transcript_recent() {  # <meta> <seconds>
  local dir hit
  while IFS= read -r dir; do
    hit=$(fm_run_timed 10 find "$dir" -name '*.jsonl' -mmin "-$(( ($2 + 59) / 60 ))" -print -quit 2>/dev/null) || return 0
    [ -z "$hit" ] || return 0
  done < <(fm_control_claude_transcript_dirs "$1")
  return 1
}

# 0 when silence proves something: the worker is between turns, or its harness
# leaves a record while a turn runs. A long turn that leaves none looks exactly
# like a hung one.
stall_silence_proven() {  # <id> <meta>
  case "$(fm_busy_classify_meta "$2" "$1" "$STATE")" in idle|idle\ *) return 0 ;; esac
  [ ! -e "$STATE/$1.progress" ] || return 0
  fm_busy_model_progress_ts "$STATE" "$1" "$(fm_meta_get "$2" harness)" >/dev/null && return 0
  [ -n "$(fm_control_claude_transcript_dirs "$2")" ]
}

# 0 when a lifecycle action holds the task right now.
stall_lifecycle_busy() {  # <id>
  local lock
  for lock in "$STATE/.control-$1.lock" "$STATE/.idle-exit-$1.lock"; do
    fm_lock_try_acquire "$lock" || return 0
    fm_lock_release "$lock" || true
  done
  return 1
}

# Deliberately not working, from the task's own files: 0 when so.
stall_excluded_locally() {  # <id> <meta> <kind>
  local id=$1 meta=$2 kind=$3 path until
  # An unconfirmed stop (bin/fm-control.sh record_control_park) proves nothing.
  if [ -e "$STATE/$id.control-parked" ]; then
    case " $(cat -- "$STATE/$id.control-parked" 2>/dev/null) " in *' outcome=unconfirmed '*) ;; *) return 0 ;; esac
  fi
  for path in "$STATE/$id.idle-exit" \
    "$STATE/$id.review-park" "$STATE/$id.review-park-land"; do
    [ ! -e "$path" ] || return 0
  done
  is_merged_cleanup_pending "$id" "$meta" && return 0
  status_is_terminal_verb "$(status_current_line "$STATE/$id.status" "$kind")" && return 0
  WAIT_LINE=$(status_declared_wait_line "$STATE/$id.status")
  status_is_captain_held "$WAIT_LINE" && return 0
  if until=$(status_paused_until "$WAIT_LINE"); then
    [ "$until" -le "$(date +%s)" ] || return 0
  fi
  return 1
}

# The reads that cost a process each, for a task that already looks stalled:
# 0 leaves it alone and drops the record, 2 leaves it untouched because a
# source could not be read, 1 lets recovery go on. Sets RUN_UNKNOWN=1 when a
# validation run is attributed but its state cannot be told.
stall_excluded_elsewhere() {  # <id>
  local id=$1 line verb src
  if [ -d "$DATA" ] && ! fm_backlog_backend_manual "$CONFIG"; then
    if fm_backlog_row_probe "$DATA" "$id"; then
      [ "$FM_BACKLOG_ROW_STATE" = "in_flight no no" ] || return 0
    elif [ "$FM_BACKLOG_ROW_RESULT" != not_found ]; then
      return 2
    fi
  fi
  if FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" FM_CONFIG_OVERRIDE="$CONFIG" \
    "$SCRIPT_DIR/fm-captain-hold.sh" open "$id" --identity >/dev/null 2>&1; then
    return 0
  fi
  line=$(FM_STATE_OVERRIDE="$STATE" FM_CREW_STATE_NO_FORGE=1 "${FM_CREW_STATE_BIN:-$SCRIPT_DIR/fm-crew-state.sh}" "$id" 2>/dev/null) || true
  case "$line" in state:\ *) ;; *) return 2 ;; esac
  verb=${line#state: }; verb=${verb%% *}
  src=${line#* · source: }; src=${src%% *}
  RUN_UNKNOWN=0
  case "$verb:$src" in
    done:*|parked:*|blocked:*|working:run-step|paused:run-step) return 0 ;;
    unknown:run-step) RUN_UNKNOWN=1 ;;
  esac
  return 1
}

# Whether the recorded PR has a GitHub check still running: 0 yes, 1 no or no
# GitHub PR, 2 unreadable.
stall_pr_checks_running() {  # <meta>
  local pr count out err rc=0
  pr=$(fm_meta_get "$1" pr)
  [ -n "$pr" ] && fm_pr_url_parse "$pr" && [ "$FM_PR_PROVIDER" = github ] || return 1
  fm_gh_budget_admit graphql || return 2
  out=$(mktemp "$STATE/.stall-gh.XXXXXX") || return 2
  err=$(mktemp "$STATE/.stall-gh.XXXXXX") || { rm -f -- "$out"; return 2; }
  fm_run_timed 20 gh pr view "$pr" --json statusCheckRollup --jq \
    '[.statusCheckRollup[]? | select((.status // "COMPLETED") != "COMPLETED" or .state == "PENDING" or .state == "EXPECTED")] | length' \
    > "$out" 2> "$err" || rc=2
  fm_gh_response_note graphql "$out" "$err" || rc=2
  count=$(cat -- "$out")
  rm -f -- "$out" "$err"
  [ "$rc" -eq 0 ] || return 2
  case "$count" in ''|*[!0-9]*) return 2 ;; 0) return 1 ;; *) return 0 ;; esac
}

# What a live worker has running. Sets RUNNING_SAMPLE to one line that changes
# when any of it uses CPU, starts, or ends (empty when nothing runs), and
# RUNNING_WAIT=1 when one of FM_STALL_WAIT_COMMANDS is among it. Returns 1 when
# the process tree cannot be read.
stall_running_read() {  # <id>
  local pids args word name wait_command
  RUNNING_SAMPLE=
  RUNNING_WAIT=0
  pids=$(FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG" \
    "$IDLE_EXIT_BIN" running "$1" 2>/dev/null) || return 1
  pids=$(printf '%s\n' "$pids" | awk 'NF { printf "%s%s", sep, $1; sep = "," }')
  [ -n "$pids" ] || return 0
  RUNNING_SAMPLE=$(LC_ALL=C ps -p "$pids" -o pid=,time= 2>/dev/null | awk '{ printf "%s%s@%s", sep, $1, $2; sep = "," }')
  while IFS= read -r args; do
    # The command, or the script its interpreter runs, is in the first words.
    set -f
    # shellcheck disable=SC2086
    set -- $args
    set +f
    for word in "${1-}" "${2-}" "${3-}"; do
      name=${word##*/}
      for wait_command in $STALL_WAIT_COMMANDS; do
        [ "$name" != "$wait_command" ] || RUNNING_WAIT=1
      done
    done
  done < <(LC_ALL=C ps -p "$pids" -o args= 2>/dev/null)
  return 0
}

stall_restart() {  # <id> <meta> <reason> <since> <sample>
  local id=$1 meta=$2 reason=$3 since=$4 sample=$5 backend note rc=0 now
  backend=$(fm_backend_of_meta "$meta")
  if ! fm_control_backend_state_verified "$backend" \
    || ! fm_control_backend_exit_supported "$backend" \
    || ! fm_control_backend_relaunch_supported "$backend"; then
    stall_write "$id" phase=stalled "reason=$reason" "since=$since" outcome=restart-unsupported
    return 0
  fi
  note=$(mktemp "$STATE/.stall-note.XXXXXX") || return 0
  {
    case "$reason" in
      session-gone) printf 'The previous agent session of this task ended without finishing it.\n' ;;
      *) printf 'The previous agent of this task was stopped because it made no progress for %s minutes.\n' "$(( ($(date +%s) - since) / 60 ))" ;;
    esac
    printf 'You are a fresh agent relaunched once, automatically, in the same local copy on the same branch.\n'
    printf 'Read your status file and inbox, check what is already done, and continue the task.\n'
    printf 'Give any network call a time limit, and declare a wait for your own job as your instructions define.\n'
  } > "$note"
  now=$(date +%s)
  if ! stall_write "$id" phase=restarting "reason=$reason" "since=$since" "restarted_at=$now"; then
    rm -f -- "$note"
    return 0
  fi
  FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" FM_CONFIG_OVERRIDE="$CONFIG" \
    fm_run_timed "$STALL_ACTION_SECS" "$CONTROL_BIN" "$id" relaunch --note-file "$note" </dev/null >/dev/null 2>&1 || rc=$?
  rm -f -- "$note"
  [ -f "$meta" ] || { stall_drop "$id"; return 0; }
  if [ "$rc" -eq "$FM_PROJECT_CAPACITY_DEFER_EXIT" ]; then
    stall_write "$id" phase=deferred "reason=$reason" "since=$since" "sample=$sample"
  elif [ "$rc" -eq 0 ] || { [ "$reason" = session-gone ] && [ "$(session_liveness "$meta")" = alive ]; }; then
    stall_write "$id" phase=restarted "reason=$reason" "since=$since" "restarted_at=$now"
  else
    stall_write "$id" phase=stalled "reason=$reason" "since=$since" "restarted_at=$now" outcome=restart-failed
  fi
}

stall_visit() {  # <id> <meta>
  local id=$1 meta=$2 kind phase liveness last age reason sample='' readable=1 rc since restarted_at
  local WAIT_LINE='' RUN_UNKNOWN=0 RUNNING_SAMPLE='' RUNNING_WAIT=0 declared_wait=0
  kind=$(fm_meta_get "$meta" kind)
  kind=${kind:-ship}
  case "$kind" in ship|scout) ;; *) return 0 ;; esac
  [ -z "$(fm_meta_get "$meta" remote_host)" ] || return 0
  [ "$(fm_meta_get "$meta" cleanup_recovery)" != orca ] || return 0
  phase=$(stall_get "$id" phase)
  if estate_hold_covers "$id" "$meta"; then stall_drop "$id"; return 0; fi
  if stall_excluded_locally "$id" "$meta" "$kind"; then stall_drop "$id"; return 0; fi
  case "$phase" in
    restarting|restarted|stalled)
      if stall_progressed "$id"; then stall_drop "$id"; return 0; fi
      [ "$phase" != stalled ] || return 0
      ;;
  esac

  last=$(stall_last_activity "$id" "$meta")
  age=$(( $(date +%s) - last ))
  # Nothing below can call a worker stalled this soon after activity.
  if [ "$age" -lt "$GRACE" ] && [ "$age" -lt "$STALL_SECS" ]; then
    case "$phase" in watching|deferred) stall_drop "$id" ;; esac
    return 0
  fi
  liveness=$(session_liveness "$meta")
  case "$liveness" in
    dead)
      [ "$(newest_anchor_age "$id")" -ge "$GRACE" ] || return 0
      if [ -n "$WAIT_LINE" ] && ! status_is_job_wait "$WAIT_LINE"; then
        if [ -e "$CONFIG/progress-sweep" ]; then stall_drop "$id"; return 0; fi
        status_paused_until "$WAIT_LINE" >/dev/null || declared_wait=1
      fi
      reason='session-gone'
      ;;
    *)
      # An endpoint this home cannot read is judged only on a runtime whose
      # state is never readable; anywhere else the failed read may pass.
      if [ "$liveness" != alive ] && fm_control_backend_state_verified "$(fm_backend_of_meta "$meta")"; then
        return 0
      fi
      reason=no-progress
      if [ -n "$WAIT_LINE" ]; then
        if ! status_is_job_wait "$WAIT_LINE"; then stall_drop "$id"; return 0; fi
        reason=wait-ended
      fi
      if [ "$age" -lt "$STALL_SECS" ] \
        || stall_transcript_recent "$meta" "$STALL_SECS" \
        || stall_worktree_recent "$id" "$STALL_SECS"; then
        case "$phase" in watching|deferred) stall_drop "$id" ;; esac
        return 0
      fi
      if stall_running_read "$id"; then
        if [ "$RUNNING_WAIT" = 1 ] || { [ "$reason" = wait-ended ] && [ -n "$RUNNING_SAMPLE" ]; }; then
          stall_drop "$id"
          return 0
        fi
        sample=$RUNNING_SAMPLE
        stall_silence_proven "$id" "$meta" || readable=0
      else
        readable=0
        sample=unreadable
      fi
      ;;
  esac
  rc=0
  stall_excluded_elsewhere "$id" || rc=$?
  case "$rc" in 0) stall_drop "$id"; return 0 ;; 2) return 0 ;; esac
  if [ "$reason" != session-gone ]; then
    rc=0
    stall_pr_checks_running "$meta" || rc=$?
    case "$rc" in 0) stall_drop "$id"; return 0 ;; 2) return 0 ;; esac
  fi

  since=$(stall_get "$id" since)
  case "$phase" in
    restarting|restarted)
      restarted_at=$(stall_get "$id" restarted_at)
      # The same two-pass rule as below, kept on the record so that its age
      # still marks the restart.
      if [ "$(stall_get "$id" sample)" != "again:$reason:$sample" ]; then
        stall_mark_sample "$id" "again:$reason:$sample"
        return 0
      fi
      stall_write "$id" phase=stalled "reason=$reason" "since=${since:-$last}" \
        "restarted_at=$restarted_at" outcome=no-progress-after-restart
      return 0
      ;;
    watching|deferred)
      if [ "$(stall_get "$id" reason)" = "$reason" ] && [ "$(stall_get "$id" sample)" = "$sample" ]; then
        stall_lifecycle_busy "$id" && return 0
        if [ "$declared_wait" = 1 ]; then
          stall_write "$id" phase=stalled "reason=$reason" "since=${since:-$last}" outcome=not-restarted-declared-wait
          return 0
        fi
        if [ "$RUN_UNKNOWN" = 1 ] || [ "$readable" = 0 ]; then
          stall_write "$id" phase=stalled "reason=$reason" "since=${since:-$last}" outcome=restart-unsafe
          return 0
        fi
        stall_restart "$id" "$meta" "$reason" "${since:-$last}" "$sample"
        return 0
      fi
      ;;
  esac
  stall_write "$id" phase=watching "reason=$reason" "since=$last" "sample=$sample"
}

# Set the record's sample without moving the record's own time.
stall_mark_sample() {  # <id> <sample>
  local rec="$STATE/$1.stall" tmp
  tmp=$(mktemp "$STATE/.stall.XXXXXX") || return 0
  if { grep -v '^sample=' "$rec"; printf 'sample=%s\n' "$2"; } > "$tmp" \
    && touch -r "$rec" "$tmp" && mv -f -- "$tmp" "$rec"; then return 0; fi
  rm -f -- "$tmp"
}

stall_notify() {
  local rec id reason outcome since text
  for rec in "$STATE"/*.stall; do
    [ -f "$rec" ] && [ ! -L "$rec" ] || continue
    id=$(basename "$rec" .stall)
    if [ ! -f "$STATE/$id.meta" ]; then stall_drop "$id"; continue; fi
    [ "$(stall_get "$id" phase)" = stalled ] && [ -z "$(stall_get "$id" notified)" ] || continue
    ! estate_hold_covers "$id" "$STATE/$id.meta" || continue
    reason=$(stall_get "$id" reason)
    outcome=$(stall_get "$id" outcome)
    since=$(stall_get "$id" since)
    text="check: stalled $id: $reason since epoch $since, $outcome; it will not be restarted automatically - inspect it, then relaunch, steer, or hold it (state/$id.stall)"
    fm_wake_append check "stalled:$id" "$text" || continue
    printf 'notified=1\n' | cat -- "$rec" - > "$rec.tmp" && touch -r "$rec" "$rec.tmp" && mv -f -- "$rec.tmp" "$rec"
    printf '%s\n' "$text"
  done
}

if [ -n "$RECOVER" ]; then
  [ "$STALL_SECS" -gt 0 ] || exit 0
  STALL_LOCK="$STATE/.stall-recover.lock"
  fm_lock_try_acquire "$STALL_LOCK" || exit 0
  trap 'fm_lock_release "$STALL_LOCK" || true' EXIT
  if [ "$RECOVER" = tick ]; then
    stall_notify
    fm_lock_release "$STALL_LOCK" || true
    trap - EXIT
    [ "${FM_STALL_INLINE:-0}" != 1 ] || exec "$SCRIPT_DIR/fm-progress-sweep.sh" --recover
    ( set -m 2>/dev/null || true
      nohup "$SCRIPT_DIR/fm-progress-sweep.sh" --recover </dev/null >/dev/null 2>&1 & )
    exit 0
  fi
  for meta in "$STATE"/*.meta; do
    [ -f "$meta" ] && [ ! -L "$meta" ] || continue
    stall_visit "$(basename "$meta" .meta)" "$meta"
  done
  exit 0
fi

[ -d "$DATA" ] || exit 0
fm_backlog_backend_manual "$CONFIG" && exit 0

if [ "$CLEAR" -eq 1 ]; then
  for record in "$STATE"/.auto-cleared-*; do
    [ -f "$record" ] || continue
    id=${record##*/.auto-cleared-}
    if [ -f "$STATE/$id.meta" ]; then
      drop_removal_record "$id"
    else
      emit_removal cleared "$id" "$(cat -- "$record")"
    fi
  done
fi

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
  MERGED_ACTIVE_DETAIL=
  meta="$STATE/$id.meta"
  meta_kind=$kind
  if [ -f "$meta" ]; then
    meta_kind=$(fm_meta_get "$meta" kind)
    [ -n "$meta_kind" ] || meta_kind=$kind
    [ "$meta_kind" != secondmate ] || continue
    [ -z "$(fm_meta_get "$meta" remote_host)" ] || continue
    # Gap 5: a merged ship whose cleanup may be eligible or retried.
    if [ "$meta_kind" = ship ] && is_merged_cleanup_pending "$id" "$meta"; then
      if handle_merged_cleanup "$id" "$meta" 1; then
        continue
      fi
    fi
  fi
  if estate_hold_covers "$id" "$meta"; then emit progressing "$id" estate-hold; continue; fi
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
    if [ -f "$STATE/$id.stall" ]; then
      emit progressing "$id" "stall-$(stall_get "$id" phase)"
      continue
    fi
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
    if [ -n "$MERGED_ACTIVE_DETAIL" ]; then
      emit progressing "$id" "post-merge-$MERGED_ACTIVE_DETAIL"
    elif [ "$(fm_meta_get "$meta" yolo)" = on ]; then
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
    handle_merged_cleanup "$id" "$meta" 0
    continue
  fi
  if estate_hold_covers "$id" "$meta"; then emit progressing "$id" estate-hold; continue; fi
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

[ "$CLEAR" -eq 0 ] || settle_parked_rows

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
# One Plan list answers every row it knows, so many waiting rows no longer cost
# two Plan calls each: a ready row may start, and a row waiting on a hold, a
# person, another job, or the Later line waits. Only the rest are asked one by one.
plan_ready='' plan_waiting='' plan_throttled=''
if [ -n "$ready_out" ] && plan_label=$(FM_PLAN_HOME_LABEL_TIMEOUT=5 fm_plan_home_label "$HOME_DIR" "$DATA" 2>/dev/null) \
  && plan_list=$(fm_run_timed "$FM_PLAN_READY_TIMEOUT" work-axi list --home "$plan_label" --level task --json 2>/dev/null </dev/null); then
  plan_ready=$(jq -r '.items[]? | select(.ready == 1) | .key' <<<"$plan_list" 2>/dev/null) || plan_ready=''
  plan_waiting=$(jq -r '.items[]? | select(.ready != 1 and (((.waiting_on // "") | IN("hold", "person", "dependency"))
    or .plan_group == "later")) | .key' <<<"$plan_list" 2>/dev/null) || plan_waiting=''
  plan_throttled=$(fm_run_timed "$FM_PLAN_READY_TIMEOUT" work-axi throttled --home "$plan_label" --json 2>/dev/null </dev/null \
    | jq -r '.items[]? | select(.waitsFor == []) | .key' 2>/dev/null) || plan_throttled=''
fi
while IFS=$'\t' read -r id kind repo _title; do
  [ -n "$id" ] || continue
  [ "$kind" != secondmate ] || continue
  if [ "$estate_held" -eq 1 ]; then emit progressing "$id" estate-hold; continue; fi
  if grep -Fxq -- "$id" <<<"$plan_waiting"; then emit progressing "$id" waiting-approval; continue; fi
  if grep -Fxq -- "$id" <<<"$plan_throttled"; then emit progressing "$id" usage-limit; continue; fi
  if [ "$plan_unavailable" -eq 0 ] && ! grep -Fxq -- "$id" <<<"$plan_ready"; then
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
