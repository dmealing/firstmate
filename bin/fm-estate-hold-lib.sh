#!/usr/bin/env bash
# fm-estate-hold-lib.sh - single owner of a second mate's estate hold record
# (state/estate-hold.json), its read/write/clear primitives, running-worker
# counts, and read-only active-validation detection.
#
# Record path: <mate-home>/state/estate-hold.json (inside the mate's own home,
# so the mate's own scripts - fm-spawn.sh, fm-control.sh, fm-session-start.sh,
# fm-fleet-read.sh - read it locally without asking another home).
#
# Schema (fm-estate-hold.v1):
#   {
#     "schema": "fm-estate-hold.v1",
#     "mode": "finish" | "stop",
#     "actor": "<who>",
#     "set_at": "<UTC ISO-8601>",
#     "set_at_epoch": <int>,
#     "reason": "<text>" | null,
#     "stopped_workers": ["<task-id>", ...]
#   }
#
# Absence of state/estate-hold.json means not on hold (fm_estate_hold_read
# returns 1 immediately with one file-existence check). Presence with a
# symlink, unreadable file, invalid JSON, or invalid fields fails closed
# (returns 2 with FM_ESTATE_HOLD_ERROR set).
#
# Requires bin/fm-backend.sh (for fm_meta_get, fm_backend_of_meta,
# fm_backend_target_of_meta, fm_backend_on_meta_socket, fm_backend_agent_state,
# fm_backend_target_exists) when calling fm_estate_hold_running_workers.
# Requires bin/fm-nm-run-lib.sh when calling fm_estate_hold_active_validation.
# No side effects on source. set -u / set -e safe. Bash 3.2 compatible.

# shellcheck disable=SC2034 # Globals are read by sourcing callers.
FM_ESTATE_HOLD_SCHEMA="fm-estate-hold.v1"
# shellcheck disable=SC2034 # Matches FM_PROJECT_CAPACITY_DEFER_EXIT (EX_TEMPFAIL).
FM_ESTATE_HOLD_DEFER_EXIT=75

fm_estate_hold_file() {  # <state-dir>
  printf '%s/estate-hold.json\n' "$1"
}

fm_estate_hold_lock_path() {  # <state-dir>
  printf '%s/.estate-hold.lock\n' "$1"
}

