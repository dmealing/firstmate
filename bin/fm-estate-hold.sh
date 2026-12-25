#!/usr/bin/env bash
# fm-estate-hold.sh - put a registered local second mate on hold, resume it,
# or inspect its hold status.
#
# Usage:
#   fm-estate-hold.sh hold <mate> [--mode finish|stop] [--reason <text>] --actor <who> [--json]
#   fm-estate-hold.sh resume <mate> --actor <who> [--json]
#   fm-estate-hold.sh status [<mate>] [--json]
#
# Records live inside each second mate's own home at state/estate-hold.json
# (schema fm-estate-hold.v1; bin/fm-estate-hold-lib.sh is the single owner of
# the record format and reads), so the mate's own scripts (fm-spawn.sh,
# fm-control.sh, fm-session-start.sh, fm-fleet-read.sh) read it directly
# without asking another home. Absence of the record means not on hold.
#
# Modes:
#   finish (default)  Block new ship and scout spawns (exit 75). Leave running
#                     workers, their validation runs, merges, and relaunches
#                     alone.
#   stop              Block new ship and scout spawns and relaunches (exit 75),
#                     wait for spawns already in flight
#                     (FM_ESTATE_HOLD_SPAWN_WAIT seconds, default 300), exit
#                     each ship/scout worker through bin/fm-control.sh <task>
#                     exit, and then abort any active or parked no-mistakes
#                     validation run owned by that worker's worktree and branch
#                     by verified run id (bin/fm-nm-run-lib.sh) and confirm it
#                     stopped. Only aborts; never tears down, deletes, forces,
#                     resets, discards, or stashes anything so commits,
#                     uncommitted changes, task records, and pipeline commits
#                     stay recoverable. Any worker, in-flight spawn, or
#                     validation run that cannot be stopped or read is reported
#                     by name (and run id when known); the hold still stands
#                     and this command exits 1. An active run on the worker's
#                     branch that cannot be attributed to its worktree is
#                     reported that way, not aborted.
#
# The second mate's own session stays up in both modes so it can still be
# talked to. Repeating hold --mode stop re-runs over the full ship/scout task
# list, retrying any worker (including unreadable endpoints) or validation run
# still active while keeping the record's actor, time, and reason; it prints
# `unchanged` only when nothing was stopped and nothing failed. Repeating hold
# in finish mode, or resuming a mate that is not on hold, changes nothing and
# says so (exit 0). Changing finish to stop works.
# resume removes the hold record and lists the workers and validation runs that
# stop ended without relaunching them, noting that relaunched workers with
# aborted validations may need `no-mistakes axi sync --recover`.
#
# Second mates are resolved through data/secondmates.md via
# bin/fm-secondmate-registry-lib.sh. Remote second mates (on another host) are
# refused with a clear message on hold, resume, and single-mate status, and
# reported as remote/unavailable in all-mates status.
#
# Exit status:
#   0  success (including no-op repeat commands)
#   1  operational failure (unknown/remote mate, unsafe home, corrupt record,
#      or one or more workers, in-flight spawns, or validation runs were not
#      stopped or could not be read in stop mode - hold still stands)
#   2  usage error
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
REG="$DATA/secondmates.md"
NM_TIMEOUT=${FM_ESTATE_HOLD_NM_TIMEOUT:-10}
case "$NM_TIMEOUT" in ''|*[!0-9]*) NM_TIMEOUT=10 ;; esac
NM_RUNS_LIMIT=${FM_ESTATE_HOLD_NM_RUNS_LIMIT:-200}
case "$NM_RUNS_LIMIT" in ''|*[!0-9]*) NM_RUNS_LIMIT=200 ;; esac
RECOVERY_NOTE="relaunched workers with aborted validations may need 'no-mistakes axi sync --recover' before continuing"

usage() {
  sed -n '2,/^set -eu$/p' "${BASH_SOURCE[0]}" | sed '$d; s/^# \{0,1\}//'
}

die() { printf 'error: %s\n' "$1" >&2; exit 1; }
die_usage() { printf 'fm-estate-hold: %s\n' "$1" >&2; usage >&2; exit 2; }

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
  hold|resume|status) SUB=$1; shift ;;
  '') die_usage "missing subcommand" ;;
  *) die_usage "unknown subcommand '$1'" ;;
esac

