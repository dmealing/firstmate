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

# Print each line of stdin whole, or cut at <limit> characters with a marker that
# says how much is missing and where the rest is: a silent cut once hid the one
# sentence the captain needed. With <first-line-number>, the marker names the line.
fm_decision_lines() {  # <limit> <where> [<prefix>] [<first-line-number>]
  jq -Rr --argjson max "$1" --arg where "$2" --arg prefix "${3:-}" --argjson first "${4:-0}" '
    $prefix + (if length > $max then .[:$max] + " [cut here: \(length - $max) more characters, in "
      + (if $first > 0 then "line \($first + input_line_number - 1) of " else "" end) + $where + "]" else . end)'
}

# The new status lines an event is about, whole up to 2,000 characters each.
fm_decision_event_lines() {  # <lines-file> <status-file>
  local n first at
  [ -s "$1" ] || return 0
  n=$(awk 'END { print NR }' "$1")
  first=1
  if [ "$n" -gt 20 ]; then first=$((n - 19)); fi
  at=$(grep -nxF -- "$(sed -n "${first}p" "$1")" "$2" 2>/dev/null | tail -n 1 | cut -d: -f1)
  printf 'New status lines, oldest first:\n'
  [ "$first" = 1 ] || printf -- '- (%s older new lines left off, just before line %s of %s: read them)\n' "$((first - 1))" "${at:-?}" "$2"
  tail -n "+$first" "$1" | fm_decision_lines 2000 "$2" '- ' "${at:-0}"
}

# The limits of one conversation: a bound on its model calls, and no way to lift
# the fleet's quota limits, run a fleet update, or restart/relaunch a second
# mate, which wait for the captain's own word to the live firstmate.
fm_decision_engine_limits() {
  export FM_SUPERVISION_ENGINE_MAX_TURNS=${FM_DECISION_MAX_TURNS:-12}
  export FM_SUPERVISION_ENGINE_DENY='Bash(*quota* override*)
Bash(*fm-update.sh*)
Bash(*fm-secondmate-restart.sh*)
Bash(*fm-remote-secondmate-relaunch.sh*)'
}

# Set when a turn stopped at that bound instead of ending.
fm_decision_hit_limit() {  # <engine-result-file>
  # Compared as text: jq -e succeeds on the empty file a dead engine leaves.
  [ "$(jq -r '.subtype? // empty' "$1" 2>/dev/null)" = error_max_turns ]
}

# shellcheck disable=SC2016,SC2034 # Literal backticks; read by bin/fm-decision.sh, which sources this file.
fm_decision_closing_message='You have used every model call this event gets. Run nothing more. End now with the one DECISION line: list under started only commands that ran and succeeded, put anything unfinished under follow_ups with a time, put already-approved live-session-only work in `hand_to_live` with empty `captain`, and whenever `captain` has words set `kind` to "question", "action", or "fyi" (question and action require `asks` with options and a recommendation).'

fm_decision_meta() {  # <state-dir> <task> <field>
  [ -f "$1/$2.meta" ] && [ ! -L "$1/$2.meta" ] || return 0
  sed -n "s/^$3=//p" "$1/$2.meta" | head -n 1
}

