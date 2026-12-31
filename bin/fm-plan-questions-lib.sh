# shellcheck shell=bash
# fm-plan-questions-lib.sh - write captain questions, answers and work holds
# straight to the Quarterdeck Plan, and keep them in a small waiting file while
# the Plan cannot be reached.
#
# Sourced by bin/fm-quarterdeck.sh, the only writer, and by
# bin/fm-procevent-quarterdeck.sh for fm_plan_own_answer alone. docs/quarterdeck.md
# ("Questions in the Plan") owns the contract and the switch. Needs
# bin/fm-quarterdeck-lib.sh, bin/fm-timeout-lib.sh, bin/fm-wake-lib.sh,
# bin/fm-plan-parent-lib.sh, bin/fm-tasks-axi-lib.sh,
# bin/fm-backlog-transition-lib.sh and bin/fm-hold-reason-lib.sh sourced first,
# and FM_HOME, STATE, DATA and CONFIG set.
#
# Waiting file: state/plan-waiting.jsonl, one JSON object per line, shared with
# Quarterdeck's own `session-end` lines, which are never touched here:
#   {"v":1,"kind":"<kind>","key":"<key>","reason":"<why it waits>",
#    "at":"<UTC time>","args":[<work-axi arguments>]}
# <kind> is question, answer, snooze, withdraw, result, hold or release. <key> is
# the item key, or `work:<task-id>` for hold and release. A question line also
# has `work` (the tasks it may be about, best first) and `fallback` (the page
# command's arguments when the Plan knows none of them).
#
# Log: state/plan-waiting.log.jsonl gets one line when a line is written
# (outcome `waiting`) and one when it is read back (`applied`, or
# `already_recorded` when the Plan had it, `not_in_plan` for a hold on a task
# the Plan does not know, `ended` for a hold whose day came while it waited, or
# `refused` for a record the Plan turned down, and for what waited behind a
# refused question).

# shellcheck disable=SC2153 # STATE and the rest are set by the sourcing script.
FM_PLAN_WRITE_TIMEOUT=${FM_PLAN_WRITE_TIMEOUT:-5}
FM_PLAN_WRITE_ERROR=
# shellcheck disable=SC2034 # Output global read by bin/fm-quarterdeck.sh.
FM_PLAN_REFUSAL_ERROR=
FM_PLAN_WRITE_OUTCOME=
FM_PLAN_WRITE_LABEL=
# shellcheck disable=SC2034 # Output global read by bin/fm-quarterdeck.sh.
FM_PLAN_WRITE_WORK=
FM_PLAN_AWAY=
# Keys whose question was refused while this command read the waiting file, and
# the tasks whose hold for one could not be lifted.
FM_PLAN_REFUSED_KEYS=$'\n'
FM_PLAN_STILL_HELD=
FM_PLAN_HOLD_RESULT=

fm_plan_waiting_file() { printf '%s/plan-waiting.jsonl\n' "$STATE"; }
fm_plan_waiting_log() { printf '%s/plan-waiting.log.jsonl\n' "$STATE"; }
fm_plan_now() { date -u +%Y-%m-%dT%H:%M:%SZ; }
# The day a pause ends when nobody named one.
FM_PLAN_PAUSE_DAYS=7
fm_plan_day_after() {  # <days>
  date -d "+$1 days" +%Y-%m-%d 2>/dev/null || date -v "+$1d" +%Y-%m-%d
}

# True when the Plan or Quarterdeck answered and refused the call (exit 2, the
# CLI validation/usage refusal code, or structured JSON `"refused": true`).
# Every other failure, including unreachable, timed out, or a database/IO error,
# is not a refusal: the record is saved for later.
fm_plan_is_refusal() {  # <exit-code> <raw-output>
  [ "$1" -eq 2 ] && return 0
  [ -n "$2" ] && jq -e 'type == "object" and .refused == true' <<<"$2" >/dev/null 2>&1
}