# shellcheck source=bin/fm-gate-refuse-lib.sh
. "$SCRIPT_DIR/fm-gate-refuse-lib.sh"
if [ "$SUB" = hold ] || [ "$SUB" = resume ]; then
  fm_refuse_if_gate_agent
fi

command -v jq >/dev/null 2>&1 || die "jq not found"

# shellcheck source=bin/fm-secondmate-registry-lib.sh
. "$SCRIPT_DIR/fm-secondmate-registry-lib.sh"
# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-nm-run-lib.sh
. "$SCRIPT_DIR/fm-nm-run-lib.sh"
# shellcheck source=bin/fm-estate-hold-lib.sh
. "$SCRIPT_DIR/fm-estate-hold-lib.sh"

HOLD_LOCK_HELD=0
HOLD_LOCK_PATH=

# Invoked by EXIT trap.
# shellcheck disable=SC2329
cleanup_lock() {
  if [ "$HOLD_LOCK_HELD" -eq 1 ] && [ -n "$HOLD_LOCK_PATH" ]; then
    fm_lock_release "$HOLD_LOCK_PATH" || true
    HOLD_LOCK_HELD=0
  fi
}
trap cleanup_lock EXIT

acquire_mate_lock() {  # <mate-state>
  mkdir -p "$1" || die "cannot create state directory: $1"
  HOLD_LOCK_PATH=$(fm_estate_hold_lock_path "$1")
  fm_lock_acquire_wait "$HOLD_LOCK_PATH" || die "could not acquire estate hold lock at $HOLD_LOCK_PATH"
  HOLD_LOCK_HELD=1
}

release_mate_lock() {
  if [ "$HOLD_LOCK_HELD" -eq 1 ] && [ -n "$HOLD_LOCK_PATH" ]; then
    fm_lock_release "$HOLD_LOCK_PATH" || true
    HOLD_LOCK_HELD=0
  fi
}

# Resolve one registered mate through bin/fm-secondmate-registry-lib.sh.
# Sets MATE_HOME, MATE_STATE, MATE_REMOTE, MATE_HOST.
resolve_mate() {  # <mate-id>
  local mate=$1 marker
  case "$mate" in ''|*[!A-Za-z0-9._-]*) die_usage "invalid second mate id: $mate" ;; esac
  if ! secondmate_registry_validate_bindings "$REG" secondmate_registry_path_key "$mate"; then
    die "$SECONDMATE_REGISTRY_ERROR"
  fi
  MATE_HOME=$SECONDMATE_REGISTRY_MATCH_HOME
  MATE_REMOTE=$SECONDMATE_REGISTRY_MATCH_REMOTE
  MATE_HOST=$SECONDMATE_REGISTRY_MATCH_HOST
  if [ "$MATE_REMOTE" -eq 1 ]; then
    die "second mate '$mate' is on remote host '$MATE_HOST'; estate hold commands are only supported for local second mates"
  fi
  [ -d "$MATE_HOME" ] && [ ! -L "$MATE_HOME" ] \
    || die "second mate '$mate' home directory is unavailable or unsafe: $MATE_HOME"
  if [ -e "$MATE_HOME/.fm-secondmate-home" ] || [ -L "$MATE_HOME/.fm-secondmate-home" ]; then
    [ -f "$MATE_HOME/.fm-secondmate-home" ] && [ ! -L "$MATE_HOME/.fm-secondmate-home" ] \
      || die "second mate '$mate' home marker is unsafe: $MATE_HOME/.fm-secondmate-home"
    marker=$(cat "$MATE_HOME/.fm-secondmate-home" 2>/dev/null || true)
    [ "$marker" = "$mate" ] \
      || die "home $MATE_HOME belongs to second mate '${marker:-unknown}', not '$mate'"
  fi
  MATE_STATE="$MATE_HOME/state"
  if [ -L "$MATE_STATE" ]; then
    die "second mate '$mate' state directory is a symlink: $MATE_STATE"
  fi
}

