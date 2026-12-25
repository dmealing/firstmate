#!/usr/bin/env bash
# fm-estate-hold-lib.sh - single owner of a second mate's estate hold record
# (state/estate-hold.json), its read/write/clear primitives, and running-worker
# counts.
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
#     "stopped_workers": ["<task-id>", ...],
#     "stopped_validations": [{"task": "<task-id>", "run_id": "<run-id>"}, ...]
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
# No side effects on source. set -u / set -e safe. Bash 3.2 compatible.

# shellcheck disable=SC2034 # Globals are read by sourcing callers.
FM_ESTATE_HOLD_SCHEMA="fm-estate-hold.v1"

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
  local state=$1 file parsed mode actor set_at set_at_epoch has_reason reason stopped_json stopped_val_json
  FM_ESTATE_HOLD_FILE=$(fm_estate_hold_file "$state")
  FM_ESTATE_HOLD_MODE=
  FM_ESTATE_HOLD_ACTOR=
  FM_ESTATE_HOLD_SET_AT=
  FM_ESTATE_HOLD_SET_AT_EPOCH=
  FM_ESTATE_HOLD_REASON=
  FM_ESTATE_HOLD_HAS_REASON=0
  FM_ESTATE_HOLD_STOPPED_JSON='[]'
  FM_ESTATE_HOLD_STOPPED_LIST=
  FM_ESTATE_HOLD_STOPPED_VALIDATIONS_JSON='[]'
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
  if ! parsed=$(jq -er --arg want "$FM_ESTATE_HOLD_SCHEMA" '
    if type != "object" then error("not a JSON object")
    elif .schema != $want then error("unsupported schema")
    elif (.mode != "finish" and .mode != "stop") then error("invalid mode")
    elif (.actor | type != "string" or length == 0) then error("missing actor")
    elif (.set_at | type != "string" or length == 0) then error("missing set_at")
    elif (.set_at_epoch | type != "number" or (floor != .)) then error("invalid set_at_epoch")
    elif (.reason != null and (.reason | type != "string")) then error("invalid reason")
    elif (.stopped_workers != null and ((.stopped_workers | type != "array") or any(.stopped_workers[]; type != "string" or length == 0))) then error("invalid stopped_workers")
    elif (.stopped_validations != null and ((.stopped_validations | type != "array") or any(.stopped_validations[]; type != "object" or (.task | type != "string" or length == 0) or (.run_id | type != "string" or length == 0)))) then error("invalid stopped_validations")
    else
      [
        .mode,
        .actor,
        .set_at,
        (.set_at_epoch | tostring),
        (if .reason == null then "0" else "1" end),
        (.stopped_workers // [] | tojson),
        (.stopped_validations // [] | tojson)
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
    IFS= read -r stopped_val_json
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
  FM_ESTATE_HOLD_STOPPED_VALIDATIONS_JSON=${stopped_val_json:-[]}
  return 0
}

# Atomically write <state-dir>/estate-hold.json.
# Caller should hold fm_estate_hold_lock_path <state-dir>.
fm_estate_hold_write() {  # <state-dir> <mode> <actor> <set-at> <set-at-epoch> <has-reason> <reason> <stopped-json> [stopped-validations-json]
  local state=$1 mode=$2 actor=$3 set_at=$4 set_at_epoch=$5 has_reason=$6 reason=$7
  local stopped_json=${8:-[]} stopped_val_json=${9:-[]}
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
    --argjson stopped_val "$stopped_val_json" \
    '{
      schema: $schema,
      mode: $mode,
      actor: $actor,
      set_at: $set_at,
      set_at_epoch: $set_at_epoch,
      reason: (if $has_reason == "1" then $reason else null end),
      stopped_workers: ($stopped | unique),
      stopped_validations: ($stopped_val | unique_by([.task, .run_id]))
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

# Mark <task-id>'s park record (state/<id>.control-parked, format owned by
# bin/fm-control.sh record_control_park) as work the stop hold ended, keeping
# its recorded outcome. Without a record the worker was not proven stopped.
fm_estate_hold_mark_task() {  # <state-dir> <task-id>
  local park="$1/$2.control-parked" record tmp
  record=$(cat -- "$park" 2>/dev/null) || record=
  case " $record " in *' hold=estate '*) return 0 ;; esac
  [ -n "$record" ] || record="parked_at=$(date +%s) outcome=unconfirmed"
  tmp=$(mktemp "$1/.$2.control-parked.XXXXXX") || return 1
  if printf '%s hold=estate\n' "$record" > "$tmp" && mv -f "$tmp" "$park"; then
    return 0
  fi
  rm -f "$tmp"
  return 1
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
#   FM_ESTATE_HOLD_RUNNING_JSON   JSON array of task ids
# Never starts a herdr or rex server.
fm_estate_hold_running_workers() {  # <state-dir>
  local state=$1 meta id kind backend target agent_state running_list="" count=0
  FM_ESTATE_HOLD_RUNNING_COUNT=0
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
  if [ "$count" -eq 0 ]; then
    FM_ESTATE_HOLD_RUNNING_JSON='[]'
  elif command -v jq >/dev/null 2>&1; then
    FM_ESTATE_HOLD_RUNNING_JSON=$(printf '%s' "$running_list" | jq -Rsc 'split("\n") | map(select(length > 0))')
  fi
  return 0
}
