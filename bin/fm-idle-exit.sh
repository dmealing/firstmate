#!/usr/bin/env bash
# fm-idle-exit.sh - stop an idle agent session to free its memory, and relaunch
# it when it is needed again. Two kinds of session qualify: a ship or scout
# worker sitting in a long declared wait, and a local secondmate with no active
# work under way.
#
# Usage:
#   fm-idle-exit.sh tick
#   fm-idle-exit.sh exit <task-id>
#   fm-idle-exit.sh wake <task-id> --trigger <text> [--detach]
#   fm-idle-exit.sh list
#   fm-idle-exit.sh running <task-id>
#   fm-idle-exit.sh run <task-id> exit|wake [<args>...]   (internal)
#
# Every stop goes through bin/fm-control.sh <id> exit and every relaunch
# through bin/fm-control.sh <id> relaunch, so the endpoint, worktree, branch,
# uncommitted changes, brief, and task record all stay exactly as they were;
# nothing here tears down, discards, or forces anything. The previous agent's
# conversation transcript stays wherever its harness keeps it, but the
# replacement is the fresh agent fm-control's relaunch starts: a ship or scout
# gets its brief plus a progress note naming the wait and the trigger, and a
# secondmate re-reads its charter and reconciles its own home.
#
# Settings: the optional local, gitignored config/idle-exit file holds
# key=value lines; an absent file or key takes the default. It is the one
# place every threshold lives (docs/configuration.md "Idle session exit"):
#   workers=on|off             worker wait exit (default on)
#   secondmates=on|off         idle secondmate exit (default on)
#   worker_wait_secs=<n>       a wait with no known end must last this long (4500)
#   worker_until_secs=<n>      a dated pause exits only while its until time is
#                              more than this far away (4500)
#   secondmate_idle_secs=<n>   a secondmate must have had no active work this long (4500)
#   secondmate_exempt=<id>     one local secondmate task id to keep always on
#                              and never stop (one id per line; repeat the line
#                              for more; none by default); adding a sleeping
#                              mate wakes it on the next tick
# A malformed value turns its behavior off and is reported once per change of
# the file (a malformed secondmate_exempt turns secondmates off so an exempt
# mate is never stopped by mistake). Turning workers or secondmates off stops
# new exits only: a session already stopped still relaunches on its triggers,
# so nothing is stranded.
#
# Worker waits (ship and scout). The classifier in bin/fm-classify-lib.sh is
# the only reader of what the worker declared:
#   - a captain-held line that is still the declared wait (no known end), or an
#     open needs-decision the worker wrote (status_worker_wait_verb), qualifies
#     once it has lasted worker_wait_secs, aged from the line's own [at=] stamp
#     (else the status file's last change) or from this lane's last relaunch,
#     whichever is later;
#   - a paused line with an `until` time (status_paused_until) qualifies at once
#     while that time is more than worker_until_secs away, and never otherwise;
#     a pause declared before this lane's last relaunch never qualifies, since
#     that relaunch answered it, so only a pause declared afterwards stops it.
# An undated pause, a blocked line, and every other state never qualify.
# Before a stop the lane must also be local (no remote_host), on a backend
# whose agent state, exit, and relaunch are verified (bin/fm-control-lib.sh),
# not already parked on review (state/<id>.review-park, owned by
# bin/fm-park.sh), with its brief and worktree present, an empty steering
# inbox, an agent that reads alive and exactly idle, nothing running under it
# (below), and a current state from bin/fm-crew-state.sh other than working
# (so an executing no-mistakes run or a busy pane keeps it running).
#
# Idle means the agent and everything it started are doing nothing. The agent's
# process tree is read from the endpoint's own process view (the pane's shell
# pid on tmux and Herdr, the foreground chain on Rex), and the stop is skipped
# when any descendant of an agent process started more than a grace window
# (FM_IDLE_EXIT_HELPER_GRACE_SECS, default 180) after the oldest agent process
# of that tree: a background test run, shell, or server the agent started is
# such a descendant, while its own helpers launched with the session (MCP
# servers) started inside the window and do not count. A zombie never counts.
# A tree that cannot be read, holds no recognizable agent process, or belongs
# to a backend with no process view reads as busy. If a stop is still
# attempted and the harness answers with its background-work exit picker, that
# is busy too: the picker is dismissed with Escape (never Enter), the agent
# keeps running, and no record is written. bin/fm-control.sh's refusal to
# press Enter there stays.
#
# Secondmates (local only; a remote route is never stopped here). A mate named
# in secondmate_exempt is always on and never stops. Otherwise, a mate has no
# active work under way when every child *.meta in its home's state (if any) is
# provably parked - a confirmed state/<cid>.review-park, a confirmed
# state/<cid>.idle-exit whose wait still holds, or a worker whose status record
# declares captain-held, a non-job paused wait before its until time, or done
# with no open decisions (an undated pause has nothing to wake on, and so has
# any custom state/*.check.sh in the home other than a validated PR poll or
# Firstmate's standing home observers: contributions.check.sh,
# pr-health.check.sh, pr-follow.check.sh, startup-growth.check.sh,
# mail.check.sh, and x-watch.check.sh), with no pending child inbox, no pending
# merge-land request, no busy or working/blocked/failed state, and nothing
# running under a live child agent - its own wake queue is empty, its
# supervision host is not running a turn, its steering inbox in this home holds no unhandled message,
# no unresolved pending reply in this home names it, and its agent reads alive
# and exactly idle with nothing running under it other than its own
# identity-verified supervision watcher and helpers (verified from its home's
# .watch.lock, .supervision-host, .supervision-host-left,
# .supervision-handoff-owner, .claude-autoarm-epoch, and .codex-park.json via
# fm_pid_identity, never by process-name guesses). Stopping a mate leaves every
# parked child lane, branch, worktree, and record in its home untouched. The
# first such observation is stamped in state/.idle-exit-since-<id>, removed by
# any observation with work or an exemption; the mate stops once the latest of
# that stamp, its status file's last change, its newest handled inbox message,
# and its last relaunch is secondmate_idle_secs old. While its record exists,
# bin/fm-secondmate-liveness-lib.sh's probe leaves the stopped endpoint down
# (status idle-exited) instead of relaunching it, so the session-start sweep
# and the watcher tick both honor a deliberate stop. A mate that dies without
# a record is relaunched exactly as before.
#
# exit <id> takes the lane lock (state/.idle-exit-<id>.lock), re-checks every
# condition, then under the task's meta lock (the lock bin/fm-send.sh records a
# steer under and bin/fm-park.sh writes state/<id>.review-park under) checks
# for a review-park record, the inbox, and idle state once more and writes the
# record marked pending=1, releases that lock, stops the agent, and rewrites the
# record without pending once the stop is confirmed. A secondmate's stop also
# holds its liveness lock. No status line is appended: the worker's declared
# wait stays its latest event. Exit status 3 means the
# lane no longer qualified and nothing changed; any other nonzero is a failure.
#
# wake <id> --trigger <text> waits (bounded) for the lane lock, then relaunches
# a recorded lane; with no record it does nothing and succeeds. A worker is
# relaunched with --note-file; success removes the record and stamps
# state/.idle-exit-woke-<id>. A relaunch deferred at project capacity (exit 75,
# bin/fm-project-capacity-lib.sh) keeps the record unchanged and exits 75, so a
# later tick retries it once a place frees; any other failure keeps the record
# with relaunch_error=, which bin/fm-crew-state.sh reports as blocked and the
# tick leaves for a manual wake. For a secondmate, the record stays in place
# while bin/fm-control.sh <id> relaunch runs (keeping the liveness probe in
# idle-exited without holding the liveness lock that fm-control.sh itself
# acquires); afterwards the record is removed so on failure the secondmate
# liveness guarantee takes over on its next tick, and the failure is reported.
# --detach returns at once and leaves the relaunch running on its own; the next
# tick reports one that failed.
#
# Triggers. bin/fm-send.sh calls wake synchronously after durably recording a
# steer for a task that has a record, before it rings the doorbell, so the
# relaunched agent finds the steer (its progress note points a fresh worker at
# the inbox, and the watcher's ordinary re-ring ladder covers the rest). A
# captain's answer or note queued in a stopped secondmate's home calls wake
# --detach at once (fm_parent_channel_wake_session). The tick is the backstop: it
# relaunches a recorded worker when its inbox holds an unhandled message,
# its dated pause reaches its until time, or its current declared wait is no
# longer the recorded line (resolved, answered, released, or any later event);
# and a recorded secondmate when its inbox holds an unhandled message, it is
# exempted by secondmate_exempt, its own wake queue has a row, its home gains a
# custom check script (other than a validated PR poll or Firstmate's standing
# home observers), a child status file changed
# since it stopped, any child lane in its home is active or has a cleared wait
# (pause elapsed, inbox arrived, busy/working, or a new active child), or a
# parked child's validated PR poll reports merged/degraded or
# bin/fm-park.sh triggers prints a relaunch trigger or unreported close for it.
# Those per-lane reads, each awake mate's checks (its own first, then its
# child lanes), and the answer listener starts below share one budget of
# FM_IDLE_EXIT_TICK_SECS per tick. A tick that runs out saves where to resume
# (state/.idle-exit-tick-next): the lane or mate it did not reach, or an awake
# mate it cut short after others had used part of the budget. A mate whose
# checks cannot finish within one budget stays awake.
#
# A stopped secondmate whose home uses Quarterdeck keeps listening for the
# captain's answers: each tick runs `fm-quarterdeck.sh listen --start` in that
# home, and bin/fm-procevent-quarterdeck.sh applies an answer there and queues
# its wake in that home, which relaunches the session at once. A listener that cannot be started is reported once. Each tick does the same for a local secondmate
# whose session is open, because its listener can stop while the session sits
# idle; one that cannot be started there is only tried again at the next tick.
#
# tick is what bin/fm-watch.sh runs on each check sweep. With both behaviors on
# by default it evaluates every local task record in this home; it holds
# state/.idle-exit-tick.lock (a held lock exits silently), settles pending
# records (a dead agent is confirmed stopped; one still alive after
# FM_IDLE_EXIT_ACTION_SECS drops the record), drops a record whose agent is
# alive again or whose task record is gone, and starts each exit or wake as a
# detached `run` action in its own process group so no watcher budget cuts it
# short. A failed action publishes one outcome line as
# state/.idle-exit-report-<id>-<epoch>-<pid>; the tick prints those lines and
# removes them, and prints a malformed-settings line once, for the watcher to
# ring as one check wake. Successful stops and relaunches print nothing.
#
# list prints each recorded lane: id, kind, when it stopped, and its wait.
#
# running prints one `<pid> <command name>` line per process a worker's agent
# started after its session began and that is still running, and nothing when
# there is none; it exits 2 with the reason when the process tree cannot be read
# (runtimes other than tmux, Herdr, and Rex). bin/fm-progress-sweep.sh reads it.
#
# The record, state/<id>.idle-exit, is key=value lines (kind=worker|secondmate,
# exited_at, wait (the declared wait line), until (epoch, dated pause only),
# pending=1 until the stop is confirmed, relaunch_error after a failed worker
# relaunch, listen_error while a stopped secondmate's answer listener cannot be
# started), mode 0600, published by rename. Teardown removes it and the
# stamps above.
#
# Overrides for tests: FM_IDLE_EXIT_CONTROL_BIN, FM_IDLE_EXIT_CREW_STATE_BIN,
# FM_IDLE_EXIT_PR_POLL_BIN, FM_IDLE_EXIT_PARK_BIN, FM_IDLE_EXIT_LISTEN_BIN,
# FM_IDLE_EXIT_ACTION_SECS (default 900, the bound on each lifecycle call and on
# lock waits), FM_IDLE_EXIT_HELPER_GRACE_SECS (default 180, the grace window
# above), FM_IDLE_EXIT_TICK_SECS (default 30, the secondmate budget above),
# and FM_IDLE_EXIT_INLINE=1, which runs detached actions in the foreground.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-$FM_ROOT}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
export FM_HOME FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG"

# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-control-lib.sh
. "$SCRIPT_DIR/fm-control-lib.sh"
# shellcheck source=bin/fm-project-capacity-lib.sh
. "$SCRIPT_DIR/fm-project-capacity-lib.sh"
# shellcheck source=bin/fm-busy-lib.sh
. "$SCRIPT_DIR/fm-busy-lib.sh"
# shellcheck source=bin/fm-task-inbox-lib.sh
. "$SCRIPT_DIR/fm-task-inbox-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$SCRIPT_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-secondmate-liveness-lib.sh
. "$SCRIPT_DIR/fm-secondmate-liveness-lib.sh"
# shellcheck source=bin/fm-agent-process-lib.sh
. "$SCRIPT_DIR/fm-agent-process-lib.sh"
# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"

CONTROL_BIN="${FM_IDLE_EXIT_CONTROL_BIN:-$SCRIPT_DIR/fm-control.sh}"
CREW_STATE_BIN="${FM_IDLE_EXIT_CREW_STATE_BIN:-$SCRIPT_DIR/fm-crew-state.sh}"
PR_POLL_BIN="${FM_IDLE_EXIT_PR_POLL_BIN:-$SCRIPT_DIR/fm-pr-poll.sh}"
PARK_BIN="${FM_IDLE_EXIT_PARK_BIN:-$SCRIPT_DIR/fm-park.sh}"
LISTEN_BIN="${FM_IDLE_EXIT_LISTEN_BIN:-$SCRIPT_DIR/fm-quarterdeck.sh}"
TICK_SECS=${FM_IDLE_EXIT_TICK_SECS:-30}
case "$TICK_SECS" in ''|*[!0-9]*) printf 'fm-idle-exit: FM_IDLE_EXIT_TICK_SECS must be whole seconds\n' >&2; exit 2 ;; esac
DEADLINE=
ACTION_SECS=${FM_IDLE_EXIT_ACTION_SECS:-900}
case "$ACTION_SECS" in ''|*[!0-9]*) printf 'fm-idle-exit: FM_IDLE_EXIT_ACTION_SECS must be whole seconds\n' >&2; exit 2 ;; esac
HELPER_GRACE_SECS=${FM_IDLE_EXIT_HELPER_GRACE_SECS:-180}
case "$HELPER_GRACE_SECS" in ''|*[!0-9]*) printf 'fm-idle-exit: FM_IDLE_EXIT_HELPER_GRACE_SECS must be whole seconds\n' >&2; exit 2 ;; esac

usage() { sed -n '2,/^set -eu$/s/^# \{0,1\}//p' "$0" | sed '$d'; }
die() { printf 'fm-idle-exit: %s\n' "$1" >&2; exit "${2:-1}"; }

LOCKS_HELD=
release_locks() {
  local lock
  for lock in $LOCKS_HELD; do fm_lock_release "$lock" || true; done
  LOCKS_HELD=
}
NOTE_TMP=
cleanup() {
  release_locks
  [ -z "$NOTE_TMP" ] || rm -f -- "$NOTE_TMP"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

lock_try() {  # <lock-path>
  fm_lock_try_acquire "$1" || return 1
  LOCKS_HELD="$LOCKS_HELD $1"
}
lock_wait() {  # <lock-path> <max-seconds>
  fm_lock_acquire_wait_max "$1" "$2" || return 1
  LOCKS_HELD="$LOCKS_HELD $1"
}
lock_drop() {  # <lock-path>
  local lock kept=
  fm_lock_release "$1" || true
  for lock in $LOCKS_HELD; do [ "$lock" = "$1" ] || kept="$kept $lock"; done
  LOCKS_HELD=$kept
}

task_id_ok() { case "${1-}" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac; }
lane_lock() { printf '%s/.idle-exit-%s.lock' "$STATE" "$1"; }
lane_busy() {  # <id>
  local lock
  lock=$(lane_lock "$1")
  fm_lock_try_acquire "$lock" || return 0
  fm_lock_release "$lock" || true
  return 1
}

record_path() { printf '%s/%s.idle-exit' "$STATE" "$1"; }
record_get() { fm_meta_get "$(record_path "$1")" "$2"; }
record_exists() { [ -e "$(record_path "$1")" ] || [ -L "$(record_path "$1")" ]; }
park_record_exists() { [ -e "$STATE/$1.review-park" ] || [ -L "$STATE/$1.review-park" ]; }
record_write() {  # <id> <key=value>...
  local id=$1 tmp
  shift
  tmp=$(mktemp "$STATE/.idle-exit.XXXXXX") || return 1
  if ! { printf '%s\n' "$@" > "$tmp" && chmod 0600 "$tmp" && mv -f -- "$tmp" "$(record_path "$id")"; }; then
    rm -f -- "$tmp"
    return 1
  fi
}
# The record's lines with <key> dropped, as arguments for record_write.
record_lines_without() {  # <id> <key>
  local line
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in "$2="*|'') ;; *) printf '%s\n' "$line" ;; esac
  done < "$(record_path "$1")"
}
record_rewrite_without() {  # <id> <key> [<extra key=value>...]
  local id=$1 key=$2 line
  local -a lines=()
  shift 2
  while IFS= read -r line; do lines+=("$line"); done < <(record_lines_without "$id" "$key")
  record_write "$id" "${lines[@]}" "$@"
}

woke_path() { printf '%s/.idle-exit-woke-%s' "$STATE" "$1"; }
since_path() { printf '%s/.idle-exit-since-%s' "$STATE" "$1"; }
read_epoch() {  # <file> -> epoch or nothing
  local v
  v=$(cat "$1" 2>/dev/null || true)
  case "$v" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s\n' "$v"
}
file_mtime() {  # <path> -> epoch or nothing
  _fm_status_file_mtime "$1" 2>/dev/null || true
}

report_write() {  # <id> <line>
  local tmp
  tmp=$(mktemp "$STATE/.idle-exit.XXXXXX") || return 1
  if ! { printf '%s\n' "$2" > "$tmp" && mv -f -- "$tmp" "$STATE/.idle-exit-report-$1-$(date +%s)-$$"; }; then
    rm -f -- "$tmp"
    return 1
  fi
}

# --- settings ----------------------------------------------------------------

