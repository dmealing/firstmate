# shellcheck shell=bash
# fm-plan-parent-lib.sh - give a new backlog item its parent in the Quarterdeck Plan.
#
# Sourced by bin/fm-tasks-axi.sh (every `add`) and bin/fm-captain-hold.sh (a new
# captain question). The Plan is written only through `work-axi`, under the
# backlog id and this home's Plan label; its timed backlog copy never changes
# the parent of an item it already holds.
#
# A home is in the Plan only when work-axi and jq are on PATH, the store exists
# (WORK_DB_PATH, default ~/.local/state/firstmate/work.sqlite), and Quarterdeck's
# config.json (QUARTERDECK_HOME, default <XDG data>/firstmate-quarterdeck) lists
# this home in `fleetHomes` with its data directory at <home>/data. Every other
# home is left alone.

# Print this home's Plan label, or return 1 when the home is not in the Plan.
fm_plan_home_label() {  # <home> <data-dir>
  local config entry
  command -v work-axi >/dev/null 2>&1 && command -v jq >/dev/null 2>&1 || return 1
  [ -f "${WORK_DB_PATH:-${HOME:-}/.local/state/firstmate/work.sqlite}" ] || return 1
  [ "$2" -ef "$1/data" ] || return 1
  config=${QUARTERDECK_HOME:-${XDG_DATA_HOME:-${HOME:-}/.local/share}/firstmate-quarterdeck}/config.json
  [ -f "$config" ] || return 1
  while IFS= read -r entry; do
    if [[ "$entry" == *=* ]] && [ "${entry#*=}" -ef "$1" ]; then
      printf '%s\n' "${entry%%=*}"
      return 0
    fi
  done < <(jq -r '.fleetHomes[]? | strings' "$config" 2>/dev/null)
  return 1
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

# The work type the Plan's backlog copy would guess; it never retypes a task it
# already holds, so a task recorded here needs the same guess.
fm_plan_work_type() {  # <kind> <title>
  local title rule
  [ "$1" != scout ] || { printf 'research\n'; return 0; }
  title=" $(printf '%s' "$2" | tr '[:upper:]' '[:lower:]' | tr -c '[:alnum:]' ' ') "
  for rule in \
    'design:design|architect|architecture|mockup|wireframe|spec|proposal|rfc' \
    'research:scout|research|investigate|investigation|study|explore|exploration|audit|benchmark|survey|compare|replay|evaluate|evaluation' \
    'bug:fix|fixes|fixed|fixing|bug|broken|crash|crashes|crashing|flake|flaky|hang|hangs|hanging|leak|leaks|leaking|stale|wrong|missing|prevent|stop|error|fail|fails|failed|failing|failure|regression|race' \
    'operation:migrate|migration|deploy|deployment|release|upgrade|rotate|rotation|install|backup|restore|switch|cut over|cutover|redeploy|provision|onboard' \
    'chore:chore|refactor|cleanup|clean up|trim|rename|lint|format|deps|bump|doc|docs|documentation|tidy|housekeeping'; do
    if [[ "$title" =~ \ (${rule#*:})\  ]]; then
      printf '%s\n' "${rule%%:*}"
      return 0
    fi
  done
  printf 'feature\n'
}

# Record task <id> under <epic> (empty: the home's Unsorted epic). A task the
# Plan already holds is moved. Prints work-axi's error on failure.
fm_plan_record() {  # <label> <id> <title> <kind> <epic>
  local out parent=()
  [ -z "$5" ] || parent=(--parent "$5")
  out=$(work-axi add task "$2" --name "${3:0:120}" --home "$1" --by firstmate \
    --type "$(fm_plan_work_type "$4" "$3")" ${parent[@]+"${parent[@]}"} 2>&1) && return 0
  if fm_plan_show "$2"; then
    [ -n "$5" ] || return 0
    out=$(work-axi move "$2" --parent "$5" 2>&1) && return 0
  fi
  printf '%s\n' "$out" >&2
  return 1
}