# Read and validate <state-dir>/estate-hold.json.
# Returns:
#   0  valid hold record present; sets FM_ESTATE_HOLD_* globals
#   1  no hold record present (not on hold)
#   2  hold record present (or symlink) but unreadable or malformed; sets FM_ESTATE_HOLD_ERROR
fm_estate_hold_read() {  # <state-dir>
  local state=$1 file parsed mode actor set_at set_at_epoch has_reason reason stopped_json
  FM_ESTATE_HOLD_FILE=$(fm_estate_hold_file "$state")
  FM_ESTATE_HOLD_MODE=
  FM_ESTATE_HOLD_ACTOR=
  FM_ESTATE_HOLD_SET_AT=
  FM_ESTATE_HOLD_SET_AT_EPOCH=
  FM_ESTATE_HOLD_REASON=
  FM_ESTATE_HOLD_HAS_REASON=0
  FM_ESTATE_HOLD_STOPPED_JSON='[]'
  FM_ESTATE_HOLD_STOPPED_LIST=
  FM_ESTATE_HOLD_ERROR=

  file=$FM_ESTATE_HOLD_FILE
  if [ ! -e "$file" ] && [ ! -L "$file" ]; then
    return 1
  fi
  if [ -L "$file" ] || [ ! -f "$file" ] || [ ! -r "$file" ]; then
    FM_ESTATE_HOLD_ERROR="$file is not a readable regular file"
    return 2
  fi
  if ! command -v jq >/dev/null 2>&1; then
    FM_ESTATE_HOLD_ERROR="jq is required to read $file"
    return 2
  fi
  # Validate full structure in one jq invocation and emit tab-free lines via @json
  # or NUL-free structured outputs. Emit scalar fields with exact jq validation.
  if ! parsed=$(jq -er --arg want "$FM_ESTATE_HOLD_SCHEMA" '
    if type != "object" then error("not a JSON object")
    elif .schema != $want then error("unsupported schema")
    elif (.mode != "finish" and .mode != "stop") then error("invalid mode")
    elif (.actor | type != "string" or length == 0) then error("missing actor")
    elif (.set_at | type != "string" or length == 0) then error("missing set_at")
    elif (.set_at_epoch | type != "number" or (floor != .)) then error("invalid set_at_epoch")
    elif (.reason != null and (.reason | type != "string")) then error("invalid reason")
    elif (.stopped_workers != null and ((.stopped_workers | type != "array") or any(.stopped_workers[]; type != "string" or length == 0))) then error("invalid stopped_workers")
    else
      [
        .mode,
        .actor,
        .set_at,
        (.set_at_epoch | tostring),
        (if .reason == null then "0" else "1" end),
        (.stopped_workers // [] | tojson)
      ] | join("\n")
    end
  ' "$file" 2>/dev/null); then
    FM_ESTATE_HOLD_ERROR="$file is malformed or has an unsupported schema"
    return 2
  fi
  {
    IFS= read -r mode
    IFS= read -r actor
    IFS= read -r set_at
    IFS= read -r set_at_epoch
    IFS= read -r has_reason
    IFS= read -r stopped_json
  } <<EOF
$parsed
EOF
  reason=
  if [ "$has_reason" = 1 ]; then
    reason=$(jq -r '.reason' "$file" 2>/dev/null) || {
      FM_ESTATE_HOLD_ERROR="$file reason could not be read"
      return 2
    }
  fi
  FM_ESTATE_HOLD_MODE=$mode
  FM_ESTATE_HOLD_ACTOR=$actor
  FM_ESTATE_HOLD_SET_AT=$set_at
  FM_ESTATE_HOLD_SET_AT_EPOCH=$set_at_epoch
  FM_ESTATE_HOLD_HAS_REASON=$has_reason
  FM_ESTATE_HOLD_REASON=$reason
  FM_ESTATE_HOLD_STOPPED_JSON=${stopped_json:-[]}
  FM_ESTATE_HOLD_STOPPED_LIST=$(printf '%s\n' "$FM_ESTATE_HOLD_STOPPED_JSON" | jq -r '.[]' 2>/dev/null || true)
  return 0
}

# Atomically write <state-dir>/estate-hold.json.
# Caller should hold fm_estate_hold_lock_path <state-dir>.
fm_estate_hold_write() {  # <state-dir> <mode> <actor> <set-at> <set-at-epoch> <has-reason> <reason> <stopped-json>
  local state=$1 mode=$2 actor=$3 set_at=$4 set_at_epoch=$5 has_reason=$6 reason=$7 stopped_json=${8:-[]}
  local file tmp
  FM_ESTATE_HOLD_ERROR=
  case "$mode" in
    finish|stop) ;;
    *) FM_ESTATE_HOLD_ERROR="invalid hold mode: $mode"; return 1 ;;
  esac
  [ -n "$actor" ] || { FM_ESTATE_HOLD_ERROR="actor is required"; return 1; }
  case "$set_at_epoch" in
    ''|*[!0-9]*) FM_ESTATE_HOLD_ERROR="invalid epoch: $set_at_epoch"; return 1 ;;
  esac
  mkdir -p "$state" 2>/dev/null || {
    FM_ESTATE_HOLD_ERROR="cannot create state directory: $state"
    return 1
  }
  file=$(fm_estate_hold_file "$state")
  if [ -L "$file" ]; then
    FM_ESTATE_HOLD_ERROR="$file is a symlink; refusing to overwrite"
    return 1
  fi
  tmp=$(umask 077; mktemp "$state/.estate-hold.json.XXXXXX" 2>/dev/null) || {
    FM_ESTATE_HOLD_ERROR="cannot create temporary hold file in $state"
    return 1
  }
  if ! jq -n \
    --arg schema "$FM_ESTATE_HOLD_SCHEMA" \
    --arg mode "$mode" \
    --arg actor "$actor" \
    --arg set_at "$set_at" \
    --argjson set_at_epoch "$set_at_epoch" \
    --arg has_reason "$has_reason" \
    --arg reason "$reason" \
    --argjson stopped "$stopped_json" \
    '{
      schema: $schema,
      mode: $mode,
      actor: $actor,
      set_at: $set_at,
      set_at_epoch: $set_at_epoch,
      reason: (if $has_reason == "1" then $reason else null end),
      stopped_workers: ($stopped | unique)
    }' > "$tmp" 2>/dev/null; then
    rm -f -- "$tmp" 2>/dev/null || true
    FM_ESTATE_HOLD_ERROR="failed to encode hold record JSON"
    return 1
  fi
  if ! mv -f -- "$tmp" "$file" 2>/dev/null; then
    rm -f -- "$tmp" 2>/dev/null || true
    FM_ESTATE_HOLD_ERROR="failed to publish $file"
    return 1
  fi
  return 0
}