WORKERS_ON=1 SECONDMATES_ON=1
WORKER_WAIT_SECS=4500 WORKER_UNTIL_SECS=4500 SECONDMATE_IDLE_SECS=4500
SECONDMATE_EXEMPT='' SECONDMATE_EXEMPT_ERROR=0
SETTINGS_ERROR=
settings_load() {
  local f="$CONFIG/idle-exit" line key value
  WORKERS_ON=1 SECONDMATES_ON=1
  WORKER_WAIT_SECS=4500 WORKER_UNTIL_SECS=4500 SECONDMATE_IDLE_SECS=4500
  SECONDMATE_EXEMPT='' SECONDMATE_EXEMPT_ERROR=0
  SETTINGS_ERROR=
  [ -e "$f" ] || return 0
  if [ ! -f "$f" ] || [ ! -r "$f" ]; then
    WORKERS_ON=0 SECONDMATES_ON=0 SECONDMATE_EXEMPT_ERROR=1
    SETTINGS_ERROR="$f is not a readable file; idle exit is off until it is fixed"
    return 0
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in ''|'#'*) continue ;; esac
    key=${line%%=*}
    value=${line#*=}
    [ "$key" != "$line" ] || { settings_bad "line '$line' is not key=value" all; continue; }
    case "$key" in
      workers|secondmates)
        case "$value" in
          on) ;;
          off) if [ "$key" = workers ]; then WORKERS_ON=0; else SECONDMATES_ON=0; fi ;;
          *) settings_bad "$key=$value is not on or off" "$key" ;;
        esac
        ;;
      worker_wait_secs|worker_until_secs|secondmate_idle_secs)
        case "$value" in
          ''|*[!0-9]*|0) settings_bad "$key=$value is not a positive whole number of seconds" "$key"; continue ;;
        esac
        [ "${#value}" -le 9 ] || { settings_bad "$key=$value is too large" "$key"; continue; }
        case "$key" in
          worker_wait_secs) WORKER_WAIT_SECS=$value ;;
          worker_until_secs) WORKER_UNTIL_SECS=$value ;;
          secondmate_idle_secs) SECONDMATE_IDLE_SECS=$value ;;
        esac
        ;;
      secondmate_exempt)
        task_id_ok "$value" || { settings_bad "secondmate_exempt=$value is not one task id" secondmate_exempt; continue; }
        SECONDMATE_EXEMPT="$SECONDMATE_EXEMPT $value"
        ;;
      *) settings_bad "unknown key '$key'" all ;;
    esac
  done < "$f"
}
settings_bad() {  # <message> <workers|secondmates|worker_*|secondmate_*|all>
  case "$2" in
    workers|worker_*) WORKERS_ON=0 ;;
    secondmate_exempt) SECONDMATES_ON=0 SECONDMATE_EXEMPT_ERROR=1 ;;
    secondmates|secondmate_*) SECONDMATES_ON=0 ;;
    *) WORKERS_ON=0 SECONDMATES_ON=0 SECONDMATE_EXEMPT_ERROR=1 ;;
  esac
  SETTINGS_ERROR="${SETTINGS_ERROR:+$SETTINGS_ERROR; }config/idle-exit: $1"
}

sm_is_exempt() {  # <id>
  case " $SECONDMATE_EXEMPT " in
    *" $1 "*) return 0 ;;
  esac
  return 1
}

# --- shared reads ------------------------------------------------------------

meta_of() { printf '%s/%s.meta' "$STATE" "$1"; }

backend_ok() {  # <meta>
  local backend
  backend=$(fm_backend_of_meta "$1")
  fm_control_backend_state_verified "$backend" \
    && fm_control_backend_exit_supported "$backend" \
    && fm_control_backend_relaunch_supported "$backend"
}

agent_state_of() {  # <id>
  local meta backend target
  meta=$(meta_of "$1")
  backend=$(fm_backend_of_meta "$meta")
  target=$(fm_backend_target_of_meta "$meta")
  [ -n "$target" ] || target=$(fm_meta_get "$meta" window)
  [ -n "$target" ] || { printf 'unreadable\n'; return 0; }
  fm_backend_agent_state "$backend" "$target" 2>/dev/null || printf 'unreadable\n'
}

agent_idle() {  # <id>
  local verdict
  verdict=$(fm_busy_classify_meta "$(meta_of "$1")" "$1" "$STATE" 2>/dev/null || true)
  case "$verdict" in idle\ *|idle) return 0 ;; esac
  return 1
}

# The pids an endpoint's process view names as its terminal's root: the pane
# shell on tmux and Herdr, the foreground chain on Rex. Any other backend, or
# an unreadable view, prints nothing.
tree_roots_meta() {  # <meta>
  local meta=$1 backend target
  backend=$(fm_backend_of_meta "$meta")
  target=$(fm_backend_target_of_meta "$meta")
  [ -n "$target" ] || target=$(fm_meta_get "$meta" window)
  [ -n "$target" ] || return 1
  fm_backend_source "$backend" >/dev/null 2>&1 || return 1
  case "$backend" in
    tmux) tmux display-message -p -t "$target" '#{pane_pid}' 2>/dev/null ;;
    herdr)
      fm_backend_herdr_parse_target "$target" || return 1
      fm_backend_herdr_cli "$FM_BACKEND_HERDR_SESSION" pane process-info --pane "$FM_BACKEND_HERDR_PANE" 2>/dev/null \
        | jq -r --arg pane "$FM_BACKEND_HERDR_PANE" '
            .result | select(.type == "pane_process_info" and .process_info.pane_id == $pane)
            | .process_info.shell_pid | select(type == "number" and . > 1) | floor' 2>/dev/null
      ;;
    rex) fm_backend_rex_live_pids "$target" 2>/dev/null | jq -r '.[]' 2>/dev/null ;;
    *) return 1 ;;
  esac | grep -E '^[0-9]+$'
}

tree_roots() {  # <id>
  tree_roots_meta "$(meta_of "$1")"
}

canonical_dir() {  # <dir>
  ( cd -P -- "$1" 2>/dev/null && pwd -P )
}

canonical_file() {  # <file>
  local dir
  dir=$(canonical_dir "$(dirname -- "$1")") || return 1
  printf '%s/%s\n' "$dir" "$(basename -- "$1")"
}

paths_same_dir() {  # <a> <b>
  local ca cb
  [ -n "$1" ] && [ -n "$2" ] || return 1
  [ "$1" != "$2" ] || return 0
  ca=$(canonical_dir "$1") && cb=$(canonical_dir "$2") && [ "$ca" = "$cb" ]
}

paths_same_file() {  # <a> <b>
  local ca cb
  [ -n "$1" ] && [ -n "$2" ] || return 1
  [ "$1" != "$2" ] || return 0
  ca=$(canonical_file "$1") && cb=$(canonical_file "$2") && [ "$ca" = "$cb" ]
}

pid_identity_norm() {  # <pid>
  local ident
  ident=$(fm_pid_identity "$1" 2>/dev/null) || return 1
  [ -n "$ident" ] || return 1
  printf '%s\n' "$ident" | tr '\t\n' '  ' | sed 's/ *$//'
}

pid_matches_identity() {  # <pid> <expected-identity> [norm=0|1]
  local pid=$1 expected=$2 norm=${3:-0} current
  case "$pid" in ''|*[!0-9]*|0) return 1 ;; esac
  [ -n "$expected" ] || return 1
  fm_pid_alive "$pid" || return 1
  if [ "$norm" = 1 ]; then
    current=$(pid_identity_norm "$pid") || return 1
  else
    current=$(fm_pid_identity "$pid" 2>/dev/null) || return 1
  fi
  [ -n "$current" ] && [ "$current" = "$expected" ]
}

# Print the live watcher pid verified by <home>/state/.watch.lock, or fail.
sm_home_watcher_pid() {  # <home>
  local home=$1 lockdir pid lock_home lock_path lock_id
  lockdir="$home/state/.watch.lock"
  [ -d "$lockdir" ] || return 1
  pid=$(cat "$lockdir/pid" 2>/dev/null || true)
  lock_home=$(cat "$lockdir/fm-home" 2>/dev/null || true)
  lock_path=$(cat "$lockdir/watcher-path" 2>/dev/null || true)
  lock_id=$(cat "$lockdir/pid-identity" 2>/dev/null || true)
  paths_same_dir "$lock_home" "$home" || return 1
  if ! paths_same_file "$lock_path" "$home/bin/fm-watch.sh" \
    && ! paths_same_file "$lock_path" "$SCRIPT_DIR/fm-watch.sh" \
    && ! paths_same_file "$lock_path" "$FM_ROOT/bin/fm-watch.sh"; then
    return 1
  fi
  pid_matches_identity "$pid" "$lock_id" 0 || return 1
  printf '%s\n' "$pid"
}

# Succeeds when <home>'s supervision host is actively running a headless engine
# turn right now (so the mate is busy, never idle).
sm_supervision_host_busy() {  # <home>
  local s="$1/state" pid ident role host_alive=0
  if [ -f "$s/.supervision-host.engine-pid" ]; then
    pid='' ident=''
    IFS="$(printf '\t')" read -r pid ident < "$s/.supervision-host.engine-pid" || true
    if pid_matches_identity "$pid" "$ident" 1; then
      return 0
    fi
  fi
  if [ -f "$s/.supervision-host-turn" ] && [ -f "$s/.supervision-host" ]; then
    while IFS="$(printf '\t')" read -r role pid ident; do
      [ "$role" = host ] || continue
      if pid_matches_identity "$pid" "$ident" 1; then
        host_alive=1
        break
      fi
    done < "$s/.supervision-host"
    [ "$host_alive" = 1 ] && return 0
  fi
  return 1
}

