#!/usr/bin/env bash
# Print the weekly list of what was decided without the captain, as Markdown.
#
# Three parts, each saying "none" when it is empty:
#   1. The choices that data/decisions.md records as made by anyone but the
#      captain, in this home and in every local home that Quarterdeck's
#      config.json names in `fleetHomes`. Read are the table rows
#      `| date | decision | decided by | basis | record |`; a choice is the
#      captain's own when "decided by" begins with "captain". Dated list lines
#      and dated headings do not say who decided in a form a script can trust, so
#      they are counted and the file is named. Also names every team that merged work on or after
#      the start date whose data/decisions.md is missing or has no line dated on
#      or after that date; a team that merged nothing is not named.
#   2. Groups of bug fixes over the size that needs the captain's yes, which
#      never wait for that yes.
#   3. Five "does not apply" lines of feature documents, picked by chance.
# Parts 2 and 3 come from `work-axi week --since <date> --json`, which prints
# {"fix_groups":[{"ref","name","tasks","hours"}],
#  "not_needed":[{"ref","name","document","reason"}]}.
# Merged work per team comes from `work-axi pr list --state merged --json`,
# `work-axi list --level task --all --json`, and `work-axi home list --json`.
# When the Plan cannot be read those parts say so, and the script exits 1 after
# printing the rest, so that a missing part never looks like a quiet week.
#
# Reads only, and starts no agent. No timer runs it: the main session runs it in
# its weekly review and puts the list on one card.
#
# Usage: fm-weekly-choices.sh [--since <YYYY-MM-DD>]   (default: 7 days ago)
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"

usage() { echo "usage: fm-weekly-choices.sh [--since <YYYY-MM-DD>]"; }

SINCE=$(date -d '7 days ago' +%Y-%m-%d 2>/dev/null || date -v -7d +%Y-%m-%d)
case "${1:-}" in
  '') ;;
  -h|--help) usage; exit 0 ;;
  --since)
    if [ "$#" -ne 2 ] || ! [[ "$2" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]]; then usage >&2; exit 2; fi
    SINCE=$2
    ;;
  *) usage >&2; exit 2 ;;
esac
command -v jq >/dev/null 2>&1 || { echo "error: fm-weekly-choices.sh needs jq" >&2; exit 1; }

status=0

