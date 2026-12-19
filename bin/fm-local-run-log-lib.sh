#!/usr/bin/env bash
# fm-local-run-log-lib.sh - automatic lifecycle logging for local-model (pi)
# worker tasks into one shared append-only JSONL ledger.
#
# ONE owner of the fm-local-run.v1 ledger contract:
#   - Default ledger path:
#       ${XDG_STATE_HOME:-$HOME/.local/state}/firstmate/local-worker-runs.jsonl
#   - Override precedence:
#       1. $CONFIG/local-worker-log (first non-empty, non-# line: an absolute
#          file path, or literal "off" to disable logging for that home).
#       2. FM_LOCAL_WORKER_LOG (absolute file path, or literal "off").
#       3. Default XDG state path above.
#   - Eligible tasks: non-secondmate worker tasks (kind != secondmate) whose
#     current harness is pi or pi-signed, or whose prior_harnesses CSV contains
#     a pi or pi-signed entry.
#   - Metadata fields maintained by bin/fm-spawn.sh when overwriting an existing
#     state/<id>.meta (relaunch or harness switch):
#       first_spawn_epoch=<epoch>  preserved from existing first_spawn_epoch or
#                                  parsed from the original spawn_gen (s<epoch>.*)
#       prior_harnesses=<csv>      <old_harness>:<old_model> appended whenever
#                                  harness changes
#   - Lifecycle producers:
#       bin/fm-spawn.sh     event="switched", outcome="switched" when an
#                           overwrite switches off pi/pi-signed onto another
#                           harness (emitted after publish/commit, under the
#                           task meta lock).
#       bin/fm-park.sh      event="park", outcome="parked" when a lane parks on
#                           review (acquires the task meta lock with a bounded
#                           wait).
#       bin/fm-teardown.sh  event="teardown", outcome in {merged, local-main,
#                           landed, completed, discarded} under the task meta
#                           lock, immediately before inbox and state/<id>.meta
#                           are deleted.
#   - Record schema (fm-local-run.v1), one JSON object per line:
#       schema           "fm-local-run.v1"
#       event            "switched" | "park" | "teardown"
#       ended_at         UTC ISO-8601 timestamp ("YYYY-MM-DDTHH:MM:SSZ")
#       started_epoch    integer Unix epoch seconds, or null if unknown
#       wall_sec         non-negative elapsed seconds (now - started_epoch), or null
#       home             secondmate id from .fm-secondmate-home, else basename of FM_HOME
#       task_id          task id
#       project          project basename from meta project=, or null
#       kind             "ship" | "scout" (default "ship")
#       delivery_mode    meta mode= (default "no-mistakes" for ship; null for scout)
#       initial_harness  first harness in prior_harnesses, else current harness
#       final_harness    current harness in meta
#       model            current model in meta, or null
#       prior_harnesses  JSON array of prior "<harness>:<model>" entries
#       moved_off_pi     true iff a prior harness was pi/pi-signed and final_harness is not
#       outcome          "switched" | "parked" | "merged" | "local-main" |
#                        "landed" | "completed" | "discarded"
#       pr_url           PR/MR URL if known, else null
#       worktree         worktree path from meta, or null
#       inbox_steers     integer count of regular *.msg files in state/<id>.inbox/handled/
#       bo_non_silent    integer count of non-silent rows for task_id in
#                        state/branch-outcomes.jsonl (at or after started_epoch when known)
#   - Concurrency & safety:
#       Writes serialize on "<ledger>.lock" using bin/fm-wake-lib.sh's portable
#       lock with a bounded wait (FM_LOCAL_WORKER_LOG_LOCK_SECS, default 5).
#       Lock order is strictly meta_lock -> ledger_lock everywhere.
#       Symlinked config or ledger targets are refused.
#       All logging runs best-effort in an isolated subshell: missing tools,
#       unwritable paths, malformed config, or lock contention warn to stderr
#       and return 0, never blocking or failing spawn, park, or cleanup.

if [ -n "${_FM_LOCAL_RUN_LOG_LIB_SOURCED:-}" ]; then
  return 0
fi
_FM_LOCAL_RUN_LOG_LIB_SOURCED=1

_FM_LOCAL_RUN_LOG_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if ! declare -F fm_lock_acquire_wait_max >/dev/null 2>&1; then
  # shellcheck source=/dev/null
  . "$_FM_LOCAL_RUN_LOG_LIB_DIR/fm-wake-lib.sh"
fi