# fm-spawn.sh holds state/.spawn-<id>.lock from before its hold check until it
# exits, so a free lock means that spawn either finished or will see the record.
# Sets SPAWN_INFLIGHT to the newline-terminated ids still locked at the deadline.
wait_for_inflight_spawns() {  # <mate-state>
  local lock id left wait=${FM_ESTATE_HOLD_SPAWN_WAIT:-300}
  local deadline=$((SECONDS + wait))
  SPAWN_INFLIGHT=
  for lock in "$1"/.spawn-*.lock; do
    [ -e "$lock" ] || [ -L "$lock" ] || continue
    left=$((deadline - SECONDS))
    [ "$left" -gt 0 ] || left=0
    if fm_lock_acquire_wait_max "$lock" "$left"; then
      fm_lock_release "$lock" || true
    else
      id=${lock##*/.spawn-}
      SPAWN_INFLIGHT="${SPAWN_INFLIGHT}${id%.lock}"$'\n'
    fi
  done
}

first_line_clean() {  # <text>
  printf '%s\n' "$1" | sed -n '/./{s/^error: //;s/[[:space:]]\{1,\}/ /g;p;q;}'
}

# Build one status JSON object for a single registered mate.
status_object_for_mate() {  # <mate-id> <home> <remote> <host> <now>
  local mate=$1 home=$2 remote=$3 host=$4 now=$5 state rc=0
  if [ "$remote" -eq 1 ]; then
    jq -cn --arg mate "$mate" --arg home "$home" --arg host "$host" \
      '{mate:$mate, home:$home, remote:true, host:$host, available:false, reason:"remote", detail:("second mate is hosted on remote host " + $host)}'
    return 0
  fi
  if [ ! -d "$home" ] || [ -L "$home" ]; then
    jq -cn --arg mate "$mate" --arg home "$home" \
      '{mate:$mate, home:$home, remote:false, available:false, reason:"home-unavailable", detail:"second mate home directory is missing or unsafe"}'
    return 0
  fi
  state="$home/state"
  fm_estate_hold_read "$state" || rc=$?
  case "$rc" in
    0)
      fm_estate_hold_running_workers "$state"
      jq -cn \
        --arg mate "$mate" \
        --arg home "$home" \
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
        '{mate:$mate, home:$home, remote:false, available:true, held:true,
          mode:$mode, actor:$actor, set_at:$set_at, set_at_epoch:$set_at_epoch,
          reason:(if $has_reason == "1" then $reason else null end),
          running:$running, running_workers:$running_workers,
          stopped_workers:$stopped_workers, stopped_validations:$stopped_validations}'
      ;;
    1)
      fm_estate_hold_running_workers "$state"
      jq -cn \
        --arg mate "$mate" \
        --arg home "$home" \
        --argjson running "$FM_ESTATE_HOLD_RUNNING_COUNT" \
        --argjson running_workers "$FM_ESTATE_HOLD_RUNNING_JSON" \
        '{mate:$mate, home:$home, remote:false, available:true, held:false,
          mode:null, actor:null, set_at:null, set_at_epoch:null, reason:null,
          running:$running, running_workers:$running_workers,
          stopped_workers:[], stopped_validations:[]}'
      ;;
    *)
      jq -cn --arg mate "$mate" --arg home "$home" --arg detail "$FM_ESTATE_HOLD_ERROR" \
        '{mate:$mate, home:$home, remote:false, available:false, reason:"hold-unreadable", detail:$detail}'
      ;;
  esac
}

