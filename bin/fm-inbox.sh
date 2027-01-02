#!/usr/bin/env bash
# fm-inbox.sh - the captain's out-of-band capture surface.
#
# Solves three DIFFERENT problems with three different mechanisms, because they
# are not the same problem:
#
#   note    Queue an idea for firstmate while firstmate is mid-turn and cannot
#           answer. Writes a durable record and appends ONE `check` wake, so the
#           note survives a crash and is presented at firstmate's next drain.
#           `announce` may append that same wake for an already-saved note.
#           These two, and `recheck`, are the only subcommands that touch
#           firstmate's wake queue.
#   say     Same as `note`, but the body comes from spoken audio on stdin.
#           Speech is an INPUT METHOD here, not an architecture: it transcribes
#           and then takes exactly the `note` path.
#   status  Answer "what is happening" from durable records ONLY. Reads no
#           network and appends NO wake, so it never interrupts work and is safe
#           to run in a loop.
#   ask     Answer a side question with a one-shot model call that never touches
#           firstmate, the backlog, or the wake queue. A side question is not
#           fleet work and must not become fleet work.
#
# Usage:
#   fm-inbox.sh note [--machine] [--request-id <id>] [--about <estate>] [--thread <thread>] [--origin <id>] [--json] [--] <text>...
#   fm-inbox.sh note [--machine] [--request-id <id>] [--about <estate>] [--thread <thread>] [--origin <id>] [--json] -   (body from stdin)
#   fm-inbox.sh announce [--json] <id>
#   fm-inbox.sh reply [--about <estate>] [--thread <thread>] [--origin <id>] [--json] [--more-coming] [--] <id> <text>...
#   fm-inbox.sh reply [--about <estate>] [--thread <thread>] [--origin <id>] [--json] [--more-coming] <id> -
#   fm-inbox.sh receipts [--after <cursor>] [--all-pending] [--all-handled] [--all-replies]
#   fm-inbox.sh ready
#   fm-inbox.sh recheck
#   fm-inbox.sh say  [<file.wav>]       (default: audio on stdin)
#   fm-inbox.sh status
#   fm-inbox.sh ask  <question>...
#   fm-inbox.sh list
#   fm-inbox.sh drain [--ack <id>...]
#   fm-inbox.sh drain --ack [--no-answer "<reason>"] <id>...
#   fm-inbox.sh test-note expect|clear <token>
#
# `note --request-id` is the idempotent capture path: a repeat of the same
# request id returns the original note instead of creating a second one, and
# prints `replay` (or JSON `"outcome":"replay"`) so a first submission and a
# retry are distinguishable. The binding is recorded before announcement, so a
# crash between save and wake still replays the original note. A repeat with
# the same request id whose body or header values (`--about`, `--thread`,
# `--origin`) differ still validates its flags, returns the original note as a
# replay, and leaves the stored note's original headers and body unchanged
# (first published write wins; a crash-window retry that finishes publishing a
# reservation-only note writes the headers it was given). Without --request-id
# the historical one-note-per-call behaviour is unchanged.
# `note` and `reply` accept three optional, independent message headers:
# `--about <estate>`, `--thread <thread>`, and `--origin <id>`, stored as
# `about=`, `thread=`, and `origin=` header lines before `--`. Without them,
# stored files, output, and exit codes are unchanged, and older notes and
# replies without them remain readable. Values must be non-empty, single-line,
# free of control characters (ASCII and Unicode line separators / C1 controls),
# and at most 128 bytes; invalid values are refused before anything is written.
# `reply` stores only the header values it was explicitly given and never
# silently inherits or invents `about`, `thread`, or `origin` from the note.
# `receipts` includes `about`, `thread`, and `origin` on notes and replies only
# where present.
# `note --machine` marks a note a machine program wrote - a notice handed over
# by a page response, for example. The acknowledgement refusal below exempts
# machine notes; they are told apart by that recorded field, never by matching
# words in the body. The writer of a machine note sets the flag; a captain's own
# note never carries it.
# `test-note expect <token>` announces one test note to this home, so a caller can
# prove that notes sent some other way arrive here. A note whose whole text is an
# expected token is recorded with `machine=1` and `test=<token>`, and that field
# keeps it from waking firstmate. The token has the form of a request id.
# `test-note clear <token>` stops expecting it and acknowledges the note that
# arrived: exit 0 when one did, 3 when none did.
# `announce` repairs the wake for an already-saved note without creating another.
# A note already acknowledged (in handled/) gets no wake from `announce` or a
# request-id replay; both report it as acknowledged and exit 0.
# It refuses a note whose announcement state is UNKNOWN: a note written before
# this home tracked announcement markers already appended its own wake at
# creation, and there is no record to prove it, so announcing it again would be
# the duplicate wake this contract exists to remove. Notes written from here on
# carry `announce_marker=1`, which is what makes a missing marker mean "not
# announced" rather than "not known". Receipts report that state as null.
# A note body is text, not options: only the flags above are parsed, anything
# else starting with `--` begins the body, and `--` ends option parsing.
# Human `note`/`list`/`drain` output and exit conventions stay as they were when
# those flags are omitted: a saved note whose wake fails still exits 1. With
# --request-id or --json, a saved-but-unannounced note exits 3 so a caller can
# tell it from a genuine failure (exit 1, nothing saved) and repair rather than
# enqueue again.
# `receipts` is the bounded JSON view of pending and handled notes, their
# acknowledgement, announcement, and any recorded reply. Default bounds omit
# rather than implying the first page is everything; omitted[] names the
# surface and how to reveal it, the same convention as fm-bearings-snapshot.sh.
# `reply` is how the primary publishes its actual answer against a note id.
# Each reply is stamped with a durable per-home sequence, so the receipts cursor
# is a strict total order and two replies recorded in the same second are both
# readable. A note can receive more than one reply, each its own record with its
# own sequence: the first lives at `.replies/<id>` in the format above, later
# ones at `.replies/<id>.r2`, `.r3`, and so on. `receipts` returns every reply
# of a note in sequence order - `replies` holds them all, and `reply` is the
# latest settled one, because a --more-coming stub is not the answer yet - and
# all of them across notes in the same order. `reply --more-coming <id>` records that
# a fuller answer is still owed; the next reply without the flag settles it.
# `drain --ack` refuses a captain note that has no reply, naming it: an answer
# must exist before a question may be marked handled. `--no-answer "<reason>"`
# is the explicit way past and records the reason beside the note. Machine notes
# are exempt. A captain note with no reply, or with a fuller answer owed, is
# raised again through the check lane: `recheck` scans the inbox, appends one
# `check: captain inbox note <id> ...` wake per still-owed note, and keeps a
# per-note raise ladder - the first raise 15 minutes after the note, then
# 21600, 43200, and 86400 seconds apart with the last value repeating - so a
# note is never raised on every pass. The watcher's check sweep runs `recheck`;
# it can also be run by hand.
# `ready` is the read-only primary-readiness projection (lock, wake-consumer
# health, away posture, observation time). It never acquires the session lock
# and never infers liveness from a lock file, a session, or a pane.
#
# Configuration. A region, a model id and an AWS profile name somebody's account
# and somebody's choices, so this file carries no default for any of them. Each is
# read from the home's gitignored config/ directory, or from the matching
# environment variable, and the model-backed subcommands refuse with the path to
# write rather than reaching for a value that belongs to another home. That
# configuration is also the opt-in: `say` and `ask` are off until it exists.
#
#   config/inbox-region     FM_INBOX_REGION     AWS region.            required
#   config/inbox-stt-model  FM_INBOX_STT_MODEL  speech-to-text model.  required by say
#   config/inbox-ask-model  FM_INBOX_ASK_MODEL  side-question model.   required by ask
#   config/inbox-profile    FM_INBOX_PROFILE    AWS profile.           optional
#
# An absent profile means the call uses whatever credentials are already in the
# environment, which is also what FM_INBOX_PROFILE= (empty) forces.
#
# `note`, `announce`, `reply`, `receipts`, `ready`, `status`, `list`, `drain`,
# `test-note` and `recheck` need NO configuration at all, because they make no model call.
# The voice handover depends on `note`, so it keeps working in a home that has
# configured nothing. `--json` / `receipts` / `ready` require python3, which a
# firstmate home already uses for other tools.
#
# Environment:
#   FM_HOME              operational home whose state/ and data/ are used.
#
# PRIVACY: `say` sends your audio and `ask` sends your question to Bedrock.
# `note`, `announce`, `reply`, `receipts`, `ready`, `status`, `list`, `drain`,
# `test-note` and `recheck` make no network call at all.
#
# `note` is also the queueing half of the spoken interface: when the voice agent
# in bin/fm-voice-relay.py hands real work over to firstmate, it runs this
# subcommand rather than carrying a second queue of its own. Keep the `note`
# contract stable for that caller. `status` is the HUMAN view of the records;
# bin/fm_voice_records.py owns the scope-controlled machine view the voice agent
# reads, because the voice agent must be able to answer without record free text
# ever reaching a model.
set -euo pipefail

