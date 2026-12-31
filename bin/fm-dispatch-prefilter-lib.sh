#!/usr/bin/env bash
# fm-dispatch-prefilter-lib.sh - mechanical false-alarm pre-filters for the
# dispatcher's decision worker (bin/fm-decision.sh).
#
# Sourced by bin/fm-decision.sh after bin/fm-wake-lib.sh, bin/fm-classify-lib.sh,
# bin/fm-dispatcher-lib.sh, and bin/fm-decision-lib.sh.
#
# Every filter here is strictly fail-closed: any missing record, unreadable
# state, mixed event, open blocker/failure/decision, or uncertainty returns 1 so
# bin/fm-decision.sh falls through to the decision model unchanged.
#
# Filters:
#   1. stale-peek: a pure stale wake for a non-secondmate task whose live state
#      (bin/fm-crew-state.sh) proves the worker is actively busy (working from
#      run-step or pane, never a stale status-log fallback) OR cleanly exited
#      with a terminal done state and no open failure/blocker/decision is
#      settled mechanically without starting a model turn. Genuine stall
#      signals (steering-inbox stuck-busy, blocked-on-prompt, model stream
#      silence, no completed turn, plan limit, parked gate, dead/unknown pane
#      without terminal done, failed/blocked status) always reach a model.
#   2. capacity-fill / stuck-work-check: a pure follow-up-due wake carrying
#      only timed, non-state capacity-fill or stuck-work-check follow-ups when
#      the home's active live workers are already at or above the home's
#      declared capacity (config/lane-capacity or config/project-capacity) is
#      deferred mechanically via bin/fm-followup.sh defer without starting a
#      model turn. State transitions, captain promises, non-capacity checks,
#      dead uncleaned lanes holding slots, and malformed capacity configs always
#      reach a model.
#   3. redundant done-review: a pure done-review signal wake for a task that
#      already has a recent model decision recorded in
#      state/dispatch/done-reviewed/<task>.json at the exact same status-file
#      byte size and file identity (with zero unread status bytes and no open
#      decisions) is settled mechanically without starting a second model turn.
#
# Settings:
#   FM_DISPATCHER_CAPACITY_DEFER_SECS  default deferral window in seconds for
#                                      capacity-full follow-ups (default 900)
#   FM_DISPATCHER_DONE_DEDUP_SECS      recency window in seconds for suppressing
#                                      redundant done-review wakes (default
#                                      14400; 0 disables)

_FM_DISPATCH_PREFILTER_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

_fm_prefilter_uint() {  # <value> <default>
  case "${1:-}" in
    ''|*[!0-9]*) printf '%s\n' "$2" ;;
    *) printf '%s\n' "$1" ;;
  esac
}

fm_dispatch_capacity_defer_secs() {
  local v
  v=$(_fm_prefilter_uint "${FM_DISPATCHER_CAPACITY_DEFER_SECS:-}" 900)
  [ "$v" -gt 0 ] || v=900
  printf '%s\n' "$v"
}

fm_dispatch_done_dedup_secs() {
  _fm_prefilter_uint "${FM_DISPATCHER_DONE_DEDUP_SECS:-}" 14400
}

