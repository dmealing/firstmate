#!/usr/bin/env bash
# fm-compact-room.sh - measure how much working room this home's running Claude
# sessions get between context compactions.
#
# A session whose compaction window sits too close to the context it still holds
# right after a compaction compacts again almost at once and spends its quota on
# compacting. This script finds that from the session transcripts alone: it
# starts no model turn and writes nothing.
#
# Usage: fm-compact-room.sh [<task-id>...]   (default: every task in state/)
#
# One tab-separated row per local Claude task (ship, scout, or secondmate) that
# has a verdict:
#   low|ok <TAB> <task-id> <TAB> <session-id> <TAB> <room in tokens>
#
# Working room is the `preTokens` of one automatic compaction minus the context
# of the first main-thread call after the compaction before it. The verdict is
# the median of the last three, so one large read cannot report a healthy
# session: `low` is under FM_COMPACT_ROOM_MIN (60000). A session without three
# measurable rooms has no row. A manual /compact ends no room, because its size
# says nothing about the window, but the next room starts from it. Side-chain
# (subagent) calls are ignored.
#
# Only the last FM_COMPACT_ROOM_TAIL_BYTES (32 MiB) of a transcript are read,
# because some grow to hundreds of megabytes.
# The session is the one a secondmate's home lock records, else the task's
# recorded claude_session_id, else the newest transcript of its worktree.
#
# bin/fm-watch.sh runs this on its check sweep and owns the once-per-session
# report (docs/configuration.md "Compaction working room").
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-$FM_ROOT}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"

case "${1:-}" in
  -h|--help) sed -n '2,/^set -u$/p' "${BASH_SOURCE[0]}" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
  -*) printf 'usage: %s [<task-id>...]\n' "$(basename "$0")" >&2; exit 2 ;;
esac

# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-control-lib.sh
. "$SCRIPT_DIR/fm-control-lib.sh"
# shellcheck source=bin/fm-session-lock-lib.sh
. "$SCRIPT_DIR/fm-session-lock-lib.sh"

ROOM_MIN=${FM_COMPACT_ROOM_MIN:-60000}
TAIL_BYTES=${FM_COMPACT_ROOM_TAIL_BYTES:-33554432}
case "$ROOM_MIN" in ''|*[!0-9]*) ROOM_MIN=60000 ;; esac
case "$TAIL_BYTES" in ''|*[!0-9]*) TAIL_BYTES=33554432 ;; esac

command -v jq >/dev/null 2>&1 || { echo "error: fm-compact-room.sh needs jq" >&2; exit 1; }

# The transcript of the task's current session.
session_transcript() {  # <meta>
  local meta=$1 home dir file id newest='' dirs=()
  while IFS= read -r dir; do dirs+=("$dir"); done < <(fm_control_claude_transcript_dirs "$meta")
  [ "${#dirs[@]}" -gt 0 ] || return 1
  home=$(fm_meta_get "$meta" home)
  id=
  [ -z "$home" ] || id=$(fm_session_lock_recorded_session_id "$home/state") || id=
  [ -n "$id" ] || id=$(fm_meta_get "$meta" claude_session_id)
  if fm_control_claude_session_id_valid "$id"; then
    for dir in "${dirs[@]}"; do
      [ ! -f "$dir/$id.jsonl" ] || { printf '%s\n' "$dir/$id.jsonl"; return 0; }
    done
  fi
  for dir in "${dirs[@]}"; do
    for file in "$dir"/*.jsonl; do
      [ -f "$file" ] || continue
      if [ -z "$newest" ] || [ "$file" -nt "$newest" ]; then newest=$file; fi
    done
  done
  [ -n "$newest" ] || return 1
  printf '%s\n' "$newest"
}

# The median of the last three rooms; nothing when there are fewer.
working_room() {  # <transcript>
  local boundaries
  boundaries=$(tail -c "$TAIL_BYTES" "$1" | grep -a -c '"compact_boundary"') || return 0
  # Three rooms need four compactions, so most transcripts stop here.
  [ "$boundaries" -ge 4 ] || return 0
  tail -c "$TAIL_BYTES" "$1" | grep -a -E '"compact_boundary"|"usage"' | jq -nRr '
    reduce (inputs | fromjson? | objects) as $o ({after: false, start: null, rooms: []};
      if $o.subtype == "compact_boundary" then
        ($o.compactMetadata // {}) as $c
        | if .start != null and ($c.preTokens | type) == "number" and $c.trigger != "manual"
          then .rooms += [$c.preTokens - .start] else . end
        | .after = true | .start = null
      elif .after and ($o.isSidechain | not) then
        (($o.message | objects | .usage | objects) // {}) as $u
        | (($u.input_tokens // 0) + ($u.cache_read_input_tokens // 0)
           + ($u.cache_creation_input_tokens // 0)) as $n
        | if $n > 0 then .start = $n | .after = false else . end
      else . end)
    | .rooms[-3:] | select(length == 3) | sort | .[1]'
}

if [ "$#" -gt 0 ]; then
  metas=()
  for id in "$@"; do metas+=("$STATE/$id.meta"); done
else
  metas=("$STATE"/*.meta)
fi
for meta in "${metas[@]}"; do
  [ -f "$meta" ] || continue
  [ -z "$(fm_meta_get "$meta" remote_host)" ] || continue
  transcript=$(session_transcript "$meta") || continue
  room=$(working_room "$transcript")
  [ -n "$room" ] || continue
  verdict=ok
  [ "$room" -ge "$ROOM_MIN" ] || verdict=low
  printf '%s\t%s\t%s\t%s\n' "$verdict" "$(basename "$meta" .meta)" "$(basename "$transcript" .jsonl)" "$room"
done
