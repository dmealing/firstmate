#!/usr/bin/env bash
# fm-session-record.sh - record and backfill worker session IDs and accounts.
#
# Single owner of writing/updating session_id= in state/<id>.meta, managing
# state/.<id>.session-pending markers for delayed discovery (e.g. agy or raw
# launches), and appending task.session records to the opt-in fleet ledger
# (bin/fm-fleet-ledger.sh).
#
# Usage:
#   fm-session-record.sh on-spawn <task-id> [--relaunch]
#   fm-session-record.sh backfill [--final] [<task-id>]
#   fm-session-record.sh lookup <harness> <worktree> [--root <dir>]
#     [--started <epoch>] [--prior <csv>] [--allow-exited] [--pid <pid>...]
#
# on-spawn: called once by bin/fm-spawn.sh after task publication. Never sleeps
# and never fails the spawn. If session_id= is still "not known" for a covered
# tool (claude, agy, pi, pi-signed), runs one non-blocking lookup; if not yet
# available, writes state/.<task-id>.session-pending so periodic backfill finds
# it later. Always appends task.session when config/fleet-ledger is present.
#
# backfill: called by bin/fm-fleet-ledger.sh capture (every watcher poll when
# the ledger is enabled), bin/fm-home-summary-refresh.sh (periodically even when
# the ledger is off), and bin/fm-teardown.sh (--final, before removing meta).
# When no pending marker exists and no <task-id> is named, exits 0 immediately
# without sourcing libraries or spawning subprocesses.
#
# Environment: FM_HOME, FM_STATE_OVERRIDE, FM_CONFIG_OVERRIDE,
# FM_SESSION_PRIOR_IDS (comma-separated prior session IDs to exclude on a
# relaunch lookup), FM_SESSION_RECORD_META_LOCK_HELD=1 (caller already holds
# the task's meta lock, e.g. bin/fm-teardown.sh; child neither takes nor
# releases it), FM_SESSION_RECORD_LOCK_WAIT (bounded lock wait seconds for
# other callers, default 5).
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"

usage() {
  echo "usage: fm-session-record.sh on-spawn <task-id> [--relaunch] | backfill [--final] [<task-id>] | lookup <harness> <worktree> [--root <dir>] [--started <epoch>] [--prior <csv>] [--allow-exited] [--pid <pid>...]" >&2
  exit 2
}

task_ok() {
  case "${1:-}" in ''|.*|*[!A-Za-z0-9._-]*) return 1 ;; esac
}

cmd=${1:-}
shift || usage

# Fast path for periodic backfill with nothing pending: zero extra forks.
if [ "$cmd" = backfill ] && [ "$#" -eq 0 ]; then
  found_pending=0
  for _p in "$STATE"/.*.session-pending; do
    if [ -f "$_p" ] && [ ! -L "$_p" ]; then
      found_pending=1
      break
    fi
  done
  [ "$found_pending" -eq 1 ] || exit 0
fi

# shellcheck source=bin/fm-session-id-lib.sh
. "$SCRIPT_DIR/fm-session-id-lib.sh"

if [ "$cmd" = lookup ]; then
  [ "$#" -ge 2 ] || usage
  harness=$1
  wt=$2
  shift 2
  root=''
  started=0
  prior=''
  allow_exited=0
  pids=()
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --root) [ "$#" -ge 2 ] || usage; root=$2; shift 2 ;;
      --started) [ "$#" -ge 2 ] || usage; started=$2; shift 2 ;;
      --prior) [ "$#" -ge 2 ] || usage; prior=$2; shift 2 ;;
      --allow-exited) allow_exited=1; shift ;;
      --pid) [ "$#" -ge 2 ] || usage; pids+=("$2"); shift 2 ;;
      *) usage ;;
    esac
  done
  [ -n "$root" ] || root=$(fm_session_account_root_dir "$harness" "")
  case "$harness" in
    claude) fm_session_lookup_claude "$root" "$wt" "${pids[@]+"${pids[@]}"}" ;;
    agy) fm_session_lookup_agy "$root" "$wt" "$started" "$prior" "$allow_exited" "${pids[@]+"${pids[@]}"}" ;;
    pi|pi-signed) fm_session_lookup_pi "$root" "$wt" "$started" "$prior" "$allow_exited" "${pids[@]+"${pids[@]}"}" ;;
    *) exit 1 ;;
  esac
  exit $?