# Record that a real model decision reviewed <task>'s status file through the
# size and identity recorded in <cursor-file>. Monotonic per file identity: an
# out-of-order older event with a smaller byte offset never regresses a newer
# record for the same file identity. Safe to repeat and atomic on disk.
fm_dispatch_record_done_review() {  # <state-dir> <task> <event-id> <cursor-file>
  local state_dir=$1 task=$2 event_id=$3 cursor_file=$4 dir file size ident now existing tmp dedup_secs
  case "$task" in ''|-|.*|*[!A-Za-z0-9._-]*) return 0 ;; esac
  [ -s "$cursor_file" ] || return 0
  IFS=$'\t' read -r _ size ident < "$cursor_file" || return 0
  case "$size" in ''|*[!0-9]*) return 0 ;; esac
  [ -n "$ident" ] || return 0
  dir="$state_dir/dispatch/done-reviewed"
  file="$dir/$task.json"
  mkdir -p "$dir" || return 1
  now=$(date +%s)
  if [ -s "$file" ]; then
    existing=$(cat "$file" 2>/dev/null) || existing=''
    if [ -n "$existing" ] && jq -en --argjson cur "$existing" --arg ident "$ident" --argjson size "$size" '
      ($cur | type) == "object"
      and ($cur.status_ident // "") == $ident
      and (($cur.status_bytes | type) == "number")
      and $cur.status_bytes > $size
    ' >/dev/null 2>&1; then
      return 0
    fi
  fi
  tmp="$file.tmp.$$"
  if ! jq -cn --arg task "$task" --arg event "$event_id" --argjson at "$now" \
    --argjson status_bytes "$size" --arg status_ident "$ident" \
    '{task: $task, event: $event, at: $at, status_bytes: $status_bytes, status_ident: $status_ident}' > "$tmp"; then
    rm -f "$tmp"
    return 1
  fi
  mv -f "$tmp" "$file" || { rm -f "$tmp"; return 1; }
  dedup_secs=$(fm_dispatch_done_dedup_secs)
  if [ "$dedup_secs" -gt 0 ]; then
    find "$dir" -name '*.json' -mmin "+$((dedup_secs / 60 + 1))" -exec rm -f {} + 2>/dev/null || true
  fi
  return 0
}

# Return 0 when <status-file> is unreadable/symlinked or carries an open
# decision, blocker, or failure; return 1 when clean (or absent).
_fm_prefilter_task_has_open_issue() {  # <status-file> <kind>
  local status=${1:-} kind=${2:-ship} line verb=''
  [ -n "$status" ] || return 1
  [ -e "$status" ] || [ -L "$status" ] || return 1
  [ -f "$status" ] && [ ! -L "$status" ] && [ -r "$status" ] || return 0
  [ -z "$(status_open_decisions "$status" "$kind" 2>/dev/null)" ] || return 0
  line=$(status_current_line "$status" "$kind" 2>/dev/null) || return 0
  status_line_verb "$line" verb
  case "$verb" in
    failed|blocked|needs-decision) return 0 ;;
  esac
  return 1
}

# Return 0 when any row in <queue-file> is not an ordinary stale wake, or
# carries an alert payload that always needs model inspection.
_fm_prefilter_stale_payload_needs_model() {  # <queue-file>
  local kind payload lc
  [ -s "$1" ] || return 0
  while IFS=$'\t' read -r _ _ kind _ payload; do
    [ "$kind" = stale ] || return 0
    lc=$(printf '%s' "$payload" | tr '[:upper:]' '[:lower:]')
    case "$lc" in
      *"unread firstmate instruction"*|*"steering-inbox"*|*"blocked-on-prompt:"*|\
      *"model stream silent"*|*"no completed turn"*|*"demand deep inspection"*|\
      *"recover the worker"*|*"inspect the worker"*|*"inspect the inbox"*|\
      *"usage limit"*|*"plan limit"*|*"idle-at-prompt"*|*"did not resume it"*)
        return 0
        ;;
    esac
  done < "$1"
  return 1
}

_fm_prefilter_write_outcome() {  # <prefilter-tag> <summary>
  local tag=$1 summary=$2
  rm -f "$DIR/attempts"
  : > "$DIR/cursor"
  jq -cn --arg tag "$tag" --arg summary "$summary" \
    '{verdict: "routine", summary: ($summary | gsub("[\\n\\r\\t]+"; " "))[0:200], captain: "", started: [], follow_ups: [], prefilter: $tag}' \
    | write_outcome
}

# Subshell wrapper around fm_dod_accept_ship_done for a cleanly exited worker
# whose pane has already closed.
# shellcheck disable=SC1091 # Linted on their own.
_fm_prefilter_ship_done_accepted() (  # <kind> <meta> <line> <state-dir> <task>
  local kind=$1 meta=$2 line=$3 state_dir=$4 task_id=$5
  . "$_FM_DISPATCH_PREFILTER_LIB_DIR/fm-timeout-lib.sh"
  . "$_FM_DISPATCH_PREFILTER_LIB_DIR/fm-nm-run-lib.sh"
  . "$_FM_DISPATCH_PREFILTER_LIB_DIR/fm-pr-lib.sh"
  . "$_FM_DISPATCH_PREFILTER_LIB_DIR/fm-dod-lib.sh"
  fm_dod_accept_ship_done "$kind" "$(fm_decision_meta "$state_dir" "$task_id" mode)" \
    "$(fm_decision_meta "$state_dir" "$task_id" worktree)" "$(fm_decision_meta "$state_dir" "$task_id" project)" \
    "$line" "$state_dir" "$task_id" "$meta" >/dev/null 2>&1
)