# Remove <state-dir>/estate-hold.json. Caller should hold fm_estate_hold_lock_path.
fm_estate_hold_remove() {  # <state-dir>
  local file
  FM_ESTATE_HOLD_ERROR=
  file=$(fm_estate_hold_file "$1")
  if [ -L "$file" ]; then
    FM_ESTATE_HOLD_ERROR="$file is a symlink; refusing to remove"
    return 1
  fi
  [ ! -e "$file" ] || rm -f -- "$file" 2>/dev/null || {
    FM_ESTATE_HOLD_ERROR="failed to remove $file"
    return 1
  }
  return 0
}

# Format one concise human clause describing the currently loaded hold record
# (after fm_estate_hold_read returned 0), suitable for `deferred:` lines.
fm_estate_hold_defer_reason() {
  local extra=
  if [ "${FM_ESTATE_HOLD_HAS_REASON:-0}" = 1 ] && [ -n "${FM_ESTATE_HOLD_REASON:-}" ]; then
    extra=$(printf '%s' "$FM_ESTATE_HOLD_REASON" | tr '\r\n\t' '   ')
    extra=", reason: $extra"
  fi
  printf 'estate hold is active (mode=%s, set by %s at %s%s)' \
    "$FM_ESTATE_HOLD_MODE" "$FM_ESTATE_HOLD_ACTOR" "$FM_ESTATE_HOLD_SET_AT" "$extra"
}

