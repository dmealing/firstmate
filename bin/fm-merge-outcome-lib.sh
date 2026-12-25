#!/usr/bin/env bash
# Shared durable, supervisor-facing outcome publication for a confirmed merge.
#
# Both a merge performed by this home and a merge detected by its existing poll
# use this operation, so neither outcome depends on an agent remembering it.
# This operation publishes the poll's local actionable row; the watcher
# immediately delivers that row as observation handling, not a second outcome
# path.
#
# The destination is the home's role, never the caller's choice:
#   - a secondmate home reports upward on its parent channel, resolved and
#     appended through bin/fm-parent-channel-lib.sh under its channel contract;
#   - a main home reports to the captain through the durable wake queue.
# A poll observed in a secondmate home also receives a local durable wake after
# the upward write, so the mate can handle its own poll observation.
# No new state file and no new transport are involved.
#
# Normal operation deduplicates the task's latest canonical PR identity through
# the merge-notification marker owned by bin/fm-pr-lib.sh. Main-home wake keys
# also include that PR identity so distinct PRs for a reused task remain
# distinct in queue presentation. The outcome is published before the marker
# is committed, so a failed commit stays eligible for at-least-once retry and
# may rarely duplicate rather than leave a merge silent.
#
# Sourced by bin/fm-pr-merge.sh, bin/fm-watch.sh, bin/fm-progress-sweep.sh,
# bin/fm-park.sh, and tests. No side effects on source beyond its sourced
# libraries.
#
# This library also owns the shared post-merge automatic-cleanup check
# (fm_merged_cleanup_check, fm_merged_cleanup_marker, fm_merged_session_liveness)
# so every automatic cleaner acting on a merge (bin/fm-progress-sweep.sh,
# bin/fm-park.sh land/tick, and the merge watch) applies one rule: never remove
# a worker whose newest status written after the merge is working or waiting
# (paused, blocked, needs-decision, or any non-done post-merge declaration),
# never remove a live worker that is still working/waiting, holds an open
# decision or unread steering message, or does not read idle
# (bin/fm-busy-lib.sh), and report - never clean up - a session that died in the
# middle of post-merge work or, outside a review park, while its newest status
# was working or paused.

_FM_MERGE_OUTCOME_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/fm-pr-lib.sh
. "$_FM_MERGE_OUTCOME_LIB_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-parent-channel-lib.sh
. "$_FM_MERGE_OUTCOME_LIB_DIR/fm-parent-channel-lib.sh"

# shellcheck disable=SC2034 # Public result consumed by sourcing callers.
FM_MERGE_OUTCOME_ALREADY_RECORDED=false

