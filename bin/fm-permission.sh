#!/usr/bin/env bash
# fm-permission.sh - see and answer the permission prompts this home's sessions
# are stopped at, and read how earlier ones were answered.
#
# Usage:
#   fm-permission.sh list [--fleet]                 prompts waiting now
#   fm-permission.sh log [--fleet] [--limit <n>]    finished prompts, newest first
#   fm-permission.sh approve <id>                   allow that prompt once
#   fm-permission.sh deny <id> [<reason>]           refuse it; the session gets the reason
#   fm-permission.sh answer <id> <text>             answer a waiting question
#   fm-permission.sh sweep                          close items whose session is gone
#
# Every command prints one JSON object. `list` prints {"mode", "prompts": [...]}
# and `log` prints {"entries": [...]}; --fleet adds the local second mates'
# homes, and each entry's `home` says where to send an answer. The fields are the
# ones bin/fm-permission-lib.sh lists. The setting itself is changed with
# bin/fm-settings.sh; docs/permission-prompts.md owns the contract.
#
# approve, deny, and answer hand the answer to the hook process that is holding
# exactly that prompt, which checks again that the prompt is still showing. They
# never type into a session. They exit 0 with {"result", ...} once the prompt
# took the answer, and 1 with {"error"} when it is no longer showing or changed;
# nothing was sent then. Exit 2 is bad usage.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-quarterdeck-lib.sh
. "$SCRIPT_DIR/fm-quarterdeck-lib.sh"
# shellcheck source=bin/fm-permission-lib.sh
. "$SCRIPT_DIR/fm-permission-lib.sh"
umask 077

usage() {
  sed -n '2,/^set -u$/p' "${BASH_SOURCE[0]}" | sed '$d; s/^# \{0,1\}//' >&2
  exit 2
}
refuse() { jq -cn --arg error "$1" '{error: $error}'; exit 1; }

# state_dirs: this home's state directory, and with --fleet each local second mate's.
FLEET=0
state_dirs() {
  local meta home
  printf '%s\n' "$STATE"
  [ "$FLEET" = 1 ] || return 0
  for meta in "$STATE"/*.meta; do
    grep -qsx 'kind=secondmate' "$meta" || continue
    home=$(sed -n 's/^home=//p' "$meta" | tail -n 1)
    [ -z "$home" ] || [ ! -d "$home/state" ] || printf '%s\n' "$home/state"
  done
}

cmd_list() {
  local dir open
  while IFS= read -r dir; do
    for open in "$dir"/permission-prompts/open/*/; do
      [ -f "$open/request.json" ] && [ ! -f "$open/settled" ] && fm_permission_live "$open" && cat "$open/request.json"
    done
  done < <(state_dirs) | jq -cs --arg mode "$(fm_permission_mode)" '{mode: $mode, prompts: sort_by(.askedAt)}'
}

cmd_log() {  # <limit>
  local dir
  while IFS= read -r dir; do
    [ ! -f "$dir/permission-prompts/log.jsonl" ] || tail -n "$1" "$dir/permission-prompts/log.jsonl"
  done < <(state_dirs) | jq -cRn --argjson limit "$1" '[inputs | fromjson?] | {entries: (sort_by(.answeredAt) | reverse | .[:$limit])}'
}

cmd_answer() {  # <id> <kind> <text>
  local open="$FM_PERMISSION_DIR/open/$1" i=0 entry gone='that prompt is no longer showing, so nothing was sent'
  fm_permission_id_valid "$1" || usage
  if [ ! -f "$open/request.json" ] || [ -f "$open/settled" ] || ! fm_permission_live "$open"; then refuse "$gone"; fi
  [ "$(jq -r .kind "$open/request.json")" = "$2" ] || refuse "that is not a waiting $2"
  [ "$(jq -r .answerable "$open/request.json")" = true ] || refuse 'that one can only be answered in the session itself'
  if [ "$2" = question ] && [ "$(jq -r '.tool_input.questions | length' "$open/payload.json" 2>/dev/null || printf 1)" -gt 1 ]; then
    if fm_quarterdeck_enabled "$CONFIG"; then
      refuse 'that form has several questions; answer each one on the Waiting on you page'
    fi
    refuse 'that one can only be answered in the session itself'
  fi
  if [ "$2" = question ] && jq -e '[.tool_input.questions[]? | .multiSelect == true] | any' "$open/payload.json" >/dev/null 2>&1; then
    if fm_quarterdeck_enabled "$CONFIG"; then
      refuse 'that question takes several picks; answer it on the Waiting on you page'
    fi
    refuse 'that one can only be answered in the session itself'
  fi
  jq -cn --arg answer "$3" '{answer: $answer}' | fm_permission_put "$open/answer.json" 2>/dev/null || refuse "$gone"
  while [ "$i" -lt 100 ]; do
    entry=$(jq -cR --arg id "$1" 'fromjson? | select(.id == $id)' "$FM_PERMISSION_LOG" 2>/dev/null | tail -n 1)
    if [ -n "$entry" ]; then
      [ "$(jq -r .by <<<"$entry")" = captain ] || refuse "$gone"
      jq -c '{result: .answer, id, session, text, reason}' <<<"$entry"
      return 0
    fi
    sleep 0.1
    i=$((i + 1))
  done
  rm -f "$open/answer.json"
  refuse 'the session did not take the answer in time; check whether the prompt is still showing'
}

cmd_sweep() {
  local open request closed=0
  for open in "$FM_PERMISSION_DIR"/open/*/; do
    if [ ! -f "$open/request.json" ] || fm_permission_live "$open"; then continue; fi
    if [ ! -f "$open/settled" ]; then
      request=$(cat "$open/request.json")
      printf '{"result":"That prompt is no longer showing, so nothing was sent.","status":"failed","by":"session"}\n' | fm_permission_put "$open/settled"
      fm_permission_log "$request" ended session 'the session ended with the prompt unanswered'
    fi
    fm_permission_settled "$open"
    [ -e "$open" ] || closed=$((closed + 1))
  done
  jq -cn --argjson closed "$closed" '{closed: $closed}'
}

command=${1:-}
[ "$#" -eq 0 ] || shift
case "$command" in
  list | log)
    limit=50
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --fleet) FLEET=1 ;;
        --limit) shift; limit=${1:-}; case "$limit" in '' | 0* | *[!0-9]*) usage ;; esac ;;
        *) usage ;;
      esac
      shift
    done
    if [ "$command" = list ]; then cmd_list; else cmd_log "$limit"; fi
    ;;
  approve) [ "$#" -eq 1 ] || usage; cmd_answer "$1" permission Approve ;;
  deny) [ "$#" -eq 1 ] || [ "$#" -eq 2 ] || usage; cmd_answer "$1" permission "Deny: ${2:-}" ;;
  answer) [ "$#" -eq 2 ] && [ -n "$2" ] || usage; cmd_answer "$1" question "$2" ;;
  sweep) [ "$#" -eq 0 ] || usage; cmd_sweep ;;
  *) usage ;;
esac