# Render a CLI error for stderr: pull .error and optional .help from JSON
# output, else keep the raw output or fallback text.
fm_plan_format_error() {  # <raw-output> <fallback>
  local raw=$1 fallback=$2 msg
  if [ -n "$raw" ] && msg=$(jq -r 'if type == "object" and (.error | type) == "string" then
        .error + (if (.help | type) == "string" and .help != "" then "\nhelp: " + .help else "" end)
      else empty end' <<<"$raw" 2>/dev/null) && [ -n "$msg" ]; then
    printf '%s\n' "$msg"
    return 0
  fi
  if [ -n "$raw" ]; then
    printf '%s\n' "$raw"
    return 0
  fi
  printf '%s\n' "$fallback"
}

# Bounded work-axi call. Its output is FM_PLAN_WRITE_OUT, a short reason for a
# failure is FM_PLAN_WRITE_ERROR, and the untruncated refusal message is
# FM_PLAN_REFUSAL_ERROR.
fm_plan_call() {  # <command> [<args>...]
  local rc=0 formatted
  # shellcheck disable=SC2034 # Output global read by bin/fm-quarterdeck.sh.
  FM_PLAN_REFUSAL_ERROR=''
  if [ -n "$FM_PLAN_AWAY" ]; then
    FM_PLAN_WRITE_OUT='' FM_PLAN_WRITE_ERROR=$FM_PLAN_AWAY
    return 124
  fi
  if ! command -v "$1" >/dev/null 2>&1; then
    FM_PLAN_WRITE_OUT='' FM_PLAN_WRITE_ERROR="$1 is not installed"
    return 127
  fi
  FM_PLAN_WRITE_OUT=$(fm_run_timed "$FM_PLAN_WRITE_TIMEOUT" "$@" </dev/null 2>&1) || rc=$?
  case "$rc" in
    0) FM_PLAN_WRITE_ERROR='' ;;
    124)
      FM_PLAN_WRITE_ERROR="$1 took over $FM_PLAN_WRITE_TIMEOUT seconds"
      FM_PLAN_AWAY=$FM_PLAN_WRITE_ERROR
      ;;
    *)
      formatted=$(fm_plan_format_error "$FM_PLAN_WRITE_OUT" "$1 exited $rc")
      # shellcheck disable=SC2034 # Output global read by bin/fm-quarterdeck.sh.
      FM_PLAN_REFUSAL_ERROR=$formatted
      FM_PLAN_WRITE_ERROR=$(printf '%s' "$formatted" | tr '\t\r\n' '   ' | cut -c1-300)
      ;;
  esac
  return "$rc"
}

# True when the Plan answers and knows this home. Once it hangs or cannot be
# reached, this command asks it nothing more.
fm_plan_reachable() {
  if [ -n "$FM_PLAN_AWAY" ]; then
    FM_PLAN_WRITE_ERROR=$FM_PLAN_AWAY
    return 1
  fi
  [ -z "$FM_PLAN_WRITE_LABEL" ] || return 0
  if ! fm_plan_call work-axi home list --json; then
    FM_PLAN_AWAY=$FM_PLAN_WRITE_ERROR
    return 1
  fi
  if ! FM_PLAN_WRITE_LABEL=$(FM_PLAN_HOME_LABEL_TIMEOUT=$FM_PLAN_WRITE_TIMEOUT fm_plan_home_label "$FM_HOME" "$DATA"); then
    FM_PLAN_WRITE_LABEL=''
    FM_PLAN_WRITE_ERROR='this home is not in the Plan (fleetHomes in its config.json)'
    FM_PLAN_AWAY=$FM_PLAN_WRITE_ERROR
    return 1
  fi
}

fm_plan_decision_state() {  # <key>
  fm_plan_call work-axi decision show "$1" --json || return 1
  jq -r '.decision.state // empty' <<<"$FM_PLAN_WRITE_OUT" 2>/dev/null
}

# The answer listener hears every answer the Plan records, including one this
# home writes itself. The mark lets it skip exactly that one: it holds the
# answer's own time once the Plan has given it.
fm_plan_own_answer_mark() {  # <state-dir> <key>
  printf '%s/quarterdeck/own-answers/%s\n' "$1" "$(printf '%s' "$2" | cksum | tr ' ' '-')"
}