# fm_merge_outcome_report <home> <state> <task-id> <pr-url> <origin> [authority]
#
# <origin> says who observed the merge, because that decides whether the
# existing poll path also needs a local wake:
#   self - this home performed the merge.
#   poll - this home's merge poll detected the merge, so the canonical outcome
#          also wakes this home after any upward hop needed by a secondmate.
# Optional <authority> is away, attended, or external (the retired yolo and
# away-grant values are still accepted for a persisted authority written before
# the words model landed). Away, external, and the retired tags are appended to
# the ledger line; attended remains untagged. The merge entrypoint supplies its
# authority after forge acceptance, while the poll supplies the persisted
# identity-bound value or external when no matching record proves that this
# home authorized the merge.
#
# Returns 0 when the outcome is recorded (or already was), 2 on an invalid
# request, 3 when this home's own role or parent binding cannot be read well
# enough to say where the outcome belongs, and 1 on any other failure to
# record. A caller that has already merged must report a non-zero return rather
# than treat it as success: the merge landed and the record did not.
fm_merge_outcome_report() {  # <home> <state> <task-id> <pr-url> <origin> [authority]
  local home=$1 state=$2 id=$3 url=$4 origin=$5
  local authority=${6-} suffix=
  local self_rc=0 destination='' line lock status=0
  local provider host path number
  # shellcheck disable=SC2034 # Sourced wake helpers consume these scoped globals.
  local STATE FM_WAKE_QUEUE FM_WAKE_QUEUE_LOCK
  FM_MERGE_OUTCOME_ALREADY_RECORDED=false
  case "$origin" in self|poll) ;; *) return 2 ;; esac
  case "$authority" in
    away|external|yolo|away-grant) suffix=" $authority" ;;
    attended|'') ;;
    *) return 2 ;;
  esac
  fm_pr_task_id_valid "$id" || return 2
  fm_pr_url_parse "$url" || return 2
  provider=$FM_PR_PROVIDER
  host=$FM_PR_HOST
  path=$FM_PR_PATH
  number=$FM_PR_NUMBER
  [ -d "$state" ] && [ ! -L "$state" ] || return 1

  if destination=$(fm_parent_channel_destination "$home" "$state"); then
    # A landed change is news for the captain and asks nothing of the parent.
    line="done [key=merged-$id] [for=captain] [class=outcome]: merged $id $FM_PR_URL$suffix"
  else
    self_rc=$?
    [ "$self_rc" -eq 1 ] || return 3
    destination=''
  fi

  STATE=$state
  # shellcheck source=bin/fm-wake-lib.sh
  . "$_FM_MERGE_OUTCOME_LIB_DIR/fm-wake-lib.sh"
  lock="$state/$id.pr-poll-merge-notified.lock"
  fm_lock_acquire_wait "$lock" || return 1
  if fm_pr_poll_merge_already_notified "$state" "$id" \
    "$provider" "$host" "$path" "$number"; then
    # shellcheck disable=SC2034 # Public result consumed by sourcing callers.
    FM_MERGE_OUTCOME_ALREADY_RECORDED=true
    fm_lock_release "$lock"
    return 0
  fi

  if [ -n "$destination" ]; then
    fm_parent_channel_append_once "$destination" "$(status_stamp_line "$line")" || status=1
  fi
  if [ "$status" -eq 0 ] && { [ "$origin" = poll ] || [ -z "$destination" ]; }; then
    fm_wake_append check "merged-$id-$FM_PR_URL" \
      "check: merge landed: $id $FM_PR_URL$suffix" || status=1
  fi
  if [ "$status" -eq 0 ]; then
    fm_pr_poll_merge_mark_notified "$state" "$id" \
      "$provider" "$host" "$path" "$number" || status=1
  fi
  fm_lock_release "$lock"
  # Opt-in fleet activity ledger (docs/fleet-ledger.md); off costs one file test.
  [ ! -e "${FM_CONFIG_OVERRIDE:-$home/config}/fleet-ledger" ] || [ "$status" -ne 0 ] || FM_HOME=$home FM_STATE_OVERRIDE=$state "$_FM_MERGE_OUTCOME_LIB_DIR/fm-fleet-ledger.sh" merged "$id" pr "$FM_PR_URL" || true
  return "$status"
}

# --- shared post-merge automatic-cleanup check --------------------------------

_fm_merge_require_wake() {  # <state>
  command -v fm_meta_get >/dev/null 2>&1 && command -v fm_path_mtime >/dev/null 2>&1 && return 0
  local STATE=$1
  # shellcheck source=bin/fm-wake-lib.sh
  . "$_FM_MERGE_OUTCOME_LIB_DIR/fm-wake-lib.sh"
}

_fm_merge_require_backend() {
  if ! command -v fm_backend_agent_state >/dev/null 2>&1; then
    # shellcheck source=bin/fm-backend.sh
    . "$_FM_MERGE_OUTCOME_LIB_DIR/fm-backend.sh"
  fi
  if ! command -v fm_agent_process_classify_name >/dev/null 2>&1; then
    # shellcheck source=bin/fm-agent-process-lib.sh
    . "$_FM_MERGE_OUTCOME_LIB_DIR/fm-agent-process-lib.sh"
  fi
}

# A live worker is removed only when its busy state reads idle; a busy or
# unreadable one turns an eligible verdict into `active`.
_fm_merged_cleanup_spare_busy() {  # <state> <id>
  local state=$1 id=$2 busy
  [ "$FM_MERGED_CLEANUP_LIVENESS" = alive ] || return 0
  _fm_merge_require_backend
  if ! command -v fm_busy_classify_meta >/dev/null 2>&1; then
    # shellcheck source=bin/fm-busy-lib.sh
    . "$_FM_MERGE_OUTCOME_LIB_DIR/fm-busy-lib.sh"
  fi
  busy=$(fm_busy_classify_meta "$state/$id.meta" "$id" "$state")
  case "$busy" in
    idle\ *) return 0 ;;
    busy\ *) FM_MERGED_CLEANUP_DETAIL="busy" ;;
    *) FM_MERGED_CLEANUP_DETAIL="busy-unreadable" ;;
  esac
  FM_MERGED_CLEANUP_VERDICT="active"
}

