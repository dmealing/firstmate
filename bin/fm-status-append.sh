#!/usr/bin/env bash
# fm-status-append.sh - the worker's one-command status append.
#
# A worker writes its status line by hand, so the written status-line cap that
# firstmate's own writers enforce (fm_status_cap_note_var in
# bin/fm-line-cap-lib.sh) is only an instruction to a worker and the epoch it
# stamps is hand-typed.
# This helper makes the worker's append follow the same cap in one command:
# it stamps the line with the current [at=<epoch>], caps the note with the
# written status-line cap, and keeps the full text of a cut line in a detail
# file named on the line as ref=<path>.
#
# The structured fields stay byte-exact and outside the cut: the state verb,
# the optional [key=<slug>] and [wait=<kind>] head tags, the [at=<epoch>] time
# stamp this helper adds, and the trailing `until <UTC ISO 8601>` and
# `pr=<url>` fields.
# Only the free-form note is cut.
#
# The appended line keeps the worker status shape readers already parse
# (bin/fm-classify-lib.sh owns the grammar), so a line written here and a line
# a worker appended with a raw echo read identically, and a raw line from an
# older brief keeps reading as it always has.
#
# Usage:
#   fm-status-append.sh <status-file> <state> [--key <slug>] [--wait job]
#                       [--until <YYYY-MM-DDTHH:MM[:SS]Z>] [--pr <url>] <note...>
#
# Examples:
#   fm-status-append.sh "$HOME/state/task.status" working "setup done"
#   fm-status-append.sh "$HOME/state/task.status" needs-decision --key api-shape "two designs, pick one"
#   fm-status-append.sh "$HOME/state/task.status" paused --wait job --until 2026-01-02T03:04Z "waiting on CI"
#   fm-status-append.sh "$HOME/state/task.status" done --pr https://github.com/o/r/pull/1 "checks green"
#
# <state> is the leading verb (working, needs-decision, blocked, paused, done,
# failed, resolved, and any other verb bin/fm-classify-lib.sh recognizes);
# bin/fm-classify-lib.sh owns the vocabulary, this helper only checks the
# shape.
# --key takes the decision-key slug charset bin/fm-classify-lib.sh owns.
# --wait accepts only the one declared-wait kind the fleet defines, job.
# --until must be the UTC shape the declared-wait reader accepts, so the
# recheck time never silently falls back to the cadence.
# --pr names a pull request by its full URL exactly as the forge printed it.
# A non-empty note is required; a note is one line, so it may not contain a
# newline. A note that itself begins with a dash-like word can follow a bare
# `--`.
#
# The detail directory is derived from the status file's <home>/state/<id>.status
# location as <home>/data/status-refs/, the directory the other capped writers
# use; a status file outside that layout gets status-refs/ beside it.
# The detail file is written only when the note is cut, and a retried write of
# the same line names the same file, so the digest naming keeps retry
# deduplication working.
#
# The fleet-ledger record of an appended line stays with the caller: the brief's
# status command runs this helper and the opt-in ledger guard in one shell
# command, exactly as it did with the plain append.
set -eu

usage() {
  cat <<EOF >&2
Usage:
  fm-status-append.sh <status-file> <state> [--key <slug>] [--wait job]
                      [--until <YYYY-MM-DDTHH:MM[:SS]Z>] [--pr <url>] <note...>
EOF
  exit 2
}

die() {
  printf 'fm-status-append: %s\n' "$1" >&2
  exit 1
}

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# The written-status cap reserves the stamp width, so the classifier library
# that owns status_stamp_width must be sourced first (fm-line-cap-lib.sh header).
# shellcheck source=bin/fm-classify-lib.sh
. "$SCRIPT_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-line-cap-lib.sh
. "$SCRIPT_DIR/fm-line-cap-lib.sh"

[ "$#" -ge 3 ] || usage
STATUS_FILE=$1
STATE=$2
shift 2

# Shape checks only: the verb vocabulary and the key charset are owned by
# bin/fm-classify-lib.sh, and a malformed structured field is refused here
# rather than written as a dead token a reader would silently ignore.
case "$STATE" in
  ''|-*) usage ;;
  *[!A-Za-z0-9._-]* | *$'\n'*) die "state is not a single bare word: $STATE" ;;