fi

# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"

# update_meta_session_id <meta> <expected_spawn_gen> <session_id>
# Atomically replaces session_id= in place (preserving PR identity order and
# owner-only mode) only while the task still belongs to <expected_spawn_gen>.
# Honors FM_SESSION_RECORD_META_LOCK_HELD=1 when the caller already holds the
# meta lock; otherwise uses a bounded wait so no caller can ever hang.
update_meta_session_id() {
  local meta=$1 expect_gen=$2 sid=$3 lock='' tmp current_gen line replaced=0 rc=0
  local lock_held=${FM_SESSION_RECORD_META_LOCK_HELD:-0}
  local wait_secs=${FM_SESSION_RECORD_LOCK_WAIT:-5}
  case "$wait_secs" in ''|*[!0-9]*|0) wait_secs=5 ;; esac
  [ -f "$meta" ] && [ ! -L "$meta" ] || return 1
  if [ "$lock_held" != 1 ]; then
    lock=$(fm_meta_lock_path "$meta") || return 1
    fm_lock_acquire_wait_max "$lock" "$wait_secs" || return 1
  fi
  if [ ! -f "$meta" ] || [ -L "$meta" ]; then
    [ "$lock_held" = 1 ] || fm_lock_release "$lock" || true
    return 1
  fi
  current_gen=$(fm_meta_get "$meta" spawn_gen)
  if [ -n "$expect_gen" ] && [ "$current_gen" != "$expect_gen" ]; then
    [ "$lock_held" = 1 ] || fm_lock_release "$lock" || true
    return 1
  fi
  tmp=$(umask 077; mktemp "$STATE/.session-meta.XXXXXX") || {
    [ "$lock_held" = 1 ] || fm_lock_release "$lock" || true
    return 1
  }
  {
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in
        session_id=*)
          if [ "$replaced" -eq 0 ]; then
            printf 'session_id=%s\n' "$sid"
            replaced=1
          fi
          ;;
        *)
          printf '%s\n' "$line"
          ;;
      esac
    done < "$meta"
    if [ "$replaced" -eq 0 ]; then
      printf 'session_id=%s\n' "$sid"
    fi
  } > "$tmp" || rc=1
  if [ "$rc" -eq 0 ]; then
    mv -f -- "$tmp" "$meta" || rc=1
  fi
  [ "$rc" -eq 0 ] || rm -f -- "$tmp"
  [ "$lock_held" = 1 ] || fm_lock_release "$lock" || true
  return "$rc"
}

# read_launch_env_from_meta <meta> -> prints launch_env= values, one per line
read_launch_env_from_meta() {
  local line
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      launch_env=*) printf '%s\n' "${line#launch_env=}" ;;
    esac
  done < "$1" 2>/dev/null || true
}