# A non-interactive `ssh host fm-inbox.sh ...` does NOT get a login shell, so it
# does not get ~/.toolbox/bin on PATH. The AWS profile's credential_process is
# the bare word `ada`, so without this the model-backed subcommands fail with
# "[Errno 2] No such file or directory: 'ada'" while note/status still work.
# Verified: this is exactly what happens over SSH without the fix.
for _extra in "$HOME/.toolbox/bin" "$HOME/.local/bin"; do
  case ":$PATH:" in
    *":$_extra:"*) ;;
    *) [ -d "$_extra" ] && PATH="$_extra:$PATH" ;;
  esac
done
unset _extra
export PATH

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="$(cd "$SELF_DIR/.." && pwd)"
FM_HOME="${FM_HOME:-$FM_ROOT}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
INBOX="$STATE/inbox"

CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"

die() { printf 'fm-inbox: %s\n' "$*" >&2; exit 1; }

# First non-comment, non-blank line of a config file, or nothing.
read_setting() {  # <file-name>
  local path="$CONFIG/$1" line
  [ -r "$path" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%%#*}
    line=${line#"${line%%[![:space:]]*}"}
    line=${line%"${line##*[![:space:]]}"}
    [ -n "$line" ] || continue
    printf '%s' "$line"
    return 0
  done < "$path"
}

# Refuse by naming the file to write. A model call that guessed at a region or an
# account would either fail confusingly or, worse, succeed against a stranger's.
require_setting() {  # <file-name> <env-var> <what>
  local value
  value=$(read_setting "$1")
  [ -n "$value" ] || die "no $3 is configured: write one line into $CONFIG/$1 or set $2"
  printf '%s' "$value"
}

REGION="${FM_INBOX_REGION:-}"
STT_MODEL="${FM_INBOX_STT_MODEL:-}"
ASK_MODEL="${FM_INBOX_ASK_MODEL:-}"
# Unset falls through to config; explicitly empty means "use ambient credentials".
PROFILE="${FM_INBOX_PROFILE-$(read_setting inbox-profile)}"

# Resolved only by the subcommands that make a model call, so note, announce,
# reply, receipts, ready, status, list and drain keep working in a home that
# has configured nothing.
need_region() {
  [ -n "$REGION" ] || REGION=$(require_setting inbox-region FM_INBOX_REGION "AWS region")
}

need_stt_model() {
  need_region
  [ -n "$STT_MODEL" ] || STT_MODEL=$(require_setting inbox-stt-model \
    FM_INBOX_STT_MODEL "speech-to-text model")
}

need_ask_model() {
  need_region
  [ -n "$ASK_MODEL" ] || ASK_MODEL=$(require_setting inbox-ask-model \
    FM_INBOX_ASK_MODEL "side-question model")
}

need() { command -v "$1" >/dev/null 2>&1 || die "required command not found: $1"; }

# The profile's credential_process (`ada`) costs a MEASURED ~1030ms on every
# single call, which is about half the wall time of `say` and `ask`. If real
# credentials are already in the environment, skip --profile entirely and let the
# ambient ones win. Set FM_INBOX_PROFILE= (empty) to force that even without env
# credentials present.
aws_call() {
  if [ -z "$PROFILE" ] || [ -n "${AWS_ACCESS_KEY_ID:-}" ]; then
    aws --region "$REGION" "$@"
  else
    aws --profile "$PROFILE" --region "$REGION" "$@"
  fi
}

# ---------------------------------------------------------------- note

REQUESTS="$INBOX/.requests"
ANNOUNCED_DIR="$INBOX/.announced"
REPLIES="$INBOX/.replies"
TEST_NOTES="$INBOX/.test-notes"

REPLY_SEQ_LOCK="$INBOX/.replies.lock"

RECEIPTS_PENDING_BOUND=20
RECEIPTS_HANDLED_BOUND=20
RECEIPTS_REPLIES_BOUND=20
HEADER_VALUE_MAX=128

# The re-raise ladder for notes that still owe an answer: the first raise comes
# this many seconds after the note, each later raise this many seconds after the
# previous one, and the last value repeats. The ladder is fixed: there is no
# environment override.
RECHECK_LADDER_VALUES=(900 21600 43200 86400)

# The next ladder interval in seconds after `raises-so-far` raises: the value
# at index `count`, or the last value once the ladder is exhausted.
recheck_next_interval() {  # <raises-so-far>
  local count=$1 i=0 entry
  for entry in "${RECHECK_LADDER_VALUES[@]}"; do
    if [ "$count" -le "$i" ]; then
      printf '%s' "$entry"
      return 0
    fi
    i=$((i + 1))
  done
  printf '%s' "${RECHECK_LADDER_VALUES[$((${#RECHECK_LADDER_VALUES[@]} - 1))]}"
}

load_wake_lib() {
  local lib="$FM_ROOT/bin/fm-wake-lib.sh"
  [ "${FM_INBOX_WAKE_LIB:-}" = 1 ] && return 0
  [ -r "$lib" ] || return 1
  # shellcheck source=bin/fm-wake-lib.sh
  FM_ROOT_OVERRIDE="$FM_ROOT" FM_HOME="$FM_HOME" STATE="$STATE" . "$lib"
  FM_INBOX_WAKE_LIB=1
}

need_python() {
  command -v python3 >/dev/null 2>&1 || die "python3 is required for machine-readable inbox output"
}

valid_request_id() {
  local LC_ALL=C
  case "$1" in
    ''|.*|*/*|*[[:space:]]*) return 1 ;;
  esac
  [ "${#1}" -le "$HEADER_VALUE_MAX" ] || return 1
  case "$1" in
    *[!A-Za-z0-9._:-]*) return 1 ;;
  esac
  return 0
}

valid_note_id() {
  local LC_ALL=C
  case "$1" in
    ''|*/*|*[[:space:]]*|*..*) return 1 ;;
  esac
  case "$1" in
    *[!A-Za-z0-9._-]*) return 1 ;;
  esac
  return 0
}

# Message headers (about, thread, origin) are stored verbatim as `key=value`
# lines before `--`. Keep them non-empty, single-line, free of control
# characters, and bounded to HEADER_VALUE_MAX bytes so a value can never forge
# another header or inject the `--` delimiter into the body.
validate_header_value() {  # <name> <value>
  local name=$1 val=$2
  local LC_ALL=C
  [ -n "$val" ] || die "invalid --$name value: must not be empty"
  case "$val" in
    *$'\n'*|*$'\r'*|*$'\xc2\x85'*|*$'\xe2\x80\xa8'*|*$'\xe2\x80\xa9'*)
      die "invalid --$name value: must be single-line (no newlines)" ;;
    *[[:cntrl:]]*|*$'\xc2'[$'\x80'-$'\x9f']*)
      die "invalid --$name value: must not contain control characters" ;;
  esac
  [ -n "${val//[[:space:]]/}" ] || die "invalid --$name value: must not be empty"
  [ "${#val}" -le "$HEADER_VALUE_MAX" ] \
    || die "invalid --$name value: exceeds $HEADER_VALUE_MAX bytes"
}

note_path() {  # <id>
  if [ -f "$INBOX/$1.note" ]; then
    printf '%s\n' "$INBOX/$1.note"
  elif [ -f "$INBOX/handled/$1.note" ]; then
    printf '%s\n' "$INBOX/handled/$1.note"
  else
    return 1
  fi
}

note_announced() {  # <id>
  [ -f "$ANNOUNCED_DIR/$1" ]
}

mark_announced() {  # <id>
  mkdir -p "$ANNOUNCED_DIR"
  printf '%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >"$ANNOUNCED_DIR/$1"
}

# true | false | unknown, for the note recorded at <path>.
# A note that carries announce_marker=1 was written by a version that keeps the
# marker, so a missing marker means it was genuinely never announced. A note
# without that header predates the marker and already appended its own wake at
# creation; nothing on disk can tell announced from unannounced for it, so it is
# unknown rather than false.
note_announce_state() {  # <id> <path>
  local marker
  if note_announced "$1"; then
    printf 'true\n'
    return 0
  fi
  marker=$(sed -n '/^--$/q;/^announce_marker=1$/p' "$2")
  if [ -n "$marker" ]; then
    printf 'false\n'
  else
    printf 'unknown\n'
  fi
}