# Filter 1: mechanical stale-peek pre-filter.
_fm_prefilter_stale_peek() {
  local kind crew_line rest c_state c_source c_detail cur_line='' cur_verb='' log_done=0
  local sep=' · '
  [ "$RULE" = stale-peek ] || return 1
  [ -n "$TASK" ] && [ "$TASK" != - ] || return 1
  [ ! -s "$DIR/follow-ups" ] || return 1
  [ -f "$STATE/$TASK.meta" ] && [ ! -L "$STATE/$TASK.meta" ] || return 1
  kind=$(fm_decision_meta "$STATE" "$TASK" kind)
  [ -n "$kind" ] || kind=ship
  [ "$kind" != secondmate ] || return 1
  [ -z "$(fm_decision_meta "$STATE" "$TASK" remote_host)" ] || return 1
  ! _fm_prefilter_stale_payload_needs_model "$DIR/queue" || return 1
  ! _fm_prefilter_task_has_open_issue "${STATUS_FILE:-}" "$kind" || return 1

  crew_line=$(FM_CREW_STATE_NO_FORGE=1 "$_FM_DISPATCH_PREFILTER_LIB_DIR/fm-crew-state.sh" "$TASK" 2>/dev/null | head -n 1) || return 1
  case "$crew_line" in
    "state: "*"${sep}source: "*) ;;
    *) return 1 ;;
  esac
  rest=${crew_line#"state: "}
  c_state=${rest%%"${sep}source: "*}
  rest=${rest#*"${sep}source: "}
  case "$rest" in
    *"$sep"*)
      c_source=${rest%%"$sep"*}
      c_detail=${rest#*"$sep"}
      ;;
    *)
      c_source=$rest
      c_detail=''
      ;;
  esac

  if [ "$c_state" = working ] && { [ "$c_source" = run-step ] || [ "$c_source" = pane ]; }; then
    case "$c_detail" in
      *"steer reattach"*|*"no CI checks reported"*) return 1 ;;
    esac
    _fm_prefilter_write_outcome stale-busy "stale-peek settled by script: worker actively busy ($c_source: ${c_detail:-working})"
    return $?
  fi

  if [ -n "$STATUS_FILE" ] && [ -f "$STATUS_FILE" ] && [ ! -L "$STATUS_FILE" ]; then
    cur_line=$(status_current_line "$STATUS_FILE" "$kind" 2>/dev/null) || cur_line=''
    status_line_verb "$cur_line" cur_verb
    [ "$cur_verb" != "done" ] || log_done=1
  fi

  if [ "$c_state" = "done" ] && { [ "$c_source" = run-step ] || [ "$c_source" = status-log ]; }; then
    if [ "$log_done" = 1 ] || [[ "$c_detail" == *"PR merged"* ]]; then
      _fm_prefilter_write_outcome stale-done "stale-peek settled by script: worker finished cleanly ($c_source: ${c_detail:-done})"
      return $?
    fi
    return 1
  fi

  if [ "$c_state" = unknown ] && [ "$c_source" = none ] && [[ "$c_detail" == "backend target gone:"* ]] && [ "$log_done" = 1 ]; then
    if _fm_prefilter_ship_done_accepted "$kind" "$STATE/$TASK.meta" "$cur_line" "$STATE" "$TASK"; then
      _fm_prefilter_write_outcome stale-done "stale-peek settled by script: worker cleanly exited in done state"
      return $?
    fi
  fi
  return 1
}