# Read-only count of currently running ship/scout workers in <state-dir>.
# Sets:
#   FM_ESTATE_HOLD_RUNNING_COUNT  integer count
#   FM_ESTATE_HOLD_RUNNING_LIST   newline-separated task ids
#   FM_ESTATE_HOLD_RUNNING_JSON   JSON array of task ids
# Never starts a herdr or rex server.
fm_estate_hold_running_workers() {  # <state-dir>
  local state=$1 meta id kind backend target agent_state running_list="" count=0
  FM_ESTATE_HOLD_RUNNING_COUNT=0
  FM_ESTATE_HOLD_RUNNING_LIST=
  FM_ESTATE_HOLD_RUNNING_JSON='[]'
  [ -d "$state" ] || return 0
  for meta in "$state"/*.meta; do
    [ -f "$meta" ] && [ ! -L "$meta" ] && [ -r "$meta" ] || continue
    kind=$(fm_meta_get "$meta" kind)
    [ "$kind" != secondmate ] || continue
    id=$(basename "$meta" .meta)
    backend=$(fm_backend_of_meta "$meta")
    target=$(fm_backend_target_of_meta "$meta")
    [ -n "$target" ] || continue
    if [ "$backend" = herdr ]; then
      { fm_backend_source herdr && fm_backend_herdr_target_observable "$target"; } >/dev/null 2>&1 || continue
    fi
    agent_state=$(FM_BACKEND_REX_NO_AUTOSTART=1 fm_backend_on_meta_socket "$meta" \
      fm_backend_agent_state "$backend" "$target" 2>/dev/null || printf 'unreadable')
    case "$agent_state" in
      alive)
        count=$((count + 1))
        running_list="${running_list}${id}"$'\n'
        ;;
      unverified)
        if FM_BACKEND_REX_NO_AUTOSTART=1 fm_backend_on_meta_socket "$meta" \
          fm_backend_target_exists "$backend" "$target" "fm-$id" >/dev/null 2>&1; then
          count=$((count + 1))
          running_list="${running_list}${id}"$'\n'
        fi
        ;;
    esac
  done
  FM_ESTATE_HOLD_RUNNING_COUNT=$count
  FM_ESTATE_HOLD_RUNNING_LIST=${running_list%$'\n'}
  if [ "$count" -eq 0 ]; then
    FM_ESTATE_HOLD_RUNNING_JSON='[]'
  elif command -v jq >/dev/null 2>&1; then
    FM_ESTATE_HOLD_RUNNING_JSON=$(printf '%s' "$running_list" | jq -Rsc 'split("\n") | map(select(length > 0))')
  fi
  return 0
}

# Read-only check for an active no-mistakes validation run on one task.
# Never aborts, mutates, or starts a daemon.
# Returns 0 when an active validation run is found, setting:
#   FM_ESTATE_HOLD_VAL_RUN_ID
#   FM_ESTATE_HOLD_VAL_STATUS
# Returns 1 otherwise.
fm_estate_hold_active_validation() {  # <script-dir> <mate-home> <mate-state> <task-id>
  local script_dir=$1 mate_home=$2 mate_state=$3 task_id=$4
  local meta="$mate_state/$task_id.meta" kind branch wt val_json avail status awaiting run_id
  local nm_out nm_branch nm_status nm_id
  FM_ESTATE_HOLD_VAL_RUN_ID=
  FM_ESTATE_HOLD_VAL_STATUS=
  [ -f "$meta" ] && [ ! -L "$meta" ] || return 1
  kind=$(fm_meta_get "$meta" kind)
  [ -z "$kind" ] || [ "$kind" = ship ] || return 1
  branch=$(fm_meta_get "$meta" branch)
  [ -n "$branch" ] || return 1

  # Path 1: read-only SQLite via fm-fleet-read.sh validation (zero daemon calls).
  if [ -x "$script_dir/fm-fleet-read.sh" ] && command -v jq >/dev/null 2>&1; then
    if val_json=$(FM_HOME="$mate_home" FM_STATE_OVERRIDE="$mate_state" \
      "$script_dir/fm-fleet-read.sh" validation "$task_id" 2>/dev/null); then
      avail=$(printf '%s\n' "$val_json" | jq -r '.available // false' 2>/dev/null || printf 'false')
      if [ "$avail" = true ]; then
        status=$(printf '%s\n' "$val_json" | jq -r '.run.status // ""' 2>/dev/null || true)
        awaiting=$(printf '%s\n' "$val_json" | jq -r '.awaiting_step // ""' 2>/dev/null || true)
        run_id=$(printf '%s\n' "$val_json" | jq -r '.run.id // ""' 2>/dev/null || true)
        case "$status" in
          pending|running|fixing|ci|awaiting_approval|fix_review)
            FM_ESTATE_HOLD_VAL_RUN_ID=${run_id:-unknown}
            FM_ESTATE_HOLD_VAL_STATUS=$status
            return 0
            ;;
        esac
        if [ -n "$awaiting" ]; then
          FM_ESTATE_HOLD_VAL_RUN_ID=${run_id:-unknown}
          FM_ESTATE_HOLD_VAL_STATUS="awaiting:$awaiting"
          return 0
        fi
        return 1
      fi
    fi
  fi

  # Path 2: bounded read-only CLI check when SQLite state is absent or unreadable.
  wt=$(fm_meta_get "$meta" worktree)
  if [ -n "$wt" ] && [ -d "$wt" ] && command -v no-mistakes >/dev/null 2>&1 \
    && declare -F fm_nm_run_checked >/dev/null 2>&1; then
    nm_out=$(FM_HOME="$mate_home" FM_CONFIG_OVERRIDE="$mate_home/config" \
      fm_nm_run_checked "$wt" 5 axi status) || nm_out=
    if [ -n "$nm_out" ] && fm_nm_run_is_active "$nm_out"; then
      nm_branch=$(fm_nm_strip_quotes "$(fm_nm_field "$nm_out" branch)")
      if [ -z "$nm_branch" ] || [ "$nm_branch" = "$branch" ]; then
        nm_id=$(fm_nm_strip_quotes "$(fm_nm_field "$nm_out" id)")
        nm_status=$(fm_nm_strip_quotes "$(fm_nm_field "$nm_out" status)")
        FM_ESTATE_HOLD_VAL_RUN_ID=${nm_id:-unknown}
        FM_ESTATE_HOLD_VAL_STATUS=${nm_status:-active}
        return 0
      fi
    fi
  fi
  return 1
}