read_note_body() {  # <file>
  awk 'found { print; next } /^--$/ { found=1 }' "$1"
}

note_summary_from_body() {
  printf '%s' "$1" | tr '\n\t' '  ' | cut -c1-100
}

# True when the note recorded at <path> carries the machine field: a machine
# program wrote it, so the acknowledgement refusal and the re-raise both
# exempt it. Told apart by the recorded field, never by words in the body.
note_is_machine() {  # <path>
  [ -n "$(sed -n '/^--$/q;/^machine=1$/p' "$1")" ]
}

# Print the token of the test note recorded at <path>, or nothing.
note_test_token() {  # <path>
  sed -n '/^--$/q;s/^test=//p' "$1"
}

# none | owed | answered, derived from a note's reply records: no reply, a
# latest reply that is a --more-coming stub, or a settled latest reply. The
# first reply lives at .replies/<id>, later ones at .r2, .r3, ...; a record
# without a valid sequence is malformed and counts as no reply.
note_answer_state() {  # <id>
  local id=$1 f seq mc best_seq=-1 best_mc=0
  for f in "$REPLIES/$id" "$REPLIES/$id".r*; do
    [ -f "$f" ] || continue
    case "${f##*/}" in *.owed) continue ;; esac
    seq=$(awk -F= '$1 == "seq" { v = $2 } /^--$/ { exit } END { print v }' "$f")
    case "$seq" in ''|*[!0-9]*) continue ;; esac
    mc=$(awk -F= '$1 == "more_coming" { v = $2 } /^--$/ { exit } END { print v }' "$f")
    if [ "$seq" -gt "$best_seq" ]; then
      best_seq=$seq
      if [ "$mc" = 1 ]; then best_mc=1; else best_mc=0; fi
    fi
  done
  if [ "$best_seq" -lt 0 ]; then
    printf 'none\n'
  elif [ "$best_mc" -eq 1 ]; then
    printf 'owed\n'
  else
    printf 'answered\n'
  fi
}

# An ISO-8601 UTC stamp to epoch seconds, or 0 when it cannot be read: an
# unreadable stamp fails toward raising the note, never toward dropping it.
recheck_iso_to_epoch() {  # <stamp>
  local ts=${1:-} epoch=
  [ -n "$ts" ] || { printf '0\n'; return 0; }
  epoch=$(date -u -d "$ts" +%s 2>/dev/null) \
    || epoch=$(date -j -u -f '%Y-%m-%dT%H:%M:%SZ' "$ts" +%s 2>/dev/null) \
    || epoch=0
  case "$epoch" in ''|*[!0-9]*) epoch=0 ;; esac
  printf '%s\n' "$epoch"
}

write_note_file() {  # <path> <id> <source> <body> [extra] [request-id] [about] [thread] [origin]
  local path=$1 id=$2 source=$3 body=$4 extra=${5:-} request_id=${6:-}
  local about=${7:-} thread=${8:-} origin=${9:-}
  {
    printf 'id=%s\n' "$id"
    printf 'at=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    printf 'source=%s\n' "$source"
    printf 'announce_marker=1\n'
    [ -z "$request_id" ] || printf 'request_id=%s\n' "$request_id"
    [ -z "$about" ] || printf 'about=%s\n' "$about"
    [ -z "$thread" ] || printf 'thread=%s\n' "$thread"
    [ -z "$origin" ] || printf 'origin=%s\n' "$origin"
    [ -z "$extra" ] || printf '%s\n' "$extra"
    printf -- '--\n'
    printf '%s' "$body"
    case "$body" in
      *$'\n') ;;
      *) printf '\n' ;;
    esac
  } >"$path"
}

emit_note_json() {  # <outcome> <id> <request-id> <saved> <announced> <path> [acknowledged]
  need_python
  python3 - "$1" "$2" "$3" "$4" "$5" "$6" "${7:-0}" <<'PY'
import json, sys
outcome, note_id, request_id, saved, announced, path, acknowledged = sys.argv[1:8]
json.dump({
    "schema": "fm-inbox-note.v1",
    "outcome": outcome,
    "id": note_id,
    "request_id": request_id or None,
    "saved": saved == "1",
    "announced": True if announced == "1" else False if announced == "0" else None,
    "acknowledged": acknowledged == "1",
    "path": path,
}, sys.stdout, separators=(",", ":"))
sys.stdout.write("\n")
PY
}

# Append exactly one wake so firstmate picks the note up at its next drain.
# Failure to wake is NOT allowed to lose the note: the record is already on
# disk, so we report the wake failure and still exit non-zero loudly.
#
# The marker test, the append and the marker write all happen under the
# wake-queue lock. Two retries of the same request id run this concurrently -
# the second replays the reservation while the first is still inside the
# append - and without that exclusion both would read "not announced" and one
# note would produce two wake rows.
#
# Returns 2 without waking when the note is no longer pending: firstmate has
# already acknowledged it, so a wake would only spend a turn on an empty inbox.
# Returns 3 without waking for a test note, which asks nothing of firstmate.
announce_note() {  # <id> <summary>
  local id=$1 summary=$2 lib="$FM_ROOT/bin/fm-wake-lib.sh" status=0
  if note_announced "$id"; then
    return 0
  fi
  [ -f "$INBOX/$id.note" ] || return 2
  [ -z "$(note_test_token "$INBOX/$id.note")" ] || return 3
  if [ ! -r "$lib" ]; then
    printf 'fm-inbox: note saved but NOT announced (missing %s)\n' "$lib" >&2
    return 1
  fi
  load_wake_lib || return 1
  fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || return 1
  if note_announced "$id"; then
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
    return 0
  fi
  if [ ! -f "$INBOX/$id.note" ]; then
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
    return 2
  fi
  if fm_wake_append_locked check "inbox:$id" "check: captain inbox note $id - $summary"; then
    mark_announced "$id"
  else
    status=1
  fi
  fm_lock_release "$FM_WAKE_QUEUE_LOCK"
  # A session stopped for being idle reads the note only once it is started.
  # shellcheck source=/dev/null  # followed, its variables would seem lost outside this subshell
  [ "$status" -ne 0 ] || ( . "$FM_ROOT/bin/fm-parent-channel-lib.sh" \
    && fm_parent_channel_wake_session "$FM_HOME" "the captain's note $id arrived" ) || true
  return "$status"
}

finish_note_result() {  # <outcome> <id> <request-id> <json> <strict-exit> <summary>
  local outcome=$1 id=$2 request_id=$3 json=$4 strict=$5 summary=$6
  local announced=0 acknowledged=0 test_note=0 path="$INBOX/$id.note" rc=0
  announce_note "$id" "$summary" || rc=$?
  case "$rc" in
    0) announced=1 ;;
    2) acknowledged=1 ;;
    3) test_note=1 ;;
  esac
  [ -f "$INBOX/handled/$id.note" ] && path="$INBOX/handled/$id.note"
  if [ "$json" -eq 1 ]; then
    emit_note_json "$outcome" "$id" "$request_id" 1 "$announced" "$path" "$acknowledged"
  else
    if [ "$outcome" = replay ]; then
      printf 'replay %s\n' "$id"
    else
      printf 'queued %s\n' "$id"
    fi
    printf '  %s\n' "$summary"
    if [ "$announced" -eq 1 ]; then
      printf '  firstmate will pick this up at its next check.\n'
    elif [ "$acknowledged" -eq 1 ]; then
      printf '  firstmate has already acknowledged this note.\n'
    elif [ "$test_note" -eq 1 ]; then
      printf '  this is a test note, so firstmate is not told.\n'
    fi
  fi
  if [ "$announced" -eq 1 ] || [ "$acknowledged" -eq 1 ] || [ "$test_note" -eq 1 ]; then
    return 0
  fi
  if [ "$strict" -eq 1 ]; then
    printf 'fm-inbox: note %s is saved at %s but firstmate was NOT woken\n' \
      "$id" "$path" >&2
    return 3
  fi
  die "note $id is saved at $path but firstmate was NOT woken"
}