# Live-session probe: prints `alive`, `dead`, or `unreadable`. A failed read of
# live sessions returns `unreadable` so callers leave the worker untouched
# rather than falsely calling it dead or clearing it.
fm_merged_session_liveness() {  # <meta>
  local meta=$1 backend target id panes panes_rc=0 cmd st
  _fm_merge_require_wake "$(dirname "$meta")"
  _fm_merge_require_backend
  backend=$(fm_backend_of_meta "$meta")
  target=$(fm_backend_target_of_meta "$meta")
  [ -n "$target" ] || { printf 'dead\n'; return 0; }
  id=$(basename "$meta" .meta)
  if [ "$backend" = tmux ]; then
    case "$target" in
      %*)
        panes=$(LC_ALL=C tmux list-panes -a -F '#{pane_id}' 2>&1) || panes_rc=$?
        if [ "$panes_rc" -ne 0 ]; then
          case "$panes" in
            *"can't find session:"*|*"no server running on "*|*"error connecting to "*" (No such file or directory)"|*"error connecting to "*" (Connection refused)")
              printf 'dead\n'
              return 0
              ;;
            *)
              printf 'unreadable\n'
              return 0
              ;;
          esac
        fi
        if ! printf '%s\n' "$panes" | grep -Fqx -- "$target"; then
          printf 'dead\n'
          return 0
        fi
        cmd=$(tmux display-message -p -t "$target" '#{pane_current_command}' 2>/dev/null || true)
        if [ -n "$cmd" ] && [ "$(fm_agent_process_classify_name "$cmd")" = shell ]; then
          printf 'dead\n'
        else
          printf 'alive\n'
        fi
        return 0
        ;;
    esac
  fi
  st=$(fm_backend_agent_state "$backend" "$target")
  case "$st" in
    alive) printf 'alive\n' ;;
    dead|missing) printf 'dead\n' ;;
    unverified)
      if fm_backend_target_exists "$backend" "$target" "fm-$id" >/dev/null 2>&1; then
        printf 'alive\n'
      else
        printf 'unreadable\n'
      fi
      ;;
    *) printf 'unreadable\n' ;;
  esac
}

# Pure local check: succeeds when a ship record has a recorded PR whose merge
# was already recorded (state/<id>.pr-poll-merge-notified or
# state/<id>.review-park-land). Sets FM_MERGED_CLEANUP_MARKER to the earliest
# matching marker file so callers can tell whether a status line was written
# after the merge.
# shellcheck disable=SC2034 # Public result consumed by sourcing callers.
FM_MERGED_CLEANUP_MARKER=
fm_merged_cleanup_marker() {  # <state> <id>
  local state=$1 id=$2 meta pr m_notified='' m_land=''
  FM_MERGED_CLEANUP_MARKER=
  _fm_merge_require_wake "$state"
  meta="$state/$id.meta"
  [ -f "$meta" ] && [ ! -L "$meta" ] || return 1
  pr=$(fm_meta_get "$meta" pr)
  [ -n "$pr" ] || return 1
  if fm_pr_url_parse "$pr" \
     && fm_pr_poll_merge_already_notified "$state" "$id" \
        "$FM_PR_PROVIDER" "$FM_PR_HOST" "$FM_PR_PATH" "$FM_PR_NUMBER"; then
    m_notified="$state/$id.pr-poll-merge-notified"
  fi
  if [ -f "$state/$id.review-park-land" ] && [ ! -L "$state/$id.review-park-land" ] \
     && [ "$(fm_meta_get "$state/$id.review-park-land" pr)" = "$pr" ]; then
    m_land="$state/$id.review-park-land"
  fi
  if [ -n "$m_notified" ] && [ -n "$m_land" ]; then
    if [ "$m_land" -ot "$m_notified" ]; then
      FM_MERGED_CLEANUP_MARKER=$m_land
    else
      FM_MERGED_CLEANUP_MARKER=$m_notified
    fi
    return 0
  elif [ -n "$m_notified" ]; then
    FM_MERGED_CLEANUP_MARKER=$m_notified
    return 0
  elif [ -n "$m_land" ]; then
    FM_MERGED_CLEANUP_MARKER=$m_land
    return 0
  fi
  return 1
}

