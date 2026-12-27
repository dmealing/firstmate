#!/usr/bin/env bash
# fm-catch-up.sh - tell the live session what decisions were made since the
# captain last typed. In a home the dispatcher runs, that session gets no wakes
# except the ring for an instruction handed to it (bin/fm-dispatcher-lib.sh), so
# this is how it knows what happened.
#
# Usage: fm-catch-up.sh [hook]
#
# Run by Claude's UserPromptSubmit hook, whose output joins the captain's
# message. It prints nothing unless the dispatcher owns the home's wakes or left
# decisions the session has not seen. Otherwise it prints the decisions in the
# journal (`decision.made` in state/fleet-ledger.jsonl) made since the last
# catch-up, those the captain was told about first in line for the space, and
# how to record a promise made in the reply. Looks a script only booked again
# are left out. state/dispatch/catch-up-seen holds the newest one shown.
#
# The whole output is at most 1,500 characters, which is under 500 tokens.
# Always exits 0: a prompt is never held up for it.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"

case "${1:-hook}" in
  hook) ;;
  -h|--help) sed -n '2,/^set -u$/p' "${BASH_SOURCE[0]}" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
  *) echo "usage: fm-catch-up.sh [hook]" >&2; exit 2 ;;
esac
# A new prompt voids a turn declaration no turn end used up.
"$SCRIPT_DIR/fm-turn-wait.sh" reset </dev/null >/dev/null 2>&1 || true
# Before anything is sourced, so a home without the dispatcher pays nothing more.
[ -f "$CONFIG/dispatcher" ] && [ -d "$STATE/dispatch" ] || exit 0

# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-dispatcher-lib.sh
. "$SCRIPT_DIR/fm-dispatcher-lib.sh"

SEEN="$STATE/dispatch/catch-up-seen"
owns=no
! fm_dispatcher_owns "$STATE" "$CONFIG" || owns=yes
seen=$(cat "$SEEN" 2>/dev/null) || seen=
out=$(tail -n 20000 "$STATE/fleet-ledger.jsonl" 2>/dev/null | grep -aF '"event":"decision.made"' | grep -avF '"class":"look"' | tail -n 500 \
  | LC_ALL=C tr -d '\000' \
  | jq -Rsr --arg seen "$seen" --arg owns "$owns" '
    def line: "- " + ((.ts // 0) | strftime("%H:%MZ")) + " " + (.task // "fleet") + ": " + (.summary // "")[0:170]
      + (if (.hand_to_live // "") != "" then " [for live firstmate: " + .hand_to_live[0:180] + "]"
         elif .verdict == "failed" then " [not handled]" elif .verdict == "interrupted" then " [cut off]" elif .verdict == "captain" then " [told]" else "" end);
    [split("\n")[] | fromjson? | select(type == "object" and .class != "note")] as $all
    | (if $seen == "" then [$all[] | select(.ts >= now - 86400)]
       else ([$all | to_entries[] | select(.value.decision == $seen) | .key] | last) as $at
         | if $at == null then [$all[] | select(.ts >= now - 86400)] else $all[$at + 1:] end end) as $new
    | [$new | to_entries[] | .value + {n: .key}] as $rows
    | (([$rows[] | select(.verdict != "routine" or (.hand_to_live // "") != "")] | reverse) + ([$rows[] | select(.verdict == "routine" and (.hand_to_live // "") == "")] | reverse)) as $order
    | (reduce $order[] as $r ({room: 950, keep: []};
        ($r | line | length + 1) as $size
        | if $size <= .room then .room -= $size | .keep += [$r] else . end) | .keep | sort_by(.n)) as $keep
    | ($all | last | .decision // ""),
      (if ($rows | length) > 0 then
        "Firstmate catch-up: \($rows | length) events were handled since the last message here. [told] means the captain has it on Quarterdeck.",
        ($keep[] | line),
        (if ($rows | length) > ($keep | length) then "- and \(($rows | length) - ($keep | length)) more in the journal" else empty end)
      else empty end),
      (if $owns == "yes" then
        "The dispatcher handles this home'\''s wakes, so none arrive here. Before this turn ends, record anything you promise the captain: bin/fm-followup.sh add --at <UTC time> | --when <task> <state>, with --consider \"<what>\", or bin/fm-followup.sh note \"<promise>\"."
      else empty end)' 2>/dev/null)
newest=${out%%$'\n'*}
[ "$newest" = "$out" ] || printf '%s\n' "${out#*$'\n'}"
[ -z "$newest" ] || [ "$newest" = "$seen" ] || fm_dispatch_put "$SEEN" "$newest"
exit 0