fm_plan_own_answer() {  # <state-dir> <key> <answer> <answered-at>
  local mark at text
  mark=$(fm_plan_own_answer_mark "$1" "$2")
  [ -f "$mark" ] || return 1
  { IFS= read -r at; IFS= read -r text; } < "$mark" || return 1
  [ "$text" = "$(printf '%s' "$3" | cksum)" ] || return 1
  [ -z "$at" ] || [ "$at" = "$4" ]
}

fm_plan_mark_answer() {  # <key> <answer> <answered-at>
  local mark
  mark=$(fm_plan_own_answer_mark "$STATE" "$1")
  (umask 077; mkdir -p "${mark%/*}" \
    && printf '%s\n%s\n' "$3" "$(printf '%s' "$2" | cksum)" > "$mark.tmp" && mv -f -- "$mark.tmp" "$mark")
}

# Apply one line to the Plan. Sets FM_PLAN_WRITE_OUTCOME to applied or
# already_recorded; returns 2 when the Plan or Quarterdeck explicitly refused
# it (FM_PLAN_REFUSAL_ERROR says why), and 1 with FM_PLAN_WRITE_ERROR when it
# could not be reached or failed transiently.
# For a question, FM_PLAN_WRITE_WORK is the work the Plan put it on, if any.
fm_plan_apply() {  # <line>
  local line=$1 kind key work state answer text call_rc
  local -a args=() works=() fallback=()
  FM_PLAN_WRITE_OUTCOME=applied
  # shellcheck disable=SC2034 # Output global read by bin/fm-quarterdeck.sh.
  FM_PLAN_WRITE_WORK=
  fm_plan_reachable || return 1
  kind=$(jq -r '.kind' <<<"$line")
  key=$(jq -r '.key' <<<"$line")
  # jq's @sh quotes every value, so this only ever assigns the arrays.
  eval "args=($(jq -r '[.args[] | tostring] | @sh' <<<"$line")) works=($(jq -r '[(.work // [])[] | tostring] | @sh' <<<"$line")) fallback=($(jq -r '[(.fallback // [])[] | tostring] | @sh' <<<"$line"))" || return 1
  case "$kind" in
    question)
      for work in "${works[@]+"${works[@]}"}"; do
        call_rc=0
        if fm_plan_call work-axi ask "$work" "${args[@]}" --home "$FM_PLAN_WRITE_LABEL" --json; then
          ! jq -e '.created == false' <<<"$FM_PLAN_WRITE_OUT" >/dev/null 2>&1 || FM_PLAN_WRITE_OUTCOME=already_recorded
          # shellcheck disable=SC2034 # Output global read by bin/fm-quarterdeck.sh.
          FM_PLAN_WRITE_WORK=$work
          return 0
        else
          call_rc=$?
        fi
        ! fm_plan_is_refusal "$call_rc" "$FM_PLAN_WRITE_OUT" || return 2
        case "$FM_PLAN_WRITE_OUT" in *'unknown work item'*) continue ;; esac
        # shellcheck disable=SC2034 # Output global read by bin/fm-quarterdeck.sh.
        FM_PLAN_WRITE_WORK=$work
        fm_plan_question_known "$key"
        return
      done
      # The Plan knows no work this is about: its page command files the
      # question under the estate's own Questions group, never as a task.
      text=$(fm_quarterdeck_cli "$CONFIG") || { FM_PLAN_WRITE_ERROR='the Quarterdeck command is not installed'; return 1; }
      call_rc=0
      fm_plan_call "$text" "${fallback[@]}" && return 0 || call_rc=$?
      ! fm_plan_is_refusal "$call_rc" "$FM_PLAN_WRITE_OUT" || return 2
      fm_plan_question_known "$key"
      ;;
    answer)
      fm_plan_call work-axi decision show "$key" --json || return 1
      state=$(jq -r '.decision.state // empty' <<<"$FM_PLAN_WRITE_OUT")
      # An answer already there, such as one pressed on the page, stands.
      case "$state" in answered|withdrawn) FM_PLAN_WRITE_OUTCOME=already_recorded; return 0 ;; esac
      answer=$(jq -r '.args as $a | $a[($a | index("--answer")) + 1]' <<<"$line")
      fm_plan_mark_answer "$key" "$answer" '' || { FM_PLAN_WRITE_ERROR='could not mark the answer as this home'\''s own'; return 1; }
      fm_plan_call work-axi "${args[@]}" --json || return 1
      fm_plan_mark_answer "$key" "$answer" "$(jq -r '.decision.answered_at // empty' <<<"$FM_PLAN_WRITE_OUT")"
      ;;
    snooze|withdraw)
      fm_plan_call work-axi "${args[@]}" --json && return 0
      text=$FM_PLAN_WRITE_ERROR
      state=$(fm_plan_decision_state "$key") || state=''
      case "$state" in answered|withdrawn) FM_PLAN_WRITE_OUTCOME=already_recorded; return 0 ;; esac
      FM_PLAN_WRITE_ERROR=$text
      return 1
      ;;
    hold|release)
      # The Plan refresh brings a task the Plan does not know, with its hold.
      if ! fm_plan_call work-axi show "${args[1]}" --json; then
        case "$FM_PLAN_WRITE_OUT" in *'unknown work item'*) FM_PLAN_WRITE_OUTCOME=not_in_plan; return 0 ;; esac
        return 1
      fi
      if [ "$kind" = release ]; then
        fm_plan_call work-axi "${args[@]}" --json
        return
      fi
      fm_plan_apply_hold "${args[@]}"
      ;;
    result) fm_plan_call work-axi "${args[@]}" --json ;;
    *) FM_PLAN_WRITE_ERROR="unknown kind $kind"; return 1 ;;
  esac
}

