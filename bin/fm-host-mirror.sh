#!/usr/bin/env bash
# fm-host-mirror.sh - the supervision host's dialog mirror: what the captain and
# MAIN said in the captain's conversation, carried to the host's headless
# engine session at the head of each attended wake, while an away wake carries
# none and never moves the cursor (docs/supervision-host.md "The dialog
# mirror"). The Pi branch mirrors the same dialog in process
# (docs/pi-supervision-branch.md "How the branch knows what the captain
# said"); this is its twin for a host that is not Pi, and the one owner of the
# mirror file, its cursor, its lock, the feed, and the verified-writer list.
#
# WRITERS. Code-owned turn surfaces append here, never the model: Claude
# through its prompt-submit and Stop hooks, Cursor through its
# beforeSubmitPrompt and afterAgentResponse hooks, Pi / pi-signed through
# .pi/extensions/fm-primary-turnend-guard.ts on agent_settled (secondmate homes
# only), and Antigravity (agy) through its Stop hook (bin/fm-turnend-guard-agy.sh),
# reading the final PLANNER_RESPONSE from the Stop payload's transcriptPath.
# Codex, Grok, OpenCode, and omp have no writer
# (docs/supervision-host.md "The dialog mirror", docs/turnend-guard.md
# "Second-mate turn-end reply recording"). A writer
# appends captain text (the submitted prompt) and MAIN text (the turn's final
# assistant message), never tool traffic, as said, with only the whitespace at
# the very end of the message trimmed. A prompt the shared operational-input
# protocol classifies
# (bin/fm-operational-input.sh: watcher wakes, guard follow-ups, launch briefs)
# is fleet machinery, not dialog, and is dropped, and so is a prompt that opens
# with the wrapper a harness puts around a turn it started itself: Claude
# submits its Stop-hook rewake inside <task-notification>, with no other field
# to tell it from a typed prompt (tests/fm-host-mirror-live-e2e.test.sh proves
# it).
# In a main home, every writer is a silent no-op unless this home runs the
# supervision host for the writer's primary (fm_supervision_host_enabled,
# checked before anything else runs: by default on Claude, never with an `off`
# file), the hook runs in a genuine primary checkout, and this session holds
# the fleet lock, so a home that opted out or never opted in, a crewmate
# worktree, and a read-only second session write nothing and print nothing;
# Pi's agent_settled writer stays a silent no-op in a main home because Pi's
# in-process branch owns main-home mirroring. Antigravity's Stop writer records
# turn-end final replies (tag "main") in both main homes and secondmate homes
# regardless of the supervision-host gate (never captain prompts, so agy stays
# outside VERIFIED WRITERS), while keeping the same primary-scope, session-lock,
# worker-exclusion, and main-home field rules.
# In a secondmate home (valid .fm-secondmate-home marker in FM_HOME, else
# FM_ROOT), turn-end final replies (tag "main") are always recorded in that
# home's own mirror regardless of the supervision-host gate, tagged with
# "about" set to the estate id and optional "thread" and "origin" when a
# record supplies them (never guessed from the text); captain prompts remain
# gated on fm_supervision_host_enabled. The same primary-scope and session-lock
# checks keep task workers, scouts, and foreign sessions inert.
#
# FILE. $STATE/.host-mirror.jsonl, one JSON object per line:
#   {"seq":N,"epoch":N,"key":"<main session>","id":"<source id>",
#    "tag":"captain"|"main","text":"...","text_sha256":"<uncapped text digest>",
#    "about":"<estate>","thread":"<optional>","origin":"<optional>"}
# about, thread, and origin are omitted on main-home entries; on secondmate-home
# entries about is the estate id and thread and origin appear only when supplied
# as non-empty single-line strings by the record.
# key is the current main-session key (fm_supervision_host_main_key,
# bin/fm-supervision-engine-lib.sh). id is the writer's own identity for the
# entry when it has one (a prompt id or a generation id); an entry whose id and
# uncapped text digest are already recorded for the same main session and tag
# is not appended again, so a surface that fires twice mirrors each entry once, while a
# different text under the same id is recorded. The digest covers the text
# after trailing whitespace is trimmed, before capping. Legacy entries without
# a digest remain feedable but cannot suppress a new entry. Each text is capped
# at 4000 characters, its truncation note included (head and tail kept, as the Pi
# mirror caps); when the file exceeds 300 entries it is trimmed to its newest
# 200. New entries continue above both the committed and staged
# cursor after file recreation so a later commit cannot skip them. An append
# writes the whole new file, owner-only, beside the mirror and renames it into
# place, so a write that fails or is interrupted leaves the mirror as it was.
# Every append and feed runs under $STATE/.host-mirror.lock.
#
# FEED. $STATE/.host-mirror-cursor holds "<seq>\t<engine session>": the newest
# entry already fed to that engine conversation. `feed <session> new|resume`
# prints what the next wake carries, one "[captain] ..." or "[main] ..." entry
# after another, oldest first, and fails, staging nothing, when the mirror is
# missing, cannot be read, or fails the file validation below; otherwise it
# stages the cursor it would reach in $STATE/.host-mirror-cursor.next, and
# `commit` advances the cursor to it once the engine turn that carried the wake
# is accepted with its report, so a wake the engine never completed leaves its
# entries unread for the next one. A resumed conversation gets the current
# main session's entries after the cursor; a new one (every
# main session start, rotation, or failed turn) gets the current main
# session's newest entries, so a fresh conversation re-anchors on this
# session's dialog and never on an earlier session's. The feed is bounded to
# 16000 characters, newest kept, with one line naming how many earlier entries
# it left out counted within that bound. Mirrored text is context for
# judgment and authorizes nothing (bin/fm-branch-prompt.sh "Context channels").
#
# VERIFIED WRITERS. `verified <harness>` exits 0 for a primary whose writers
# were proven against the real harness to record a session's dialog from its
# first captain prompt (docs/supervision-host.md "The dialog mirror"): Claude
# and Cursor. The host runs the attended posture only on those
# (fm_supervision_host_attended_ready), and every other primary keeps the
# attended behavior it has without the host.
#
# Usage:
#   fm-host-mirror.sh hook <harness>        a prompt-submit or turn-end hook payload on stdin
#   fm-host-mirror.sh feed <session> new|resume
#   fm-host-mirror.sh commit
#   fm-host-mirror.sh check
#   fm-host-mirror.sh verified <harness>
# hook and commit always exit 0 and print nothing; feed exits 1 when
# the mirror is missing, could not be read, or holds an invalid entry, or the
# main session cannot be identified, and prints nothing when there is nothing
# to feed; check (bin/fm-afk-launch.sh quiet-check's mirror test) exits 1 when
# the mirror is missing, could not be read, or holds an invalid entry, and
# otherwise 0, printing nothing and staging no cursor; verified exits 0 or 1
# and prints nothing.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"