# Print space-separated live pids belonging to <home>'s own supervision stack,
# each proven strictly by its recorded OS process identity (fm_pid_identity).
sm_supervision_pids() {  # <home>
  local home=$1 s="$1/state" pids='' pid role ident
  if pid=$(sm_home_watcher_pid "$home"); then
    pids="$pids $pid"
  fi
  if [ -f "$s/.supervision-host" ]; then
    while IFS="$(printf '\t')" read -r role pid ident; do
      case "$role" in host|arm) ;; *) continue ;; esac
      if pid_matches_identity "$pid" "$ident" 1; then
        pids="$pids $pid"
      fi
    done < "$s/.supervision-host"
  fi
  if [ -f "$s/.supervision-host-left" ]; then
    pid='' ident=''
    IFS="$(printf '\t')" read -r pid ident < "$s/.supervision-host-left" || true
    if pid_matches_identity "$pid" "$ident" 1; then
      pids="$pids $pid"
    fi
  fi
  if [ -f "$s/.supervision-handoff-owner" ]; then
    pid='' ident=''
    IFS="$(printf '\t')" read -r pid ident < "$s/.supervision-handoff-owner" || true
    if pid_matches_identity "$pid" "$ident" 0 || pid_matches_identity "$pid" "$ident" 1; then
      pids="$pids $pid"
    fi
  fi
  if fm_autoarm_ledger_read "$s" >/dev/null 2>&1 \
    && [ "${FM_AUTOARM_OUTCOME:-}" = arming ] \
    && pid_matches_identity "${FM_AUTOARM_OWNER:-}" "${FM_AUTOARM_IDENTITY:-}" 0; then
    pids="$pids $FM_AUTOARM_OWNER"
  fi
  if [ -f "$s/.codex-park.json" ] && command -v jq >/dev/null 2>&1; then
    pid=$(jq -r '.pid // empty' "$s/.codex-park.json" 2>/dev/null || true)
    ident=$(jq -r '.identity // empty' "$s/.codex-park.json" 2>/dev/null || true)
    if pid_matches_identity "$pid" "$ident" 0; then
      pids="$pids $pid"
    fi
  fi
  printf '%s\n' "$pids"
}

# Succeeds only when nothing is running under the agent that it did not start
# with its session (header "Idle means"); prints the reason and returns 1
# otherwise, including whenever the tree cannot be read or classified. When
# <sup-home> is passed (for a secondmate), that home's own identity-verified
# supervision watcher/helpers, their descendants, and their exact ancestor chain
# up to the agent are excluded from busy work while no engine turn is running.
agent_tree_quiet_meta() {  # <meta> [sup-home]
  local meta=$1 sup_home=${2:-} out
  if [ -n "$sup_home" ] && sm_supervision_host_busy "$sup_home"; then
    echo "its supervision host is running a turn"
    return 1
  fi
  out=$(agent_tree_running_meta "$meta" "$sup_home") || { printf '%s\n' "$out"; return 1; }
  [ -z "$out" ] || { echo "something it started is still running under its agent (${out%%$'\n'*})"; return 1; }
}