# 0 when <line> in <status-file> was written after <merge-marker>. Uses the
# line's explicit [at=<epoch>] tag when present and falls back to file mtimes,
# with -nt subsecond tiebreaking on same-second timestamps.
_fm_status_written_after_merge() {  # <status-file> <line> <merge-marker> <state> <id>
  local status_file=$1 line=$2 marker=$3 state=$4 id=$5
  local merge_epoch line_at status_mtime
  [ -n "$marker" ] && [ -e "$marker" ] || return 1
  merge_epoch=$(fm_path_mtime "$marker") || return 1
  case "$merge_epoch" in ''|*[!0-9]*) return 1 ;; esac
  if _fm_status_at_epoch "$line" line_at; then
    if [ "$line_at" -gt "$merge_epoch" ]; then
      return 0
    elif [ "$line_at" -lt "$merge_epoch" ]; then
      return 1
    fi
    if [ "$marker" -nt "$status_file" ]; then
      return 1
    fi
    if [ "$status_file" -nt "$marker" ]; then
      return 0
    fi
    [ ! -e "$state/$id.review-park" ]
    return $?
  fi
  status_mtime=$(fm_path_mtime "$status_file") || return 1
  case "$status_mtime" in ''|*[!0-9]*) return 1 ;; esac
  if [ "$status_mtime" -gt "$merge_epoch" ]; then
    return 0
  elif [ "$status_mtime" -lt "$merge_epoch" ]; then
    return 1
  fi
  if [ "$marker" -nt "$status_file" ]; then
    return 1
  fi
  if [ "$status_file" -nt "$marker" ]; then
    return 0
  fi
  [ ! -e "$state/$id.review-park" ]
}

