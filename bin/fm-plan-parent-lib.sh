# shellcheck shell=bash
# fm-plan-parent-lib.sh - give a new backlog item its parent in the Quarterdeck Plan.
#
# Sourced by bin/fm-tasks-axi.sh (every `add`), bin/fm-captain-hold.sh (a new
# captain question), bin/fm-lavish-url.sh (`route --file`), and
# bin/fm-plan-refresh.sh, which copies every other backlog change right after it
# is made. The Plan is written only through `work-axi`, under the backlog id and
# this home's Plan label; its backlog copy never changes the parent of an item it
# already holds.
#
# A home is in the Plan only when work-axi and jq are on PATH, the store exists
# (WORK_DB_PATH, default ~/.local/state/firstmate/work.sqlite), and Quarterdeck's
# config.json (QUARTERDECK_HOME, default <XDG data>/firstmate-quarterdeck) lists
# this home in `fleetHomes` with its data directory at <home>/data. Every other
# home is left alone.

# How long the `work-axi home list` lookup may take before falling back to the
# fleetHomes name. The launch-path callers (bin/fm-plan-start-lib.sh,
# bin/fm-plan-checks-lib.sh) bound each of their own Plan calls with
# fm_run_timed, so this must stay well under their bounds.
FM_PLAN_HOME_LABEL_TIMEOUT=10

# shellcheck source=bin/fm-timeout-lib.sh disable=SC1091
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/fm-timeout-lib.sh"

# Print this home's Plan label, or return 1 when the home is not in the Plan.
# The label is the name of the local Plan home whose records_path is <home>, or
# the `fleetHomes` name when none matches, work-axi cannot list homes, or the
# listing times out.
fm_plan_home_label() {  # <home> <data-dir>
  local config entry name records homes
  command -v work-axi >/dev/null 2>&1 && command -v jq >/dev/null 2>&1 || return 1
  [ -f "${WORK_DB_PATH:-${HOME:-}/.local/state/firstmate/work.sqlite}" ] || return 1
  [ "$2" -ef "$1/data" ] || return 1
  config=${QUARTERDECK_HOME:-${XDG_DATA_HOME:-${HOME:-}/.local/share}/firstmate-quarterdeck}/config.json
  [ -f "$config" ] || return 1
  while IFS= read -r entry; do
    if [[ "$entry" == *=* ]] && [ "${entry#*=}" -ef "$1" ]; then
      homes=$(fm_run_timed "$FM_PLAN_HOME_LABEL_TIMEOUT" work-axi home list --json 2>/dev/null) || homes=
      while IFS=$'\t' read -r name records; do
        if [ "$records" -ef "$1" ]; then
          printf '%s\n' "$name"
          return 0
        fi
      done < <(jq -r '.homes[]? | select(.host == null and .records_path != null) | [.name, .records_path] | @tsv' <<<"$homes" 2>/dev/null)
      printf '%s\n' "${entry%%=*}"
      return 0
    fi
  done < <(jq -r '.fleetHomes[]? | strings' "$config" 2>/dev/null)
  return 1
}

# Print the choices a new task has for its place.
fm_plan_choices() {  # <label>
  printf '%s\n' 'pass exactly one of --epic <key>, --new-epic "<name>" --initiative <key>, or --unsorted "<why its place is unclear>"' \
    "  list epics: work-axi list --level epic --home $1" \
    "  list initiatives: work-axi list --level initiative --home $1"
}

# Read one Plan item. FM_PLAN_JSON holds it; returns 1 when the Plan has no such
# key and 2 when the Plan could not be read.
fm_plan_show() {  # <key>
  FM_PLAN_JSON=$(work-axi show "$1" --json 2>&1) && return 0
  case "$FM_PLAN_JSON" in *'unknown work item'*) return 1 ;; esac
  return 2
}

# Set FM_PLAN_EPIC to <key> when it is an epic, else to the epic of the task
# <key>. Returns 1 when there is none (or only an Unsorted one), 2 when the Plan
# could not be read.
fm_plan_epic_of() {  # <key>
  FM_PLAN_EPIC=
  fm_plan_show "$1" || return $?
  FM_PLAN_EPIC=$(jq -r 'if .item.level == "epic" then .item.key else (.parent | select(.level == "epic") | .key) // empty end' <<<"$FM_PLAN_JSON")
  case "$FM_PLAN_EPIC" in ''|unsorted|unsorted-*) FM_PLAN_EPIC=; return 1 ;; esac
}

