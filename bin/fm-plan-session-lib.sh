# shellcheck shell=bash
# fm-plan-session-lib.sh - record a session's end in the Quarterdeck Plan.
#
# Sourced by bin/fm-teardown.sh (before state/<id>.meta is removed, on ordinary
# clean-up, --keep-branch, and estate clean-up) and bin/fm-spawn.sh (when a
# relaunch replaces an earlier launch).
#
# Opt-in per home: does nothing unless config/quarterdeck (or its compatibility
# alias config/attention-ledger) exists. When enabled, runs:
#   work-axi session end <launch-key> --home <home> --reason <reason>
# bounded at FM_PLAN_SESSION_END_TIMEOUT seconds (default 5). When work-axi is
# missing, exits non-zero, or hits the bound, appends one compact JSON line to
# <state-dir>/plan-waiting.jsonl:
#   {"v":1,"kind":"session-end","key":"<launch key>","reason":"completed|replaced|stopped|lost","at":"<UTC time, ISO>"}
# and returns 0, so clean-up and relaunch never fail or wait on the Plan.
# Repeat-safe: work-axi session end is idempotent on already-ended rows, and
# the waiting file skips keys it already holds as session-end.
#
# set -u / set -e safe.

if [ -n "${_FM_PLAN_SESSION_LIB_SOURCED:-}" ]; then
  return 0
fi
_FM_PLAN_SESSION_LIB_SOURCED=1

_FM_PLAN_SESSION_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
if ! declare -F fm_run_timed >/dev/null 2>&1; then
  # shellcheck source=bin/fm-timeout-lib.sh disable=SC1091
  . "$_FM_PLAN_SESSION_DIR/fm-timeout-lib.sh"
fi

_fm_plan_session_home_name() {  # <home> <config-dir>
  local home=$1 config=$2 qd_config entry qd_file='' id=''
  qd_config=${QUARTERDECK_HOME:-${XDG_DATA_HOME:-${HOME:-}/.local/share}/firstmate-quarterdeck}/config.json
  if [ -f "$qd_config" ] && command -v jq >/dev/null 2>&1; then
    while IFS= read -r entry; do
      if [[ "$entry" == *=* ]] && [ "${entry#*=}" -ef "$home" ]; then
        printf '%s\n' "${entry%%=*}"
        return 0
      fi
    done < <(jq -r '.fleetHomes[]? | strings' "$qd_config" 2>/dev/null)
  fi
  if [ -f "$config/quarterdeck" ]; then
    qd_file="$config/quarterdeck"
  elif [ -f "$config/attention-ledger" ]; then
    qd_file="$config/attention-ledger"
  fi
  if [ -n "$qd_file" ]; then
    id=$(awk '
      /^[[:space:]]*(#|$)/ { next }
      {
        line = $0
        sub(/^[[:space:]]+/, "", line)
        split(line, parts, "=")
        name = parts[1]
        sub(/[[:space:]]+$/, "", name)
        if (name != "home-id") next
        val = substr(line, index(line, "=") + 1)
        sub(/^[[:space:]]+/, "", val)
        sub(/[[:space:]]+$/, "", val)
        found = val
      }
      END { if (found != "") print found }
    ' "$qd_file" 2>/dev/null) || id=
  fi
  if [ -z "$id" ] && [ -f "$home/.fm-secondmate-home" ] && [ ! -L "$home/.fm-secondmate-home" ]; then
    id=$(head -n 1 "$home/.fm-secondmate-home" 2>/dev/null || true)
  fi
  [ -n "$id" ] || id=main
  printf '%s\n' "$id"
}

_fm_plan_session_queue_end() {  # <state-dir> <launch-key> <reason>
  local state=$1 launch_key=$2 reason=$3 waiting at line='' esc_key
  [ -d "$state" ] || return 0
  waiting="$state/plan-waiting.jsonl"
  [ ! -L "$waiting" ] || return 0
  if [ -e "$waiting" ] && [ ! -f "$waiting" ]; then
    return 0
  fi
  esc_key=${launch_key//\\/\\\\}
  esc_key=${esc_key//\"/\\\"}
  esc_key=$(printf '%s' "$esc_key" | tr -d '\r\n\t')
  if [ -f "$waiting" ]; then
    if command -v jq >/dev/null 2>&1; then
      if jq -R --arg key "$launch_key" \
          'fromjson? | select(type == "object" and .kind == "session-end" and .key == $key) | "found"' \
          "$waiting" 2>/dev/null | grep -q .; then
        return 0
      fi
    elif grep -Fq -- "\"kind\":\"session-end\",\"key\":\"$esc_key\"" "$waiting" 2>/dev/null; then
      return 0
    fi
  fi
  at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  if command -v jq >/dev/null 2>&1; then
    line=$(jq -cn --arg key "$launch_key" --arg reason "$reason" --arg at "$at" \
      '{v:1,kind:"session-end",key:$key,reason:$reason,at:$at}' 2>/dev/null) || line=
  fi
  if [ -z "$line" ]; then
    line="{\"v\":1,\"kind\":\"session-end\",\"key\":\"$esc_key\",\"reason\":\"$reason\",\"at\":\"$at\"}"
  fi
  printf '%s\n' "$line" >> "$waiting" 2>/dev/null || true
}

fm_plan_session_end() {  # <home> <state-dir> <config-dir> <launch-key> [<reason>]
  local home=${1:-} state=${2:-} config=${3:-} launch_key=${4:-} reason=${5:-completed}
  local timeout home_name
  [ -n "$config" ] || return 0
  [ -e "$config/quarterdeck" ] || [ -e "$config/attention-ledger" ] || return 0
  case "$launch_key" in
    ''|legacy-*) return 0 ;;
  esac
  case "$reason" in
    completed|replaced|stopped|lost) ;;
    *) reason=completed ;;
  esac
  timeout=${FM_PLAN_SESSION_END_TIMEOUT:-5}
  case "$timeout" in
    ''|0|*[!0-9]*) timeout=5 ;;
  esac
  if command -v work-axi >/dev/null 2>&1; then
    home_name=$(_fm_plan_session_home_name "$home" "$config")
    [ -n "$home_name" ] || home_name=main
    if fm_run_timed "$timeout" work-axi session end "$launch_key" --home "$home_name" --reason "$reason" </dev/null >/dev/null 2>&1; then
      return 0
    fi
  fi
  _fm_plan_session_queue_end "$state" "$launch_key" "$reason"
  return 0
}