# Prints one `<pid> <command name>` line per live process under the agent that
# it did not start with its session, and nothing when there is none. Returns 2
# with the reason instead when the tree cannot be read or classified.
agent_tree_running_meta() {  # <meta> [sup-home] [more-supervision-pids]
  local meta=$1 sup_home=${2:-} roots members pid age comm args argv0 amax=-1 agents='' sup_pids=''
  roots=$(tree_roots_meta "$meta" 2>/dev/null | tr '\n' ' ') || roots=
  case "$roots" in *[0-9]*) ;; *) echo "its process tree could not be read"; return 2 ;; esac
  members=$(LC_ALL=C ps -axo pid=,ppid=,etime=,stat=,comm= 2>/dev/null | awk -v roots="$roots" '
    function secs(e,  d, p, n, i, s) {
      d = 0
      if (index(e, "-")) { split(e, p, "-"); d = p[1]; e = p[2] }
      n = split(e, p, ":"); s = 0
      for (i = 1; i <= n; i++) s = s * 60 + p[i]
      return d * 86400 + s
    }
    BEGIN { n = split(roots, r, " "); for (i = 1; i <= n; i++) want[r[i]] = 1 }
    {
      pid[NR] = $1; ppid[NR] = $2; age[NR] = secs($3); stat[NR] = $4
      c = $0
      sub(/^[ \t]*[0-9]+[ \t]+[0-9]+[ \t]+[^ \t]+[ \t]+[^ \t]+[ \t]+/, "", c)
      comm[NR] = c
    }
    END {
      changed = 1
      while (changed) {
        changed = 0
        for (i = 1; i <= NR; i++) if ((ppid[i] in want) && !(pid[i] in want)) { want[pid[i]] = 1; changed = 1 }
      }
      for (i = 1; i <= NR; i++) if (pid[i] in want) printf "%s\t%s\t%s\t%s\t%s\n", pid[i], ppid[i], age[i], stat[i], comm[i]
    }' || true)
  [ -n "$members" ] || { echo "its process tree could not be read"; return 2; }
  while IFS=$'\t' read -r pid _ age _ comm; do
    [ -n "$pid" ] || continue
    args=$(LC_ALL=C ps -p "$pid" -o args= 2>/dev/null) || continue
    args=${args#"${args%%[![:space:]]*}"}
    argv0=${args%%[[:space:]]*}
    [ "$(fm_agent_process_classify "${comm##*/}" "$argv0" "$args" "$pid")" = agent ] || continue
    agents="$agents $pid"
    [ "$age" -le "$amax" ] || amax=$age
  done <<EOF
$members
EOF
  [ -n "$agents" ] || { echo "no agent process was found in its terminal"; return 2; }
  if [ -n "$sup_home" ]; then
    sup_pids="$(sm_supervision_pids "$sup_home") ${3:-}"
  fi
  printf '%s\n' "$members" | awk -F'\t' -v agents="$agents" -v amax="$amax" -v grace="$HELPER_GRACE_SECS" -v sup_in="$sup_pids" '
    BEGIN {
      n = split(agents, a, " "); for (i = 1; i <= n; i++) if (a[i] != "") root[a[i]] = 1
      m = split(sup_in, s, " "); for (i = 1; i <= m; i++) if (s[i] != "") sup_seed[s[i]] = 1
    }
    { pid[NR] = $1; ppid[NR] = $2; age[NR] = $3; stat[NR] = $4; comm[NR] = $5; ppid_of[$1] = $2 }
    END {
      changed = 1
      for (i = 1; i <= NR; i++) if (ppid[i] in root) under[pid[i]] = 1
      while (changed) {
        changed = 0
        for (i = 1; i <= NR; i++) if ((ppid[i] in under) && !(pid[i] in under)) { under[pid[i]] = 1; changed = 1 }
      }
      # Identity-verified supervision helpers and their descendants (e.g.
      # fm-watch.sh and its poll sleep), plus only the exact ancestor chain
      # linking them up to the agent (without exempting unrelated siblings).
      for (i = 1; i <= NR; i++) {
        if ((pid[i] in under) && (pid[i] in sup_seed)) {
          sup_sub[pid[i]] = 1
          cur = ppid[i]
          steps = 0
          while ((cur in under) && !(cur in root) && steps < NR) {
            sup_anc[cur] = 1
            cur = ppid_of[cur]
            steps++
          }
        }
      }
      changed = 1
      while (changed) {
        changed = 0
        for (i = 1; i <= NR; i++) if ((ppid[i] in sup_sub) && !(pid[i] in sup_sub)) { sup_sub[pid[i]] = 1; changed = 1 }
      }
      for (i = 1; i <= NR; i++)
        if ((pid[i] in under) && !(pid[i] in sup_sub) && !(pid[i] in sup_anc) && stat[i] !~ /^Z/ && age[i] + grace < amax) {
          printf "%s %s\n", pid[i], comm[i]
        }
    }'
}

agent_tree_quiet() {  # <id>
  local meta sup_home=''
  meta=$(meta_of "$1")
  if [ "$(fm_meta_get "$meta" kind)" = secondmate ]; then
    sup_home=$(sm_home "$1")
  fi
  agent_tree_quiet_meta "$meta" "$sup_home"
}

# The harness answered the stop with its background-work exit picker: close it
# with Escape, never Enter, so the agent keeps running its job.
dismiss_exit_picker() {  # <id>
  local meta backend target screen
  meta=$(meta_of "$1")
  backend=$(fm_backend_of_meta "$meta")
  target=$(fm_backend_target_of_meta "$meta")
  [ -n "$target" ] || target=$(fm_meta_get "$meta" window)
  fm_backend_source "$backend" >/dev/null 2>&1 || return 0
  screen=$(fm_backend_visible_capture "$backend" "$target" "fm-$1" 2>/dev/null) || return 0
  fm_composer_blocking_dialog "$screen" >/dev/null || return 0
  fm_backend_send_key "$backend" "$target" Escape "fm-$1" >/dev/null 2>&1 || true
}

inbox_pending() {  # <id>
  fm_task_inbox_has_waking_pending "$STATE" "$1"
}

# An agent that is alive, exactly idle, has nothing waiting in its inbox, and
# has nothing running under it; prints the refusal and returns 1 otherwise.
agent_quiet() {  # <id>
  local state
  inbox_pending "$1" && { echo "an instruction is waiting in its inbox"; return 1; }
  state=$(agent_state_of "$1")
  [ "$state" = alive ] || { echo "its agent reads $state, not alive"; return 1; }
  agent_idle "$1" || { echo "its agent is not idle"; return 1; }
  agent_tree_quiet "$1" || return 1
}

newest_handled_mtime() {  # <id>
  local rec m newest=0
  for rec in "$STATE/$1.inbox/handled"/*.msg; do
    [ -e "$rec" ] || continue
    m=$(file_mtime "$rec")
    case "$m" in ''|*[!0-9]*) continue ;; esac
    [ "$m" -le "$newest" ] || newest=$m
  done
  printf '%s\n' "$newest"
}

# --- worker waits --------------------------------------------------------------

# Sets WAIT_KIND (held|decision|paused), WAIT_LINE, WAIT_AGE, WAIT_UNTIL
# (epoch, paused only), and WAIT_WOKE (1 when the lane was relaunched after the
# wait was declared, so WAIT_AGE counts from that relaunch) for a worker in a
# declared wait of a qualifying kind; returns 1 when it is in none. The age is
# not checked here.
worker_wait() {  # <id>
  local id=$1 f line verb now file_age mtime woke at
  f="$STATE/$id.status"
  WAIT_KIND='' WAIT_LINE='' WAIT_AGE=0 WAIT_UNTIL='' WAIT_WOKE=0
  [ -f "$f" ] || return 1
  line=$(status_declared_wait_line "$f")
  if [ -n "$line" ] && status_is_captain_held "$line"; then
    WAIT_KIND=held
  elif [ -n "$line" ] && WAIT_UNTIL=$(status_paused_until "$line"); then
    WAIT_KIND=paused
  elif verb=$(status_worker_wait_verb "$f") && [ "$verb" = needs-decision ]; then
    WAIT_KIND=decision
    line=$(last_status_line "$f")
  else
    WAIT_UNTIL=''
    return 1
  fi
  WAIT_LINE=$line
  now=$(date +%s)
  mtime=$(file_mtime "$f")
  case "$mtime" in ''|*[!0-9]*) mtime=$now ;; esac
  file_age=$(( now - mtime ))
  WAIT_AGE=$file_age
  if at=$(status_line_at_epoch "$line") && [ "$at" -le "$now" ]; then
    WAIT_AGE=$(( now - at ))
  fi
  if woke=$(read_epoch "$(woke_path "$id")") && [ "$woke" -le "$now" ] \
    && [ $(( now - woke )) -le "$WAIT_AGE" ]; then
    WAIT_AGE=$(( now - woke ))
    WAIT_WOKE=1
  fi
  return 0
}

# Succeeds when the worker's current wait is long enough to stop it (header
# "Worker waits").
worker_wait_long() {
  local now
  case "$WAIT_KIND" in
    held|decision) [ "$WAIT_AGE" -ge "$WORKER_WAIT_SECS" ] ;;
    paused)
      [ "$WAIT_WOKE" = 0 ] || return 1
      now=$(date +%s)
      [ $(( WAIT_UNTIL - now )) -gt "$WORKER_UNTIL_SECS" ]
      ;;
    *) return 1 ;;
  esac
}

# Every condition for stopping a worker; prints the first refusal.
worker_preflight() {  # <id>
  local id=$1 meta kind wt crew
  meta=$(meta_of "$id")
  [ -f "$meta" ] || { echo "no task record"; return 1; }
  kind=$(fm_meta_get "$meta" kind)
  case "${kind:-ship}" in ship|scout) ;; *) echo "kind $kind is not a worker"; return 1 ;; esac
  [ -z "$(fm_meta_get "$meta" remote_host)" ] || { echo "it runs on another host"; return 1; }
  backend_ok "$meta" || { echo "its backend cannot prove a stop and relaunch"; return 1; }
  [ -f "$DATA/$id/brief.md" ] || { echo "it has no instructions on disk to relaunch from"; return 1; }
  wt=$(fm_meta_get "$meta" worktree)
  [ -n "$wt" ] && [ -d "$wt" ] || { echo "its local copy is missing"; return 1; }
  record_exists "$id" && { echo "it is already stopped"; return 1; }
  park_record_exists "$id" && { echo "review-park already owns it"; return 1; }
  worker_wait "$id" || { echo "it is not in a qualifying declared wait"; return 1; }
  worker_wait_long || { echo "its $WAIT_KIND wait is not long enough"; return 1; }
  agent_quiet "$id" || return 1
  crew=$(FM_HOME=$FM_HOME FM_STATE_OVERRIDE=$STATE fm_run_timed 60 "$CREW_STATE_BIN" "$id" 2>/dev/null | head -1 || true)
  case "$crew" in
    'state: paused '*|'state: parked '*|'state: blocked '*) ;;
    *) echo "its current state is not a wait (${crew:-unreadable})"; return 1 ;;
  esac
}

# --- secondmates -----------------------------------------------------------------

sm_home() {  # <id>
  local meta home
  meta=$(meta_of "$1")
  home=$(fm_meta_get "$meta" home)
  [ -n "$home" ] || home=$(fm_meta_get "$meta" worktree)
  printf '%s\n' "$home"
}

# Succeeds when <status-file>'s current qualifying worker wait still equals
# <expected-line> (the same three wait shapes worker_wait recognizes).
sm_child_wait_matches() {  # <status-file> <expected-line>
  local f=$1 expected=$2 line verb
  [ -f "$f" ] || return 1
  line=$(status_declared_wait_line "$f")
  if [ -n "$line" ] && status_is_captain_held "$line"; then
    :
  elif [ -n "$line" ] && status_paused_until "$line" >/dev/null; then
    :
  elif verb=$(status_worker_wait_verb "$f") && [ "$verb" = needs-decision ]; then
    line=$(last_status_line "$f")
  else
    return 1
  fi
  [ "$line" = "$expected" ]
}

# Succeeds when child task <cid> in secondmate home <home> is provably parked
# (review-parked, idle-exited with its wait still holding, captain-held,
# externally paused before any until time, or finished-parked / PR ready
# awaiting merge with no open decisions, and not actively running). Prints the
# active reason and returns 1 otherwise (fail closed).
sm_child_parked() {  # <home> <cid>
  local home=$1 cid=$2 cstate cconfig meta kind rec until now wait_rec status_f
  local decl_wait last_line verb open_dec busy target backend astate crew why
  cstate="$home/state"
  cconfig="$home/config"
  meta="$cstate/$cid.meta"
  task_id_ok "$cid" || { echo "invalid child task id"; return 1; }
  [ -f "$meta" ] || { echo "missing child metadata for $cid"; return 1; }
  kind=$(fm_meta_get "$meta" kind)
  case "${kind:-ship}" in
    ship|scout) ;;
    *) echo "child $cid kind $kind is not a worker"; return 1 ;;
  esac
  [ -z "$(fm_meta_get "$meta" remote_host)" ] || { echo "child $cid runs remotely"; return 1; }
  if fm_task_inbox_has_waking_pending "$cstate" "$cid"; then
    echo "child $cid has an unread instruction"
    return 1
  fi
  if [ -e "$cstate/$cid.review-park-land" ] || [ -L "$cstate/$cid.review-park-land" ]; then
    echo "child $cid has a pending merge cleanup"
    return 1
  fi
  now=$(date +%s)
  rec="$cstate/$cid.review-park"
  if [ -e "$rec" ] || [ -L "$rec" ]; then
    [ -f "$rec" ] || { echo "child $cid has an unreadable review-park record"; return 1; }
    [ -z "$(fm_meta_get "$rec" pending)" ] || { echo "child $cid is still parking on review"; return 1; }
    [ -z "$(fm_meta_get "$rec" resume_error)" ] || { echo "child $cid failed to resume from review-park"; return 1; }
    return 0
  fi
  rec="$cstate/$cid.idle-exit"
  if [ -e "$rec" ] || [ -L "$rec" ]; then
    [ -f "$rec" ] || { echo "child $cid has an unreadable idle-exit record"; return 1; }
    [ -z "$(fm_meta_get "$rec" pending)" ] || { echo "child $cid is still stopping while idle"; return 1; }
    [ -z "$(fm_meta_get "$rec" relaunch_error)" ] || { echo "child $cid failed to relaunch from idle-exit"; return 1; }
    until=$(fm_meta_get "$rec" until)
    case "$until" in
      ''|*[!0-9]*) ;;
      *) [ "$now" -lt "$until" ] || { echo "child $cid idle-exit wait time arrived"; return 1; } ;;
    esac
    wait_rec=$(fm_meta_get "$rec" wait)
    if [ -n "$wait_rec" ] && ! sm_child_wait_matches "$cstate/$cid.status" "$wait_rec"; then
      echo "child $cid declared wait changed or cleared"
      return 1
    fi
    return 0
  fi
  status_f="$cstate/$cid.status"
  [ -f "$status_f" ] || { echo "child $cid has no status record"; return 1; }
  decl_wait=$(status_declared_wait_line "$status_f")
  if [ -n "$decl_wait" ] && status_is_captain_held "$decl_wait"; then
    :
  elif [ -n "$decl_wait" ] && status_is_paused "$decl_wait"; then
    if status_is_job_wait "$decl_wait"; then
      echo "child $cid is waiting on its own running job"
      return 1
    fi
    if ! until=$(status_paused_until "$decl_wait"); then
      echo "child $cid is paused with no until time to wake on"
      return 1
    fi
    if [ "$now" -ge "$until" ]; then
      echo "child $cid dated pause time arrived"
      return 1
    fi
  else
    last_line=$(last_status_line "$status_f")
    verb=$(status_line_verb "$last_line")
    if [ "$verb" = "done" ]; then
      open_dec=$(status_open_decisions "$status_f")
      [ -z "$open_dec" ] || { echo "child $cid has an open decision or blocker"; return 1; }
    else
      echo "child $cid status is ${verb:-unrecognized}"
      return 1
    fi
  fi
  busy=$(fm_busy_classify_meta "$meta" "$cid" "$cstate" 2>/dev/null || true)
  case "$busy" in
    busy\ *|busy) echo "child $cid agent is busy"; return 1 ;;
  esac
  crew=$(FM_HOME="$home" FM_STATE_OVERRIDE="$cstate" FM_CONFIG_OVERRIDE="$cconfig" \
    FM_CREW_STATE_NO_FORGE=1 fm_run_timed 15 "$CREW_STATE_BIN" "$cid" 2>/dev/null | head -1 || true)
  case "$crew" in
    'state: working '*) echo "child $cid is working ($crew)"; return 1 ;;
    'state: blocked '*) echo "child $cid is blocked ($crew)"; return 1 ;;
    'state: failed '*) echo "child $cid failed ($crew)"; return 1 ;;
    'state: parked · source: run-step'*)
      if [ -z "$decl_wait" ] || ! status_is_captain_held "$decl_wait"; then
        echo "child $cid is parked at a pipeline gate"
        return 1
      fi
      ;;
  esac
  backend=$(fm_backend_of_meta "$meta")
  target=$(fm_backend_target_of_meta "$meta")
  [ -n "$target" ] || target=$(fm_meta_get "$meta" window)
  if [ -n "$target" ]; then
    astate=$(fm_backend_agent_state "$backend" "$target" 2>/dev/null || printf 'unreadable')
    case "$astate" in
      dead|missing) ;;
      alive)
        case "$busy" in
          idle\ *|idle)
            if ! why=$(agent_tree_quiet_meta "$meta"); then
              echo "child $cid: $why"
              return 1
            fi
            ;;
          'unknown codex-unverified')
            case "$crew" in
              'state: done '*|'state: paused '*) ;;
              *) echo "child $cid live agent state is unverified"; return 1 ;;
            esac
            ;;
          *) echo "child $cid has a live agent whose state is ${busy:-unknown}"; return 1 ;;
        esac
        ;;
      *)
        case "$busy" in
          idle\ *|idle) ;;
          *) echo "child $cid endpoint reads $astate"; return 1 ;;
        esac
        ;;
    esac
  fi
  return 0
}

# Firstmate's own standing home observer shims that a sleeping secondmate may
# pause until it wakes. Any other state/*.check.sh that is not a validated PR
# poll is a custom per-task check and keeps the mate awake.
sm_standing_observer_check() {  # <check-basename>
  case "$1" in
    contributions.check.sh|pr-health.check.sh|pr-follow.check.sh|startup-growth.check.sh|mail.check.sh|x-watch.check.sh)
      return 0
      ;;
  esac
  return 1
}

# Succeeds (printing the reason) when <home> has a custom check script other
# than a validated PR poll or a standing home observer: nothing runs it while
# the mate sleeps.
sm_unwatched_check() {  # <home>
  local home=$1 c base cid
  for c in "$home/state"/*.check.sh; do
    [ -e "$c" ] || [ -L "$c" ] || continue
    base=${c##*/}
    sm_standing_observer_check "$base" && continue
    cid=${base%.check.sh}
    fm_pr_poll_snapshot_capture "$home/state" "$cid" "$SCRIPT_DIR/fm-pr-poll.sh" >/dev/null 2>&1 && continue
    printf 'check %s would not run while it sleeps\n' "$base"
    return 0
  done
  return 1
}

# Succeeds (printing the reason) when <home> holds a wait a sleeping mate could
# not observe, or any child in <home>/state is active or non-parked; returns 2
# when the tick's $DEADLINE passes before every child was read.
sm_has_active_child() {  # <home>
  local home=$1 m cid why
  sm_unwatched_check "$home" && return 0
  for m in "$home/state"/*.meta; do
    [ -e "$m" ] || [ -L "$m" ] || continue
    cid=${m##*/}
    cid=${cid%.meta}
    [ -z "$DEADLINE" ] || [ "$(date +%s)" -lt "$DEADLINE" ] || return 2
    if ! why=$(sm_child_parked "$home" "$cid"); then
      printf '%s\n' "$why"
      return 0
    fi
  done
  return 1
}

# Read-only forge check for one parked child of a sleeping secondmate: its
# validated PR poll, then bin/fm-park.sh's own trigger rule, without mutating
# the secondmate's home. Prints the wake trigger when the wait cleared.
sm_child_forge_trigger() {  # <home> <cid>
  local home=$1 cid=$2 cstate="$1/state" cconfig="$1/config" out degraded_id
  if [ -e "$cstate/$cid.check.sh" ] \
    && fm_pr_poll_snapshot_capture "$cstate" "$cid" "$SCRIPT_DIR/fm-pr-poll.sh" >/dev/null 2>&1; then
    out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$cstate" FM_CONFIG_OVERRIDE="$cconfig" \
      fm_run_timed 15 "$PR_POLL_BIN" --validated \
      "$FM_PR_POLL_SNAPSHOT_PROVIDER" "$FM_PR_POLL_SNAPSHOT_URL" \
      "$FM_PR_POLL_SNAPSHOT_HOST" "$FM_PR_POLL_SNAPSHOT_PATH" \
      "$FM_PR_POLL_SNAPSHOT_NUMBER" 2>/dev/null | head -1 || true)
    if [ "$out" = merged ]; then
      printf 'parked lane %s PR merged (%s)\n' "$cid" "$FM_PR_POLL_SNAPSHOT_URL"
      return 0
    fi
    if [ -e "$cconfig/pr-degraded-watch" ] && [ "${out%% *}" = degraded ]; then
      degraded_id=${out#'degraded '}
      degraded_id=${degraded_id%% *}
      if fm_pr_poll_degraded_identity_valid "$degraded_id"; then
        if [ "$degraded_id" = train=dropped ]; then
          if fm_pr_poll_degraded_already_notified "$cstate" "$cid" \
            "$FM_PR_POLL_SNAPSHOT_PROVIDER" "$FM_PR_POLL_SNAPSHOT_HOST" \
            "$FM_PR_POLL_SNAPSHOT_PATH" "$FM_PR_POLL_SNAPSHOT_NUMBER" train=on; then
            printf 'parked lane %s PR degraded (%s)\n' "$cid" "$FM_PR_POLL_SNAPSHOT_URL"
            return 0
          fi
        elif ! fm_pr_poll_degraded_already_notified "$cstate" "$cid" \
          "$FM_PR_POLL_SNAPSHOT_PROVIDER" "$FM_PR_POLL_SNAPSHOT_HOST" \
          "$FM_PR_POLL_SNAPSHOT_PATH" "$FM_PR_POLL_SNAPSHOT_NUMBER" "$degraded_id"; then
          printf 'parked lane %s PR degraded (%s)\n' "$cid" "$FM_PR_POLL_SNAPSHOT_URL"
          return 0
        fi
      fi
    fi
  fi
  if [ -e "$cstate/$cid.review-park" ] || [ -n "$(fm_meta_get "$cstate/$cid.meta" pr)" ]; then
    out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$cstate" FM_CONFIG_OVERRIDE="$cconfig" \
      fm_run_timed 15 "$PARK_BIN" triggers "$cid" 2>/dev/null | head -1 || true)
    [ -z "$out" ] || printf 'parked lane %s: %s\n' "$cid" "${out#trigger: }"
  fi
}

# Prints the trigger when child <cid> of sleeping mate <id> stopped being parked
# or its wait cleared on the forge.
sm_lane_trigger() {  # <id> <cid>
  local home why
  home=$(sm_home "$1")
  if ! why=$(sm_child_parked "$home" "$2"); then
    printf 'its home has active work (%s)\n' "$why"
    return 0
  fi
  sm_child_forge_trigger "$home" "$2"
}

sm_reply_open() {  # <id>
  local rec phase
  for rec in "$STATE/pending-replies"/*; do
    [ -f "$rec" ] || continue
    [ "$(fm_meta_get "$rec" task_id)" = "$1" ] || continue
    phase=$(fm_meta_get "$rec" phase)
    [ "$phase" = resolved ] || return 0
  done
  return 1
}

# Every condition for a secondmate to have no active work right now; prints the
# first reason it has some (or cannot be stopped), or returns 2 when the tick's
# budget ran out before its child lanes were all read.
sm_preflight() {  # <id>
  local id=$1 meta home why rc=0
  meta=$(meta_of "$id")
  [ -f "$meta" ] || { echo "no task record"; return 1; }
  [ "$(fm_meta_get "$meta" kind)" = secondmate ] || { echo "not a secondmate"; return 1; }
  [ "$SECONDMATE_EXEMPT_ERROR" = 0 ] || { echo "config/idle-exit secondmate_exempt is malformed"; return 1; }
  ! sm_is_exempt "$id" || { echo "it is exempt from idle exit (config/idle-exit)"; return 1; }
  [ -z "$(fm_meta_get "$meta" remote_host)" ] || { echo "it runs on another host"; return 1; }
  backend_ok "$meta" || { echo "its backend cannot prove a stop and relaunch"; return 1; }
  record_exists "$id" && { echo "it is already stopped"; return 1; }
  home=$(sm_home "$id")
  [ -n "$home" ] && [ -d "$home/state" ] || { echo "its home state is unreadable"; return 1; }
  [ "$(cat "$home/.fm-secondmate-home" 2>/dev/null || true)" = "$id" ] || { echo "its home is not marked as its own"; return 1; }
  [ ! -s "$home/state/.wake-queue" ] || { echo "its home has a queued notification"; return 1; }
  sm_reply_open "$id" && { echo "it owes a reply"; return 1; }
  agent_quiet "$id" || return 1
  why=$(sm_has_active_child "$home") || rc=$?
  case "$rc" in
    0) echo "it has work under way ($why)"; return 1 ;;
    2) return 2 ;;
  esac
}

# Seconds the mate has had no work, from the latest of its first idle
# observation, its status file's last change, its newest handled message, and
# its last relaunch.
sm_idle_age() {  # <id>
  local id=$1 now latest v
  now=$(date +%s)
  latest=$(read_epoch "$(since_path "$id")") || latest=$now
  v=$(file_mtime "$STATE/$id.status")
  case "$v" in ''|*[!0-9]*) ;; *) [ "$v" -le "$latest" ] || latest=$v ;; esac
  v=$(newest_handled_mtime "$id")
  [ "$v" -le "$latest" ] || latest=$v
  if v=$(read_epoch "$(woke_path "$id")"); then [ "$v" -le "$latest" ] || latest=$v; fi
  [ "$latest" -le "$now" ] || latest=$now
  printf '%s\n' $(( now - latest ))
}

# --- exit --------------------------------------------------------------------------

cmd_exit() {
  local id=${1-} kind meta why meta_lock live_lock='' out rc=0 now started
  task_id_ok "$id" || die "usage: fm-idle-exit.sh exit <task-id>" 2
  settings_load
  meta=$(meta_of "$id")
  [ -f "$meta" ] || die "no task record for $id" 3
  kind=$(fm_meta_get "$meta" kind)
  lock_try "$(lane_lock "$id")" || die "another idle-exit action holds $id" 3
  if [ "$kind" = secondmate ]; then
    started=$(date +%s)
    why=$(sm_preflight "$id") || die "not stopping $id: $why" 3
    [ "$(sm_idle_age "$id")" -ge "$SECONDMATE_IDLE_SECS" ] || die "not stopping $id: it has not been idle long enough" 3
    live_lock="$STATE/.secondmate-liveness-$id.lock"
    lock_try "$live_lock" || die "not stopping $id: a liveness check holds it" 3
  else
    why=$(worker_preflight "$id") || die "not stopping $id: $why" 3
  fi
  # bin/fm-send.sh writes a steer under the task's meta lock and looks for the
  # record only after releasing it, and bin/fm-park.sh checks for an idle-exit
  # record and writes state/<id>.review-park under that same lock, so the last
  # review-park check, quiet check, and pending record are made under that lock:
  # a steer or review-park recorded first refuses the stop, and one recorded
  # afterwards finds this record. The lock is released before the stop because
  # bin/fm-control.sh takes it too.
  meta_lock=$(fm_meta_lock_path "$(meta_of "$id")") || die "not stopping $id: its task metadata lock could not be resolved" 3
  fm_task_inbox_lock_acquire "$meta_lock" || die "not stopping $id: its task metadata could not be locked" 3
  if park_record_exists "$id"; then
    fm_lock_release "$meta_lock" || true
    die "not stopping $id: review-park already owns it" 3
  fi
  if ! why=$(agent_quiet "$id"); then
    fm_lock_release "$meta_lock" || true
    die "not stopping $id: $why" 3
  fi
  now=$(date +%s)
  local -a fields=("exited_at=$now")
  if [ "$kind" = secondmate ]; then
    fields=("kind=secondmate" "exited_at=$started")
  elif worker_wait "$id"; then
    fields=("kind=worker" "${fields[@]}" "wait=$WAIT_LINE")
    [ -z "$WAIT_UNTIL" ] || fields+=("until=$WAIT_UNTIL")
  else
    fm_lock_release "$meta_lock" || true
    die "not stopping $id: its declared wait cleared" 3
  fi
  if ! record_write "$id" "${fields[@]}" "pending=1"; then
    fm_lock_release "$meta_lock" || true
    die "could not write the idle-exit record for $id"
  fi
  fm_lock_release "$meta_lock" || true
  out=$(FM_HOME=$FM_HOME fm_run_timed "$ACTION_SECS" "$CONTROL_BIN" "$id" exit 2>&1) || rc=$?
  if [ "$rc" -ne 0 ]; then
    if printf '%s\n' "$out" | grep -q 'Claude background-task exit picker'; then
      dismiss_exit_picker "$id"
      rm -f -- "$(record_path "$id")"
      die "not stopping $id: its harness reports background work still running" 3
    fi
    if [ "$(agent_state_of "$id")" = alive ]; then
      rm -f -- "$(record_path "$id")"
    fi
    die "could not stop $id: $(printf '%s\n' "$out" | tail -1)"
  fi
  record_write "$id" "${fields[@]}" || die "$id was stopped but its record could not be marked stopped; the next tick settles it"
  rm -f -- "$(since_path "$id")"
  printf 'stopped %s (%s) while idle\n' "$id" "${fields[0]#kind=}"
}

# --- wake --------------------------------------------------------------------------

worker_note() {  # <id> <trigger> <file>
  local wait
  wait=$(record_get "$1" wait)
  {
    printf 'Firstmate stopped the previous agent of this task to free memory while it waited on this declared wait:\n'
    printf '  %s\n' "${wait:-unknown}"
    printf 'You are a fresh agent relaunched in the same local copy on the same branch because %s.\n' "$2"
    printf 'Read your status file and inbox, then continue the task from that wait exactly as your instructions define.\n'
  } > "$3"
}

cmd_wake() {
  local id=${1-} trigger kind out rc=0 live_lock
  task_id_ok "$id" || die "usage: fm-idle-exit.sh wake <task-id> --trigger <text>" 2
  shift
  [ "${1-}" = --trigger ] && [ -n "${2-}" ] || die "usage: fm-idle-exit.sh wake <task-id> --trigger <text> [--detach]" 2
  trigger=$2
  record_exists "$id" || return 0
  if [ "${3-}" = --detach ]; then
    action_start "$id" wake --trigger "$trigger"
    return 0
  fi
  lock_wait "$(lane_lock "$id")" "$ACTION_SECS" || die "another idle-exit action still holds $id"
  record_exists "$id" || return 0
  if [ -n "$(record_get "$id" pending)" ]; then
    if [ "$(agent_state_of "$id")" = alive ]; then
      rm -f -- "$(record_path "$id")"
      return 0
    fi
    record_rewrite_without "$id" pending || die "could not settle the idle-exit record for $id"
  fi
  kind=$(record_get "$id" kind)
  if [ "$kind" = secondmate ]; then
    # Wait for any in-progress liveness check to finish, then release before
    # invoking fm-control.sh: fm-control.sh relaunch acquires this same lock
    # itself, and state/<id>.idle-exit remains in place until relaunch finishes
    # so any intervening liveness probe sees idle-exited and stands down.
    live_lock="$STATE/.secondmate-liveness-$id.lock"
    lock_wait "$live_lock" "$ACTION_SECS" || die "a liveness check still holds $id"
    lock_drop "$live_lock"
    out=$(FM_HOME=$FM_HOME fm_run_timed "$ACTION_SECS" "$CONTROL_BIN" "$id" relaunch 2>&1) || rc=$?
    # Either way the deliberate stop is over: on failure the liveness guarantee
    # relaunches the mate on its next tick.
    rm -f -- "$(record_path "$id")"
    if [ "$rc" -ne 0 ]; then
      die "relaunch of secondmate $id ($trigger) failed: $(printf '%s\n' "$out" | tail -1); the liveness check takes it over"
    fi
  else
    NOTE_TMP=$(mktemp "$STATE/.idle-exit-note.XXXXXX") || die "could not write the relaunch note for $id"
    worker_note "$id" "$trigger" "$NOTE_TMP"
    out=$(FM_HOME=$FM_HOME fm_run_timed "$ACTION_SECS" "$CONTROL_BIN" "$id" relaunch --note-file "$NOTE_TMP" 2>&1) || rc=$?
    if [ "$rc" -eq "$FM_PROJECT_CAPACITY_DEFER_EXIT" ]; then
      printf 'fm-idle-exit: relaunch of %s (%s) deferred: %s\n' "$id" "$trigger" "$(printf '%s\n' "$out" | tail -1)" >&2
      return "$rc"
    fi
    if [ "$rc" -ne 0 ]; then
      record_rewrite_without "$id" relaunch_error "relaunch_error=$(date +%s)" || true
      die "relaunch of $id ($trigger) failed: $(printf '%s\n' "$out" | tail -1); run fm-idle-exit.sh wake $id --trigger <why> once it is fixed"
    fi
    rm -f -- "$(record_path "$id")"
  fi
  date +%s > "$(woke_path "$id")" || true
  printf 'relaunched %s: %s\n' "$id" "$trigger"
}

# --- tick --------------------------------------------------------------------------

action_start() {  # <id> <verb> <args...>
  if [ "${FM_IDLE_EXIT_INLINE:-0}" = 1 ]; then
    "$SCRIPT_DIR/fm-idle-exit.sh" run "$@" </dev/null >/dev/null 2>&1 || true
    return 0
  fi
  ( set -m 2>/dev/null || true
    nohup "$SCRIPT_DIR/fm-idle-exit.sh" run "$@" </dev/null >/dev/null 2>&1 & )
}

# Prints the trigger that should relaunch a recorded lane, or nothing.
recorded_trigger() {  # <id>
  local id=$1 home now until why exited f changed
  inbox_pending "$id" && { echo "an instruction arrived in its inbox"; return 0; }
  if [ "$(record_get "$id" kind)" = secondmate ]; then
    sm_is_exempt "$id" && { echo "it is exempt from idle exit"; return 0; }
    home=$(sm_home "$id")
    [ ! -s "$home/state/.wake-queue" ] || { echo "its home has a queued notification"; return 0; }
    if why=$(sm_unwatched_check "$home"); then
      echo "its home has active work ($why)"
      return 0
    fi
    exited=$(record_get "$id" exited_at)
    case "$exited" in ''|*[!0-9]*) return 0 ;; esac
    for f in "$home/state"/*.status; do
      [ -e "$f" ] || continue
      changed=$(file_mtime "$f")
      case "$changed" in ''|*[!0-9]*) continue ;; esac
      [ "$changed" -lt "$exited" ] || { f=${f##*/}; echo "child ${f%.status} reported since it stopped"; return 0; }
    done
    return 0
  fi
  until=$(record_get "$id" until)
  now=$(date +%s)
  case "$until" in
    ''|*[!0-9]*) ;;
    *) [ "$now" -lt "$until" ] || { echo "its declared wait time arrived"; return 0; } ;;
  esac
  if ! worker_wait "$id" || [ "$WAIT_LINE" != "$(record_get "$id" wait)" ]; then
    echo "its declared wait changed or cleared"
  fi
}

