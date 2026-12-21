#!/usr/bin/env bash
# fm-decision-lib.sh - what a fresh decision conversation is told, and how its
# answer is read. Shared by the decision worker (bin/fm-decision.sh) and the
# replay (bin/fm-decision-replay.sh), so a replay measures the message the
# dispatcher sends. Sourced after bin/fm-classify-lib.sh.
#
# The fixed instructions are `bin/fm-branch-prompt.sh --decision`; everything
# here belongs to the first message, which carries what differs by home or event.

fm_decision_home_rules() {  # <config-dir>
  printf '# HOME RULES\n\n'
  if [ -s "$1/branch-prompt-include.md" ]; then cat "$1/branch-prompt-include.md"; else printf '(none)\n'; fi
}

fm_decision_meta() {  # <state-dir> <task> <field>
  [ -f "$1/$2.meta" ] && [ ! -L "$1/$2.meta" ] || return 0
  sed -n "s/^$3=//p" "$1/$2.meta" | head -n 1
}

# The journal and the older outcome store as one list of decisions, oldest
# first: {epoch, task, verdict, summary, told}. `told` states delivery as a
# fact: yes, no, or pending while Quarterdeck has not taken the words.
fm_decision_history() {  # <state-dir> [<before-epoch>]
  local state=$1 before=${2:-} pending='' f
  for f in "$state"/dispatch/outbox/*.json; do
    [ -f "$f" ] || continue
    f=${f##*/}; pending="$pending ${f%.json}"
  done
  {
    [ ! -f "$state/branch-outcomes.jsonl" ] || tail -n 200 "$state/branch-outcomes.jsonl"
    [ ! -f "$state/fleet-ledger.jsonl" ] || tail -n 5000 "$state/fleet-ledger.jsonl" | grep '"event":"decision.made"' | tail -n 200
  } | jq -Rc --arg pending "$pending" --argjson before "${before:-0}" '
    ($pending | split(" ")) as $waiting
    | fromjson? | select(type == "object")
    | select((.silent // false) != true and .verdict != "notice")
    | {epoch: (.ts // .epoch // 0), task: (.task // "fleet"), verdict: (.verdict // "?"), summary: (.summary // ""),
       told: (if .decision and (.decision as $d | $waiting | index($d)) then "pending"
              elif .verdict == "captain" or .verdict == "failed" then "yes" else "no" end)}
    | select($before == 0 or .epoch < $before)' 2>/dev/null | jq -sc 'sort_by(.epoch)[]'
}

fm_decision_told_words='(if .told == "yes" then "the captain was told" elif .told == "pending" then "written for the captain, not delivered yet" else "the captain was not told" end)'

# <status-file> may be a cut copy, so a replay shows the task as it was.
fm_decision_task_card() {  # <home-dir> <state-dir> <task> <status-file> [<before-epoch>]
  local home=$1 state=$2 task=$3 status=$4 before=${5:-} kind project pr yolo title open n brief intent
  kind=$(fm_decision_meta "$state" "$task" kind)
  project=$(fm_decision_meta "$state" "$task" project)
  pr=$(fm_decision_meta "$state" "$task" pr)
  yolo=$(fm_decision_meta "$state" "$task" yolo)
  printf '\n# TASK CARD\n\ntask=%s kind=%s project=%s yolo=%s pr=%s\n' "$task" "${kind:-unknown}" "${project:-unknown}" "${yolo:-off}" "${pr:-none}"
  title=$(jq -r --arg id "$task" '[(.queued // [])[], (.active_children // [])[] | select(.id == $id) | .title // .name // empty] | first // empty' \
    "$state/home-summary.json" 2>/dev/null)
  [ -z "$title" ] || printf 'title=%s\n' "$title"
  brief="$home/data/$task/brief.md"
  if [ -f "$brief" ] && [ "$kind" != secondmate ]; then
    printf 'brief=%s\n' "$brief"
    intent=$(awk '/^## Captain.s intent/ { on = 1; next } on && /^#/ { exit } on && NF { printf "%s%s", sep, $0; sep = " " }' "$brief" | cut -c1-600)
    [ -z "$intent" ] || printf 'The captain asked for: %s\n' "$intent"
  fi
  open=$(status_open_decisions "$status" "${kind:-ship}" 2>/dev/null)
  printf 'Open questions:\n'
  if [ -z "$open" ]; then
    printf -- '- none\n'
  else
    printf '%s\n' "$open" | tail -n 8 | awk -F'\t' '{ print "- [" $1 "] " $2 ": " $3 }' | cut -c1-240
    n=$(printf '%s\n' "$open" | awk 'END { print NR }')
    [ "$n" -le 8 ] || printf -- '- (%s older open questions left off)\n' "$((n - 8))"
  fi
  printf 'Recent status lines, oldest first:\n'
  tail -n 5 "$status" 2>/dev/null | cut -c1-400 | sed 's/^/- /'
  printf 'Earlier decisions on this task, oldest first:\n'
  n=$(fm_decision_history "$state" "$before" | jq -r --arg t "$task" "
    select(.task == \$t) | \"- \" + (.epoch | strftime(\"%m-%d %H:%MZ\")) + \" (\" + $fm_decision_told_words + \"): \" + .summary[0:200]" 2>/dev/null | tail -n 5)
  printf '%s\n' "${n:-- none recorded}"
}

fm_decision_event() {  # <seq> <kind> <key> <epoch>, event text on stdin
  printf '\n# EVENT\n\nseq=%s kind=%s key=%s time=%s\n' "$1" "$2" "$3" \
    "$(date -u -d "@$4" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || date -u -r "$4" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || printf '%s' "$4")"
  cat
}

# Print the conversation's DECISION object, normalized, or fail when it ended
# without a usable one. A `captain` text always means the verdict is captain.
fm_decision_parse() {  # <engine-result-file>
  jq -r '.result // ""' "$1" 2>/dev/null | sed -n 's/^DECISION //p' | tail -n 1 | jq -ce '
    def text: if type == "string" then gsub("[\\n\\r\\t]+"; " ") else "" end;
    def list: if type == "array" then . else [] end;
    select(type == "object" and (.verdict == "routine" or .verdict == "captain"))
    | {verdict, summary: (.summary | text)[0:200], captain: (.captain | if type == "string" then . else "" end),
       started: [.started | list[] | text | select(. != "") | .[0:300]], follow_ups: (.follow_ups | list)}
    | select(.summary != "")
    | if .captain != "" then .verdict = "captain" elif .verdict == "captain" then .captain = .summary else . end' 2>/dev/null
}
