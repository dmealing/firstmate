# shellcheck shell=bash
# fm-plan-parent-lib.sh - give a new backlog item its parent in the Quarterdeck Plan
# and report whether an estate's project list is owned by the Plan.
#
# Sourced by bin/fm-tasks-axi.sh (every `add`), bin/fm-lavish-url.sh (`route --file`),
# bin/fm-plan-refresh.sh (which copies every other backlog change right after it
# is made), bin/fm-settings.sh, bin/fm-home-seed.sh, bin/fm-quarterdeck.sh,
# bin/fm-brief.sh, and bin/fm-watch.sh (the last three only for this home's
# Plan label). The Plan is written
# only through `work-axi`, under the backlog id and this home's Plan label; its
# backlog copy never changes the parent of an item it already holds.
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

# Answer whether <home> has its project list owned by the Quarterdeck Plan
# (`listsSource` in $QUARTERDECK_HOME/config.json).
#   0: switched on; prints the estate name to stdout and sets FM_PLAN_LISTS_ESTATE.
#   1: not switched on (missing config.json, missing listsSource key, or this
#      home is not switched on).
#   2: config.json is present but unreadable or malformed; prints a plain error
#      to stderr and sets FM_PLAN_LISTS_ERROR. Callers must stop any write to
#      data/projects.md rather than falling back to editing the file.
# shellcheck disable=SC2034 # Sets output globals read by the sourcing caller.
fm_plan_lists_estate() {  # <home> [data-dir]
  local home=$1 data=${2:-} config switched fleet_entries key entry matched_fleet unresolved homes name records
  FM_PLAN_LISTS_ESTATE=
  FM_PLAN_LISTS_ERROR=
  if [ -n "$data" ] && [ ! "$data" -ef "$home/data" ]; then
    return 1
  fi
  config=${QUARTERDECK_HOME:-${XDG_DATA_HOME:-${HOME:-}/.local/share}/firstmate-quarterdeck}/config.json
  if [ ! -e "$config" ] && [ ! -L "$config" ]; then
    return 1
  fi
  if [ ! -f "$config" ] || [ ! -r "$config" ]; then
    FM_PLAN_LISTS_ERROR="Quarterdeck config is unreadable: $config"
    printf '%s\n' "$FM_PLAN_LISTS_ERROR" >&2
    return 2
  fi
  if ! command -v jq >/dev/null 2>&1; then
    FM_PLAN_LISTS_ERROR="jq is required to read Quarterdeck config: $config"
    printf '%s\n' "$FM_PLAN_LISTS_ERROR" >&2
    return 2
  fi
  if ! jq -e 'type == "object"
    and (.fleetHomes == null or (.fleetHomes | type == "array"))
    and (.listsSource == null or (.listsSource | type == "object"))' "$config" >/dev/null 2>&1; then
    FM_PLAN_LISTS_ERROR="Quarterdeck config is unreadable or malformed: $config"
    printf '%s\n' "$FM_PLAN_LISTS_ERROR" >&2
    return 2
  fi
  switched=$(jq -r '.listsSource // {} | to_entries[] | select(.value == "work-db") | .key' "$config")
  [ -n "$switched" ] || return 1

  fleet_entries=$(jq -r '.fleetHomes[]? | strings' "$config")
  unresolved=0
  while IFS= read -r key; do
    [ -n "$key" ] || continue
    matched_fleet=0
    while IFS= read -r entry; do
      if [[ "$entry" == *=* ]] && [ "${entry%%=*}" = "$key" ]; then
        matched_fleet=1
        if [ "${entry#*=}" -ef "$home" ]; then
          FM_PLAN_LISTS_ESTATE=$key
          printf '%s\n' "$key"
          return 0
        fi
      fi
    done <<<"$fleet_entries"
    [ "$matched_fleet" -eq 1 ] || unresolved=1
  done <<<"$switched"

  if [ "$unresolved" -eq 1 ] && command -v work-axi >/dev/null 2>&1; then
    homes=$(fm_run_timed "$FM_PLAN_HOME_LABEL_TIMEOUT" work-axi home list --json 2>/dev/null) || homes=
    while IFS=$'\t' read -r name records; do
      if [ "$records" -ef "$home" ] \
        && jq -e --arg n "$name" '.listsSource[$n] == "work-db"' "$config" >/dev/null 2>&1; then
        FM_PLAN_LISTS_ESTATE=$name
        printf '%s\n' "$name"
        return 0
      fi
    done < <(jq -r '.homes[]? | select(.host == null and .records_path != null) | [.name, .records_path] | @tsv' <<<"$homes" 2>/dev/null)
  fi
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

# Set FM_PLAN_PROJECT to the name of the Plan's project for <repo>, a backlog
# row's repository: the one with the origin of the clone in <projects-dir>/<repo>,
# else the one named <repo>, else the only one whose repository is called <repo>.
# Returns 1 when there is none, 2 when the Plan could not be read.
fm_plan_project_of() {  # <projects-dir> <repo>
  local origin ref out name=${2##*/}
  FM_PLAN_PROJECT=
  origin=$(git -C "$1/$2" config --local --get remote.origin.url 2>/dev/null) || origin=
  for ref in "$origin" "$2"; do
    [ -n "$ref" ] || continue
    if out=$(work-axi project show "$ref" --json 2>&1); then
      FM_PLAN_PROJECT=$(jq -r '.project.name // empty' <<<"$out" 2>/dev/null)
      [ -n "$FM_PLAN_PROJECT" ] || return 2
      return 0
    fi
    case "$out" in *'unknown project'*) ;; *) return 2 ;; esac
  done
  out=$(work-axi project list --json 2>/dev/null) || return 2
  FM_PLAN_PROJECT=$(jq -r --arg name "$name" '[.projects[] | select((.origin // "" | split("/") | last) == $name) | .name]
    | if length == 1 then .[0] else empty end' <<<"$out" 2>/dev/null) || return 2
  [ -n "$FM_PLAN_PROJECT" ]
}

# True when a project of the Plan asks for documents or sizes.
fm_plan_has_rules() {
  local name
  while IFS= read -r name; do
    work-axi project show "$name" --json 2>/dev/null \
      | jq -e '(.document_rules // [] | length > 0) or .project.size_since != null' >/dev/null 2>&1 && return 0
  done < <(work-axi project list --json 2>/dev/null | jq -r '.projects[]?.name' 2>/dev/null)
  return 1
}

# Record task <id> in the Plan at its place: `--parent <epic>`,
# `--new-epic <name> --initiative <key>`, or `--unsorted <why>`. <project>,
# when there is one, is its project there (fm_plan_project_of). A task the Plan already holds as this home's task is moved
# there, or for `--unsorted` gets the reason as a note. A key held by anything
# else is left alone and sets FM_PLAN_KEY_TAKEN=1.
# Further work-axi add flags (such as --asked, --right-away, --piece-of, --bug, --urgent,
# --size-hours, and --type) may follow the place; they reach a new task only. When work-axi holds
# a new task back as a waiting idea instead of adding it to the Plan,
# FM_PLAN_HELD_BACK=1 is set and fm_plan_record returns 0.
# FM_PLAN_ADD holds the work-axi arguments that add it. Prints work-axi's error on
# failure.
fm_plan_record() {  # <label> <id> <title> <kind> <project> <place-flag> <value> [--initiative <key>] [<add-flag>...]
  local label=$1 id=$2 project=$5 out rc=0 arg type='' skip_next=0
  # shellcheck disable=SC2034 # Read by bin/fm-tasks-axi.sh.
  FM_PLAN_KEY_TAKEN=0
  # shellcheck disable=SC2034 # Read by bin/fm-tasks-axi.sh.
  FM_PLAN_HELD_BACK=0
  FM_PLAN_ADD=(add task "$id" --name "${3:0:120}" --home "$label" --by firstmate)
  case "$4" in scout|captain) type=research ;; esac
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
  [ -z "$project" ] || FM_PLAN_ADD+=(--project "$project")
  out=$(work-axi "${FM_PLAN_ADD[@]}" --json 2>&1) || rc=$?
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

# Make the Plan's task for the captain question <id>, which is about to close,
# one that ends with its answer: research that is done once accepted. Otherwise
# the Plan copies the closed row as a feature, which stays at `merged` for ever
# because it has no approved documents. A question the Plan does not know yet is
# added in <epic> (else as unsorted) on the captain's <answer>; with no answer,
# as when a supervisor closes it, it stays out of the Plan. Returns 1 with the
# reason in FM_PLAN_JSON when the Plan did not take it.
fm_plan_question_closes() {  # <label> <id> <title> <epic> <answer>
  local label=$1 id=$2 rc=0 revision out added=0
  local -a place=(--unsorted 'a question for the captain that names no epic') ends=(--type research --done-when accepted)
  [ -z "$4" ] || place=(--parent "$4")
  fm_plan_show "$id" || rc=$?
  if [ "$rc" = 1 ]; then
    [ -n "$5" ] || return 0
    # One word alone is read as the id of a card.
    out=$(fm_run_timed 10 work-axi add task "$id" --name "${3:0:120}" --home "$label" --by firstmate \
      "${place[@]}" "${ends[@]}" --asked "The captain answered: ${5:0:500}" --json 2>&1) || added=$?
    # A Plan refresh may have added it first, as a feature.
    rc=0
    fm_plan_show "$id" || rc=$?
    [ "$rc" = 0 ] || [ "$added" = 0 ] || FM_PLAN_JSON=$out
  fi
  [ "$rc" = 0 ] || return 1
  revision=$(jq -r --arg home "$label" 'select(.item.level == "task" and .home.name == $home)
    | .item | select(.work_type != "research" or .done_when != "accepted") | .revision' <<<"$FM_PLAN_JSON") || return 1
  [ -n "$revision" ] || return 0
  FM_PLAN_JSON=$(fm_run_timed 10 work-axi edit "$id" --revision "$revision" "${ends[@]}" --no-approval \
    --reason 'a question for the captain' --by firstmate --json 2>&1)
}