# A stopped secondmate has no supervision cycle to keep its Quarterdeck answer
# listener running, and an open idle one may have lost its cycle, so the tick
# does that instead. A failure is printed once and kept in the record until a
# later tick succeeds; an open secondmate has no record, so nothing is printed.
keep_listening() {  # <id> <home>
  local id=$1 home=$2 out
  [ -e "$home/config/quarterdeck" ] || return 0
  if out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    FM_DATA_OVERRIDE="$home/data" fm_run_timed 15 "$LISTEN_BIN" listen --start 2>&1 >/dev/null); then
    [ -z "$(record_get "$id" listen_error)" ] || record_rewrite_without "$id" listen_error || true
    return 0
  fi
  record_exists "$id" || return 0
  [ -z "$(record_get "$id" listen_error)" ] || return 0
  record_rewrite_without "$id" listen_error "listen_error=$(date +%s)" || true
  printf 'the closed home %s is not listening for Quarterdeck answers: %s\n' "$id" \
    "$(printf '%s\n' "${out:-no answer in time}" | tail -n 1)"
}

tick_recorded() {  # <id>
  local id=$1 state exited trigger home m
  lane_busy "$id" && return 0
  [ -f "$(meta_of "$id")" ] || { rm -f -- "$(record_path "$id")"; return 0; }
  state=$(agent_state_of "$id")
  if [ -n "$(record_get "$id" pending)" ]; then
    case "$state" in
      dead) record_rewrite_without "$id" pending || true ;;
      alive)
        exited=$(record_get "$id" exited_at)
        case "$exited" in ''|*[!0-9]*) exited=0 ;; esac
        [ $(( $(date +%s) - exited )) -le "$ACTION_SECS" ] || rm -f -- "$(record_path "$id")"
        ;;
    esac
    return 0
  fi
  # Relaunched some other way: the deliberate stop is over.
  [ "$state" != alive ] || { rm -f -- "$(record_path "$id")"; return 0; }
  [ -z "$(record_get "$id" relaunch_error)" ] || return 0
  trigger=$(recorded_trigger "$id")
  if [ -n "$trigger" ]; then
    action_start "$id" wake --trigger "$trigger"
  elif [ "$(record_get "$id" kind)" = secondmate ]; then
    home=$(sm_home "$id")
    LANES+=("$id")
    for m in "$home/state"/*.meta; do
      [ -e "$m" ] || [ -L "$m" ] || continue
      m=${m##*/}
      LANES+=("$id/${m%.meta}")
    done
  fi
}