# Record one hold on a task FM_PLAN_WRITE_OUT describes. A changed reason, date
# or kind replaces the pause that was there, but only the captain's own words
# replace one of theirs. A hold whose day came while it waited has ended. The
# Plan takes no pause on finished work, now or later, so that is a refusal
# (return 2); its text names the command for what the work waits for instead.
fm_plan_apply_hold() {  # hold <task-id> <kind> --reason <r> [--until <day>] [--asked <words> | --stopped-by-team]
  local task=$2 kind=$3 reason='' until='' asked='' basis=0 open ids id kept='' rc=0
  local -a call=("$@")
  shift 3
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --reason) reason=${2:-}; shift ;;
      --until) until=${2:-}; shift ;;
      --asked) asked=${2:-} basis=1; shift ;;
      --stopped-by-team) basis=1 ;;
    esac
    shift
  done
  open=$(jq -c --arg kind "$kind" '[.holds[]? | select(.released_at == null and (.kind | IN("parked", "future", "external", $kind)))]' \
    <<<"$FM_PLAN_WRITE_OUT" 2>/dev/null) || open='[]'
  # A line saved before a pause had to say who stopped it and until when.
  if [ "$kind" = parked ] && [ "$basis" = 0 ]; then
    call+=(--stopped-by-team)
    if [ -z "$until" ]; then
      until=$(jq -r --arg reason "$reason" '[.[] | select(.kind == "parked" and .reason == $reason)][0].until // empty' <<<"$open")
      [ -n "$until" ] || until=$(fm_plan_day_after "$FM_PLAN_PAUSE_DAYS") || return 1
      call+=(--until "$until")
    fi
  fi
  ids=$(jq -r --arg kind "$kind" --arg reason "$reason" --arg until "$until" --arg asked "$asked" '
    def same: .kind == $kind and .reason == $reason and (.until // "") == $until and ($asked == "" or .asked == $asked);
    if any(.[]; same) then "same" else empty end,
    (.[] | select((same | not) and ($asked != "" or .asked == null)) | .id // empty)' <<<"$open")
  if [[ $'\n'"$ids"$'\n' == *$'\nsame\n'* ]]; then
    FM_PLAN_WRITE_OUTCOME=already_recorded
  else
    fm_plan_call work-axi "${call[@]}" --json || rc=$?
    case "$rc:$FM_PLAN_WRITE_OUT" in
      0:*) ;;
      *'has come already'*) FM_PLAN_WRITE_OUTCOME=ended; rc=0 ;;
      *'parked hold is not allowed'* | *'cannot take a parked hold'*) rc=2 ;;
    esac
    [ "$rc" -eq 0 ] || return "$rc"
    kept=$(jq -r '.hold.id // empty' <<<"$FM_PLAN_WRITE_OUT" 2>/dev/null) || kept=''
  fi
  # Only now: a refused hold leaves the earlier ones as they were.
  for id in $ids; do
    [ "$id" != same ] && [ "$id" != "$kept" ] || continue
    fm_plan_call work-axi release "$task" --id "$id" --json || return 1
  done
}

