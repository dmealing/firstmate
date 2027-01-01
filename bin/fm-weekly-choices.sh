#!/usr/bin/env bash
# Print the weekly list of what was decided without the captain, as Markdown.
#
# Three parts, each saying "none" when it is empty:
#   1. The choices that data/decisions.md records as made by anyone but the
#      captain, in this home and in every local home that Quarterdeck's
#      config.json names in `fleetHomes`. Read are the table rows
#      `| date | decision | decided by | basis | record |`; a choice is the
#      captain's own when "decided by" begins with "captain". Dated list lines
#      do not say who decided in a form a script can trust, so they are counted
#      and the file is named.
#   2. Groups of bug fixes over the size that needs the captain's yes, which
#      never wait for that yes.
#   3. Five "does not apply" lines of feature documents, picked by chance.
# Parts 2 and 3 come from `work-axi week --since <date> --json`, which prints
# {"fix_groups":[{"ref","name","tasks","hours"}],
#  "not_needed":[{"ref","name","document","reason"}]}.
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
    /^- (\*\*)?[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]/ {
      date = $0; sub(/^- (\*\*)?/, "", date)
      if (substr(date, 1, 10) >= since) loose++
    }
    END { if (loose) printf "- %s: %d more %s not in the table and may hold choices, see %s\n", home, loose, (loose == 1 ? "line is" : "lines are"), file }
  ' "$2"
}

# Print `<name>=<data dir>` for this home and every local home of the fleet.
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

print_or_none() { if [ -n "$1" ]; then printf '%s\n' "$1"; else echo none; fi; }

printf '# What was decided without you since %s\n\n## Choices\n\n' "$SINCE"
dirs=$(data_dirs) || { echo "The list of homes could not be read, so only this home is here."; echo; status=1; }
choices=
while IFS= read -r entry; do
  file=${entry#*=}/decisions.md
  [ -e "$file" ] || continue
  if found=$(own_choices "${entry%%=*}" "$file" 2>/dev/null); then
    [ -z "$found" ] || choices+=$found$'\n'
  else
    choices+="- The decisions of ${entry%%=*} could not be read."$'\n'
    status=1
  fi
done <<<"$dirs"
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