visit_sleeping_lane() {  # <id>/<cid>
  local id=${1%%/*} trigger
  case "$WOKEN_MATES" in *" $id "*) return 0 ;; esac
  trigger=$(sm_lane_trigger "$id" "${1#*/}") || true
  [ -n "$trigger" ] || return 0
  WOKEN_MATES="$WOKEN_MATES$id "
  action_start "$id" wake --trigger "$trigger"
}

visit_awake_mate() {  # <id>
  local id=$1 rc=0
  ( sm_preflight "$id" >/dev/null ) || rc=$?
  if [ "$rc" = 2 ]; then
    [ "$VISITS" = 1 ] || CUT_SHORT=$id
    return 0
  fi
  if [ "$rc" != 0 ]; then
    rm -f -- "$(since_path "$id")"
    return 0
  fi
  [ -e "$(since_path "$id")" ] || date +%s > "$(since_path "$id")" || return 0
  [ "$(sm_idle_age "$id")" -ge "$SECONDMATE_IDLE_SECS" ] || return 0
  action_start "$id" exit
}

visit_lane() {  # <id>[/<cid>]
  VISITS=$((VISITS + 1))
  case "$1" in
    */*) visit_sleeping_lane "$1" ;;
    *)
      [ -n "$(fm_meta_get "$(meta_of "$1")" remote_host)" ] || keep_listening "$1" "$(sm_home "$1")"
      record_exists "$1" || [ "$SECONDMATES_ON" != 1 ] || visit_awake_mate "$1"
      ;;
  esac
}

settings_report_once() {
  local sig marker="$STATE/.idle-exit-settings-reported"
  if [ -z "$SETTINGS_ERROR" ]; then
    rm -f -- "$marker"
    return 0
  fi
  sig=$(cksum < "$CONFIG/idle-exit" 2>/dev/null || echo unreadable)
  [ "$(cat "$marker" 2>/dev/null || true)" != "$sig" ] || return 0
  printf '%s\n' "$sig" > "$marker" 2>/dev/null || true
  printf '%s\n' "$SETTINGS_ERROR"
}

cmd_tick() {
  local meta id kind report DEADLINE WOKEN_MATES=' ' VISITS=0 CUT_SHORT=''
  local cursor="$STATE/.idle-exit-tick-next"
  local -a LANES=()
  settings_load
  lock_try "$STATE/.idle-exit-tick.lock" || return 0
  settings_report_once
  for report in "$STATE"/.idle-exit-report-*; do
    [ -f "$report" ] || continue
    cat "$report"
    rm -f -- "$report"
  done
  for report in "$STATE"/*.idle-exit; do
    [ -e "$report" ] || continue
    id=${report##*/}
    id=${id%.idle-exit}
    task_id_ok "$id" || continue
    tick_recorded "$id"
  done
  for meta in "$STATE"/*.meta; do
    [ -f "$meta" ] || continue
    id=${meta##*/}
    id=${id%.meta}
    task_id_ok "$id" || continue
    record_exists "$id" && continue
    lane_busy "$id" && continue
    kind=$(fm_meta_get "$meta" kind)
    case "${kind:-ship}" in
      ship|scout)
        [ "$WORKERS_ON" = 1 ] || continue
        # The cheap declared-wait read first; the full preflight runs only for
        # a lane that is already in a long qualifying wait.
        worker_wait "$id" || continue
        worker_wait_long || continue
        worker_preflight "$id" >/dev/null || continue
        action_start "$id" exit
        ;;
      secondmate) LANES+=("$id") ;;
    esac
  done
  DEADLINE=$(( $(date +%s) + TICK_SECS ))
  visit_lanes "$cursor" visit_lane ${LANES[@]+"${LANES[@]}"} || true
  [ -z "$CUT_SHORT" ] || printf '%s\n' "$CUT_SHORT" > "$cursor"
}