print_human_status() {  # <status-object-json>
  jq -r '
    if .available == false then
      if .remote then
        .mate + ": remote (host=" + .host + "; estate hold unsupported for remote mates)"
      else
        .mate + ": error (" + (.reason // "unavailable") + (if .detail then ": " + .detail else "" end) + ")"
      end
    elif .held then
      .mate + ": held (mode=" + .mode + ", actor=" + .actor + ", since=" + .set_at
        + ", running=" + (.running | tostring)
        + (if .reason != null and .reason != "" then ", reason=" + .reason else "" end)
        + (if (.stopped_workers | length) > 0 then ", stopped=" + (.stopped_workers | join(",")) else "" end)
        + (if (.stopped_validations | length) > 0 then ", stopped_validations=" + ([.stopped_validations[] | .task + ":" + .run_id] | join(",")) else "" end)
        + ")"
    else
      .mate + ": active (not on hold, running=" + (.running | tostring) + ")"
    end
  ' <<< "$1"
}

cmd_status() {
  local mate='' json=0 now obj objs='' line
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --json) json=1; shift ;;
      -h|--help) usage; exit 0 ;;
      -*) die_usage "unknown option for status: $1" ;;
      *)
        [ -z "$mate" ] || die_usage "unexpected extra argument: $1"
        mate=$1
        shift
        ;;
    esac
  done
  now=$(date +%s)
  if [ -n "$mate" ]; then
    resolve_mate "$mate"
    obj=$(status_object_for_mate "$mate" "$MATE_HOME" "$MATE_REMOTE" "$MATE_HOST" "$now")
    if [ "$json" -eq 1 ]; then
      jq -cn --argjson now "$now" --argjson obj "$obj" \
        '{schema:"fm-estate-hold.status.v1", generated:$now} + $obj'
    else
      print_human_status "$obj"
    fi
    [ "$(jq -r '.available' <<< "$obj")" = true ] || exit 1
    return 0
  fi

  # All registered second mates.
  if [ ! -e "$REG" ] && [ ! -L "$REG" ]; then
    if [ "$json" -eq 1 ]; then
      jq -cn --argjson now "$now" '{schema:"fm-estate-hold.status.v1", generated:$now, mates:[]}'
    else
      printf '(no second mates registered)\n'
    fi
    return 0
  fi
  if ! secondmate_registry_validate_bindings "$REG" secondmate_registry_path_key; then
    die "$SECONDMATE_REGISTRY_ERROR"
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in '- '*) ;; *) continue ;; esac
    secondmate_registry_parse_line "$line" || continue
    obj=$(status_object_for_mate "$SECONDMATE_REGISTRY_ID" "$SECONDMATE_REGISTRY_HOME" \
      "$SECONDMATE_REGISTRY_REMOTE" "$SECONDMATE_REGISTRY_HOST" "$now")
    objs="${objs}${obj}"$'\n'
  done < "$REG"
  if [ "$json" -eq 1 ]; then
    if [ -z "$objs" ]; then
      jq -cn --argjson now "$now" '{schema:"fm-estate-hold.status.v1", generated:$now, mates:[]}'
    else
      printf '%s' "$objs" | jq -cs --argjson now "$now" \
        '{schema:"fm-estate-hold.status.v1", generated:$now, mates:.}'
    fi
  else
    if [ -z "$objs" ]; then
      printf '(no second mates registered)\n'
    else
      while IFS= read -r obj; do
        [ -n "$obj" ] || continue
        print_human_status "$obj"
      done <<< "$objs"
    fi
  fi
}