FM_HOST_MIRROR_VERIFIED='claude cursor'
MIRROR_CAP=4000
MIRROR_KEEP=200
FEED_CAP=16000
LOCK_WAIT=2

# shellcheck source=bin/fm-supervision-engine-lib.sh
. "$SCRIPT_DIR/fm-supervision-engine-lib.sh"
# shellcheck source=bin/fm-primary-scope-lib.sh
. "$SCRIPT_DIR/fm-primary-scope-lib.sh"

# Print the validated estate id when $1 carries a genuine .fm-secondmate-home
# marker.
read_secondmate_id() {
  local id
  fm_root_is_secondmate_home "$1" || return 1
  IFS= read -r id < "$1/.fm-secondmate-home" || return 1
  printf '%s\n' "${id//[[:space:]]/}"
}

resolve_estate() {
  if [ -e "$FM_HOME/.fm-secondmate-home" ] || [ -L "$FM_HOME/.fm-secondmate-home" ]; then
    read_secondmate_id "$FM_HOME"
    return
  fi
  [ "$FM_ROOT" != "$FM_HOME" ] || return 1
  read_secondmate_id "$FM_ROOT"
}

usage() {
  sed -n '/^# Usage:/,/^# hook and commit/p' "${BASH_SOURCE[0]}" | sed '$d' | sed 's/^# \{0,1\}//' >&2
  exit 2
}