# Record task <id> in the Plan at its place: `--parent <epic>`,
# `--new-epic <name> --initiative <key>`, or `--unsorted <why>`. <repo>, the
# row's repository, becomes its project when the Plan knows that project, and is
# left off otherwise. A task the Plan already holds as this home's task is moved
# there, or for `--unsorted` gets the reason as a note. A key held by anything
# else is left alone and sets FM_PLAN_KEY_TAKEN=1.
# Further work-axi add flags (such as --asked, --piece-of, --bug, --urgent, and
# --type) may follow the place; they reach a new task only. When work-axi holds
# a new task back as a waiting idea instead of adding it to the Plan,
# FM_PLAN_HELD_BACK=1 is set and fm_plan_record returns 0.
# FM_PLAN_ADD holds the work-axi arguments that add it. Prints work-axi's error on
# failure.
fm_plan_record() {  # <label> <id> <title> <kind> <repo> <place-flag> <value> [--initiative <key>] [<add-flag>...]
  local label=$1 id=$2 repo=$5 out rc=0 arg type='' skip_next=0
  # shellcheck disable=SC2034 # Read by bin/fm-tasks-axi.sh.
  FM_PLAN_KEY_TAKEN=0
  # shellcheck disable=SC2034 # Read by bin/fm-tasks-axi.sh.
  FM_PLAN_HELD_BACK=0
  FM_PLAN_ADD=(add task "$id" --name "${3:0:120}" --home "$label" --by firstmate)
  [ "$4" != scout ] || type=research
  shift 5
  for arg in "$@"; do
    if [ "$skip_next" = 1 ]; then
      skip_next=0
      continue
    fi
    case "$arg" in
      --type) type=''; skip_next=1 ;;
      --type=*) type='' ;;
      --*) skip_next=1 ;;
    esac
  done
  [ -z "$type" ] || FM_PLAN_ADD+=(--type "$type")
  FM_PLAN_ADD+=("$@")
  if [ -n "$repo" ]; then
    out=$(work-axi "${FM_PLAN_ADD[@]}" --project "$repo" --json 2>&1) || rc=$?
    case "$rc:$out" in
      0:*) ;;
      *'unknown project'*) repo='' ;;
      *) FM_PLAN_ADD+=(--project "$repo") ;;
    esac
  fi
  if [ -z "$repo" ]; then
    rc=0
    out=$(work-axi "${FM_PLAN_ADD[@]}" --json 2>&1) || rc=$?
  fi
  if [ "$rc" -eq 0 ]; then
    if jq -e '(.result == "suggested" or .result == "already_suggested") or (.idea != null and .item == null)' <<<"$out" >/dev/null 2>&1; then
      # shellcheck disable=SC2034 # Read by bin/fm-tasks-axi.sh.
      FM_PLAN_HELD_BACK=1
      return 0
    fi
    [ "$1" = --unsorted ] && jq -e '.created == false' <<<"$out" >/dev/null 2>&1 || return 0
  elif ! fm_plan_show "$id"; then
    printf '%s\n' "$out" >&2
    return 1
  elif ! jq -e --arg home "$label" '.item.level == "task" and .home.name == $home' <<<"$FM_PLAN_JSON" >/dev/null; then
    # shellcheck disable=SC2034 # Read by bin/fm-tasks-axi.sh.
    FM_PLAN_KEY_TAKEN=1
    printf '%s\n' "$out" >&2
    return 1
  fi
  out=$(
    case "$1" in
      (--parent) work-axi move "$id" --parent "$2" ;;
      (--new-epic)
        work-axi add epic "$id-epic" --parent "$4" --name "$2" --home "$label" --by firstmate \
          && work-axi move "$id" --parent "$id-epic"
        ;;
      (--unsorted) work-axi note "$id" "Unsorted: $2" --by firstmate ;;
    esac 2>&1
  ) && return 0
  printf '%s\n' "$out" >&2
  return 1
}