claim_request_id() {  # <request-id> <note-id>  -> 0 claimed, 1 already exists
  local request_id=$1 note_id=$2 reserved
  reserved="$REQUESTS/$request_id"
  mkdir -p "$REQUESTS"
  if ( set -C; printf '%s\n' "$note_id" >"$reserved" ) 2>/dev/null; then
    return 0
  fi
  return 1
}

publish_from_reservation() {  # <request-id> <source> <body> <extra> [about] [thread] [origin]
  local request_id=$1 source=$2 body=$3 extra=$4
  local about=${5:-} thread=${6:-} origin=${7:-}
  local reserved="$REQUESTS/$request_id" id tmp
  [ -f "$reserved" ] || return 1
  id=$(tr -d '\r' <"$reserved")
  id=${id%%$'\n'*}
  valid_note_id "$id" || return 1
  if [ ! -f "$INBOX/$id.note" ] && [ ! -f "$INBOX/handled/$id.note" ]; then
    tmp=$(mktemp "$INBOX/.staging-XXXXXX")
    write_note_file "$tmp" "$id" "$source" "$body" "$extra" "$request_id" "$about" "$thread" "$origin"
    mv "$tmp" "$INBOX/$id.note"
  fi
  printf '%s\n' "$id"
}

queue_note() {
  local source=$1 body=$2 extra=${3:-} request_id=${4:-} json=${5:-0}
  local about=${6:-} thread=${7:-} origin=${8:-}
  local strict=0
  if [ -n "$request_id" ] || [ "$json" -eq 1 ]; then
    strict=1
  fi
  [ -n "${body//[[:space:]]/}" ] || die "refusing to queue an empty note"
  mkdir -p "$INBOX"

  local tmp id summary staging_name reserved

  if [ -n "$request_id" ]; then
    reserved="$REQUESTS/$request_id"
    if [ -f "$reserved" ]; then
      id=$(publish_from_reservation "$request_id" "$source" "$body" "$extra" "$about" "$thread" "$origin") \
        || die "request id $request_id is reserved but unreadable; retry the same request id"
      summary=$(note_summary_from_body "$(read_note_body "$(note_path "$id")")")
      finish_note_result replay "$id" "$request_id" "$json" "$strict" "$summary"
      return $?
    fi
    tmp=$(mktemp "$INBOX/.staging-XXXXXX")
    staging_name=$(basename "$tmp")
    id="$(date +%s)-${staging_name#.staging-}"
    write_note_file "$tmp" "$id" "$source" "$body" "$extra" "$request_id" "$about" "$thread" "$origin"
    if ! claim_request_id "$request_id" "$id"; then
      rm -f "$tmp"
      id=$(publish_from_reservation "$request_id" "$source" "$body" "$extra" "$about" "$thread" "$origin") \
        || die "request id $request_id is reserved but unreadable; retry the same request id"
      summary=$(note_summary_from_body "$(read_note_body "$(note_path "$id")")")
      finish_note_result replay "$id" "$request_id" "$json" "$strict" "$summary"
      return $?
    fi
    mv "$tmp" "$INBOX/$id.note"
    summary=$(note_summary_from_body "$body")
    finish_note_result created "$id" "$request_id" "$json" "$strict" "$summary"
    return $?
  fi

  tmp=$(mktemp "$INBOX/.staging-XXXXXX")
  staging_name=$(basename "$tmp")
  id="$(date +%s)-${staging_name#.staging-}"
  write_note_file "$tmp" "$id" "$source" "$body" "$extra" "" "$about" "$thread" "$origin"
  mv "$tmp" "$INBOX/$id.note"
  summary=$(note_summary_from_body "$body")
  finish_note_result created "$id" "" "$json" "$strict" "$summary"
}

cmd_note() {
  local body json=0 request_id="" machine=0 extra="" about="" thread="" origin=""
  local usage="usage: fm-inbox.sh note [--machine] [--request-id <id>] [--about <estate>] [--thread <thread>] [--origin <id>] [--json] [--] <text>... (or: note [options] -)"
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --json) json=1; shift ;;
      --machine) machine=1; shift ;;
      --request-id)
        [ "$#" -ge 2 ] || die "$usage"
        request_id=$2
        valid_request_id "$request_id" \
          || die "invalid request id (use 1-$HEADER_VALUE_MAX characters: A-Za-z0-9._:-)"
        shift 2
        ;;
      --about)
        [ "$#" -ge 2 ] || die "$usage"
        about=$2
        validate_header_value about "$about"
        shift 2
        ;;
      --thread)
        [ "$#" -ge 2 ] || die "$usage"
        thread=$2
        validate_header_value thread "$thread"
        shift 2
        ;;
      --origin)
        [ "$#" -ge 2 ] || die "$usage"
        origin=$2
        validate_header_value origin "$origin"
        shift 2
        ;;
      --) shift; break ;;
      -h|--help) die "$usage" ;;
      *) break ;;
    esac
  done
  if [ "$#" -eq 0 ]; then
    die "$usage"
  elif [ "$1" = "-" ]; then
    [ "$#" -eq 1 ] || die "usage: fm-inbox.sh note [--machine] [--request-id <id>] [--about <estate>] [--thread <thread>] [--origin <id>] [--json] -"
    body=$(cat; printf .)
    body=${body%.}
  else
    body="$*"
  fi
  if [ "$machine" -eq 1 ]; then
    extra="machine=1"
  fi
  if valid_request_id "$body" && [ -f "$TEST_NOTES/$body" ]; then
    extra="machine=1"$'\n'"test=$body"
  fi
  queue_note text "$body" "$extra" "$request_id" "$json" "$about" "$thread" "$origin"
}

cmd_announce() {
  local json=0 id summary path state rc=0
  if [ "${1:-}" = "--json" ]; then
    json=1
    shift
  fi
  id=${1:-}
  [ -n "$id" ] || die "usage: fm-inbox.sh announce [--json] <id>"
  valid_note_id "$id" || die "invalid note id"
  path=$(note_path "$id") || die "no such note: $id"
  summary=$(note_summary_from_body "$(read_note_body "$path")")
  state=$(note_announce_state "$id" "$path")
  if [ "$state" != true ] && [ "$path" = "$INBOX/handled/$id.note" ]; then
    state=acknowledged
  fi
  case "$state" in
    true)
      if [ "$json" -eq 1 ]; then
        emit_note_json replay "$id" "" 1 1 "$path"
      else
        printf 'already-announced %s\n' "$id"
      fi
      return 0
      ;;
    unknown)
      if [ "$json" -eq 1 ]; then
        emit_note_json refused "$id" "" 1 unknown "$path"
      fi
      printf 'fm-inbox: note %s predates the announcement marker, so whether it was already announced is UNKNOWN; refusing to announce it again\n' \
        "$id" >&2
      exit 1
      ;;
  esac
  announce_note "$id" "$summary" || rc=$?
  [ "$rc" -ne 3 ] || die "note $id is a test note, so it wakes nobody"
  if [ "$rc" -eq 0 ]; then
    if [ "$json" -eq 1 ]; then
      emit_note_json created "$id" "" 1 1 "$path"
    else
      printf 'announced %s\n' "$id"
    fi
    return 0
  fi
  if [ "$rc" -eq 2 ] || [ "$state" = acknowledged ]; then
    path=$(note_path "$id") || path="$INBOX/handled/$id.note"
    if [ "$json" -eq 1 ]; then
      emit_note_json replay "$id" "" 1 0 "$path" 1
    else
      printf 'already-acknowledged %s\n' "$id"
    fi
    return 0
  fi
  if [ "$json" -eq 1 ]; then
    emit_note_json created "$id" "" 1 0 "$path"
    printf 'fm-inbox: note %s is saved at %s but firstmate was NOT woken\n' \
      "$id" "$path" >&2
    return 3
  fi
  die "note $id is saved at $path but firstmate was NOT woken"
}

# Claim the next reply sequence. The caller holds REPLY_SEQ_LOCK across the
# claim AND the record write, so a reply a reader can see implies every lower
# sequence is already readable: the cursor stays a strict total order.
# The claim is above both the counter and every recorded reply, and the counter
# is replaced by rename, so a torn or lost counter can never move it backwards.
next_reply_seq() {
  local seq_file="$REPLIES/.seq" seq recorded tmp
  seq=$(cat "$seq_file" 2>/dev/null || printf '0')
  case "$seq" in
    ''|*[!0-9]*) seq=0 ;;
  esac
  recorded=$(find "$REPLIES" -maxdepth 1 -type f ! -name '.*' -exec awk '
    FNR == 1 { head = 1 }
    /^--$/ { head = 0 }
    head && /^seq=[0-9]+$/ { v = substr($0, 5) + 0; if (v > max) max = v }
    END { print max + 0 }' {} + 2>/dev/null | sort -n | tail -n 1)
  case "$recorded" in
    ''|*[!0-9]*) recorded=0 ;;
  esac
  [ "$recorded" -le "$seq" ] || seq=$recorded
  seq=$((seq + 1))
  tmp=$(mktemp "$REPLIES/.seq-XXXXXX") || return 1
  if ! printf '%s\n' "$seq" >"$tmp" || ! mv "$tmp" "$seq_file"; then
    rm -f "$tmp"
    return 1
  fi
  printf '%s\n' "$seq"
}

