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
# bounded at FM_PLAN_SESSION_END_TIMEOUT seconds (default 5), with <home> named
# by fm_plan_home_label. When the home is not in the Plan, or work-axi is
# missing, exits non-zero, or hits the bound, appends one compact JSON line to
# <state-dir>/plan-waiting.jsonl under that file's lock, and logs it
# (bin/fm-plan-questions-lib.sh owns both):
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
if ! declare -F fm_plan_home_label >/dev/null 2>&1; then
  # shellcheck source=bin/fm-plan-parent-lib.sh disable=SC1091
  . "$_FM_PLAN_SESSION_DIR/fm-plan-parent-lib.sh"
fi

# A subshell, so the waiting-file owner reads this home's paths without changing
# the caller's.
_fm_plan_session_queue_end() (  # <home> <state-dir> <config-dir> <launch-key> <reason>
  [ -d "$2" ] || exit 0
  FM_HOME=$1 STATE=$2 CONFIG=$3
  launch_key=$4 reason=$5
  # shellcheck source=bin/fm-wake-lib.sh disable=SC1091
  declare -F fm_lock_acquire_wait_max >/dev/null 2>&1 || . "$_FM_PLAN_SESSION_DIR/fm-wake-lib.sh"
  # shellcheck source=bin/fm-quarterdeck-lib.sh disable=SC1091
  . "$_FM_PLAN_SESSION_DIR/fm-quarterdeck-lib.sh"
  # shellcheck source=bin/fm-plan-questions-lib.sh disable=SC1091
  . "$_FM_PLAN_SESSION_DIR/fm-plan-questions-lib.sh"
  STATE=$2
  waiting=$(fm_plan_waiting_file)
  [ ! -L "$waiting" ] || exit 0
  if [ -e "$waiting" ] && [ ! -f "$waiting" ]; then
    exit 0
  fi
  esc_key=${launch_key//\\/\\\\}
  esc_key=${esc_key//\"/\\\"}
  esc_key=$(printf '%s' "$esc_key" | tr -d '\r\n\t')
  if ! fm_plan_waiting_lock; then
    printf 'fm-plan-session: the waiting file is busy; the end of session %s was not recorded\n' "$launch_key" >&2
    exit 0
  fi
  trap fm_plan_waiting_unlock EXIT
  if [ -f "$waiting" ]; then
    if command -v jq >/dev/null 2>&1; then
      if jq -R --arg key "$launch_key" \
          'fromjson? | select(type == "object" and .kind == "session-end" and .key == $key) | "found"' \
          "$waiting" 2>/dev/null | grep -q .; then
        exit 0
      fi
    elif grep -Fq -- "\"kind\":\"session-end\",\"key\":\"$esc_key\"" "$waiting" 2>/dev/null; then
      exit 0
    fi
  fi
  at=$(fm_plan_now)
  line=
  if command -v jq >/dev/null 2>&1; then
    line=$(jq -cn --arg key "$launch_key" --arg reason "$reason" --arg at "$at" \
      '{v:1,kind:"session-end",key:$key,reason:$reason,at:$at}' 2>/dev/null) || line=
  fi
  if [ -z "$line" ]; then
    line="{\"v\":1,\"kind\":\"session-end\",\"key\":\"$esc_key\",\"reason\":\"$reason\",\"at\":\"$at\"}"
  fi
  if printf '%s\n' "$line" >> "$waiting" 2>/dev/null; then
    fm_plan_waiting_note "$line" waiting || true
  fi
)

fm_plan_session_end() {  # <home> <state-dir> <config-dir> <launch-key> [<reason>]
  local home=${1:-} state=${2:-} config=${3:-} launch_key=${4:-} reason=${5:-completed}
  local timeout label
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
  if label=$(export FM_PLAN_HOME_LABEL_TIMEOUT=$timeout; fm_plan_home_label "$home" "$home/data") \
    && fm_run_timed "$timeout" work-axi session end "$launch_key" --home "$label" --reason "$reason" </dev/null >/dev/null 2>&1; then
    return 0
  fi
  _fm_plan_session_queue_end "$home" "$state" "$config" "$launch_key" "$reason"
  return 0
}