fm_local_run_is_pi_harness() {  # <harness>
  case "${1:-}" in
    pi|pi-signed) return 0 ;;
    *) return 1 ;;
  esac
}

fm_local_run_prior_contains_pi() {  # <prior-harnesses-csv>
  local rest=${1:-} entry harness
  [ -n "$rest" ] || return 1
  while [ -n "$rest" ]; do
    case "$rest" in
      *,*) entry=${rest%%,*}; rest=${rest#*,} ;;
      *) entry=$rest; rest= ;;
    esac
    harness=${entry%%:*}
    if fm_local_run_is_pi_harness "$harness"; then
      return 0
    fi
  done
  return 1
}

fm_local_run_epoch_from_spawn_gen() {  # <spawn-gen>
  local gen=${1:-} epoch
  case "$gen" in
    s[0-9]*)
      epoch=${gen#s}
      epoch=${epoch%%.*}
      case "$epoch" in
        ''|*[!0-9]*) return 1 ;;
        *) printf '%s\n' "$epoch"; return 0 ;;
      esac
      ;;
  esac
  return 1
}

_fm_local_run_meta_get() {  # <meta-file> <key>
  local meta=$1 key=$2 line value=''
  [ -f "$meta" ] && [ ! -L "$meta" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      "$key="*) value=${line#*=} ;;
    esac
  done < "$meta" 2>/dev/null || true
  printf '%s' "$value"
}

_fm_local_run_trim() {  # <string>
  local s=${1:-}
  s=${s%$'\r'}
  s=${s#"${s%%[![:space:]]*}"}
  s=${s%"${s##*[![:space:]]}"}
  printf '%s' "$s"
}

# Compute preserved metadata fields when bin/fm-spawn.sh overwrites an existing
# state/<id>.meta. Sets:
#   FM_LOCAL_RUN_FIRST_SPAWN_EPOCH
#   FM_LOCAL_RUN_PRIOR_HARNESSES
#   FM_LOCAL_RUN_SWITCHED_OFF_PI   (0 or 1)
fm_local_run_compute_relaunch_fields() {  # <prior-meta> <new-harness>
  local prior_meta=${1:-} new_harness=${2:-}
  local first_epoch prior_gen prior_csv old_harness old_model entry
  FM_LOCAL_RUN_FIRST_SPAWN_EPOCH=
  FM_LOCAL_RUN_PRIOR_HARNESSES=
  FM_LOCAL_RUN_SWITCHED_OFF_PI=0
  [ -n "$prior_meta" ] && [ -f "$prior_meta" ] && [ ! -L "$prior_meta" ] || return 0

  first_epoch=$(_fm_local_run_meta_get "$prior_meta" first_spawn_epoch)
  case "$first_epoch" in
    ''|*[!0-9]*)
      prior_gen=$(_fm_local_run_meta_get "$prior_meta" spawn_gen)
      first_epoch=$(fm_local_run_epoch_from_spawn_gen "$prior_gen" || true)
      ;;
  esac
  # shellcheck disable=SC2034  # Output globals read by callers (bin/fm-spawn.sh).
  FM_LOCAL_RUN_FIRST_SPAWN_EPOCH=$first_epoch

  prior_csv=$(_fm_local_run_meta_get "$prior_meta" prior_harnesses)
  old_harness=$(_fm_local_run_meta_get "$prior_meta" harness)
  old_model=$(_fm_local_run_meta_get "$prior_meta" model)
  if [ -n "$old_harness" ] && [ -n "$new_harness" ] && [ "$old_harness" != "$new_harness" ]; then
    entry="${old_harness}:${old_model:-default}"
    if [ -n "$prior_csv" ]; then
      prior_csv="${prior_csv},${entry}"
    else
      prior_csv="$entry"
    fi
    if fm_local_run_is_pi_harness "$old_harness" && ! fm_local_run_is_pi_harness "$new_harness"; then
      # shellcheck disable=SC2034  # Output global read by callers (bin/fm-spawn.sh).
      FM_LOCAL_RUN_SWITCHED_OFF_PI=1
    fi
  fi
  # shellcheck disable=SC2034  # Output global read by callers (bin/fm-spawn.sh).
  FM_LOCAL_RUN_PRIOR_HARNESSES=$prior_csv
}

# Print the resolved absolute ledger path on stdout and return 0.
# Return 2 when disabled via "off"; return 1 with a stderr warning on invalid config.
fm_local_run_resolve_ledger_path() {  # <config-dir>
  local config_dir=${1:-} cfg line trimmed raw='' val xdg_state
  if [ -n "$config_dir" ]; then
    cfg="${config_dir}/local-worker-log"
    if [ -e "$cfg" ] || [ -L "$cfg" ]; then
      if [ -L "$cfg" ] || [ ! -f "$cfg" ] || [ ! -r "$cfg" ]; then
        printf 'warning: local-worker-log: ignoring unsafe or unreadable config %s\n' "$cfg" >&2
        return 1
      fi
      while IFS= read -r line || [ -n "$line" ]; do
        trimmed=$(_fm_local_run_trim "$line")
        case "$trimmed" in
          ''|'#'*) continue ;;
          *) raw=$trimmed; break ;;
        esac
      done < "$cfg"
      if [ -n "$raw" ]; then
        if [ "$raw" = off ]; then
          return 2
        fi
        case "$raw" in
          /*) printf '%s\n' "$raw"; return 0 ;;
          *)
            printf 'warning: local-worker-log: config %s must contain an absolute path or "off"\n' "$cfg" >&2
            return 1
            ;;
        esac
      fi
    fi
  fi

  if [ -n "${FM_LOCAL_WORKER_LOG:-}" ]; then
    val=$(_fm_local_run_trim "$FM_LOCAL_WORKER_LOG")
    if [ "$val" = off ]; then
      return 2
    fi
    case "$val" in
      /*) printf '%s\n' "$val"; return 0 ;;
      *)
        printf 'warning: local-worker-log: FM_LOCAL_WORKER_LOG must be an absolute path or "off"\n' >&2
        return 1
        ;;
    esac
  fi

  xdg_state=${XDG_STATE_HOME:-}
  if [ -z "$xdg_state" ]; then
    if [ -z "${HOME:-}" ]; then
      printf 'warning: local-worker-log: cannot resolve default ledger path without XDG_STATE_HOME or HOME\n' >&2
      return 1
    fi
    xdg_state="${HOME%/}/.local/state"
  fi
  case "$xdg_state" in
    /*) ;;
    *)
      printf 'warning: local-worker-log: XDG_STATE_HOME must be an absolute path; skipping log\n' >&2
      return 1
      ;;
  esac
  printf '%s/firstmate/local-worker-runs.jsonl\n' "${xdg_state%/}"
}

fm_local_run_home_name() {  # <fm-home>
  local home_dir=${1:-} marker id trimmed
  if [ -n "$home_dir" ]; then
    marker="${home_dir%/}/.fm-secondmate-home"
    if [ -f "$marker" ] && [ ! -L "$marker" ] && [ -r "$marker" ]; then
      IFS= read -r id < "$marker" 2>/dev/null || id=
      id=$(_fm_local_run_trim "$id")
      if [ -n "$id" ]; then
        printf '%s\n' "$id"
        return 0
      fi
    fi
  fi
  trimmed=${home_dir%/}
  if [ -n "$trimmed" ]; then
    printf '%s\n' "${trimmed##*/}"
  else
    printf 'firstmate\n'
  fi
}