ESTATE=
HOST_ON=0
case "${1:-}" in
  verified)
    [ "$#" -eq 2 ] || usage
    case " $FM_HOST_MIRROR_VERIFIED " in *" $2 "*) exit 0 ;; esac
    exit 1
    ;;
  hook)
    # Task workers and scouts are never recorded.
    [ -z "${FM_TASK_ID:-}" ] || exit 0
    ESTATE=$(resolve_estate || true)
    fm_supervision_host_enabled "$CONFIG" "${2:-}" && HOST_ON=1
    # In a main home, the home gate runs before anything else is sourced or
    # created so a home that does not run the host stays inert. Pi's writer
    # records only in secondmate homes; agy records turn-end replies in both
    # main and secondmate homes regardless of the supervision-host gate.
    if [ -z "$ESTATE" ] && [ "${2:-}" != agy ]; then
      [ "$HOST_ON" -eq 1 ] || exit 0
      [ "${2:-}" != pi ] || exit 0
    fi
    ;;
  feed|commit|check) ;;
  -h|--help) sed -n '2,/^set -u/p' "${BASH_SOURCE[0]}" | sed '$d' | sed 's/^# \{0,1\}//'; exit 0 ;;
  *) usage ;;
esac

if ! command -v jq >/dev/null 2>&1 || [ ! -d "$STATE" ]; then
  case "$1" in feed|check) exit 1 ;; esac
  exit 0
fi

# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"

umask 077
MIRROR="$STATE/.host-mirror.jsonl"
CURSOR="$STATE/.host-mirror-cursor"
STAGED="$CURSOR.next"
LOCK="$STATE/.host-mirror.lock"
# Every entry must parse and carry its fields, with positive integral
# sequence numbers rising in file order, and the file must end with a newline
# (appends run under the lock, so a complete file always does): a feed that
# would skip one cannot vouch for the dialog it carries, so it fails and
# stages nothing. Read with jq -Rs.
ENTRIES='if . == "" or endswith("\n") then .[:-1] else error("unterminated mirror record") end
  | [split("\n")[] | fromjson]
  | if all(type == "object" and (.seq | type) == "number" and .seq >= 1 and .seq == (.seq | floor)
      and (.key | type) == "string" and (.tag == "captain" or .tag == "main") and (.text | type) == "string"
      and ((has("about") | not) or (.about | type) == "string")
      and ((has("thread") | not) or (.thread | type) == "string")
      and ((has("origin") | not) or (.origin | type) == "string"))
      and (map(.seq) | [.[:-1], .[1:]] | transpose | all(.[0] < .[1]))
    then . else error("invalid mirror entry") end'

# A writer records only the lock-owning primary session's dialog.
writer_in_scope() {
  # shellcheck source=bin/fm-session-lock-lib.sh
  . "$SCRIPT_DIR/fm-session-lock-lib.sh"
  fm_primary_scope_matches "$FM_ROOT" "$STATE" && fm_session_lock_owned_by_self "$STATE"
}

operational() {  # <text>
  printf '%s' "$1" | "$SCRIPT_DIR/fm-operational-input.sh" classify >/dev/null 2>&1
}