# A question refused because the Plan already holds its key, whatever has
# happened to it since, is recorded.
fm_plan_question_known() {  # <key>
  local error=$FM_PLAN_WRITE_ERROR
  if fm_plan_decision_state "$1" >/dev/null; then
    FM_PLAN_WRITE_OUTCOME=already_recorded
    return 0
  fi
  FM_PLAN_WRITE_ERROR=$error
  return 1
}

fm_plan_waiting_ours() {  # <line>
  jq -e 'type == "object" and .v == 1 and (.key | type) == "string" and (.args | type) == "array"
    and (.kind | IN("question", "answer", "snooze", "withdraw", "result", "hold", "release"))' <<<"$1" >/dev/null 2>&1
}

fm_plan_waiting_has() {  # <key> [<kind>]
  local file
  file=$(fm_plan_waiting_file)
  [ -s "$file" ] || return 1
  jq -Rn --arg key "$1" --arg kind "${2:-}" -e '
    any(inputs | fromjson? | objects; .args != null and .key == $key and ($kind == "" or .kind == $kind))' "$file" >/dev/null 2>&1
}

fm_plan_waiting_note() {  # <line> <outcome>
  (umask 077; jq -c --arg logged "$(fm_plan_now)" --arg home "$(fm_quarterdeck_home_id "$FM_HOME" "$CONFIG")" --arg outcome "$2" \
    '{v: 1, logged_at: $logged, home: $home, kind, key, reason, at, outcome: $outcome}' <<<"$1" >> "$(fm_plan_waiting_log)")
}

fm_plan_waiting_lock() { fm_lock_acquire_wait_max "$STATE/.plan-waiting.lock" 60; }
fm_plan_waiting_unlock() { fm_lock_release "$STATE/.plan-waiting.lock" 2>/dev/null || true; }

# One field of a `tasks-axi show --full` answer, decoded.
fm_plan_row_field() {  # <shown> <field>
  local value
  value=$(sed -n "s/^  $2: *//p" <<<"$1" | head -1)
  case "$value" in '"-"'|-) ;; \"*) jq -r . <<<"$value" ;; *) printf '%s\n' "$value" ;; esac
}