cmd_hold() {
  local mate='' mode=finish actor='' reason='' has_reason=0 json=0
  local prev_rc=0 prev_stopped_json='[]' prev_stopped_val_json='[]' changed_from=''
  local set_at set_at_epoch meta task_id task_ids='' kind task_mode wt branch ctrl_out ctrl_err_file ctrl_rc err_line
  local stopped_json stopped_val_json newly_stopped_json='[]' newly_stopped_val_json='[]' failed_json='[]'
  local failed_count=0 newly_stopped_count=0 newly_stopped_val_count=0 retry=0 changed=true val_rc
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --mode)
        [ "$#" -ge 2 ] || die_usage "--mode requires a value"
        mode=$2; shift 2 ;;
      --mode=*)
        mode=${1#--mode=}; shift ;;
      --reason)
        [ "$#" -ge 2 ] || die_usage "--reason requires a value"
        reason=$2; has_reason=1; shift 2 ;;
      --reason=*)
        reason=${1#--reason=}; has_reason=1; shift ;;
      --actor)
        [ "$#" -ge 2 ] || die_usage "--actor requires a value"
        actor=$2; shift 2 ;;
      --actor=*)
        actor=${1#--actor=}; shift ;;
      --json)
        json=1; shift ;;
      -h|--help)
        usage; exit 0 ;;
      -*)
        die_usage "unknown option for hold: $1" ;;
      *)
        [ -z "$mate" ] || die_usage "unexpected extra argument: $1"
        mate=$1; shift ;;
    esac
  done
  [ -n "$mate" ] || die_usage "hold requires <mate>"
  [ -n "$actor" ] || die_usage "hold requires --actor <who>"
  case "$mode" in
    finish|stop) ;;
    *) die_usage "--mode must be 'finish' or 'stop', got '$mode'" ;;
  esac
  if [ "$has_reason" -eq 1 ] && [ -z "$reason" ]; then
    has_reason=0
  fi

  resolve_mate "$mate"
  acquire_mate_lock "$MATE_STATE"

  fm_estate_hold_read "$MATE_STATE" || prev_rc=$?
  case "$prev_rc" in
    0)
      if [ "$FM_ESTATE_HOLD_MODE" = "$mode" ]; then
        retry=1
        actor=$FM_ESTATE_HOLD_ACTOR
        set_at=$FM_ESTATE_HOLD_SET_AT
        set_at_epoch=$FM_ESTATE_HOLD_SET_AT_EPOCH
        has_reason=$FM_ESTATE_HOLD_HAS_REASON
        reason=$FM_ESTATE_HOLD_REASON
      else
        changed_from=$FM_ESTATE_HOLD_MODE
        # Preserve existing reason when changing mode without specifying a new reason.
        if [ "$has_reason" -eq 0 ] && [ "$FM_ESTATE_HOLD_HAS_REASON" = 1 ]; then
          has_reason=1
          reason=$FM_ESTATE_HOLD_REASON
        fi
      fi
      prev_stopped_json=$FM_ESTATE_HOLD_STOPPED_JSON
      prev_stopped_val_json=$FM_ESTATE_HOLD_STOPPED_VALIDATIONS_JSON
      ;;
    1) ;;
    *)
      release_mate_lock
      die "existing estate hold record for '$mate' is unreadable or malformed: $FM_ESTATE_HOLD_ERROR"
      ;;
  esac

  stopped_json=$prev_stopped_json
  stopped_val_json=$prev_stopped_val_json

  # Write the hold record FIRST so every spawn or relaunch that checks it from
  # here on is deferred; stop mode then waits out the ones already past it.
  if [ "$retry" -eq 0 ]; then
    set_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    set_at_epoch=$(date +%s)
    if ! fm_estate_hold_write "$MATE_STATE" "$mode" "$actor" "$set_at" "$set_at_epoch" \
      "$has_reason" "$reason" "$stopped_json" "$stopped_val_json"; then
      release_mate_lock
      die "$FM_ESTATE_HOLD_ERROR"
    fi
  fi

  if [ "$mode" = stop ]; then
    wait_for_inflight_spawns "$MATE_STATE"
    for task_id in $SPAWN_INFLIGHT; do
      failed_count=$((failed_count + 1))
      err_line="spawn still in flight; not stopped"
      failed_json=$(jq -cn --argjson list "$failed_json" --arg id "$task_id" --arg err "$err_line" \
        '$list + [{task:$id, error:$err}]')
      if [ "$json" -eq 0 ]; then
        printf 'stop-failed: %s: %s\n' "$task_id" "$err_line" >&2
      fi
    done
    # Always iterate the full ship/scout task list on both first stop and
    # retries so unreadable endpoints and still-active validations are retried.
    for meta in "$MATE_STATE"/*.meta; do
      [ -f "$meta" ] && [ ! -L "$meta" ] || continue
      kind=$(fm_meta_get "$meta" kind)
      [ "$kind" != secondmate ] || continue
      task_ids="${task_ids}$(basename "$meta" .meta)"$'\n'
    done
  fi

  for task_id in $task_ids; do
    case $'\n'"${SPAWN_INFLIGHT:-}" in *$'\n'"$task_id"$'\n'*) continue ;; esac

    # Step 1: Exit the worker first (so it cannot start another validation run).
    # Never tear down, force, discard, or stash anything.
    ctrl_rc=0
    ctrl_err_file=$(mktemp "$MATE_STATE/.estate-hold-exit.XXXXXX") \
      || die "cannot create temporary file in $MATE_STATE"
    ctrl_out=$(env -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_PROJECTS_OVERRIDE \
      FM_HOME="$MATE_HOME" FM_ROOT_OVERRIDE="$FM_ROOT" FM_CONTROL_PARK_HOLD=estate \
      "$SCRIPT_DIR/fm-control.sh" "$task_id" exit 2>"$ctrl_err_file") || ctrl_rc=$?
    err_line=$(first_line_clean "$(cat "$ctrl_err_file")")
    rm -f -- "$ctrl_err_file"
    if [ "$ctrl_rc" -eq 0 ]; then
      case "$ctrl_out" in
        "stopped "*)
          newly_stopped_count=$((newly_stopped_count + 1))
          newly_stopped_json=$(jq -cn --argjson list "$newly_stopped_json" --arg id "$task_id" '$list + [$id]')
          stopped_json=$(jq -cn --argjson list "$stopped_json" --arg id "$task_id" '($list + [$id]) | unique')
          fm_estate_hold_write "$MATE_STATE" "$mode" "$actor" "$set_at" "$set_at_epoch" \
            "$has_reason" "$reason" "$stopped_json" "$stopped_val_json" || {
            release_mate_lock
            die "$FM_ESTATE_HOLD_ERROR"
          }
          if [ "$json" -eq 0 ]; then
            printf 'stopped: %s\n' "$task_id"
          fi
          ;;
      esac
    else
      failed_count=$((failed_count + 1))
      [ -n "$err_line" ] || err_line="fm-control exit failed (exit $ctrl_rc)"
      failed_json=$(jq -cn --argjson list "$failed_json" --arg id "$task_id" --arg err "$err_line" \
        '$list + [{task:$id, error:$err}]')
      if [ "$json" -eq 0 ]; then
        printf 'stop-failed: %s: %s\n' "$task_id" "$err_line" >&2
      fi
    fi

    # Step 2: For ship tasks, abort any active or parked validation run owned
    # by this worker's worktree and branch by verified run id, and confirm it
    # stopped. Runs even when Step 1 failed to exit the worker so an active
    # pipeline cannot push or open a PR under a stop hold; the Step 1 failure
    # still keeps failed_count > 0 so stop exits non-zero. Never delete, reset,
    # or stash; commits stay recoverable.
    meta="$MATE_STATE/$task_id.meta"
    kind=$(fm_meta_get "$meta" kind)
    task_mode=$(fm_meta_get "$meta" mode)
    if { [ -z "$kind" ] || [ "$kind" = ship ]; } \
      && { [ "${task_mode:-no-mistakes}" = no-mistakes ] || command -v no-mistakes >/dev/null 2>&1; }; then
      branch=$(fm_meta_get "$meta" branch)
      wt=$(fm_meta_get "$meta" worktree)
      val_rc=0
      FM_HOME="$MATE_HOME" FM_CONFIG_OVERRIDE="$MATE_HOME/config" \
        fm_nm_query_own_active_run "$wt" "$branch" "$NM_TIMEOUT" "$NM_RUNS_LIMIT" || val_rc=$?
      if [ "$val_rc" -eq 0 ]; then
        # Mark before aborting: an abort that lands late leaves a repeated stop
        # no active run to attribute to the hold.
        fm_estate_hold_mark_task "$MATE_STATE" "$task_id" \
          || printf 'warning: %s: the hold could not mark this task; its record may be cleared after resume\n' "$task_id" >&2
        if FM_HOME="$MATE_HOME" FM_CONFIG_OVERRIDE="$MATE_HOME/config" \
          fm_nm_abort_and_confirm_run "$wt" "$FM_NM_OWN_RUN_ID" "$NM_TIMEOUT"; then
          newly_stopped_val_count=$((newly_stopped_val_count + 1))
          newly_stopped_val_json=$(jq -cn --argjson list "$newly_stopped_val_json" \
            --arg task "$task_id" --arg run "$FM_NM_OWN_RUN_ID" \
            '$list + [{task:$task, run_id:$run}]')
          stopped_val_json=$(jq -cn --argjson list "$stopped_val_json" \
            --arg task "$task_id" --arg run "$FM_NM_OWN_RUN_ID" \
            '($list + [{task:$task, run_id:$run}]) | unique_by([.task, .run_id])')
          fm_estate_hold_write "$MATE_STATE" "$mode" "$actor" "$set_at" "$set_at_epoch" \
            "$has_reason" "$reason" "$stopped_json" "$stopped_val_json" || {
            release_mate_lock
            die "$FM_ESTATE_HOLD_ERROR"
          }
          if [ "$json" -eq 0 ]; then
            printf 'validation-stopped: %s run=%s\n' "$task_id" "$FM_NM_OWN_RUN_ID"
          fi
        else
          failed_count=$((failed_count + 1))
          err_line="validation run $FM_NM_OWN_RUN_ID could not be aborted or confirmed stopped"
          failed_json=$(jq -cn --argjson list "$failed_json" \
            --arg id "$task_id" --arg run "$FM_NM_OWN_RUN_ID" --arg err "$err_line" \
            '$list + [{task:$id, run_id:$run, error:$err}]')
          if [ "$json" -eq 0 ]; then
            printf 'stop-failed: %s run=%s: %s\n' "$task_id" "$FM_NM_OWN_RUN_ID" "$err_line" >&2
          fi
        fi
      elif [ "$val_rc" -eq 2 ]; then
        failed_count=$((failed_count + 1))
        err_line=${FM_NM_OWN_RUN_ERROR:-could not read validation state}
        failed_json=$(jq -cn --argjson list "$failed_json" \
          --arg id "$task_id" --arg err "$err_line" \
          '$list + [{task:$id, run_id:null, error:$err}]')
        if [ "$json" -eq 0 ]; then
          printf 'stop-failed: %s: %s\n' "$task_id" "$err_line" >&2
        fi
      fi
    fi
  done

  if [ "$retry" -eq 1 ] && [ "$newly_stopped_count" -eq 0 ] && [ "$newly_stopped_val_count" -eq 0 ] && [ "$failed_count" -eq 0 ]; then
    fm_estate_hold_running_workers "$MATE_STATE"
    release_mate_lock
    if [ "$json" -eq 1 ]; then
      jq -cn \
        --arg mate "$mate" --arg mode "$mode" \
        --arg actor "$actor" --arg set_at "$set_at" \
        --argjson set_at_epoch "$set_at_epoch" \
        --arg has_reason "$has_reason" --arg reason "$reason" \
        --argjson running "$FM_ESTATE_HOLD_RUNNING_COUNT" \
        --argjson running_workers "$FM_ESTATE_HOLD_RUNNING_JSON" \
        --argjson stopped_workers "$stopped_json" \
        --argjson stopped_validations "$stopped_val_json" \
        '{schema:"fm-estate-hold.hold.v1", changed:false, mate:$mate, held:true,
          mode:$mode, actor:$actor, set_at:$set_at, set_at_epoch:$set_at_epoch,
          reason:(if $has_reason == "1" then $reason else null end),
          running:$running, running_workers:$running_workers,
          stopped_workers:$stopped_workers, stopped_validations:$stopped_validations,
          newly_stopped:[], newly_stopped_validations:[], failed_workers:[]}'
    else
      printf 'unchanged: %s is already on hold (mode=%s, actor=%s, since=%s, running=%s)\n' \
        "$mate" "$mode" "$actor" "$set_at" "$FM_ESTATE_HOLD_RUNNING_COUNT"
    fi
    return 0
  fi

  [ "$retry" -eq 0 ] || [ "$newly_stopped_count" -gt 0 ] || [ "$newly_stopped_val_count" -gt 0 ] || changed=false

  fm_estate_hold_running_workers "$MATE_STATE"
  release_mate_lock

  if [ "$json" -eq 1 ]; then
    jq -cn \
      --arg mate "$mate" --arg mode "$mode" --arg changed_from "$changed_from" \
      --arg actor "$actor" --arg set_at "$set_at" --argjson set_at_epoch "$set_at_epoch" \
      --arg has_reason "$has_reason" --arg reason "$reason" \
      --argjson running "$FM_ESTATE_HOLD_RUNNING_COUNT" \
      --argjson running_workers "$FM_ESTATE_HOLD_RUNNING_JSON" \
      --argjson stopped_workers "$stopped_json" \
      --argjson stopped_validations "$stopped_val_json" \
      --argjson newly_stopped "$newly_stopped_json" \
      --argjson newly_stopped_validations "$newly_stopped_val_json" \
      --argjson failed_workers "$failed_json" \
      --argjson changed "$changed" \
      '{schema:"fm-estate-hold.hold.v1", changed:$changed, mate:$mate, held:true,
        mode:$mode, changed_from:(if $changed_from == "" then null else $changed_from end),
        actor:$actor, set_at:$set_at, set_at_epoch:$set_at_epoch,
        reason:(if $has_reason == "1" then $reason else null end),
        running:$running, running_workers:$running_workers,
        stopped_workers:$stopped_workers, stopped_validations:$stopped_validations,
        newly_stopped:$newly_stopped, newly_stopped_validations:$newly_stopped_validations,
        failed_workers:$failed_workers}'
  else
    local mode_desc=$mode reason_part=''
    [ -z "$changed_from" ] || mode_desc="$mode (changed from $changed_from)"
    [ "$has_reason" -eq 0 ] || reason_part=" reason=$reason"
    if [ "$mode" = stop ]; then
      printf 'held: %s mode=%s actor=%s at=%s stopped=%s validations=%s failed=%s running=%s%s\n' \
        "$mate" "$mode_desc" "$actor" "$set_at" "$newly_stopped_count" "$newly_stopped_val_count" \
        "$failed_count" "$FM_ESTATE_HOLD_RUNNING_COUNT" "$reason_part"
    else
      printf 'held: %s mode=%s actor=%s at=%s running=%s%s\n' \
        "$mate" "$mode_desc" "$actor" "$set_at" "$FM_ESTATE_HOLD_RUNNING_COUNT" "$reason_part"
    fi
  fi

  [ "$failed_count" -eq 0 ] || exit 1
}

cmd_resume() {
  local mate='' actor='' json=0 rc=0 prev_mode prev_actor prev_set_at
  local prev_stopped_json prev_stopped_val_json prev_stopped_csv prev_stopped_val_csv
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --actor)
        [ "$#" -ge 2 ] || die_usage "--actor requires a value"
        actor=$2; shift 2 ;;
      --actor=*)
        actor=${1#--actor=}; shift ;;
      --json)
        json=1; shift ;;
      -h|--help)
        usage; exit 0 ;;
      -*)
        die_usage "unknown option for resume: $1" ;;
      *)
        [ -z "$mate" ] || die_usage "unexpected extra argument: $1"
        mate=$1; shift ;;
    esac
  done
  [ -n "$mate" ] || die_usage "resume requires <mate>"
  [ -n "$actor" ] || die_usage "resume requires --actor <who>"

  resolve_mate "$mate"
  acquire_mate_lock "$MATE_STATE"

  fm_estate_hold_read "$MATE_STATE" || rc=$?
  case "$rc" in
    1)
      release_mate_lock
      if [ "$json" -eq 1 ]; then
        jq -cn --arg mate "$mate" --arg actor "$actor" \
          '{schema:"fm-estate-hold.resume.v1", changed:false, mate:$mate, held:false, actor:$actor, stopped_workers:[], stopped_validations:[], recovery_note:null}'
      else
        printf 'unchanged: %s is not on hold\n' "$mate"
      fi
      return 0
      ;;
    0)
      prev_mode=$FM_ESTATE_HOLD_MODE
      prev_actor=$FM_ESTATE_HOLD_ACTOR
      prev_set_at=$FM_ESTATE_HOLD_SET_AT
      prev_stopped_json=$FM_ESTATE_HOLD_STOPPED_JSON
      prev_stopped_val_json=$FM_ESTATE_HOLD_STOPPED_VALIDATIONS_JSON
      ;;
    *)
      release_mate_lock
      die "existing estate hold record for '$mate' is unreadable or malformed: $FM_ESTATE_HOLD_ERROR"
      ;;
  esac

  if ! fm_estate_hold_remove "$MATE_STATE"; then
    release_mate_lock
    die "$FM_ESTATE_HOLD_ERROR"
  fi
  release_mate_lock

  if [ "$json" -eq 1 ]; then
    jq -cn --arg mate "$mate" --arg actor "$actor" \
      --arg prev_mode "$prev_mode" --arg prev_actor "$prev_actor" --arg prev_set_at "$prev_set_at" \
      --argjson stopped "$prev_stopped_json" \
      --argjson stopped_val "$prev_stopped_val_json" \
      --arg recovery_note "$RECOVERY_NOTE" \
      '{schema:"fm-estate-hold.resume.v1", changed:true, mate:$mate, held:false, actor:$actor,
        previous_mode:$prev_mode, previous_actor:$prev_actor, previous_set_at:$prev_set_at,
        stopped_workers:$stopped, stopped_validations:$stopped_val,
        recovery_note:(if ($stopped_val | length) > 0 then $recovery_note else null end)}'
  else
    printf 'resumed: %s actor=%s (was mode=%s, set by %s at %s)\n' \
      "$mate" "$actor" "$prev_mode" "$prev_actor" "$prev_set_at"
    prev_stopped_csv=$(printf '%s\n' "$prev_stopped_json" | jq -r 'if length == 0 then "" else join(", ") end')
    if [ -n "$prev_stopped_csv" ]; then
      printf 'stopped-workers: %s\n' "$prev_stopped_csv"
    else
      printf 'stopped-workers: none\n'
    fi
    prev_stopped_val_csv=$(printf '%s\n' "$prev_stopped_val_json" | jq -r 'if length == 0 then "" else ([.[] | .task + " (" + .run_id + ")"] | join(", ")) end')
    if [ -n "$prev_stopped_val_csv" ]; then
      printf 'stopped-validations: %s\n' "$prev_stopped_val_csv"
      printf 'note: %s.\n' "$RECOVERY_NOTE"
    else
      printf 'stopped-validations: none\n'
    fi
  fi
}

case "$SUB" in
  hold) cmd_hold "$@" ;;
  resume) cmd_resume "$@" ;;
  status) cmd_status "$@" ;;
esac