# Append one entry. The caller holds nothing; this takes the mirror lock with a
# bounded wait so a contested lock never blocks or delays the end of a turn.
# Returns 1 when the entry could not be recorded; an entry dropped by design
# (injected, operational, or already recorded) returns 0.
append_entry() {  # <captain|main> <text> [<id>] [<about>] [<thread>] [<origin>]
  local tag=$1 text=$2 id=${3:-} about=${4:-} thread=${5:-} origin=${6:-}
  local key last seq tmp record digest lines=0 recorded=/dev/null
  if [ "$tag" = captain ]; then
    case "${text#"${text%%[![:space:]]*}"}" in
      '<task-notification>'*) return 0 ;;
    esac
    ! operational "$text" || return 0
  fi
  key=$(fm_supervision_host_main_key "$STATE") || return 1
  # Keep dialog off process argument lists and refuse an unavailable digest
  # rather than using a lossy presentation as reply identity.
  digest=$(
    set -o pipefail
    if command -v shasum >/dev/null 2>&1; then
      printf '%s' "$text" | shasum -a 256 | awk '{print $1}'
    elif command -v sha256sum >/dev/null 2>&1; then
      printf '%s' "$text" | sha256sum | awk '{print $1}'
    else
      exit 1
    fi
  ) 2>/dev/null || return 1
  [[ "$digest" =~ ^[a-f0-9]{64}$ ]] || return 1
  fm_lock_acquire_wait_max "$LOCK" "$LOCK_WAIT" || return 1
  [ ! -f "$MIRROR" ] || recorded=$MIRROR
  last=$(jq -Rn '[inputs | fromjson? | select(type == "object") | .seq | numbers] | max // 0' "$MIRROR" 2>/dev/null)
  case "$last" in ''|*[!0-9]*) last=0 ;; esac
  # The file may have been removed while either cursor survived. Keep new
  # sequence numbers ahead of both so a later commit cannot skip new dialog.
  for tmp in "$CURSOR" "$STAGED"; do
    if [ -f "$tmp" ]; then
      IFS="$(printf '\t')" read -r seq _ < "$tmp" || true
      case "$seq" in ''|*[!0-9]*) seq=0 ;; esac
      [ "$seq" -le "$last" ] || last=$seq
    fi
  done
  seq=$((last + 1))
  record=$(printf '%s' "$text" | jq -cRs --argjson seq "$seq" --argjson epoch "$(date +%s)" --arg key "$key" \
    --arg id "$id" --arg tag "$tag" --arg digest "$digest" \
    --arg about "$about" --arg thread "$thread" --arg origin "$origin" \
    --argjson cap "$MIRROR_CAP" --rawfile recorded "$recorded" '
      . as $text
      | def note($n): "\n[mirror truncated: \($n) characters omitted]\n";
      def capped: if length <= $cap then .
        else length as $len
          | ($cap - (note($len - $cap + (note($len - $cap) | length)) | length)) as $keep
          | .[0:($keep / 2 | ceil)] + note($len - $keep) + .[$len - ($keep / 2 | floor):]
        end;
      ({seq: $seq, epoch: $epoch, key: $key, id: $id, tag: $tag, text: ($text | capped), text_sha256: $digest}
       + (if $about != "" then {about: $about} else {} end)
       + (if $about != "" and $thread != "" then {thread: $thread} else {} end)
       + (if $about != "" and $origin != "" then {origin: $origin} else {} end)) as $entry
      | if $id != "" and any($recorded | split("\n")[] | fromjson? | select(type == "object");
          .id == $id and .tag == $tag and .key == $key and .text_sha256 == $digest)
        then empty else $entry end' 2>/dev/null) \
    || { fm_lock_release "$LOCK"; return 1; }
  if [ -z "$record" ]; then
    fm_lock_release "$LOCK"
    return 0
  fi
  tmp=$(mktemp "$MIRROR.tmp.XXXXXX" 2>/dev/null) || { fm_lock_release "$LOCK"; return 1; }
  if [ -f "$MIRROR" ]; then
    lines=$(wc -l < "$MIRROR" 2>/dev/null | tr -d ' ')
    case "$lines" in ''|*[!0-9]*) lines=0 ;; esac
  fi
  if ! {
    if [ "$lines" -ge $((MIRROR_KEEP + 100)) ]; then tail -n $((MIRROR_KEEP - 1)) "$MIRROR"
    elif [ -f "$MIRROR" ]; then cat "$MIRROR"
    fi && printf '%s\n' "$record"
  } > "$tmp" 2>/dev/null || ! mv -f "$tmp" "$MIRROR" 2>/dev/null; then
    rm -f "$tmp" 2>/dev/null
    fm_lock_release "$LOCK"
    return 1
  fi
  fm_lock_release "$LOCK"
}