# Lift the hold a refused question left and give the task its text back. Sets
# FM_PLAN_HOLD_RESULT to what happened, and FM_PLAN_SETTLED_ANSWER to the
# captain's answer when the task already records one for it. A hold with other words belongs to a
# newer question.
fm_plan_lift_refused_hold() {  # <task-id> <question> <occurrence>
  local task=$1 question=$2 occurrence=$3 data shown reason body
  FM_PLAN_HOLD_RESULT="task $task may STILL BE HELD for the captain; lift it from the backlog root with: tasks-axi unhold $task"
  FM_PLAN_SETTLED_ANSWER=''
  if data=$(fm_backlog_data_absolute "$DATA") && shown=$(fm_backlog_row_show "$data" "$task" --full); then
    if [ "$(fm_plan_row_field "$shown" state)" = "done" ] || [ "$(fm_plan_row_field "$shown" hold_kind)" != captain ]; then
      FM_PLAN_HOLD_RESULT='no hold is left'
      # Once this question is settled, its end is the newest record in the text.
      body=$(fm_plan_row_field "$shown" body)
      [ "$(grep -Ec '^Resolution recorded by fm-(captain|decision)-hold[.]$' <<<"$body")" != "$occurrence" ] \
        || FM_PLAN_SETTLED_ANSWER=$(awk '/^Resolution recorded by / && seen++ { exit } seen && sub(/^Answer: /, "") { print; exit }' <<<"$body")
      return 0
    fi
    reason=$(jq -cn --arg r "$(fm_plan_row_field "$shown" hold_reason)" '{records: [{hold_reason: $r}]}' \
      | fm_hold_reason_decode_stream json | jq -r '.records[0].hold_reason') || reason=''
    if [ -n "$reason" ] && [ "$reason" != "$question" ]; then
      FM_PLAN_HOLD_RESULT='a newer question for the task decides its hold'
      return 0
    fi
    body=$(fm_plan_row_field "$shown" body)
    if fm_backlog_tasks_axi_addressing "$DATA" \
      && (cd "$FM_BACKLOG_AXI_ROOT" && tasks-axi unhold "$task" ${FM_BACKLOG_AXI_FILE:+--file "$FM_BACKLOG_AXI_FILE"}) >/dev/null 2>&1; then
      FM_PLAN_HOLD_RESULT='its hold is lifted'
      fm_backlog_restore_body "$DATA" "$task" "$(fm_backlog_body_without_hold "$body")" \
        || printf 'fm-quarterdeck: the text of %s still shows the refused question\n' "$task" >&2
      return 0
    fi
  elif grep -q '^code: NOT_FOUND$' <<<"${shown:-}"; then
    FM_PLAN_HOLD_RESULT='no hold is left'
    return 0
  fi
  FM_PLAN_STILL_HELD+=" $task"
  printf 'actionable: the refused question left a hold: %s\n' "$FM_PLAN_HOLD_RESULT" >&2
  return 1
}