cmd_reply() {
  local json=0 more_coming=0 id="" body path staging seq dest from_stdin=0 literal=0
  local about="" thread="" origin=""
  local usage="usage: fm-inbox.sh reply [--about <estate>] [--thread <thread>] [--origin <id>] [--json] [--more-coming] [--] <id> <text>... (or: reply [options] <id> -)"
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --json) json=1; shift ;;
      --more-coming) more_coming=1; shift ;;
      --about)
        [ "$#" -ge 2 ] || die "$usage"
        about=$2
        validate_header_value about "$about"
        shift 2
        ;;
      --thread)
        [ "$#" -ge 2 ] || die "$usage"
        thread=$2
        validate_header_value thread "$thread"
        shift 2
        ;;
      --origin)
        [ "$#" -ge 2 ] || die "$usage"
        origin=$2
        validate_header_value origin "$origin"
        shift 2
        ;;
      -h|--help) die "$usage" ;;
      --) literal=1; shift; break ;;
      --*) die "unknown option for reply: $1" ;;
      *) break ;;
    esac
  done
  id=${1:-}
  [ -n "$id" ] || die "$usage"
  if [ "$literal" -eq 0 ]; then
    case "$id" in
      -h|--help) die "$usage" ;;
      --*) die "unknown option for reply: $id" ;;
    esac
  fi
  shift
  if [ "$#" -eq 0 ]; then
    die "$usage"
  fi
  if [ "$literal" -eq 0 ]; then
    case "$1" in
      -h|--help) die "$usage" ;;
      -)
        [ "$#" -eq 1 ] || die "usage: fm-inbox.sh reply [--about <estate>] [--thread <thread>] [--origin <id>] [--json] [--more-coming] <id> -"
        from_stdin=1
        ;;
      --)
        shift
        [ "$#" -gt 0 ] || die "$usage"
        ;;
      --*) die "unknown option for reply: $1" ;;
    esac
  fi
  valid_note_id "$id" || die "invalid note id"
  path=$(note_path "$id") || die "no such note: $id"
  if [ "$from_stdin" -eq 1 ]; then
    body=$(cat; printf .)
    body=${body%.}
  else
    body="$*"
  fi
  [ -n "${body//[[:space:]]/}" ] || die "refusing to record an empty reply"
  mkdir -p "$REPLIES"
  load_wake_lib || die "the reply sequence needs $FM_ROOT/bin/fm-wake-lib.sh"
  fm_lock_acquire_wait "$REPLY_SEQ_LOCK" || die "could not claim the reply sequence"
  # The first reply of a note lives at .replies/<id>; every later reply is its
  # own record at .r2, .r3, ... Each still carries its own sequence, so the
  # receipts cursor stays the one strict total order across all of them.
  dest="$REPLIES/$id"
  if [ -f "$dest" ]; then
    local n=2
    while [ -f "$REPLIES/$id.r$n" ]; do n=$((n + 1)); done
    dest="$REPLIES/$id.r$n"
  fi
  if ! seq=$(next_reply_seq); then
    fm_lock_release "$REPLY_SEQ_LOCK"
    die "could not claim the reply sequence"
  fi
  staging=$(mktemp "$REPLIES/.staging-XXXXXX")
  {
    printf 'id=%s\n' "$id"
    printf 'at=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    printf 'seq=%s\n' "$seq"
    if [ "$more_coming" -eq 1 ]; then
      printf 'more_coming=1\n'
    fi
    [ -z "$about" ] || printf 'about=%s\n' "$about"
    [ -z "$thread" ] || printf 'thread=%s\n' "$thread"
    [ -z "$origin" ] || printf 'origin=%s\n' "$origin"
    printf -- '--\n'
    printf '%s' "$body"
    case "$body" in
      *$'\n') ;;
      *) printf '\n' ;;
    esac
  } >"$staging"
  mv "$staging" "$dest"
  # The .owed marker is the recheck scan's accelerator for a settled note; the
  # reply records stay the truth. A reply without --more-coming settles it.
  if [ "$more_coming" -eq 1 ]; then
    printf '%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >"$REPLIES/$id.owed"
  else
    rm -f "$REPLIES/$id.owed"
  fi
  fm_lock_release "$REPLY_SEQ_LOCK"
  if [ "$json" -eq 1 ]; then
    need_python
    python3 - "$id" "$dest" "$seq" "$more_coming" <<'PY'
import json, sys
note_id, path, seq, more_coming = sys.argv[1:5]
json.dump({
    "schema": "fm-inbox-reply.v1",
    "outcome": "created",
    "id": note_id,
    "seq": int(seq),
    "more_coming": more_coming == "1",
    "path": path,
}, sys.stdout, separators=(",", ":"))
sys.stdout.write("\n")
PY
  elif [ "$more_coming" -eq 1 ]; then
    printf 'replied %s (fuller answer owed)\n' "$id"
  else
    printf 'replied %s\n' "$id"
  fi
}

cmd_receipts() {
  local after="" all_pending=0 all_handled=0 all_replies=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --after)
        [ "$#" -ge 2 ] || die "usage: fm-inbox.sh receipts [--after <cursor>] [--all-pending] [--all-handled] [--all-replies]"
        after=$2
        shift 2
        ;;
      --all-pending) all_pending=1; shift ;;
      --all-handled) all_handled=1; shift ;;
      --all-replies) all_replies=1; shift ;;
      -h|--help) die "usage: fm-inbox.sh receipts [--after <cursor>] [--all-pending] [--all-handled] [--all-replies]" ;;
      --*) die "unknown option for receipts: $1" ;;
      *) die "usage: fm-inbox.sh receipts [--after <cursor>] [--all-pending] [--all-handled] [--all-replies]" ;;
    esac
  done
  need_python
  python3 - "$INBOX" "$ANNOUNCED_DIR" "$REPLIES" "$FM_HOME" \
    "$RECEIPTS_PENDING_BOUND" "$RECEIPTS_HANDLED_BOUND" "$RECEIPTS_REPLIES_BOUND" \
    "$all_pending" "$all_handled" "$all_replies" "$after" \
    "$(date -u +%Y-%m-%dT%H:%M:%SZ)" <<'PY'
import json, re, sys
from pathlib import Path

inbox, announced_dir, replies_dir, home = sys.argv[1:5]
pending_bound = int(sys.argv[5])
handled_bound = int(sys.argv[6])
replies_bound = int(sys.argv[7])
all_pending = sys.argv[8] == "1"
all_handled = sys.argv[9] == "1"
all_replies = sys.argv[10] == "1"
after = sys.argv[11]
generated = sys.argv[12]

# A record that vanishes between listing and reading - drain --ack moving a
# note to handled/ - is skipped, and undecodable bytes are replaced, so one bad
# or moving file never fails the whole view.
def parse_record(path):
    try:
        text = Path(path).read_bytes().decode("utf-8", errors="replace")
    except FileNotFoundError:
        return None
    headers, sep, body = text.partition("\n--\n")
    if not sep:
        headers, sep, body = text.partition("\n--")
        if sep:
            body = body[1:] if body.startswith("\n") else body
        else:
            body = ""
    meta = {}
    for line in headers.split("\n"):
        if "=" in line:
            key, val = line.split("=", 1)
            meta[key] = val
    if body.endswith("\n"):
        body = body[:-1]
    return meta, body

def add_optional_headers(record, meta):
    for key in ("about", "thread", "origin"):
        val = meta.get(key)
        if val:
            record[key] = val
    return record

def list_notes(folder):
    folder = Path(folder)
    if not folder.is_dir():
        return []
    notes = []
    for path in sorted(folder.glob("*.note"), key=lambda p: p.name, reverse=True):
        if path.name.startswith("."):
            continue
        record = parse_record(path)
        if record is None:
            continue
        meta, body = record
        note_id = meta.get("id") or path.name[:-5]
        notes.append(add_optional_headers({
            "id": note_id,
            "at": meta.get("at"),
            "source": meta.get("source"),
            "request_id": meta.get("request_id"),
            "announce_marker": meta.get("announce_marker") == "1",
            "body": body,
            "path": str(path),
        }, meta))
    return notes