esac

KEY=
WAIT=
UNTIL=
PR=
NOTE=
NOTE_SEEN=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --key)
      [ "$#" -ge 2 ] && [ -n "$2" ] || usage
      KEY=$2
      shift 2
      ;;
    --wait)
      [ "$#" -ge 2 ] && [ -n "$2" ] || usage
      [ "$2" = job ] || die "--wait accepts only job: $2"
      WAIT=$2
      shift 2
      ;;
    --until)
      [ "$#" -ge 2 ] && [ -n "$2" ] || usage
      fm_utc_iso_to_epoch "$2" >/dev/null 2>&1 || die "--until is not a UTC YYYY-MM-DDTHH:MM[:SS]Z time: $2"
      UNTIL=$2
      shift 2
      ;;
    --pr)
      [ "$#" -ge 2 ] && [ -n "$2" ] || usage
      case "$2" in
        '' | *[[:space:]]* | *\[* | *\]* | *$'\n'*) die "--pr is not a bare URL: $2" ;;
      esac
      PR=$2
      shift 2
      ;;
    --)
      shift
      NOTE=
      while [ "$#" -gt 0 ]; do
        if [ -z "$NOTE" ]; then NOTE=$1; else NOTE="$NOTE $1"; fi
        shift
      done
      NOTE_SEEN=1
      break
      ;;
    --*)
      die "unknown option: $1"
      ;;
    *)
      NOTE=$1
      NOTE_SEEN=1
      shift
      while [ "$#" -gt 0 ]; do
        NOTE="$NOTE $1"
        shift
      done
      break
      ;;
  esac
done

[ "$NOTE_SEEN" -eq 1 ] && [ -n "$NOTE" ] || usage
case "$NOTE" in
  *$'\n'*) die "the note is one line and may not contain a newline" ;;
esac
if [ -n "$KEY" ]; then
  _fm_decision_slug_ok "$KEY" || die "--key is not a decision-key slug: $KEY"
fi
[ -n "$STATUS_FILE" ] || usage
STATUS_DIR=$(dirname "$STATUS_FILE")
[ -d "$STATUS_DIR" ] || die "the status file's directory does not exist: $STATUS_DIR"

# The head keeps the state and the structured head tags byte-exact; the note is
# the only cuttable part; the trailing structured fields stay whole after it.
HEAD="$STATE"
if [ -n "$KEY" ]; then HEAD="$HEAD [key=$KEY]"; fi
if [ -n "$WAIT" ]; then HEAD="$HEAD [wait=$WAIT]"; fi
HEAD="$HEAD: "
SUFFIX=
if [ -n "$UNTIL" ]; then SUFFIX="$SUFFIX until $UNTIL"; fi
if [ -n "$PR" ]; then SUFFIX="$SUFFIX pr=$PR"; fi

case "$STATUS_FILE" in
  */state/*) REF_DIR="${STATUS_FILE%/state/*}/data/status-refs" ;;
  *) REF_DIR="$STATUS_DIR/status-refs" ;;
esac

# The cap subtracts the stamp width it expects a writer to add afterwards; the
# stamp is inserted after the cut, exactly as the other capped writers stamp
# after fm_status_cap_note_var returns.
fm_status_cap_note_var "$HEAD" "$NOTE" "$SUFFIX" "$REF_DIR"
LINE=$FM_STATUS_CAP_LINE

EPOCH=$(date +%s) || die "the clock cannot be read"
case "$EPOCH" in
  ''|*[!0-9]*) die "the clock cannot be read" ;;
esac
# The capped line starts with the bare state, followed by either the colon
# (no head tags) or the first head tag; the stamp goes between them, so the
# structured head keeps its shape and only the note was weighed against the cap.
case "$LINE" in
  "$STATE:"* | "$STATE "*) LINE="$STATE [at=$EPOCH]${LINE#"$STATE"}" ;;
  *) die "internal error: the capped line lost its head: $LINE" ;;
esac

# The append is quiet on success, exactly like the plain append it replaces;
# a failure reports on stderr and exits nonzero so the caller's chained
# ledger record never runs after a failed append.
printf '%s\n' "$LINE" >> "$STATUS_FILE" || die "cannot append to $STATUS_FILE"