# --- list and detached run --------------------------------------------------------

cmd_list() {
  local rec id
  for rec in "$STATE"/*.idle-exit; do
    [ -f "$rec" ] || continue
    id=${rec##*/}
    id=${id%.idle-exit}
    printf '%s\t%s\t%s\t%s\n' "$id" "$(fm_meta_get "$rec" kind)" "$(fm_meta_get "$rec" exited_at)" "$(fm_meta_get "$rec" wait)"
  done
}

cmd_running() {
  local meta sup_home parked=''
  task_id_ok "${1-}" && [ "$#" -eq 1 ] || die "usage: fm-idle-exit.sh running <task-id>" 2
  meta=$(meta_of "$1")
  [ -f "$meta" ] || { echo "no task record"; return 2; }
  sup_home=
  if [ "$(fm_meta_get "$meta" kind)" = secondmate ] && [ -z "$(fm_meta_get "$meta" remote_host)" ]; then
    sup_home=$(fm_meta_get "$meta" home)
    if [ -n "$sup_home" ] && sm_supervision_host_busy "$sup_home"; then
      echo "0 supervision-host-turn"
      return 0
    fi
    # The turn-end hook an agy mate waits in between turns is not its work.
    if [ -n "$sup_home" ] && fm_task_inbox_agy_parked "$meta"; then
      parked=$(cat "$sup_home/state/.agy-park-owner" 2>/dev/null) || parked=
      parked=${parked%%:*}
    fi
  fi
  agent_tree_running_meta "$meta" "$sup_home" "$parked"
}

cmd_run() {
  local id=${1-} verb=${2-} out rc=0
  task_id_ok "$id" || die "usage: fm-idle-exit.sh run <task-id> exit|wake [<args>...]" 2
  case "$verb" in exit|wake) ;; *) die "usage: fm-idle-exit.sh run <task-id> exit|wake [<args>...]" 2 ;; esac
  shift 2
  # A command substitution does not inherit the EXIT trap, so the action
  # releases its own locks and removes any temporary relaunch note.
  out=$( LOCKS_HELD=; NOTE_TMP=; trap cleanup EXIT; "cmd_$verb" "$id" "$@" 2>&1 ) || rc=$?
  # 3 is a lane that no longer qualified and 75 a relaunch deferred at project
  # capacity: nothing changed and nothing to say.
  if [ "$rc" -ne 0 ] && [ "$rc" -ne 3 ] && [ "$rc" -ne "$FM_PROJECT_CAPACITY_DEFER_EXIT" ]; then
    report_write "$id" "idle-exit $verb $id failed: $(printf '%s\n' "$out" | tail -1 | sed 's/^fm-idle-exit: //')" || true
  fi
  return 0
}

case "${1-}" in
  tick) shift; cmd_tick "$@" ;;
  exit) shift; cmd_exit "$@" ;;
  wake) shift; cmd_wake "$@" ;;
  list) shift; cmd_list "$@" ;;
  running) shift; cmd_running "$@" ;;
  run) shift; cmd_run "$@" ;;
  -h|--help) usage ;;
  *) usage >&2; exit 2 ;;
esac