# The cursor is the reply sequence, a strict total order in creation order.
# Every reply is recorded with one, so a reply without a valid sequence is
# malformed: it is reported in omitted[] rather than given a made-up position.
# A note can carry several replies - the first at .replies/<id>, later ones at
# .r2, .r3, ... - and every one of them is returned, in sequence order.
malformed_replies = []

def reply_records(note_id):
    records = []
    for path in reply_files.get(note_id, []):
        record = parse_record(path)
        if record is None:
            continue
        meta, body = record
        raw_seq = meta.get("seq") or ""
        if not (raw_seq.isascii() and raw_seq.isdigit()):
            malformed_replies.append(path.name)
            continue
        records.append(add_optional_headers({
            "id": note_id,
            "at": meta.get("at"),
            "body": body,
            "seq": int(raw_seq),
            "more_coming": meta.get("more_coming") == "1",
            "cursor": "%012d" % int(raw_seq),
        }, meta))
    records.sort(key=lambda r: r["seq"])
    return records

# announced is null - not false - for a note written before this home tracked
# announcement markers: it appended its own wake at creation and left no record
# of it, so "not announced" is not something anyone can read off this state.
def enrich(note, acknowledged):
    note_id = note["id"]
    rec = dict(note)
    rec["acknowledged"] = acknowledged
    if (Path(announced_dir) / note_id).is_file():
        rec["announced"] = True
    elif note.get("announce_marker"):
        rec["announced"] = False
    else:
        rec["announced"] = None
    rec["replies"] = reply_records(note_id)
    # The note's `reply` is its latest settled reply: a --more-coming stub
    # means a fuller answer is still owed, so it is not the answer yet.
    settled = [r for r in rec["replies"] if not r["more_coming"]]
    rec["reply"] = settled[-1] if settled else None
    rec.pop("path", None)
    rec.pop("announce_marker", None)
    return rec

# Pending is listed before handled so a note acked mid-listing still appears
# in handled; one that was seen in both is reported once, as handled.
pending_notes = list_notes(inbox)
handled_notes = list_notes(Path(inbox) / "handled")
handled_ids = {n["id"] for n in handled_notes}
try:
    reply_paths = sorted(Path(replies_dir).iterdir())
except FileNotFoundError:
    reply_paths = []
reply_files = {}
for path in reply_paths:
    if path.is_file():
        reply_files.setdefault(re.sub(r"\.r[0-9]+$", "", path.name), []).append(path)
pending_all = [enrich(n, False) for n in pending_notes if n["id"] not in handled_ids]
handled_all = [enrich(n, True) for n in handled_notes]

def bound_list(rows, limit, unlimited):
    if unlimited or limit <= 0 or len(rows) <= limit:
        return rows, 0
    return rows[:limit], len(rows) - limit

pending, pending_omitted = bound_list(pending_all, pending_bound, all_pending)
handled, handled_omitted = bound_list(handled_all, handled_bound, all_handled)

replies_all = []
for group in (pending_all, handled_all):
    for note in group:
        replies_all.extend(note["replies"])
replies_all.sort(key=lambda r: r["cursor"])

if after:
    replies_all = [r for r in replies_all if r["cursor"] > after]

replies, replies_omitted = bound_list(replies_all, replies_bound, all_replies)
reply_cursor = replies[-1]["cursor"] if replies else (after or "")

omitted = []
if pending_omitted:
    omitted.append({
        "surface": "pending notes omitted by bound: %d" % pending_omitted,
        "reveal": "pass --all-pending",
    })
if handled_omitted:
    omitted.append({
        "surface": "handled notes omitted by bound: %d" % handled_omitted,
        "reveal": "pass --all-handled",
    })
if replies_omitted:
    omitted.append({
        "surface": "replies omitted by bound: %d" % replies_omitted,
        "reveal": "pass --all-replies",
    })
if malformed_replies:
    omitted.append({
        "surface": "malformed replies without a valid sequence: %d (%s)"
            % (len(malformed_replies), ", ".join(sorted(malformed_replies))),
        "reveal": "inspect %s" % replies_dir,
    })

home_label = "/".join(Path(home).parts[-2:]) if home else home
json.dump({
    "schema": "fm-inbox-receipts.v1",
    "home": home_label,
    "generated": generated,
    "pending": pending,
    "handled": handled,
    "replies": replies,
    "reply_cursor": reply_cursor,
    "omitted": omitted,
}, sys.stdout, separators=(",", ":"))
sys.stdout.write("\n")
PY
}

cmd_ready() {
  [ "$#" -eq 0 ] || die "usage: fm-inbox.sh ready"
  need_python
  # shellcheck source=bin/fm-session-lock-lib.sh
  . "$SELF_DIR/fm-session-lock-lib.sh"
  load_wake_lib || true
  local lock_state=unknown lock_pid="" live_harness=unknown
  local consumer_state=unknown consumer_reason="" beacon_age=""
  local posture=unknown can_receive=unknown observed
  observed=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  fm_session_lock_inspect "$STATE"
  lock_state=$FM_LOCK_INSPECT_STATE
  lock_pid=$FM_LOCK_INSPECT_PID
  live_harness=$FM_LOCK_INSPECT_LIVE_HARNESS

  if [ -e "$STATE/.afk" ]; then
    if command -v fm_afk_mode >/dev/null 2>&1; then
      posture=$(fm_afk_mode "$STATE")
    else
      posture=unknown
    fi
  elif [ -e "$STATE/.afk-contract" ]; then
    posture=away
  else
    posture=present
  fi

  # Only ever the age of a beacon that exists: fm_path_age prints a sentinel for
  # a missing path, and a home that never ran a watcher has no observation to
  # report an age for.
  local beat="$STATE/.last-watcher-beat" watch="$SELF_DIR/fm-watch.sh"
  if [ -e "$beat" ] && command -v fm_path_age >/dev/null 2>&1; then
    beacon_age=$(fm_path_age "$beat")
    case "$beacon_age" in
      ''|*[!0-9]*) beacon_age="" ;;
    esac
  fi

  # The supervision model belongs to the INSPECTED home, not to whoever ran
  # this command. An explicit FM_SUPERVISION_MODEL still wins; otherwise
  # classify the lock-holder pid through fm-harness.sh ancestry. No holder,
  # or a walk that names nothing, is honest unknown - never the caller's
  # own harness, and never a durable per-home model record.
  local resolved_model harness anc
  resolved_model=${FM_SUPERVISION_MODEL:-}
  if [ -z "$resolved_model" ] && [ "$lock_state" = held ] && [ -n "$lock_pid" ]; then
    anc=$("$SELF_DIR/fm-harness.sh" ancestry "$lock_pid" 2>/dev/null || true)
    harness=${anc#* }
    case "$harness" in
      claude|cursor|agy) resolved_model=autoarm ;;
      pi|pi-signed|omp) resolved_model=extension ;;
      '') ;;
      unknown) ;;
      *) resolved_model=persistent ;;
    esac
  fi
  if [ -z "$resolved_model" ]; then
    consumer_state=unknown
    consumer_reason="supervision-model-unknown-for-home"
  elif ! command -v fm_watcher_supervision_verdict >/dev/null 2>&1; then
    consumer_state=unknown
    consumer_reason="no-wake-lib"
  else
    FM_SUPERVISION_MODEL=$resolved_model \
      fm_watcher_supervision_verdict "$STATE" "$watch" "${FM_GUARD_GRACE:-300}" \
        "$FM_HOME" "$FM_ROOT"
    if [ "$FM_WATCHER_VERDICT_OK" = true ]; then
      consumer_state=healthy
      consumer_reason="supervised"
    elif [ "$FM_WATCHER_VERDICT_REASON" = no-watcher ]; then
      consumer_state=unknown
      consumer_reason="no-watcher"
    elif [ -e "$beat" ]; then
      consumer_state=down
      consumer_reason="stale-beacon"
    else
      consumer_state=down
      consumer_reason="no-beacon"
    fi
  fi

  case "$lock_state:$consumer_state" in
    held:healthy) can_receive=true ;;
    free:*|stale:*|*:down) can_receive=false ;;
    *) can_receive=unknown ;;
  esac

  python3 - "$lock_state" "$lock_pid" "$live_harness" \
    "$consumer_state" "$consumer_reason" "$beacon_age" \
    "$posture" "$can_receive" "$observed" "$FM_HOME" <<'PY'