# Print the choices of one decisions file that are not the captain's own.
own_choices() {  # <home name> <decisions.md>
  awk -v since="$SINCE" -v home="$1" -v file="$2" '
    function trim(text) { gsub(/^[ \t]+|[ \t]+$/, "", text); gsub(/\001/, "|", text); return text }
    { gsub(/\\\|/, "\001") }
    /^\|[ \t]*[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9][ \t]*\|/ {
      split($0, cell, "|")
      date = trim(cell[2]); who = trim(cell[4]); why = trim(cell[5])
      if (date < since || tolower(who) ~ /^captain/) next
      printf "- %s, %s (%s): %s%s\n", date, who, home, trim(cell[3]), (why == "" ? "" : ". Why: " why)
    }
    /^(-|#+)[ \t]+(\*\*)?[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]/ {
      date = $0; sub(/^(-|#+)[ \t]+(\*\*)?/, "", date)
      if (substr(date, 1, 10) >= since) loose++
    }
    END { if (loose) printf "- %s: %d more %s not in the table and may hold choices, see %s\n", home, loose, (loose == 1 ? "line is" : "lines are"), file }
  ' "$2"
}

# Return 0 when <decisions.md> has at least one entry dated on or after $SINCE.
has_dated_line_since() {  # <decisions.md>
  awk -v since="$SINCE" '
    /^\|[ \t]*[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9][ \t]*\|/ {
      split($0, cell, "|")
      gsub(/^[ \t]+|[ \t]+$/, "", cell[2])
      if (cell[2] >= since) { found = 1; exit 0 }
    }
    /^- (\*\*)?[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]/ {
      date = $0; sub(/^- (\*\*)?/, "", date)
      if (substr(date, 1, 10) >= since) { found = 1; exit 0 }
    }
    /^#+[ \t]+(\*\*)?[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]/ {
      date = $0; sub(/^#+[ \t]+(\*\*)?/, "", date)
      if (substr(date, 1, 10) >= since) { found = 1; exit 0 }
    }
    END { exit(found ? 0 : 1) }
  ' "$1"
}

# Print `<name>\t<records_path>` for every Plan home that merged a PR on or
# after $SINCE. Fails when the Plan cannot be read.
merged_plan_homes() {
  local tmp
  tmp=$(mktemp -d) || return 1
  if ! fm_run_timed 30 work-axi pr list --state merged --json >"$tmp/prs.json" 2>/dev/null \
    || ! fm_run_timed 30 work-axi list --level task --all --json >"$tmp/tasks.json" 2>/dev/null \
    || ! fm_run_timed 30 work-axi home list --json >"$tmp/homes.json" 2>/dev/null; then
    rm -rf "$tmp"
    return 1
  fi
  if ! jq -er --arg since "$SINCE" \
    --slurpfile prs "$tmp/prs.json" \
    --slurpfile tasks "$tmp/tasks.json" \
    --slurpfile homes "$tmp/homes.json" '
      ($prs[0] | type == "object" and (.pull_requests | type == "array"))
      and ($tasks[0] | type == "object" and (.items | type == "array"))
      and ($homes[0] | type == "object" and (.homes | type == "array"))
    ' -n >/dev/null 2>&1; then
    rm -rf "$tmp"
    return 1
  fi
  jq -r --arg since "$SINCE" \
    --slurpfile prs "$tmp/prs.json" \
    --slurpfile tasks "$tmp/tasks.json" \
    --slurpfile homes "$tmp/homes.json" '
      ($tasks[0].items | map({(.key): .home_name}) | add // {}) as $home_of
      | ($homes[0].homes | map(select(.host == null) | {(.name): (.records_path // "")}) | add // {}) as $path_of
      | [ $prs[0].pull_requests[]
          | select((.merged_at // "") >= $since)
          | .task_keys[]?
          | $home_of[.]
          | select(type == "string" and length > 0)
        ] | unique[]
      | [., ($path_of[.] // "")] | @tsv
    ' -n
  local rc=$?
  rm -rf "$tmp"
  return "$rc"
}

# Print `<name>=<data dir>` for this home and every local home of the fleet.
# Also records THIS_HOME_FLEET_NAME when fleetHomes names this home.
THIS_HOME_FLEET_NAME=''
data_dirs() {
  local config entry
  config=${QUARTERDECK_HOME:-${XDG_DATA_HOME:-${HOME:-}/.local/share}/firstmate-quarterdeck}/config.json
  printf 'this home=%s\n' "$DATA"
  [ -f "$config" ] || return 0
  jq -r '.fleetHomes[]? | strings' "$config" | while IFS= read -r entry; do
    [[ "$entry" == *=* ]] && [ -d "${entry#*=}/data" ] || continue
    [ "${entry#*=}/data" -ef "$DATA" ] || printf '%s/data\n' "$entry"
  done
  return "${PIPESTATUS[0]}"
}

this_home_fleet_name() {
  local config entry
  config=${QUARTERDECK_HOME:-${XDG_DATA_HOME:-${HOME:-}/.local/share}/firstmate-quarterdeck}/config.json
  [ -f "$config" ] || return 0
  while IFS= read -r entry; do
    [[ "$entry" == *=* ]] && [ -d "${entry#*=}/data" ] || continue
    if [ "${entry#*=}/data" -ef "$DATA" ]; then
      printf '%s\n' "${entry%%=*}"
      return 0
    fi
  done < <(jq -r '.fleetHomes[]? | strings' "$config" 2>/dev/null)
}

# 0 when <display-name> at <data-dir> matches one of the lines in $merged_homes.
team_merged_in_window() {  # <display-name> <data-dir>
  local display=$1 dir=$2 home_dir m_name m_path d_lc m_lc f_lc=''
  [ -n "$merged_homes" ] || return 1
  home_dir=${dir%/data}
  d_lc=$(printf '%s' "$display" | tr '[:upper:]' '[:lower:]')
  [ -z "$THIS_HOME_FLEET_NAME" ] || f_lc=$(printf '%s' "$THIS_HOME_FLEET_NAME" | tr '[:upper:]' '[:lower:]')
  while IFS=$'\t' read -r m_name m_path; do
    [ -n "$m_name" ] || continue
    if [ -n "$m_path" ]; then
      if [ "$m_path/data" -ef "$dir" ] || [ "$m_path" -ef "$home_dir" ]; then
        return 0
      fi
      continue
    fi
    m_lc=$(printf '%s' "$m_name" | tr '[:upper:]' '[:lower:]')
    if [ "$d_lc" = "$m_lc" ] || { [ "$display" = 'this home' ] && [ -n "$f_lc" ] && [ "$f_lc" = "$m_lc" ]; }; then
      return 0
    fi
  done <<<"$merged_homes"
  return 1
}

print_or_none() { if [ -n "$1" ]; then printf '%s\n' "$1"; else echo none; fi; }

printf '# What was decided without you since %s\n\n## Choices\n\n' "$SINCE"
dirs=$(data_dirs) || { echo "The list of homes could not be read, so only this home is here."; echo; status=1; }
THIS_HOME_FLEET_NAME=$(this_home_fleet_name)
merged_homes=''
merged_checked=1
if ! merged_homes=$(merged_plan_homes); then
  merged_homes=''
  merged_checked=0
  status=1
fi
choices=
while IFS= read -r entry; do
  name=${entry%%=*}
  dir=${entry#*=}
  file=$dir/decisions.md
  if [ ! -e "$file" ]; then
    if [ "$merged_checked" = 1 ] && team_merged_in_window "$name" "$dir"; then
      choices+="- $name: merged work since $SINCE, but data/decisions.md is missing"$'\n'
    fi
    continue
  fi
  if found=$(own_choices "$name" "$file" 2>/dev/null); then
    [ -z "$found" ] || choices+=$found$'\n'
    if [ "$merged_checked" = 1 ] && team_merged_in_window "$name" "$dir" \
      && ! has_dated_line_since "$file" 2>/dev/null; then
      choices+="- $name: merged work since $SINCE, but data/decisions.md has no line dated on or after $SINCE"$'\n'
    fi
  else
    choices+="- The decisions of $name could not be read."$'\n'
    status=1
  fi
done <<<"$dirs"
if [ "$merged_checked" = 0 ]; then
  choices+="- Which teams merged work could not be read from the Plan."$'\n'
fi
print_or_none "${choices%$'\n'}"

groups=""
lines=""
picked=""
if week=$(fm_run_timed 30 work-axi week --since "$SINCE" --json 2>/dev/null) \
  && groups=$(jq -er '.fix_groups | map("- \(.ref) \(.name): \(.hours) hours in \(.tasks) fixes") | join("\n")' <<<"$week" 2>/dev/null) \
  && lines=$(jq -er '.not_needed | map("- \(.ref) \(.name), \(.document): \(.reason | gsub("\\s+"; " "))") | join("\n")' <<<"$week" 2>/dev/null); then
  count=0
  if [ -n "$lines" ]; then
    count=$(printf '%s\n' "$lines" | wc -l | tr -d ' ')
    picked=$(printf '%s\n' "$lines" | awk 'BEGIN { srand() } { print rand() "\t" $0 }' | sort -n | cut -f 2- | head -n 5)
  fi
  printf '\n## Large groups of bug fixes\n\n'
  print_or_none "$groups"
  if [ "$count" -gt 5 ]; then
    printf '\n## Documents that do not apply, 5 of %s picked by chance\n\n' "$count"
  else
    printf '\n## Documents that do not apply\n\n'
  fi
  print_or_none "$picked"
else
  printf '\n## Large groups of bug fixes, and documents that do not apply\n\n%s\n' \
    "The Plan could not be read, so these two parts are missing."
  status=1
fi
exit "$status"