# Return 0 when <followup-json> is strictly a timed, non-state capacity-fill or
# stuck-work-check follow-up with no captain promise or non-capacity action.
_fm_prefilter_followup_is_capacity_check() {  # <followup-json>
  [ -f "$1" ] && [ ! -L "$1" ] || return 1
  jq -e '
    type == "object"
    and (.at | type) == "number"
    and ((.state // "") == "")
    and ((.id // "") | type) == "string"
    and ([.consider // "", (.also // [])[]] | map(tostring) | length > 0)
    and ([.consider // "", (.also // [])[]] | map(tostring | ascii_downcase) | all(
      (test("\\b(captain|promise|go[- ]live|install|restart|merge|deploy|re-?run|pull request|review|notify|remind|tell)\\b") | not)
      and (test("\\bpr\\b") | not)
    ))
    and (
      (((.id // "") | ascii_downcase | test("^(capacity-fill|stuck-work-check)([-._].*)?$"))
        and ((.also // []) | length == 0))
      or (
        [.consider // "", (.also // [])[]] | map(tostring | ascii_downcase) | all(
          test("capacity[- ]fill|stuck[- ]work[- ]check")
          or (
            test("capacity|\\bcap\\b|at cap|place(s)? (is |are )?free|place frees|slot(s)? (is |are )?free|slot(s)? open|slot frees|lane(s)? (is |are )?free|lane(s)? open|lane frees|free (lane|slot|place)|start limit|worker limit|worker cap|lane cap|project cap")
            and test("dispatch|spawn|start|launch|queued|queue|backlog|fill|retry|re-?check|check|defer|next")
          )
        )
      )
    )
  ' "$1" >/dev/null 2>&1
}

# Print a short reason and return 0 when active live workers are already at or
# above the home's declared capacity (config/lane-capacity or
# config/project-capacity). Any unreadable or malformed configuration fails
# closed (returns 1).
# shellcheck disable=SC1091 # Linted on their own.
_fm_prefilter_at_capacity() (
  local doc cap_status cap_mode target total_lanes active_lanes reasons
  local cap_config projects_dir proj lock checked=0 full=1 entry limit group
  local -a declared=()
  projects_dir="${FM_PROJECTS_OVERRIDE:-$FM_HOME/projects}"
  . "$_FM_DISPATCH_PREFILTER_LIB_DIR/fm-secondmate-registry-lib.sh"
  . "$_FM_DISPATCH_PREFILTER_LIB_DIR/fm-backend.sh"
  . "$_FM_DISPATCH_PREFILTER_LIB_DIR/fm-project-capacity-lib.sh"

  count_active_lanes() {
    local c=0 m k b t id
    for m in "$STATE"/*.meta; do
      [ -f "$m" ] && [ ! -L "$m" ] || continue
      k=$(fm_meta_get "$m" kind)
      [ "$k" != secondmate ] || continue
      id=$(basename "$m" .meta)
      b=$(fm_backend_of_meta "$m")
      t=$(fm_backend_target_of_meta "$m")
      if [ -n "$t" ] \
        && ! fm_project_capacity_lock_held "$STATE/.control-$id.lock" \
        && ! fm_project_capacity_lock_held "$(fm_meta_lock_path "$m")" \
        && fm_backend_on_meta_socket "$m" fm_project_capacity_lane_parked "$b" "$t"; then
        continue
      fi
      c=$((c + 1))
    done
    printf '%s\n' "$c"
  }

  if [ -e "$CONFIG/lane-capacity" ] || [ -L "$CONFIG/lane-capacity" ]; then
    doc=$("$_FM_DISPATCH_PREFILTER_LIB_DIR/fm-capacity.sh" --json 2>/dev/null) || return 1
    cap_status=$(jq -r '.cap.status // ""' <<< "$doc" 2>/dev/null) || return 1
    [ "$cap_status" = ok ] || return 1
    cap_mode=$(jq -r '.cap.mode // "fixed"' <<< "$doc" 2>/dev/null)
    target=$(jq -r '.cap.target // ""' <<< "$doc" 2>/dev/null)
    total_lanes=$(jq -r '.lanes.count // 0' <<< "$doc" 2>/dev/null)
    active_lanes=$(count_active_lanes)
    if [ "$cap_mode" = fixed ]; then
      case "$target" in ''|*[!0-9]*) return 1 ;; esac
      if [ "$active_lanes" -ge "$target" ]; then
        printf 'lane capacity full (%s/%s active)\n' "$active_lanes" "$target"
        return 0
      fi
    elif [ "$cap_mode" = auto ]; then
      if [ "$(jq -r '.verdict.admit // true' <<< "$doc" 2>/dev/null)" = false ] \
        && [ "$active_lanes" -ge "$total_lanes" ]; then
        reasons=$(jq -r '(.verdict.reasons // []) | join(", ")' <<< "$doc" 2>/dev/null)
        printf 'lane capacity full (auto: %s active%s)\n' "$active_lanes" "${reasons:+; $reasons}"
        return 0
      fi
    fi
  fi

  cap_config=$(fm_project_capacity_config_dir "$FM_HOME" "$CONFIG" 2>/dev/null) || return 1
  if [ ! -e "$cap_config/project-capacity" ] && [ ! -L "$cap_config/project-capacity" ]; then
    return 1
  fi
  fm_project_capacity_lookup "$cap_config" "" || return 1

  if [ -n "$TASK" ] && [ "$TASK" != - ]; then
    proj=$(fm_decision_meta "$STATE" "$TASK" project)
    [ -n "$proj" ] || proj=$(jq -r --arg id "$TASK" '[(.queued // [])[] | select(.id == $id) | .project // .repo // empty] | first // empty' "$STATE/home-summary.json" 2>/dev/null)
    [ -n "$proj" ] || proj=$("$_FM_DISPATCH_PREFILTER_LIB_DIR/fm-tasks-axi.sh" show "$TASK" 2>/dev/null | sed -n 's/^ *repo: *//p' | head -n 1)
    if [ -n "$proj" ]; then
      fm_project_capacity_lookup "$cap_config" "$proj" || return 1
      if [ -n "$FM_PROJECT_CAPACITY" ] && [ -d "$projects_dir/$proj" ] \
        && lock=$(fm_treehouse_project_lock_path "$projects_dir/$proj" 2>/dev/null) \
        && fm_project_capacity_occupants "$lock" "$projects_dir/$proj" "$STATE" ""; then
        if [ "$FM_PROJECT_CAPACITY_OCCUPANTS" -ge "$FM_PROJECT_CAPACITY" ]; then
          printf 'project %s at capacity (%s/%s active)\n' "$proj" "$FM_PROJECT_CAPACITY_OCCUPANTS" "$FM_PROJECT_CAPACITY"
          return 0
        fi
        return 1
      fi
    fi
    return 1
  fi

  declared=("${FM_PROJECT_CAPACITY_DECLARED[@]+"${FM_PROJECT_CAPACITY_DECLARED[@]}"}")
  if [ "${#declared[@]}" -gt 0 ]; then
    for proj in "${declared[@]}"; do
      [ -d "$projects_dir/$proj" ] || continue
      fm_project_capacity_lookup "$cap_config" "$proj" || return 1
      lock=$(fm_treehouse_project_lock_path "$projects_dir/$proj" 2>/dev/null) || return 1
      fm_project_capacity_occupants "$lock" "$projects_dir/$proj" "$STATE" "" || return 1
      checked=$((checked + 1))
      if [ "$FM_PROJECT_CAPACITY_OCCUPANTS" -lt "$FM_PROJECT_CAPACITY" ]; then
        full=0
        break
      fi
    done
    if [ "$checked" -gt 0 ] && [ "$full" -eq 1 ]; then
      printf 'all %s declared project cap(s) full\n' "$checked"
      return 0
    fi
    return 1
  fi

  if [ "${#FM_HARNESS_LIMITS[@]}" -gt 0 ]; then
    for entry in "${FM_HARNESS_LIMITS[@]}"; do
      limit=${entry##* }
      group=${entry% *}
      fm_harness_limit_occupants "$group" "$STATE" "" || return 1
      checked=$((checked + 1))
      if [ "$FM_PROJECT_CAPACITY_OCCUPANTS" -lt "$limit" ]; then
        full=0
        break
      fi
    done
    if [ "$checked" -gt 0 ] && [ "$full" -eq 1 ]; then
      printf 'all %s declared worker tool limit(s) full\n' "$checked"
      return 0
    fi
  fi
  return 1
)

# Filter 2: mechanical capacity-fill / stuck-work-check follow-up pre-filter.
_fm_prefilter_capacity_followup() {
  local id reason count=0
  [ "$RULE" = follow-up-due ] || return 1
  [ -s "$DIR/follow-ups" ] || return 1
  [ -s "$DIR/queue" ] || return 1
  awk -F '\t' '!($3 == "check" && $4 ~ /^followup:/) { bad = 1 } END { exit bad || !NR }' "$DIR/queue" || return 1
  while IFS= read -r id; do
    [ -n "$id" ] || continue
    _fm_prefilter_followup_is_capacity_check "$STATE/dispatch/followups/$id.json" || return 1
    count=$((count + 1))
  done < "$DIR/follow-ups"
  [ "$count" -gt 0 ] || return 1
  reason=$(_fm_prefilter_at_capacity) || return 1
  _fm_prefilter_write_outcome capacity-full "follow-up deferred by script: active workers at declared capacity ($reason)"
}

# Filter 3: redundant done-review suppression.
_fm_prefilter_redundant_done_review() {
  local dedup_secs rec now snap cur_bytes cur_ident kind prior_event prior_bytes
  [ "$RULE" = done-review ] || return 1
  [ -n "$TASK" ] && [ "$TASK" != - ] || return 1
  [ -n "$STATUS_FILE" ] && [ -f "$STATUS_FILE" ] && [ ! -L "$STATUS_FILE" ] || return 1
  [ ! -s "$DIR/follow-ups" ] || return 1
  [ -s "$DIR/queue" ] || return 1
  awk -F '\t' -v key="$TASK.status" '!($3 == "signal" && $4 == key) { bad = 1 } END { exit bad || !NR }' "$DIR/queue" || return 1

  dedup_secs=$(fm_dispatch_done_dedup_secs)
  [ "$dedup_secs" -gt 0 ] || return 1

  rec="$STATE/dispatch/done-reviewed/$TASK.json"
  [ -s "$rec" ] && [ ! -L "$rec" ] || return 1

  kind=$(fm_decision_meta "$STATE" "$TASK" kind)
  [ -n "$kind" ] || kind=ship
  ! _fm_prefilter_task_has_open_issue "$STATUS_FILE" "$kind" || return 1

  # Confirm zero unread status lines relative to the presentation cursor.
  [ -z "$(status_new_lines_since_cursor "$STATUS_FILE" 2>/dev/null)" ] || return 1

  snap=$(status_presentation_snapshot "$STATE" 2>/dev/null | awk -F '\t' -v t="$TASK" '$1 == t { print; exit }')
  [ -n "$snap" ] || return 1
  IFS=$'\t' read -r _ cur_bytes cur_ident <<< "$snap"
  case "$cur_bytes" in ''|*[!0-9]*) return 1 ;; esac
  [ -n "$cur_ident" ] || return 1

  now=$(date +%s)
  jq -en --slurpfile r "$rec" --argjson now "$now" --argjson limit "$dedup_secs" \
    --argjson bytes "$cur_bytes" --arg ident "$cur_ident" '
    ($r[0] | type) == "object"
    and ($r[0].at | type) == "number"
    and ($r[0].status_bytes | type) == "number"
    and ($r[0].status_ident | type) == "string"
    and $r[0].status_bytes == $bytes
    and $r[0].status_ident == $ident
    and $now >= $r[0].at
    and ($now - $r[0].at) < $limit
  ' >/dev/null 2>&1 || return 1

  prior_event=$(jq -r '.event // "prior"' "$rec" 2>/dev/null)
  prior_bytes=$(jq -r '.status_bytes // 0' "$rec" 2>/dev/null)
  _fm_prefilter_write_outcome done-dedup "redundant done-review settled by script: no new status bytes since decision $prior_event (offset $prior_bytes)"
}

# Entry point called by bin/fm-decision.sh before decide().
# Returns 0 when an event was settled mechanically (outcome.json written);
# returns 1 to proceed to decide().
fm_dispatch_prefilter() {
  _fm_prefilter_stale_peek && return 0
  _fm_prefilter_capacity_followup && return 0
  _fm_prefilter_redundant_done_review && return 0
  return 1
}