# lookup_for_meta <meta> <prior_ids_csv> <allow_exited>
lookup_for_meta() {
  local meta=$1 prior_csv=${2:-} allow_exited=${3:-0}
  local harness wt spawn_gen started account root backend target identity agent ref sid
  local -a launch_env=() pids=()
  local line
  harness=$(fm_meta_get "$meta" harness)
  case "$harness" in
    claude|agy|pi|pi-signed) ;;
    *) return 1 ;;
  esac
  wt=$(fm_meta_get "$meta" worktree)
  [ -n "$wt" ] || return 1
  spawn_gen=$(fm_meta_get "$meta" spawn_gen)
  started=$(fm_session_started_epoch "$spawn_gen") || started=0
  account=$(fm_meta_get "$meta" account)
  while IFS= read -r line; do
    [ -z "$line" ] || launch_env+=("$line")
  done < <(read_launch_env_from_meta "$meta")
  root=$(fm_session_account_root_dir "$harness" "$account" "${launch_env[@]+"${launch_env[@]}"}")
  [ -n "$root" ] || return 1

  backend=$(fm_backend_of_meta "$meta")
  target=$(fm_backend_target_of_meta "$meta")

  # For Pi on Herdr, Herdr's own pane registration may already hold the exact
  # session path or id.
  if [ "$backend" = herdr ] && { [ "$harness" = pi ] || [ "$harness" = pi-signed ]; } && [ -n "$target" ]; then
    if fm_backend_herdr_parse_target "$target"; then
      if identity=$(fm_backend_herdr_pane_agent_session_ref "$FM_BACKEND_HERDR_SESSION" "$FM_BACKEND_HERDR_PANE" 2>/dev/null); then
        agent=${identity%%$'\t'*}
        ref=${identity#*$'\t'}
        if [ "$agent" = pi ] && sid=$(fm_session_extract_pi_ref "$ref") && [ -n "$sid" ]; then
          case ",$prior_csv," in
            *",$sid,"*) ;;
            *) printf '%s\n' "$sid"; return 0 ;;
          esac
        fi
      fi
    fi
  fi

  while IFS= read -r line; do
    case "$line" in ''|*[!0-9]*) continue ;; esac
    pids+=("$line")
  done < <(fm_session_endpoint_pids "$meta")

  # When the backend does not expose PIDs (non-herdr/tmux/rex), require live
  # endpoint proof unless allow_exited=1.
  if [ "${#pids[@]}" -eq 0 ] && [ "$allow_exited" -ne 1 ]; then
    case "$backend" in
      herdr|tmux|rex) ;;
      *)
        [ -n "$target" ] || return 1
        [ "$(fm_backend_on_meta_socket "$meta" fm_backend_agent_alive "$backend" "$target" 2>/dev/null)" = alive ] || return 1
        ;;
    esac
  fi

  case "$harness" in
    claude)
      [ "${#pids[@]}" -gt 0 ] || return 1
      fm_session_lookup_claude "$root" "$wt" "${pids[@]}"
      ;;
    agy)
      fm_session_lookup_agy "$root" "$wt" "$started" "$prior_csv" "$allow_exited" "${pids[@]+"${pids[@]}"}"
      ;;
    pi|pi-signed)
      fm_session_lookup_pi "$root" "$wt" "$started" "$prior_csv" "$allow_exited" "${pids[@]+"${pids[@]}"}"
      ;;
    *) return 1 ;;
  esac
}

emit_ledger_session() {  # <id> <meta> <relaunch_flag:0|1> <session_id>
  local id=$1 meta=$2 relaunch=$3 sid=$4
  local spawn_gen kind proj_abs proj_name harness model sacc
  [ -e "$CONFIG/fleet-ledger" ] || return 0
  spawn_gen=$(fm_meta_get "$meta" spawn_gen)
  kind=$(fm_meta_get "$meta" kind)
  proj_abs=$(fm_meta_get "$meta" project)
  proj_name=${proj_abs##*/}
  harness=$(fm_meta_get "$meta" harness)
  model=$(fm_meta_get "$meta" model)
  [ "$model" != default ] || model=''
  sacc=$(fm_meta_get "$meta" session_account)
  [ -n "$sacc" ] || sacc=$FM_SESSION_UNKNOWN
  FM_HOME=$FM_HOME FM_STATE_OVERRIDE=$STATE FM_CONFIG_OVERRIDE=$CONFIG \
    "$SCRIPT_DIR/fm-fleet-ledger.sh" session \
    "$id" "$spawn_gen" "$relaunch" "$kind" "$proj_name" "$harness" "$model" "$sid" "$sacc" >/dev/null 2>&1 || true
}

pending_path() { printf '%s/.%s.session-pending' "$STATE" "$1"; }

write_pending() {  # <id> <spawn_gen> <relaunch:0|1> <prior_ids_csv>
  local id=$1 gen=$2 relaunch=$3 prior=$4 p tmp
  p=$(pending_path "$id")
  tmp=$(umask 077; mktemp "$STATE/.$id.session-pending.XXXXXX") || return 1
  {
    printf 'spawn_gen=%s\n' "$gen"
    printf 'relaunch=%s\n' "$relaunch"
    [ -z "$prior" ] || printf 'prior_ids=%s\n' "$prior"
  } > "$tmp" || { rm -f -- "$tmp"; return 1; }
  mv -f -- "$tmp" "$p" || { rm -f -- "$tmp"; return 1; }
}

cmd_on_spawn() {
  local id=$1 relaunch=0 meta harness backend spawn_gen sid found prior
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --relaunch) relaunch=1; shift ;;
      *) usage ;;
    esac
  done
  task_ok "$id" || usage
  meta="$STATE/$id.meta"
  [ -f "$meta" ] && [ ! -L "$meta" ] || exit 0
  rm -f -- "$(pending_path "$id")" 2>/dev/null || true

  harness=$(fm_meta_get "$meta" harness)
  backend=$(fm_backend_of_meta "$meta")
  spawn_gen=$(fm_meta_get "$meta" spawn_gen)
  sid=$(fm_meta_get "$meta" session_id)
  [ -n "$sid" ] || sid=$FM_SESSION_UNKNOWN
  prior=${FM_SESSION_PRIOR_IDS:-}

  if ! fm_session_id_valid "$sid" && [ "$backend" != t3code ]; then
    case "$harness" in
      claude|agy|pi|pi-signed)
        if found=$(lookup_for_meta "$meta" "$prior" 0) && fm_session_id_valid "$found"; then
          if update_meta_session_id "$meta" "$spawn_gen" "$found"; then
            sid=$found
          fi
        else
          write_pending "$id" "$spawn_gen" "$relaunch" "$prior" || true
        fi
        ;;
    esac
  fi

  emit_ledger_session "$id" "$meta" "$relaunch" "$sid"
}