import json, sys
from pathlib import Path
(lock_state, lock_pid, live_harness, consumer_state, consumer_reason,
 beacon_age, posture, can_receive, observed, home) = sys.argv[1:11]
live_val = True if live_harness == "true" else False if live_harness == "false" else None
recv = True if can_receive == "true" else False if can_receive == "false" else "unknown"
pid_val = int(lock_pid) if lock_pid.isdigit() else None
age_val = int(beacon_age) if beacon_age.isdigit() else None
home_label = "/".join(Path(home).parts[-2:]) if home else home
json.dump({
    "schema": "fm-primary-ready.v1",
    "home": home_label,
    "observed_at": observed,
    "lock": {
        "state": lock_state,
        "pid": pid_val,
        "live_harness": live_val,
    },
    "wake_consumer": {
        "state": consumer_state,
        "reason": consumer_reason or None,
        "beacon_age_seconds": age_val,
    },
    "posture": {"state": posture},
    "can_receive": recv,
}, sys.stdout, separators=(",", ":"))
sys.stdout.write("\n")
PY
}

# ---------------------------------------------------------------- say

cmd_say() {
  # Before the tool checks, so an unconfigured home is told what to configure
  # rather than what to install for a call it is not yet allowed to make.
  need_stt_model
  need aws
  need python3
  need base64

  local src wav raw transcript
  raw=$(mktemp /tmp/fm-inbox-audio-XXXXXX)
  wav=$(mktemp /tmp/fm-inbox-wav-XXXXXX.wav)
  # shellcheck disable=SC2064
  trap "rm -f '$raw' '$wav' '$wav.json'" EXIT

  if [ "$#" -ge 1 ] && [ "$1" != "-" ]; then
    src=$1
    [ -r "$src" ] || die "cannot read audio file: $src"
    cat "$src" >"$raw"
  else
    cat >"$raw"
  fi
  [ -s "$raw" ] || die "no audio received on stdin"

  # Accept a real WAV as-is; wrap headerless 16kHz mono s16le PCM if that is
  # what arrived. Anything else is rejected rather than silently mistranscribed.
  python3 - "$raw" "$wav" <<'PY'
import sys, wave
src, dst = sys.argv[1], sys.argv[2]
data = open(src, 'rb').read()
if data[:4] == b'RIFF':
    open(dst, 'wb').write(data)
    sys.stderr.write("fm-inbox: input is WAV, passing through\n")
elif data[:4] in (b'OggS', b'fLaC') or data[:3] == b'ID3':
    sys.exit("fm-inbox: got Ogg/FLAC/MP3; re-encode to WAV first")
else:
    if len(data) % 2:
        data = data[:-1]
    w = wave.open(dst, 'wb')
    w.setnchannels(1); w.setsampwidth(2); w.setframerate(16000)
    w.writeframes(data); w.close()
    sys.stderr.write("fm-inbox: input looked like raw PCM, wrapped as 16kHz mono WAV\n")
PY

  local secs
  secs=$(python3 -c "
import wave,sys
w=wave.open('$wav'); print(round(w.getnframes()/w.getframerate(),2))")
  printf 'fm-inbox: %ss of audio, transcribing with %s in %s\n' "$secs" "$STT_MODEL" "$REGION" >&2

  python3 - "$wav" "$wav.json" <<'PY'
import base64, json, sys
b = base64.b64encode(open(sys.argv[1], 'rb').read()).decode()
json.dump([{"role": "user", "content": [
    {"audio": {"format": "wav", "source": {"bytes": b}}},
    {"text": "Transcribe the speech exactly. Output only the transcript, nothing else."},
]}], open(sys.argv[2], 'w'))
PY

  transcript=$(aws_call bedrock-runtime converse \
    --model-id "$STT_MODEL" \
    --messages "file://$wav.json" \
    --inference-config '{"maxTokens":600,"temperature":0}' \
    --query 'output.message.content[0].text' --output text) \
    || die "transcription failed"

  [ -n "${transcript//[[:space:]]/}" ] || die "transcription came back empty"
  printf 'fm-inbox: heard: %s\n' "$transcript" >&2
  queue_note voice "$transcript" "transcript_model=$STT_MODEL
audio_seconds=$secs"
}

# ---------------------------------------------------------------- status

cmd_status() {
  local pending=0
  [ -d "$INBOX" ] && pending=$(find "$INBOX" -maxdepth 1 -name '*.note' 2>/dev/null | wc -l | tr -d ' ')

  # Both kinds of owed answer are named: a captain note with no reply at all,
  # and one whose latest reply is a --more-coming stub. Machine notes are not
  # owed anything.
  local awaiting=0 owed=0 sf sid sstate
  for sf in "$INBOX"/*.note; do
    [ -e "$sf" ] || break
    if note_is_machine "$sf"; then continue; fi
    sid=$(basename "$sf" .note)
    sstate=$(note_answer_state "$sid")
    case "$sstate" in
      none) awaiting=$((awaiting + 1)) ;;
      owed) owed=$((owed + 1)) ;;
    esac
  done

  printf '=== firstmate status (read-only, no wake sent) ===\n'
  printf 'home     %s\n' "$FM_HOME"
  printf 'time     %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  if [ $((awaiting + owed)) -gt 0 ]; then
    printf 'inbox    %s note(s) waiting for firstmate (%s awaiting a reply, %s awaiting a fuller answer)\n' \
      "$pending" "$awaiting" "$owed"
  else
    printf 'inbox    %s note(s) waiting for firstmate\n' "$pending"
  fi

  if [ -f "$DATA/backlog.md" ]; then
    printf '\n--- in flight ---\n'
    awk '/^## In flight/{f=1;next} /^## /{f=0} f && /^- \[/{print}' \
      "$DATA/backlog.md" | sed 's/^- \[ \] /  /' | cut -c1-150
  else
    printf '\n(no backlog at %s)\n' "$DATA/backlog.md"
  fi

  local any=0
  for m in "$STATE"/*.meta; do
    [ -e "$m" ] || break
    if [ "$any" -eq 0 ]; then printf '\n--- workers ---\n'; any=1; fi
    local id kind mode last
    id=$(basename "$m" .meta)
    kind=$(sed -n 's/^kind=//p' "$m" | head -1)
    mode=$(sed -n 's/^mode=//p' "$m" | head -1)
    last=""
    [ -f "$STATE/$id.status" ] && last=$(tail -1 "$STATE/$id.status" 2>/dev/null | cut -c1-100)
    printf '  %-42s %-6s %-10s %s\n' "$id" "${kind:-?}" "${mode:--}" "${last:-(no events yet)}"
  done
  [ "$any" -eq 1 ] || printf '\n(no workers on deck)\n'

  printf '\nNote: the last event line is history, not current state.\n'
}

# ---------------------------------------------------------------- ask

cmd_ask() {
  [ "$#" -gt 0 ] || die "usage: fm-inbox.sh ask <question>..."
  need_ask_model
  need aws
  need python3
  local q="$*" msg
  msg=$(mktemp /tmp/fm-inbox-ask-XXXXXX.json)
  # shellcheck disable=SC2064
  trap "rm -f '$msg'" EXIT

  Q="$q" python3 - "$msg" <<'PY'
import json, os, sys
json.dump([{"role": "user", "content": [{"text": os.environ["Q"]}]}],
          open(sys.argv[1], 'w'))
PY

  aws_call bedrock-runtime converse \
    --model-id "$ASK_MODEL" \
    --messages "file://$msg" \
    --system '[{"text":"You are a terse engineering assistant answering a side question. Be direct and concrete. No preamble. If you are not sure, say so."}]' \
    --inference-config '{"maxTokens":700,"temperature":0.2}' \
    --query 'output.message.content[0].text' --output text \
    || die "ask failed"
}

# ---------------------------------------------------------------- list / drain

cmd_list() {
  [ -d "$INBOX" ] || { printf '(inbox empty)\n'; return 0; }
  local any=0 f id state
  for f in "$INBOX"/*.note; do
    [ -e "$f" ] || break
    any=1
    id=$(basename "$f" .note)
    printf '%s\n' "$id"
    sed -n '/^--$/,$p' "$f" | tail -n +2 | sed 's/^/    /'
    if ! note_is_machine "$f"; then
      state=$(note_answer_state "$id")
      case "$state" in
        none) printf '    [awaiting a reply]\n' ;;
        owed) printf '    [fuller answer owed]\n' ;;
      esac
    fi
  done
  [ "$any" -eq 1 ] || printf '(inbox empty)\n'
}

cmd_drain() {
  if [ "${1:-}" = "--ack" ]; then
    shift
    local no_answer="" reason reason_line=""
    if [ "${1:-}" = "--no-answer" ]; then
      shift
      [ "$#" -ge 1 ] || die "usage: fm-inbox.sh drain --ack [--no-answer \"<reason>\"] <id>..."
      reason=$1
      shift
      [ -n "${reason//[[:space:]]/}" ] || die "refusing an empty --no-answer reason"
      reason_line=$(printf '%s' "$reason" | tr '\n\t' '  ')
      no_answer=1
    fi
    [ "$#" -gt 0 ] || die "usage: fm-inbox.sh drain --ack <id>... (or: drain --ack [--no-answer \"<reason>\"] <id>...)"
    mkdir -p "$INBOX/handled"
    local id f refused=0
    for id in "$@"; do
      f="$INBOX/$id.note"
      if [ ! -f "$f" ]; then
        printf 'already-acked %s\n' "$id"
      elif note_is_machine "$f" || [ "$(note_answer_state "$id")" != none ]; then
        # A machine notice owes nothing, and a captain note with any reply has
        # been answered; both may be acknowledged.
        mv "$f" "$INBOX/handled/$id.note"
        printf 'acked %s\n' "$id"
      elif [ -n "$no_answer" ]; then
        mkdir -p "$INBOX/.no-answer"
        {
          printf 'id=%s\n' "$id"
          printf 'at=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
          printf -- '--\n'
          printf '%s\n' "$reason"
        } >"$INBOX/.no-answer/$id"
        mv "$f" "$INBOX/handled/$id.note"
        printf 'acked %s (no answer: %s)\n' "$id" "$reason_line"
      else
        # The refusal that keeps a question from being filed as handled with
        # no answer: the note stays pending and names itself.
        refused=1
        printf 'fm-inbox: refusing to ack %s: a captain note with no reply; publish the answer with fm-inbox.sh reply %s, or pass --no-answer "<reason>" to record why it needs none\n' \
          "$id" "$id" >&2
      fi
    done
    [ "$refused" -eq 0 ] || return 1
    return 0
  fi
  cmd_list
  printf '\nAck with: fm-inbox.sh drain --ack <id>...\n'
}

# ---------------------------------------------------------------- test-note

cmd_test_note() {
  local action=${1:-} token=${2:-} f arrived=3
  local usage="usage: fm-inbox.sh test-note expect|clear <token>"
  [ "$#" -eq 2 ] || die "$usage"
  valid_request_id "$token" || die "$usage"
  case "$action" in
    expect)
      mkdir -p "$TEST_NOTES"
      : >"$TEST_NOTES/$token"
      ;;
    clear)
      rm -f -- "$TEST_NOTES/$token"
      for f in "$INBOX"/*.note; do
        [ -f "$f" ] || continue
        [ "$(note_test_token "$f")" = "$token" ] || continue
        cmd_drain --ack "$(basename "$f" .note)"
        arrived=0
      done
      return "$arrived"
      ;;
    *) die "$usage" ;;
  esac
}

# ---------------------------------------------------------------- recheck

# Raise the check-lane wakes for captain notes that still owe an answer: a
# note with no reply, or one whose latest reply is a --more-coming stub. Each
# raise is one `check: captain inbox note <id> ...` row under the same key the
# note's own announcement used, so the existing check path delivers it. A note
# is raised at most on the per-note ladder (first 15 minutes after the note,
# then 21600, 43200, and 86400 seconds apart), never on every pass, and never
# while its row is still queued. The watcher's check sweep runs this; a manual
# run prints each raised row and exits non-zero only when a wake append failed.
cmd_recheck() {
  [ "$#" -eq 0 ] || die "usage: fm-inbox.sh recheck"
  load_wake_lib || die "the recheck raise needs $FM_ROOT/bin/fm-wake-lib.sh"
  mkdir -p "$INBOX/.recheck"
  local now queued failed=0
  local f id h state marker at last count interval at_epoch tmp reason kind summary due
  now=$(date +%s)
  queued=$'\n'$(fm_wake_queued_keys check)$'\n'
  # Candidate rows: "<id>\t<note file>\t<state>". Pending notes are scanned
  # whole; a settled note owes a raise only through its .owed marker, which is
  # the scan's accelerator - the reply records stay the truth.
  local candidates=""
  for f in "$INBOX"/*.note; do
    [ -e "$f" ] || continue
    id=$(basename "$f" .note)
    if note_is_machine "$f"; then continue; fi
    state=$(note_answer_state "$id")
    if [ "$state" != answered ]; then
      candidates+="$id"$'\t'"$f"$'\t'"$state"$'\n'
    fi
  done
  for f in "$REPLIES"/*.owed; do
    [ -e "$f" ] || continue
    id=$(basename "$f" .owed)
    h="$INBOX/handled/$id.note"
    [ -f "$h" ] || continue
    if note_is_machine "$h"; then continue; fi
    if [ "$(note_answer_state "$id")" = owed ]; then
      candidates+="$id"$'\t'"$h"$'\t'owed$'\n'
    fi
  done
  while IFS=$'\t' read -r id note_file state; do
    [ -n "$id" ] || continue
    marker="$INBOX/.recheck/$id"
    last="" count=""
    if [ -f "$marker" ]; then
      read -r last count <"$marker" || { last=""; count=""; }
      case " ${last:-} ${count:-} " in
        *[!0-9\ ]*) last=""; count="" ;;
      esac
    fi
    due=0
    if [ -n "$last" ] && [ -n "$count" ]; then
      interval=$(recheck_next_interval "$count")
      if [ $((now - last)) -ge "$interval" ]; then due=1; fi
    else
      # No raise recorded yet, or a marker too malformed to read: the first
      # rung of the ladder decides, measured from the note's own stamp.
      at=$(sed -n '/^--$/q; s/^at=//p' "$note_file" | head -n 1)
      at_epoch=$(recheck_iso_to_epoch "$at")
      interval=$(recheck_next_interval 0)
      if [ $((now - at_epoch)) -ge "$interval" ]; then due=1; fi
    fi
    [ "$due" -eq 1 ] || continue
    case "$queued" in
      # The note is already raised and its row is still queued: nothing to add.
      *$'\n'"inbox:$id"$'\n'*) continue ;;
    esac
    summary=$(note_summary_from_body "$(read_note_body "$note_file")")
    if [ "$state" = owed ]; then
      kind="fuller answer owed"
    else
      kind="no answer yet"
    fi
    reason="check: captain inbox note $id - $kind: $summary"
    if ! fm_wake_append check "inbox:$id" "$reason"; then
      printf 'fm-inbox: recheck could not raise %s\n' "$id" >&2
      failed=1
      continue
    fi
    tmp=$(mktemp "$INBOX/.recheck/.XXXXXX")
    printf '%s %s\n' "$now" $((count + 1)) >"$tmp"
    mv -f "$tmp" "$marker"
    queued+="inbox:$id"$'\n'
    printf '%s\n' "$reason"
  done <<<"$candidates"
  [ "$failed" -eq 0 ] || return 1
  return 0
}

# ---------------------------------------------------------------- dispatch

case "${1:-}" in
  note)     shift; cmd_note "$@" ;;
  announce) shift; cmd_announce "$@" ;;
  reply)    shift; cmd_reply "$@" ;;
  receipts) shift; cmd_receipts "$@" ;;
  ready)    shift; cmd_ready "$@" ;;
  recheck)  shift; cmd_recheck "$@" ;;
  say)      shift; cmd_say "$@" ;;
  status)   shift; cmd_status ;;
  ask)      shift; cmd_ask "$@" ;;
  list)     shift; cmd_list ;;
  drain)    shift; cmd_drain "$@" ;;
  test-note) shift; cmd_test_note "$@" ;;
  ''|-h|--help|help)
    # The whole header block, found rather than counted: everything after the
    # shebang up to the first line that is not a comment. A fixed line range
    # silently truncates this help the next time the header grows, and the last
    # thing to fall off the end is the PRIVACY paragraph, which is the one place
    # a new operator is told which subcommands send anything off this host.
    awk 'NR == 1 { next }
         /^#/ { sub(/^# ?/, ""); print; next }
         { exit }' "${BASH_SOURCE[0]}" ;;
  *) die "unknown subcommand: $1 (try --help)" ;;
esac