_fm_local_run_lock_secs() {
  local secs=${FM_LOCAL_WORKER_LOG_LOCK_SECS:-5}
  case "$secs" in
    ''|0|*[!0-9]*) secs=5 ;;
  esac
  printf '%s\n' "$secs"
}

_fm_local_run_count_handled_steers() {  # <state-dir> <task-id>
  local handled_dir="$1/$2.inbox/handled" count=0 f
  if [ -d "$handled_dir" ] && [ ! -L "$handled_dir" ]; then
    for f in "$handled_dir"/*.msg; do
      if [ -f "$f" ] && [ ! -L "$f" ]; then
        count=$((count + 1))
      fi
    done
  fi
  printf '%s\n' "$count"
}

_fm_local_run_count_bo_non_silent() {  # <state-dir> <task-id> <started-epoch-or-empty>
  local bo_file="$1/branch-outcomes.jsonl" task_id=$2 since=${3:-0} count
  [ -n "$since" ] || since=0
  if [ ! -f "$bo_file" ] || [ -L "$bo_file" ] || [ ! -r "$bo_file" ] || [ ! -s "$bo_file" ]; then
    printf '0\n'
    return 0
  fi
  # shellcheck disable=SC2016  # jq variables, not shell expansion.
  count=$(jq -Rn --arg task "$task_id" --argjson since "$since" '
    [inputs | try fromjson catch empty
     | select(type == "object" and .task == $task and (.silent != true)
              and ($since == 0 or ((.epoch // 0) >= $since)))] | length
  ' "$bo_file" 2>/dev/null) || count=0
  case "$count" in
    ''|*[!0-9]*) count=0 ;;
  esac
  printf '%s\n' "$count"
}

# Append one fm-local-run.v1 JSONL line when the task ran on pi or pi-signed.
# Caller must hold the task's meta lock. Never writes to stdout; never fails.
fm_local_run_log_record() {  # <fm-home> <state-dir> <config-dir> <task-id> <event> <outcome> [pr-url-override]
  (
    set +e
    local fm_home=${1:-} state_dir=${2:-} config_dir=${3:-} task_id=${4:-}
    local event=${5:-} outcome=${6:-} pr_override=${7:-}
    local meta kind harness prior_harnesses ledger resolve_rc
    local model mode proj worktree pr_url first_epoch now_epoch wall_sec
    local initial_harness first_entry moved_off_pi home_name inbox_steers bo_non_silent
    local json_line ledger_dir lock lock_secs

    meta="$state_dir/$task_id.meta"
    [ -n "$task_id" ] && [ -f "$meta" ] && [ ! -L "$meta" ] || exit 0

    kind=$(_fm_local_run_meta_get "$meta" kind)
    [ -n "$kind" ] || kind=ship
    [ "$kind" != secondmate ] || exit 0

    harness=$(_fm_local_run_meta_get "$meta" harness)
    prior_harnesses=$(_fm_local_run_meta_get "$meta" prior_harnesses)
    if ! fm_local_run_is_pi_harness "$harness" && ! fm_local_run_prior_contains_pi "$prior_harnesses"; then
      exit 0
    fi

    ledger=$(fm_local_run_resolve_ledger_path "$config_dir")
    resolve_rc=$?
    [ "$resolve_rc" -eq 0 ] && [ -n "$ledger" ] || exit 0

    if ! command -v jq >/dev/null 2>&1; then
      printf 'warning: local-worker-log: jq is unavailable; skipping record for %s\n' "$task_id" >&2
      exit 0
    fi

    model=$(_fm_local_run_meta_get "$meta" model)
    mode=$(_fm_local_run_meta_get "$meta" mode)
    if [ -z "$mode" ] && [ "$kind" = ship ]; then
      mode=no-mistakes
    fi
    proj=$(_fm_local_run_meta_get "$meta" project)
    proj=${proj%/}
    proj=${proj##*/}
    worktree=$(_fm_local_run_meta_get "$meta" worktree)
    pr_url=$pr_override
    [ -n "$pr_url" ] || pr_url=$(_fm_local_run_meta_get "$meta" pr)

    first_epoch=$(_fm_local_run_meta_get "$meta" first_spawn_epoch)
    case "$first_epoch" in
      ''|*[!0-9]*)
        first_epoch=$(fm_local_run_epoch_from_spawn_gen "$(_fm_local_run_meta_get "$meta" spawn_gen)" || true)
        ;;
    esac
    now_epoch=$(date +%s 2>/dev/null || true)
    case "$now_epoch" in
      ''|*[!0-9]*)
        printf 'warning: local-worker-log: could not read clock; skipping record for %s\n' "$task_id" >&2
        exit 0
        ;;
    esac
    wall_sec=
    if [ -n "$first_epoch" ]; then
      wall_sec=$(( now_epoch - first_epoch ))
      [ "$wall_sec" -ge 0 ] || wall_sec=0
    fi

    if [ -n "$prior_harnesses" ]; then
      first_entry=${prior_harnesses%%,*}
      initial_harness=${first_entry%%:*}
    else
      initial_harness=$harness
    fi
    if fm_local_run_prior_contains_pi "$prior_harnesses" && ! fm_local_run_is_pi_harness "$harness"; then
      moved_off_pi=true
    else
      moved_off_pi=false
    fi

    home_name=$(fm_local_run_home_name "$fm_home")
    inbox_steers=$(_fm_local_run_count_handled_steers "$state_dir" "$task_id")
    bo_non_silent=$(_fm_local_run_count_bo_non_silent "$state_dir" "$task_id" "$first_epoch")

    # shellcheck disable=SC2016  # jq variables, not shell expansion.
    json_line=$(jq -cn \
      --arg schema "fm-local-run.v1" \
      --arg event "$event" \
      --argjson now "$now_epoch" \
      --arg started "$first_epoch" \
      --arg wall "$wall_sec" \
      --arg home "$home_name" \
      --arg task_id "$task_id" \
      --arg project "$proj" \
      --arg kind "$kind" \
      --arg delivery_mode "$mode" \
      --arg initial_harness "$initial_harness" \
      --arg final_harness "$harness" \
      --arg model "$model" \
      --arg prior_csv "$prior_harnesses" \
      --argjson moved_off_pi "$moved_off_pi" \
      --arg outcome "$outcome" \
      --arg pr_url "$pr_url" \
      --arg worktree "$worktree" \
      --argjson inbox_steers "$inbox_steers" \
      --argjson bo_non_silent "$bo_non_silent" \
      '
      def n: if . == "" then null else . end;
      def num: if . == "" then null else tonumber end;
      {
        schema: $schema,
        event: $event,
        ended_at: ($now | todate),
        started_epoch: ($started | num),
        wall_sec: ($wall | num),
        home: $home,
        task_id: $task_id,
        project: ($project | n),
        kind: $kind,
        delivery_mode: ($delivery_mode | n),
        initial_harness: ($initial_harness | n),
        final_harness: ($final_harness | n),
        model: ($model | n),
        prior_harnesses: (if $prior_csv == "" then [] else ($prior_csv | split(",")) end),
        moved_off_pi: $moved_off_pi,
        outcome: $outcome,
        pr_url: ($pr_url | n),
        worktree: ($worktree | n),
        inbox_steers: $inbox_steers,
        bo_non_silent: $bo_non_silent
      }
      ' 2>/dev/null)
    if [ -z "$json_line" ]; then
      printf 'warning: local-worker-log: failed to encode JSON record for %s\n' "$task_id" >&2
      exit 0
    fi

    if [ -L "$ledger" ] || { [ -e "$ledger" ] && [ ! -f "$ledger" ]; }; then
      printf 'warning: local-worker-log: refusing unsafe ledger target %s\n' "$ledger" >&2
      exit 0
    fi
    ledger_dir=${ledger%/*}
    if [ -z "$ledger_dir" ] || ! mkdir -p -- "$ledger_dir" 2>/dev/null; then
      printf 'warning: local-worker-log: cannot create ledger directory for %s\n' "$ledger" >&2
      exit 0
    fi

    lock="$ledger.lock"
    lock_secs=$(_fm_local_run_lock_secs)
    if ! fm_lock_acquire_wait_max "$lock" "$lock_secs" 2>/dev/null; then
      printf 'warning: local-worker-log: timed out waiting for lock %s; skipping record for %s\n' "$lock" "$task_id" >&2
      exit 0
    fi
    trap 'fm_lock_release "$lock" 2>/dev/null || true' EXIT
    if [ -L "$ledger" ] || { [ -e "$ledger" ] && [ ! -f "$ledger" ]; }; then
      printf 'warning: local-worker-log: refusing unsafe ledger target %s\n' "$ledger" >&2
      exit 0
    fi
    umask 077
    if ! printf '%s\n' "$json_line" >> "$ledger" 2>/dev/null; then
      printf 'warning: local-worker-log: cannot append to %s; skipping record for %s\n' "$ledger" "$task_id" >&2
      exit 0
    fi
  ) || true
  return 0
}

# Variant for callers (bin/fm-park.sh) that do not currently hold the task's
# meta lock. Acquires the task meta lock with a bounded wait, then logs.
# Never writes to stdout; never fails.
fm_local_run_log_record_locked() {  # <fm-home> <state-dir> <config-dir> <task-id> <event> <outcome> [pr-url-override]
  (
    set +e
    local state_dir=${2:-} task_id=${4:-} meta meta_lock lock_secs
    meta="$state_dir/$task_id.meta"
    [ -n "$task_id" ] && [ -f "$meta" ] && [ ! -L "$meta" ] || exit 0
    meta_lock=$(fm_meta_lock_path "$meta" 2>/dev/null) || exit 0
    lock_secs=$(_fm_local_run_lock_secs)
    if ! fm_lock_acquire_wait_max "$meta_lock" "$lock_secs" 2>/dev/null; then
      printf 'warning: local-worker-log: timed out waiting for meta lock %s; skipping record for %s\n' "$meta_lock" "$task_id" >&2
      exit 0
    fi
    trap 'fm_lock_release "$meta_lock" 2>/dev/null || true' EXIT
    fm_local_run_log_record "$@"
  ) || true
  return 0
}