backfill_one() {  # <id> <final:0|1>
  local id=$1 final=$2 p meta p_gen p_relaunch p_prior m_gen m_sid found backend target alive
  p=$(pending_path "$id")
  [ -f "$p" ] && [ ! -L "$p" ] || return 0
  meta="$STATE/$id.meta"
  if [ ! -f "$meta" ] || [ -L "$meta" ]; then
    rm -f -- "$p" 2>/dev/null || true
    return 0
  fi
  p_gen=$(fm_meta_get "$p" spawn_gen)
  p_relaunch=$(fm_meta_get "$p" relaunch)
  case "$p_relaunch" in 0|1) ;; *) p_relaunch=0 ;; esac
  p_prior=$(fm_meta_get "$p" prior_ids)
  m_gen=$(fm_meta_get "$meta" spawn_gen)
  if [ -n "$p_gen" ] && [ "$m_gen" != "$p_gen" ]; then
    rm -f -- "$p" 2>/dev/null || true
    return 0
  fi
  m_sid=$(fm_meta_get "$meta" session_id)
  if fm_session_id_valid "$m_sid"; then
    rm -f -- "$p" 2>/dev/null || true
    return 0
  fi

  if found=$(lookup_for_meta "$meta" "$p_prior" "$final") && fm_session_id_valid "$found"; then
    if update_meta_session_id "$meta" "$m_gen" "$found"; then
      emit_ledger_session "$id" "$meta" "$p_relaunch" "$found"
    fi
    rm -f -- "$p" 2>/dev/null || true
    return 0
  fi

  if [ "$final" -eq 1 ]; then
    rm -f -- "$p" 2>/dev/null || true
    return 0
  fi

  # If the worker is already gone, try one final allow_exited lookup (agy DB /
  # pi session file survive process exit) and then retire the pending marker.
  backend=$(fm_backend_of_meta "$meta")
  target=$(fm_backend_target_of_meta "$meta")
  alive=''
  if [ -n "$target" ]; then
    alive=$(fm_backend_on_meta_socket "$meta" fm_backend_agent_alive "$backend" "$target" 2>/dev/null) || alive=''
  fi
  if [ "$alive" = dead ] || [ "$alive" = missing ]; then
    if found=$(lookup_for_meta "$meta" "$p_prior" 1) && fm_session_id_valid "$found"; then
      if update_meta_session_id "$meta" "$m_gen" "$found"; then
        emit_ledger_session "$id" "$meta" "$p_relaunch" "$found"
      fi
    fi
    rm -f -- "$p" 2>/dev/null || true
  fi
  return 0
}

cmd_backfill() {
  local final=0 target_id='' p name id
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --final) final=1; shift ;;
      -*) usage ;;
      *) [ -z "$target_id" ] || usage; target_id=$1; shift ;;
    esac
  done
  if [ -n "$target_id" ]; then
    task_ok "$target_id" || usage
    backfill_one "$target_id" "$final"
    return 0
  fi
  for p in "$STATE"/.*.session-pending; do
    [ -f "$p" ] && [ ! -L "$p" ] || continue
    name=${p##*/}
    id=${name#.}
    id=${id%.session-pending}
    task_ok "$id" || continue
    backfill_one "$id" "$final"
  done
}

case "$cmd" in
  on-spawn) [ "$#" -ge 1 ] || usage; cmd_on_spawn "$@" ;;
  backfill) cmd_backfill "$@" ;;
  *) usage ;;
esac