# Shared gate for every automatic cleaner acting on a merged PR.
# Sets:
#   FM_MERGED_CLEANUP_VERDICT  unreadable | active | dead-mid-work |
#                              eligible-post-merge-done | eligible
#   FM_MERGED_CLEANUP_DETAIL   short token naming why
#   FM_MERGED_CLEANUP_LIVENESS alive | dead | unreadable
#   FM_MERGED_CLEANUP_MARKER   earliest matching merge marker path, or empty
# shellcheck disable=SC2034 # Public results consumed by sourcing callers.
FM_MERGED_CLEANUP_VERDICT=
# shellcheck disable=SC2034
FM_MERGED_CLEANUP_DETAIL=
# shellcheck disable=SC2034
FM_MERGED_CLEANUP_LIVENESS=
# shellcheck disable=SC2034 # Public results consumed by sourcing callers.
fm_merged_cleanup_check() {  # <state> <id> [<liveness>]
  local state=$1 id=$2 liveness=${3-}
  local meta="$state/$id.meta" status_file="$state/$id.status"
  local kind marker='' last='' last_verb='' after_merge=0 open_dec=''
  FM_MERGED_CLEANUP_VERDICT="unreadable"
  FM_MERGED_CLEANUP_DETAIL="endpoint-unreadable"
  FM_MERGED_CLEANUP_LIVENESS="unreadable"
  FM_MERGED_CLEANUP_MARKER=""
  _fm_merge_require_wake "$state"

  if [ ! -f "$meta" ] || [ -L "$meta" ]; then
    FM_MERGED_CLEANUP_VERDICT="eligible"
    FM_MERGED_CLEANUP_DETAIL="no-meta"
    FM_MERGED_CLEANUP_LIVENESS="dead"
    return 0
  fi
  if [ -z "$liveness" ]; then
    liveness=$(fm_merged_session_liveness "$meta")
  fi
  FM_MERGED_CLEANUP_LIVENESS=$liveness
  if [ "$liveness" = unreadable ]; then
    FM_MERGED_CLEANUP_VERDICT="unreadable"
    FM_MERGED_CLEANUP_DETAIL="endpoint-unreadable"
    return 0
  fi

  # A symlinked or unreadable status file fails closed.
  if [ -L "$status_file" ] || { [ -e "$status_file" ] && [ ! -r "$status_file" ]; }; then
    FM_MERGED_CLEANUP_VERDICT="unreadable"
    FM_MERGED_CLEANUP_DETAIL="status-unreadable"
    return 0
  fi

  fm_merged_cleanup_marker "$state" "$id" || true
  marker=$FM_MERGED_CLEANUP_MARKER

  kind=$(fm_meta_get "$meta" kind)
  kind=${kind:-ship}

  if [ -f "$status_file" ]; then
    last=$(last_status_line "$status_file")
    [ -z "$last" ] || status_line_verb "$last" last_verb
    open_dec=$(status_open_decisions "$status_file" "$kind")
  fi

  if [ -n "$last" ] && [ -n "$marker" ] \
     && _fm_status_written_after_merge "$status_file" "$last" "$marker" "$state" "$id"; then
    after_merge=1
  fi

  # 1. Any status written after the merge takes top precedence: only `done`
  #    with no open decision clears the worker; every other post-merge
  #    declaration leaves a live worker alone and reports a dead one.
  if [ "$after_merge" -eq 1 ]; then
    if [ "$last_verb" = "done" ] && [ -z "$open_dec" ]; then
      FM_MERGED_CLEANUP_VERDICT="eligible-post-merge-done"
      FM_MERGED_CLEANUP_DETAIL="done"
      _fm_merged_cleanup_spare_busy "$state" "$id"
    elif [ "$liveness" = alive ]; then
      FM_MERGED_CLEANUP_VERDICT="active"
      FM_MERGED_CLEANUP_DETAIL="${last_verb:-post-merge}"
    else
      FM_MERGED_CLEANUP_VERDICT="dead-mid-work"
      FM_MERGED_CLEANUP_DETAIL="${last_verb:-post-merge}"
    fi
    return 0
  fi

  # A session that ended while working or waiting died mid-work, even when this
  # home recorded the merge only afterwards; a review park stops it on purpose.
  if [ "$liveness" = dead ] && [ ! -e "$state/$id.review-park" ]; then
    case "$last_verb" in
      working|paused)
        FM_MERGED_CLEANUP_VERDICT="dead-mid-work"
        FM_MERGED_CLEANUP_DETAIL="$last_verb"
        return 0
        ;;
    esac
  fi

  # 2. Any still-open decision (blocked / needs-decision) is outstanding work.
  if [ -n "$open_dec" ]; then
    if [ "$liveness" = alive ]; then
      FM_MERGED_CLEANUP_VERDICT="active"
      FM_MERGED_CLEANUP_DETAIL="open-decision"
    else
      FM_MERGED_CLEANUP_VERDICT="dead-mid-work"
      FM_MERGED_CLEANUP_DETAIL="open-decision"
    fi
    return 0
  fi

  # 3. A live worker whose newest status is still working or waiting (not a
  #    stopped review-park lane) or that has an unread steering instruction
  #    must not be removed by a merge.
  if [ "$liveness" = alive ]; then
    case "$last_verb" in
      working|paused|blocked|needs-decision|resolved|captain-held)
        if [ ! -e "$state/$id.review-park" ]; then
          FM_MERGED_CLEANUP_VERDICT="active"
          FM_MERGED_CLEANUP_DETAIL="$last_verb"
          return 0
        fi
        ;;
    esac
    if find "$state/$id.inbox" -maxdepth 1 -name '*.msg' 2>/dev/null | grep -q .; then
      FM_MERGED_CLEANUP_VERDICT="active"
      FM_MERGED_CLEANUP_DETAIL="pending-inbox"
      return 0
    fi
  fi

  # 4. Otherwise nothing post-merge or live-active is outstanding.
  FM_MERGED_CLEANUP_VERDICT="eligible"
  if [ -e "$state/$id.review-park" ]; then
    FM_MERGED_CLEANUP_DETAIL="parked-on-review"
  elif [ "$liveness" = dead ]; then
    FM_MERGED_CLEANUP_DETAIL="session-ended"
  else
    FM_MERGED_CLEANUP_DETAIL="${last_verb:-merged}"
  fi
  _fm_merged_cleanup_spare_busy "$state" "$id"
  return 0
}