case "$1" in
  hook)
    [ "$#" -eq 2 ] || exit 0
    PAYLOAD=$(cat 2>/dev/null || true)
    [ -n "$PAYLOAD" ] || exit 0
    if [ "$2" = claude ]; then
      # shellcheck source=bin/fm-hook-host-lib.sh
      . "$SCRIPT_DIR/fm-hook-host-lib.sh"
      # Cursor loads the tracked Claude settings too; its own entries mirror it.
      fm_hook_payload_is_foreign_host "$PAYLOAD" && exit 0
    fi
    if [ "$2" = agy ]; then
      AGY_META=$(printf '%s' "$PAYLOAD" | jq -r '
        def meta_str:
          if type == "string" then
            gsub("^[ \\t]+|[ \\t]+$"; "")
            | if test("[\\r\\n]") or . == "" then "" else . end
          else "" end;
        if type != "object" then empty
        elif ((.hookEventName // "") | tostring) != "Stop" then empty
        elif ((.terminationReason // "") | tostring) != "NO_TOOL_CALL" then empty
        else
          ((.transcriptPath // "") | if type == "string" then . else "" end) as $tp
          | if $tp == "" or ($tp | test("[\\r\\n]")) then empty
            else
              ((.conversationId // "") | if type == "string" then gsub("[\\r\\n]+"; "") else "" end) as $cid
              | (.thread | meta_str) as $thread
              | (.origin | meta_str) as $origin
              | "\($tp)\n\($cid)\n\($thread)\n\($origin)"
            end
        end' 2>/dev/null) || exit 0
      [ -n "$AGY_META" ] || exit 0
      TRANSCRIPT_PATH=$(printf '%s\n' "$AGY_META" | sed -n '1p')
      CONV_ID=$(printf '%s\n' "$AGY_META" | sed -n '2p')
      THREAD=$(printf '%s\n' "$AGY_META" | sed -n '3p')
      ORIGIN=$(printf '%s\n' "$AGY_META" | sed -n '4p')
      writer_in_scope || exit 0
      [ -f "$TRANSCRIPT_PATH" ] && [ -r "$TRANSCRIPT_PATH" ] || exit 0
      PARSED=$(tail -n 5 -- "$TRANSCRIPT_PATH" 2>/dev/null | jq -Rrs --arg cid "$CONV_ID" '
        split("\n")
        | map(select(test("\\S")))
        | if length == 0 then empty else .[-1] end
        | fromjson
        | if type != "object"
            or .type != "PLANNER_RESPONSE"
            or .source != "MODEL"
            or .status != "DONE"
            or (((.tool_calls // []) | (type != "array" or length > 0)))
            or ((.content | type) != "string")
          then empty
          else
            (.content | sub("\\s+\\z"; "")) as $text
            | if $text == "" then empty
              else
                (if (.step_index | type) == "number" then (.step_index | floor | tostring) else "" end) as $sidx
                | (if (.response_id | type) == "string" then (.response_id | gsub("[\\r\\n]+"; "")) else "" end) as $rid
                | (if $sidx != "" and $rid != "" then "\($sidx):\($rid)"
                   elif $rid != "" then $rid
                   elif $sidx != "" then "step:\($sidx)"
                   else "" end) as $entry_id
                | (if $cid != "" and $entry_id != "" then "\($cid):\($entry_id)"
                   elif $entry_id != "" then $entry_id
                   else $cid end) as $id
                | "\($id)\n\($text)"
              end
          end' 2>/dev/null) || exit 0
      [ -n "$PARSED" ] || exit 0
      ID=$(printf '%s\n' "$PARSED" | sed -n '1p')
      TEXT=$(printf '%s\n' "$PARSED" | sed '1d')
      [ -n "$TEXT" ] || exit 0
      append_entry main "$TEXT" "$ID" "$ESTATE" "$THREAD" "$ORIGIN"
      exit 0
    fi
    # Four single-line headers (tag, id, thread, origin), then the text as the remainder.
    PARSED=$(printf '%s' "$PAYLOAD" | jq -r --arg harness "$2" '
      def meta_str:
        if type == "string" then
          gsub("^[ \\t]+|[ \\t]+$"; "")
          | if test("[\\r\\n]") or . == "" then "" else . end
        else "" end;
      if type != "object" then empty else
        ((.hook_event_name // "") | tostring) as $event
        | (.thread | meta_str) as $thread
        | (.origin | meta_str) as $origin
        | if ($harness == "claude" and $event == "UserPromptSubmit")
             or ($harness == "cursor" and $event == "beforeSubmitPrompt") then
            ["captain", ((.prompt_id // .generation_id // "") | tostring), ((.prompt // "") | tostring)]
          elif ($harness == "claude" and $event == "Stop") then
            ["main", ((.prompt_id // .generation_id // "") | tostring),
             ((.last_assistant_message // "") | tostring)]
          elif ($harness == "cursor" and $event == "afterAgentResponse") then
            ["main", ((.generation_id // "") | tostring), ((.text // "") | tostring)]
          elif ($harness == "pi" and $event == "agent_settled") then
            ["main", ((.id // "") | tostring), ((.last_assistant_message // "") | tostring)]
          else empty end
        | .[1] |= gsub("[\\r\\n]+"; "")
        | .[2] |= sub("\\s+\\z"; "")
        | select(.[2] != "")
        | "\(.[0])\n\(.[1])\n\($thread)\n\($origin)\n\(.[2])"
      end' 2>/dev/null) || exit 0
    [ -n "$PARSED" ] || exit 0
    TAG=$(printf '%s\n' "$PARSED" | sed -n '1p')
    ID=$(printf '%s\n' "$PARSED" | sed -n '2p')
    THREAD=$(printf '%s\n' "$PARSED" | sed -n '3p')
    ORIGIN=$(printf '%s\n' "$PARSED" | sed -n '4p')
    TEXT=$(printf '%s\n' "$PARSED" | sed '1,4d')
    # Captain prompts are only recorded while the supervision host is enabled;
    # secondmate turn-end replies (tag=main) are recorded regardless.
    [ "$TAG" = main ] || [ "$HOST_ON" -eq 1 ] || exit 0
    writer_in_scope || exit 0
    append_entry "$TAG" "$TEXT" "$ID" "$ESTATE" "$THREAD" "$ORIGIN"
    exit 0
    ;;
  commit)
    [ "$#" -eq 1 ] || usage
    [ -f "$STAGED" ] || exit 0
    fm_lock_acquire_wait "$LOCK" || exit 0
    mv -f "$STAGED" "$CURSOR" 2>/dev/null || true
    fm_lock_release "$LOCK"
    exit 0
    ;;
  check)
    [ "$#" -eq 1 ] || usage
    [ -f "$MIRROR" ] && fm_lock_acquire_wait "$LOCK" || exit 1
    rc=0
    jq -Rs "$ENTRIES" "$MIRROR" >/dev/null 2>&1 || rc=1
    fm_lock_release "$LOCK"
    exit "$rc"
    ;;
esac

# feed <session> new|resume
[ "$#" -eq 3 ] || usage
SESSION=$2
MODE=$3
case "$MODE" in new|resume) ;; *) usage ;; esac
rm -f "$STAGED"
[ -f "$MIRROR" ] || exit 1
KEY=$(fm_supervision_host_main_key "$STATE") || exit 1
fm_lock_acquire_wait "$LOCK" || exit 1
CURSOR_SEQ=0
CURSOR_SESSION=
if [ -f "$CURSOR" ]; then
  IFS="$(printf '\t')" read -r CURSOR_SEQ CURSOR_SESSION < "$CURSOR" || true
  case "$CURSOR_SEQ" in ''|*[!0-9]*) CURSOR_SEQ=0 ;; esac
fi
# A cursor that belongs to another conversation proves nothing about this one.
if [ "$MODE" = new ] || [ "$CURSOR_SESSION" != "$SESSION" ]; then
  CURSOR_SEQ=0
fi
if ! OUT=$(jq -Rrs --arg key "$KEY" --argjson after "$CURSOR_SEQ" --argjson cap "$FEED_CAP" "$ENTRIES"'
    | map(select(.key == $key and .seq > $after))
    | map("[\(.tag)] \(.text)")
    | reverse
    | def omitted($n): "(\($n) earlier mirrored entries are not shown)";
      reduce .[] as $entry ({kept: [], used: 0, left: 0};
        if .left == 0 and (.used + ($entry | length) + 1) <= $cap then
          .kept += [$entry] | .used += (($entry | length) + 1)
        else .left += 1 end)
    | until(.left == 0 or (.used + (omitted(.left) | length) + 1) <= $cap;
        .used -= ((.kept[-1] | length) + 1) | .kept |= .[:-1] | .left += 1)
    | (.kept | reverse) as $kept
    | (if .left > 0 then [omitted(.left)] else [] end) + $kept
    | .[]' "$MIRROR" 2>/dev/null); then
  fm_lock_release "$LOCK"
  exit 1
fi
if ! LAST=$(jq -Rs "$ENTRIES"' | map(.seq) | max // 0' "$MIRROR" 2>/dev/null); then
  fm_lock_release "$LOCK"
  exit 1
fi
case "$LAST" in ''|*[!0-9]*) LAST=0 ;; esac
printf '%s\t%s\n' "$LAST" "$SESSION" > "$STAGED" 2>/dev/null || true
fm_lock_release "$LOCK"
[ -z "$OUT" ] || printf '%s\n' "$OUT"
exit 0