# Wake main once about a waiting record the Plan refused, and lift the hold a
# refused question still has, unless a newer question for the task waits or is
# being asked (<asking>, its line). An answer of the captain that waited behind
# the question goes with it, so the wake says it. Returns non-zero when the wake
# could not be written; FM_PLAN_STILL_HELD names each task whose hold stayed.
fm_plan_report_refusal() {  # <line> [<asking-line>]
  local line=$1 asking=${2:-} key task question reason newer='' answer='' waiting_file
  key=$(jq -r '.key' <<<"$line")
  reason=$(tr '\n' ' ' <<<"${FM_PLAN_REFUSAL_ERROR:-$FM_PLAN_WRITE_ERROR}")
  if [ "$(jq -r '.kind' <<<"$line")" != question ]; then
    fm_wake_append check "plan-refused:$key" \
      "check: plan-refused $key: the Plan refused the waiting $(jq -r '.kind' <<<"$line"): $reason; it is dropped, so correct what the reason names and give the command again" >/dev/null
    return
  fi
  question=$(jq -r '.args as $a | $a[($a | index("--question")) + 1]' <<<"$line")
  fm_quarterdeck_parse_key "$key" || return 1
  task=$FM_QUARTERDECK_KEY_TASK
  waiting_file=$(fm_plan_waiting_file)
  [ -s "$waiting_file" ] || waiting_file=/dev/null
  # Every record after this one: a newer question, or this one's answer.
  { IFS= read -r newer; IFS= read -r answer; } < <(jq -Rrn --argjson old "$line" --arg asking "$asking" --arg task "${key%:*:*}:" '
    def body: del(.at?, .reason?);
    [inputs | fromjson? | objects] as $all
    | ([$all[] | body] | index([$old | body]) // -1) as $at
    | ($all[$at + 1:] + [$asking | fromjson? | objects]) as $later
    | any($later[]; .kind == "question" and (.key | type) == "string" and (.key | startswith($task)) and .args != $old.args),
      ([$later[] | select(.key == $old.key)] | .[:(map(.kind) | index("question")) // length]
        | map(select(.kind == "answer") | .args as $a | $a[($a | index("--answer")) + 1]) | last // "" | gsub("[\\r\\n]+"; " "))' "$waiting_file")
  if [ "$newer" = true ]; then
    FM_PLAN_HOLD_RESULT='a newer question for the task decides its hold'
  else
    fm_plan_lift_refused_hold "$task" "$question" "$FM_QUARTERDECK_KEY_OCCURRENCE" || true
    [ -n "$answer" ] || answer=$FM_PLAN_SETTLED_ANSWER
  fi
  [ -z "$answer" ] || answer=" the captain had already answered it, and that answer is not in the Plan, so act on it from here: \"$answer\";"
  fm_wake_append check "plan-refused:$key" \
    "check: plan-refused $task: the Plan refused the waiting question $key \"$question\": $reason; $FM_PLAN_HOLD_RESULT;$answer correct the question and ask again" \
    >/dev/null
}

# True for the answer, snooze or withdrawal of a question refused just now.
fm_plan_ends_refused() {  # <line>
  [[ "$FM_PLAN_REFUSED_KEYS" == *$'\n'"$(jq -r '.key' <<<"$1")"$'\n'* ]] \
    && jq -e '.kind | IN("answer", "snooze", "withdraw")' <<<"$1" >/dev/null
}

# Read the waiting file back in order. A line the Plan does not take stays, and
# so does every later line with its key, so an answer never overtakes its
# question. A refused record is reported and dropped, and a refused question
# takes its own waiting answer, snooze and withdrawal along. Returns 1 when any line
# is left. Caller holds the waiting lock. <asking> is the line about to be
# written, if any.
fm_plan_read_back_locked() {  # [<asking-line>]
  local asking=${1:-} file tmp line key size blocked=$'\n' left=0 removed=0 error='' rc record
  file=$(fm_plan_waiting_file)
  [ -s "$file" ] || return 0
  grep -q '"args"' "$file" || return 0
  fm_plan_reachable || return 1
  size=$(wc -c < "$file" | tr -d ' ')
  tmp=$(umask 077; mktemp "$file.XXXXXX") || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    if fm_plan_waiting_ours "$line"; then
      key=$(jq -r '.key' <<<"$line")
      if [[ "$blocked" != *$'\n'"$key"$'\n'* ]]; then
        rc=0
        if fm_plan_ends_refused "$line"; then
          FM_PLAN_WRITE_OUTCOME=refused
        else
          fm_plan_apply "$line" || rc=$?
          # Another question under the same key starts afresh.
          [ "$rc" -ne 0 ] || FM_PLAN_REFUSED_KEYS=${FM_PLAN_REFUSED_KEYS//$'\n'"$key"$'\n'/$'\n'}
        fi
        if [ "$rc" -eq 2 ]; then
          FM_PLAN_WRITE_OUTCOME=refused
          if fm_plan_report_refusal "$line" "$asking"; then
            rc=0
            [ "$(jq -r '.kind' <<<"$line")" != question ] || FM_PLAN_REFUSED_KEYS+="$key"$'\n'
            # A question that never reached the page starts afresh, and one
            # asked again under the same key is told again if it waits.
            if record=$(fm_quarterdeck_rec_path "$STATE" "$key") && [ -f "$record" ]; then
              if [ -n "$asking" ] && [ "$(jq -r '.key' <<<"$asking")" = "$key" ]; then
                fm_quarterdeck_rec_set "$record" waiting_told ''
              elif [ -z "$(fm_quarterdeck_rec_get "$record" digest)" ]; then
                rm -f -- "$record"
              fi
            fi
          else
            FM_PLAN_WRITE_ERROR='the refusal could not be reported'
          fi
        fi
        if [ "$rc" -eq 0 ]; then
          if fm_plan_waiting_note "$line" "$FM_PLAN_WRITE_OUTCOME"; then
            removed=1
            continue
          fi
          FM_PLAN_WRITE_ERROR='the log could not be written'
        fi
      fi
      blocked+="$key"$'\n'
      left=1
      [ -n "$error" ] || error=$FM_PLAN_WRITE_ERROR
    fi
    printf '%s\n' "$line" >> "$tmp"
  done < <(head -c "$size" "$file")
  # Keep a line another writer added meanwhile.
  if [ "$removed" = 1 ]; then
    if ! { tail -c "+$((size + 1))" "$file" >> "$tmp" && mv -f -- "$tmp" "$file"; }; then
      rm -f -- "$tmp"
      return 1
    fi
  else
    rm -f -- "$tmp"
  fi
  FM_PLAN_WRITE_ERROR=$error
  [ "$left" = 0 ]
}

fm_plan_read_back() {
  local rc=0
  [ -s "$(fm_plan_waiting_file)" ] || return 0
  fm_plan_waiting_lock || return 1
  fm_plan_read_back_locked || rc=$?
  fm_plan_waiting_unlock
  return "$rc"
}

# Write one record to the Plan now, or to the waiting file when the Plan could
# not be reached. Returns 0 when the Plan has it, 2 when the Plan or
# Quarterdeck explicitly refused it (never saved to the waiting file;
# FM_PLAN_REFUSAL_ERROR / FM_PLAN_WRITE_ERROR says why), 3 when it waits
# (FM_PLAN_WRITE_ERROR says why), and 1 when neither took it. The end of a
# question the Plan refused during this very call is logged and needs no more, so
# it returns 0. <extra> is a JSON
# object merged into the line.
fm_plan_write() {  # <kind> <key> <extra-json> <work-axi-args>...
  local kind=$1 key=$2 extra=$3 line rc=0 file
  shift 3
  line=$(jq -cn --arg kind "$kind" --arg key "$key" --arg at "$(fm_plan_now)" --argjson extra "$extra" \
    '{v: 1, kind: $kind, key: $key, reason: "", at: $at, args: $ARGS.positional} + $extra' --args -- "$@") || return 1
  fm_plan_waiting_lock || { FM_PLAN_WRITE_ERROR='the waiting file is busy'; return 1; }
  fm_plan_read_back_locked "$line" || true
  if fm_plan_ends_refused "$line" && fm_plan_waiting_note "$line" refused; then
    fm_plan_waiting_unlock
    FM_PLAN_WRITE_OUTCOME=refused
    return 0
  fi
  if fm_plan_waiting_has "$key"; then
    [ -n "$FM_PLAN_WRITE_ERROR" ] || FM_PLAN_WRITE_ERROR='an earlier record for it still waits'
    rc=1
  else
    fm_plan_apply "$line" || rc=$?
  fi
  if [ "$rc" -eq 2 ]; then
    fm_plan_waiting_unlock
    return 2
  fi
  if [ "$rc" -ne 0 ]; then
    line=$(jq -c --arg reason "$FM_PLAN_WRITE_ERROR" '.reason = $reason' <<<"$line")
    file=$(fm_plan_waiting_file)
    rc=3
    # The same record waits once, whatever the time and reason of a repeat, and
    # a question has one end.
    if ! jq -Rn --argjson line "$line" -e '($line | del(.at, .reason)) as $want
        | [inputs | fromjson? | objects | select(.key == $line.key)]
        | (last | del(.at?, .reason?) == $want)
          or (($line.kind | IN("answer", "withdraw")) and any(.[]; .kind | IN("answer", "withdraw")))' "$file" >/dev/null 2>&1; then
      # shellcheck disable=SC2094 # Only a byte test before the append.
      if (umask 077; { [ ! -s "$file" ] || [ -z "$(tail -c 1 "$file")" ] || printf '\n'; printf '%s\n' "$line"; } >> "$file"); then
        fm_plan_waiting_note "$line" waiting || true
      else
        rc=1
      fi
    fi
  fi
  fm_plan_waiting_unlock
  return "$rc"
}