# The journal and the older outcome store as one list of decisions, oldest
# first: {epoch, task, verdict, summary, told}. `summary` is the words the captain
# got when there are any, else the journal's summary. `told` states delivery as a
# fact: yes, no, or pending while Quarterdeck has not taken the words.
fm_decision_history() {  # <state-dir> [<before-epoch>]
  local state=$1 before=${2:-} pending='' f
  for f in "$state"/dispatch/outbox/*.json; do
    [ -f "$f" ] || continue
    f=${f##*/}; pending="$pending ${f%.json}"
  done
  {
    [ ! -f "$state/branch-outcomes.jsonl" ] || tail -n 200 "$state/branch-outcomes.jsonl"
    [ ! -f "$state/fleet-ledger.jsonl" ] || tail -n 5000 "$state/fleet-ledger.jsonl" | grep -aF '"event":"decision.made"' | grep -avF '"class":"look"' | tail -n 200 | LC_ALL=C tr -d '\000'
  } | jq -Rc --arg pending "$pending" --argjson before "${before:-0}" '
    ($pending | split(" ")) as $waiting
    | fromjson? | select(type == "object")
    | select((.silent // false) != true and .verdict != "notice")
    | {epoch: (.ts // .epoch // 0), task: (.task // "fleet"), verdict: (.verdict // "?"), summary: ((if (.captain // "") != "" then .captain else .summary // "" end) | gsub("[[:space:]]+"; " ")),
       told: (if .decision and (.decision as $d | $waiting | index($d)) then "pending"
              elif .verdict == "captain" or .verdict == "failed" then "yes" else "no" end)}
    | select($before == 0 or .epoch < $before)' 2>/dev/null | jq -sc 'sort_by(.epoch)[]'
}

# <status-file> may be a cut copy, so a replay shows the task as it was.
# Lines of <event-lines-file> are in the event already, so the card leaves them out.
fm_decision_task_card() {  # <home-dir> <state-dir> <task> <status-file> [<before-epoch>] [<event-lines-file>]
  local home=$1 state=$2 task=$3 status=$4 before=${5:-} event=${6:-/dev/null} kind project pr yolo title open n brief intent history urls line
  kind=$(fm_decision_meta "$state" "$task" kind)
  project=$(fm_decision_meta "$state" "$task" project)
  pr=$(fm_decision_meta "$state" "$task" pr)
  yolo=$(fm_decision_meta "$state" "$task" yolo)
  # A job not started yet has no record of its own: show its project's
  # registered merge setting, or none, never a guessed off.
  [ -n "$project" ] || project=$(jq -r --arg id "$task" '[(.queued // [])[] | select(.id == $id) | .project // .repo // empty] | first // empty' \
    "$state/home-summary.json" 2>/dev/null)
  if [ -z "$yolo" ] && [ -n "$project" ]; then
    yolo=$(FM_HOME=$home "${BASH_SOURCE[0]%/*}/fm-project-mode.sh" "$project" 2>&1) || yolo=
    case "$yolo" in *'; defaulting'*) yolo= ;; *) yolo=${yolo##* } ;; esac
  fi
  printf '\n# TASK CARD\n\ntask=%s kind=%s project=%s%s pr=%s\n' "$task" "${kind:-unknown}" "${project:-unknown}" "${yolo:+ yolo=$yolo}" "${pr:-none}"
  title=$(jq -r --arg id "$task" '[(.queued // [])[], (.active_children // [])[] | select(.id == $id) | .title // .name // empty] | first // empty' \
    "$state/home-summary.json" 2>/dev/null)
  [ -z "$title" ] || printf 'title=%s\n' "$title"
  brief="$home/data/$task/brief.md"
  if [ -f "$brief" ] && [ "$kind" != secondmate ]; then
    printf 'brief=%s\n' "$brief"
    intent=$(awk '/^## Captain.s intent/ { on = 1; next } on && /^#/ { exit } on && NF { printf "%s%s", sep, $0; sep = " " }' "$brief" \
      | fm_decision_lines 1200 "$brief")
    [ -z "$intent" ] || printf 'The captain asked for: %s\n' "$intent"
  fi
  open=$(status_open_decisions "$status" "${kind:-ship}" 2>/dev/null)
  printf 'Open questions:\n'
  if [ -z "$open" ]; then
    printf -- '- none\n'
  else
    printf '%s\n' "$open" | tail -n 8 | awk -F'\t' '{ print "- [" $1 "] " $2 ": " $3 }' | fm_decision_lines 400 "$status"
    n=$(printf '%s\n' "$open" | awk 'END { print NR }')
    [ "$n" -le 8 ] || printf -- '- (%s older open questions left off)\n' "$((n - 8))"
  fi
  printf 'Status lines before this event, oldest first:\n'
  n=$(tail -n 40 "$status" 2>/dev/null | { if [ -s "$event" ]; then grep -vxF -f "$event"; else cat; fi; } | tail -n 5)
  if [ -z "$n" ]; then
    printf -- '- none\n'
  else
    printf '%s\n' "$n" | while IFS= read -r line; do
      printf '%s\n' "$line" | fm_decision_lines 600 "$status" '- ' "$(grep -nxF -- "$line" "$status" | tail -n 1 | cut -d: -f1)"
    done
  fi
  history=$(fm_decision_history "$state" "$before")
  # Another task's message counts when it was about the same change.
  urls=$(grep -oE 'https?://[^][ )>",;]+' "$event" 2>/dev/null | sed 's/[.:]*$//' | sort -u)
  printf 'What the captain was last told on this task, oldest first:\n'
  n=$(printf '%s\n' "$history" | jq -r --arg t "$task" --arg urls "$urls" "
    (\$urls | split(\"\n\") | map(select(. != \"\"))) as \$u | .summary as \$s
    | select(.told != \"no\" and (.task == \$t or any(\$u[]; . as \$one | \$s | contains(\$one))))
    | \"- \" + (.epoch | strftime(\"%m-%d %H:%MZ\")) + (if .told == \"pending\" then \" (not delivered yet)\" else \"\" end) + \": \" + \$s" 2>/dev/null | tail -n 4)
  printf '%s\n' "${n:-- nothing recorded}" | fm_decision_lines 500 "$state/fleet-ledger.jsonl or $state/branch-outcomes.jsonl"
  printf 'Decisions on this task the captain was not told about, oldest first:\n'
  n=$(printf '%s\n' "$history" | jq -r --arg t "$task" '
    select(.told == "no" and .task == $t) | "- " + (.epoch | strftime("%m-%d %H:%MZ")) + ": " + .summary[0:200]' 2>/dev/null | tail -n 3)
  printf '%s\n' "${n:-- none recorded}"
}

fm_decision_event() {  # <seq> <kind> <key> <epoch>, event text on stdin
  printf '\n# EVENT\n\nseq=%s kind=%s key=%s time=%s\n' "$1" "$2" "$3" \
    "$(date -u -d "@$4" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || date -u -r "$4" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || printf '%s' "$4")"
  cat
}

# The DECISION object, normalized, as jq definitions. Words for the captain must
# declare `kind` as "question", "action", or "fyi". `question` and `action` need
# `asks` with question, options, and a recommendation; `fyi` must carry no
# options, recommendation, or requested action. When $no_fyi is 1, `fyi` and
# empty captain words are refused.
# `problem` says what makes an object unusable, or is empty.
# shellcheck disable=SC2016 # The $ are jq's.
_fm_decision_jq='
  def text: if type == "string" then gsub("[\\n\\r\\t]+"; " ") | gsub("^ +| +$"; "") else "" end;
  def list: if type == "array" then . else [] end;
  def has_fyi_ask_fields:
    (.asks != null)
    or ((.options | type) == "array" and (.options | length) > 0)
    or ((.options | type) == "string" and (.options | text) != "")
    or ((.recommend | type) == "string" and (.recommend | text) != "")
    or ((.question | type) == "string" and (.question | text) != "")
    or ((.requested_action | type) == "string" and (.requested_action | text) != "")
    or ((.action | type) == "string" and (.action | text) != "");
  def asks: if type != "object" then . else
      {question: (.question | text), recommend: (.recommend | text), task: (.task | text | if . == "-" then "" else . end),
       options: [.options | list[] | if type == "object" then {choice: (.choice | text), consequence: (.consequence | text)} else {choice: "", consequence: ""} end],
       documents: [.documents | list[] | text]} end;
  def decision:
    (has_fyi_ask_fields) as $fyi_ask_fields
    | {verdict, summary: (.summary | text)[0:200], captain: (.captain | if type == "string" then . else "" end),
       started: [.started | list[] | text | select(. != "") | .[0:300]], follow_ups: (.follow_ups | list)}
      + (.kind | text | if . != "" then {kind: .} else {} end)
      + (.go_live | text | if . != "" then {go_live: .[0:300]} else {} end)
      + (.hand_to_live | text | if . != "" then {hand_to_live: .[0:500]} else {} end)
      + (if .asks == null then {} else {asks: (.asks | asks)} end)
      + (if $fyi_ask_fields then {_fyi_ask_fields: true} else {} end)
    | if .captain != "" then .verdict = "captain"
      elif (.asks | type) == "object" and .asks.question != "" then .captain = .asks.question | .verdict = "captain"
      elif .verdict == "captain" then .captain = .summary else . end
    # With no words and nothing asked, "fyi" says nothing.
    | if .captain == "" and .kind == "fyi" and ($fyi_ask_fields | not) then del(.kind) else . end;
  def clean: del(._fyi_ask_fields);
  def problem:
    if (.verdict == "routine" or .verdict == "captain") | not then "`verdict` must be routine or captain"
    elif .summary == "" then "`summary` is empty"
    elif $no_fyi == 1 and (.kind != "question" and .kind != "action") then "`fyi` is not allowed here: set `kind` to \"question\" or \"action\" with real options and a recommendation in `asks`"
    elif (.hand_to_live // "") != "" and .captain != "" and (.kind != "question" and .kind != "action") then "`hand_to_live` is for already-approved live-session work with empty `captain` (no card to the captain); if it needs the captain'\''s word, set `kind` to \"question\" or \"action\" with options in `asks` instead"
    elif .captain == "" then
      if (.kind // "") == "" then ""
      elif .kind == "fyi" or .kind == "question" or .kind == "action" then "`kind` is set without `captain` words"
      else "`kind` must be \"question\", \"action\", or \"fyi\"" end
    elif (.kind // "") == "" then "`captain` has words and `kind` is missing: set `kind` to \"question\", \"action\", or \"fyi\""
    elif (.kind != "question" and .kind != "action" and .kind != "fyi") then "`kind` must be \"question\", \"action\", or \"fyi\""
    elif .kind == "fyi" then
      if ._fyi_ask_fields == true then "`kind` is \"fyi\" but options, a recommendation, or a requested action are present: use `kind` \"question\" or \"action\" with `asks`, or remove those fields"
      else "" end
    elif (.asks | type) != "object" then "`kind` \"" + .kind + "\" requires an `asks` object with question, options, and recommend"
    else .asks | [.options[].choice] as $choices
      | if .question == "" then "`asks.question` is empty"
        elif ($choices | length) < 2 then "`asks.options` needs two or more options"
        elif any(.options[]; .choice == "" or .consequence == "") then "every option in `asks.options` needs a choice and a consequence"
        elif any($choices[]; contains("=>")) then "a choice in `asks.options` must not contain =>"
        elif ($choices | unique | length) < ($choices | length) then "two options in `asks.options` have the same choice"
        elif .recommend as $r | $choices | index($r) | not then "`asks.recommend` must be one of the choices, word for word"
        elif .task | test("^[A-Za-z0-9._-]*$") | not then "`asks.task` must be one task id, or left out"
        else "" end
    end;'

_fm_decision_line() {  # <engine-result-file>
  jq -r '.result // ""' "$1" 2>/dev/null | sed -n 's/^DECISION //p' | tail -n 1
}

# Print the conversation's DECISION object, normalized, or fail when it ended
# without a usable one. A `captain` text always means the verdict is captain.
fm_decision_parse() {  # <engine-result-file>
  _fm_decision_line "$1" | jq -ce --argjson no_fyi "${FM_DECISION_NO_FYI:-0}" "$_fm_decision_jq"'
    select(type == "object") | decision | select(problem == "") | clean' 2>/dev/null
}

# Say what makes a DECISION line unusable; nothing when there is no such line or
# nothing is wrong with it.
fm_decision_problem() {  # <engine-result-file>
  local line
  line=$(_fm_decision_line "$1")
  [ -n "$line" ] || return 0
  jq -r --argjson no_fyi "${FM_DECISION_NO_FYI:-0}" "$_fm_decision_jq"' if type == "object" then decision | problem else "it is not a JSON object" end' <<< "$line" 2>/dev/null \
    || printf 'it is not valid JSON\n'
}

# The words of the event's lines whose writer tagged them [for=captain].
fm_decision_captain_lines() {  # <lines-file>
  awk '{ i = index($0, ":"); if (!i || !index(substr($0, 1, i), "[for=captain]")) next
         text = substr($0, i + 1); sub(/^[ \t]+/, "", text); print (text == "" ? $0 : text) }' "$1" 2>/dev/null
}

# Add to the outcome on stdin every such line its captain words do not already
# hold, so no answer can keep a line written for the captain from being told.
# `title` heads the news when the decision had nothing for the captain itself.
# What is added has its unattachable local paths and pictures masked, so it can
# never make the question it joins unholdable.
fm_decision_tell_tagged() {  # <lines-file>
  local lines safe
  lines=$(fm_decision_captain_lines "$1")
  safe=$(printf '%s\n' "$lines" | "$(dirname "${BASH_SOURCE[0]}")/fm-captain-hold.sh" mask) || return 1
  jq -c --arg lines "$lines" --arg safe "$safe" '
    .captain as $said
    | ($safe | split("\n")) as $safe
    | ([$lines | split("\n") | to_entries[] | select(.value != "") | .value as $raw | $safe[.key] as $masked
        | select(($said | contains($raw) or contains($masked)) | not) | $masked] | join("\n")) as $unsaid
    | if $unsaid == "" then . else
        .captain = (if $said == "" then $unsaid else $said + "\n\n" + $unsaid end)
        | .tagged = $unsaid
        | (if $said == "" then .title = ($unsaid | gsub("\n"; "; ")) else . end)
        | (if .verdict == "routine" then .verdict = "captain" else . end)
      end'
}
