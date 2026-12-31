#!/usr/bin/env bash
# fm-task-inbox-lib.sh - the per-task steering inbox: durable records plus a
# constant doorbell.
#
# ONE owner of the steering-inbox contract: the record format, sequence
# allocation, the idempotent re-enqueue dedup, the handled/ acknowledgement,
# the self-describing doorbell line, and the watcher's re-ring ladder policy.
# bin/fm-send.sh writes and rings locally, the host-local remote steer leg
# (bin/fm-remote-secondmate-control.sh cmd_send) writes idempotently and rings
# on the remote host, bin/fm-watch.sh polls and re-rings, and the brief
# scaffold (bin/fm-brief.sh) tells the worker how to read and acknowledge;
# none of them restates the format.
#
# Design (captain-adopted, data/fm-send-reliability-reframe-s1/report.md): the
# payload moves to the filesystem, which is reliable; the backend endpoint carries
# only a short constant doorbell line. While the endpoint remains available, that
# line does not need to be reliable because ringing it again is free. A
# duplicated doorbell is a no-op by construction (the worker finds the inbox
# empty or already handled), and a swallowed doorbell is detected by the
# absence of the worker's acknowledgement and re-rung on a bounded schedule.
# A positively dead or missing endpoint bypasses that schedule without being
# submitted to, and its unhandled record surfaces through the ordinary stale wake
# into stuck-crewmate-recovery.
#
# Layout under <state-dir>:
#   <task>.inbox/NNN.msg       one durable steer, numeric sequence, atomic rename
#   <task>.inbox/handled/      the worker's `mv` here IS the acknowledgement
#   <task>.inbox/handled/receipts.log
#                              one receipt line per record bin/fm-task-inbox-ack.sh
#                              moved, written by that script rather than a model
#                              turn (fm_task_inbox_ack below)
#   <task>.inbox/.seq.lock     serializes sequence allocation across writers
#                              (the session and the away daemon)
#   <task>.inbox/.ring-state   watcher re-ring ladder: "<msg>\t<count>\t<epoch>"
#   <task>.inbox/.busy-state   consecutive busy deferrals: "<msg>\t<count>\t<since-epoch>"
#   <task>.inbox/.escalated    oldest-message name already surfaced as stale,
#                              so later polls suppress another escalation
#   <task>.inbox/.quiet-told   newest no-decision record already reported to
#                              firstmate because its session is closed
#   <task>.inbox/.wait-asked   the wait the watcher last asked the worker to name
#                              (ask_unnamed_wait in bin/fm-watch.sh)
#   <task>.inbox/.retry-ring   name of a fire-and-forget record still owed its
#                              one retry ring (fm_task_inbox_mark_retry)
#
# Record format (fm_task_inbox_write / fm_task_inbox_body):
#   schema=fm-task-inbox.v1
#   at=<utc timestamp>
#   body-terminator=1          present on records written with a synthetic final newline
#   delivery=fire-and-forget   present only when the re-ring ladder must ignore it
#                              (it still gets one retry ring; see below)
#   delivery=no-decision       present only for quiet notes recorded without a
#                              doorbell; presented batched on the next
#                              natural drain, or rung once it is overdue
#   --
#   <exact message text; newlines are legal; a marked secondmate request keeps
#    its from-firstmate marker and corr token verbatim in this body>
#
# Sequence numbers are never reused within a task: allocation scans both the
# inbox root and handled/, so a message is processed at most once per worker
# lifetime even if every doorbell is duplicated. Concurrent writers serialize
# on .seq.lock; the worst racing outcome is ordering, never loss.
#
# Re-ring ladder (fm_task_inbox_due_action): an unhandled message older than
# FM_TASK_INBOX_GRACE_SECS is due one delivery attempt per grace period; an
# attempt may ring or be skipped to protect another draft in a proven pending
# composer; an unsubmitted copy of this doorbell is retried. After
# FM_TASK_INBOX_RING_MAX attempts without an acknowledgement it escalates. The
# caller owns the busy and recovery-grade endpoint checks: due actions deferred
# by the caller's delivery guard consume a separate durable consecutive-poll budget,
# FM_TASK_INBOX_BUSY_MAX. At that bound the same escalation path surfaces a
# stuck-busy reason without submission. With config/task-inbox-busy-bound present,
# the watcher instead waits for BUSY_TURN_MAX_SECS since the first consecutive
# busy-deferred due check; the reason includes elapsed seconds and deferral count.
# An allowed due check or acknowledgement resets both the count and start time.
# Legacy two-field busy records start their time bound on the next busy check.
# fm-busy-lib.sh owns the backend-specific delivery guard.
# Fire-and-forget retries remain outside escalation. A positively
# dead or missing endpoint skips delivery and the ladder and escalates directly.
# This library owns the schedule, durable budgets, and escalation marker.
# If delivery-attempt or busy-deferral bookkeeping fails while the record remains unhandled,
# the caller surfaces that failure instead of retrying silently; a concurrently
# removed inbox is a quiet no-op. Escalation deliberately queues the wake before
# writing the deduplication marker: normal polls surface a message once, while a
# crash or marker failure may produce a rare duplicate rather than silently lose
# a wake.
#
# Queued agy doorbell (fm_task_inbox_agy_look): text typed into a busy agy pane
# waits in agy's own queue and may never be read. The watcher takes two looks at
# such a pane, at least FM_TASK_INBOX_GRACE_SECS apart. A look counts only while
# agy's queued-messages line shows, a message is unread, and the last 40 rows
# are the same as in the look before; only the braille spinner glyphs and
# trailing blanks are left out of that comparison. inbox_agy_queued_check in
# bin/fm-watch.sh then proves that nothing is running, and once per message
# interrupts and sends one Enter; a failure goes to firstmate.
#
# Retry ring (fm_task_inbox_mark_retry): only while config/wait-no-turns is
# present, or when a busy agy pane put the ring off. A fire-and-forget record never enters the ladder, but when
# fm-send's ring at enqueue did not land
# (fm_task_inbox_ring returned 1 or 2) it marks the record, and one grace later
# the due action is `retry`: once the worker has no open decision of its own,
# the watcher rings once more and spends the mark
# whatever the result, so the record never rings a third time and never
# escalates. A waiting worker does not poll its inbox (bin/fm-brief.sh), so
# without this retry the record could sit unread until a checkpoint. A pending ordinary record's
# ladder rings the same inbox, so the retry waits behind it, and an
# acknowledged record drops its mark. The remote steer leg has no watcher
# ladder and owes no retry.
#
# Overdue quiet notes: a home with no wakes (an idle session, or one whose
# dispatcher owns the queue) may never drain, so once a no-decision record is
# older than FM_TASK_INBOX_QUIET_MAX_SECS and no ordinary record is pending, it
# enters the ladder above and is rung like any other message. A busy session is
# left alone, since it is rung as soon as it is idle. A quiet note never opens
# a session stopped on purpose (bin/fm-idle-exit.sh): the watcher tells its own
# firstmate once per note instead (fm_task_inbox_record_quiet_told), and the
# note is presented when that session next opens. A remote mate's notes have no
# watcher ladder and still wait for its next drain.
#
# Inbox names containing bytes outside printable ASCII are unsupported. The
# doorbell refuses them rather than sending terminal control bytes to a pane.
#
# fm_task_inbox_ring requires bin/fm-backend.sh's dispatch (sourced below) and
# bin/fm-busy-lib.sh's classifier (sourced on first use); the other helpers are
# dependency-light. Sourced by bin/fm-send.sh, bin/fm-watch.sh, and tests. No
# side effects on source beyond its sourced libraries.
#
# Tunables (env):
#   FM_TASK_INBOX_GRACE_SECS   default 90; delivery-attempt grace and spacing
#   FM_TASK_INBOX_RING_MAX     default 3; delivery attempts before escalation
#   FM_TASK_INBOX_BUSY_MAX     default 2; consecutive busy-deferred due polls before escalation
#   FM_TASK_INBOX_QUIET_MAX_SECS  default 1800; how long a no-decision note may wait unread

_FM_TASK_INBOX_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Both dependencies are canonical lint roots in their own right. Keep them as
# analysis boundaries here so ShellCheck's external-source traversal does not
# recursively duplicate the full backend graph for every inbox consumer.
# shellcheck source=/dev/null
. "$_FM_TASK_INBOX_LIB_DIR/fm-wake-lib.sh"
# shellcheck source=/dev/null
. "$_FM_TASK_INBOX_LIB_DIR/fm-backend.sh"

FM_TASK_INBOX_SCHEMA='fm-task-inbox.v1'
FM_TASK_INBOX_GRACE_DEFAULT=90
FM_TASK_INBOX_RING_MAX_DEFAULT=3
FM_TASK_INBOX_BUSY_MAX_DEFAULT=2
FM_TASK_INBOX_LOCK_WAIT_DEFAULT=5
FM_TASK_INBOX_QUIET_MAX_DEFAULT=1800
FM_TASK_INBOX_DOORBELL_HEAD=': Firstmate instruction waiting:'

fm_task_inbox_grace_secs() {
  local g=${FM_TASK_INBOX_GRACE_SECS:-$FM_TASK_INBOX_GRACE_DEFAULT}
  case "$g" in ''|*[!0-9]*) g=$FM_TASK_INBOX_GRACE_DEFAULT ;; esac
  printf '%s' "$g"
}

fm_task_inbox_quiet_max_secs() {
  local q=${FM_TASK_INBOX_QUIET_MAX_SECS:-$FM_TASK_INBOX_QUIET_MAX_DEFAULT}
  case "$q" in ''|*[!0-9]*) q=$FM_TASK_INBOX_QUIET_MAX_DEFAULT ;; esac
  printf '%s' "$q"
}

fm_task_inbox_ring_max() {
  local m=${FM_TASK_INBOX_RING_MAX:-$FM_TASK_INBOX_RING_MAX_DEFAULT}
  case "$m" in ''|*[!0-9]*) m=$FM_TASK_INBOX_RING_MAX_DEFAULT ;; esac
  printf '%s' "$m"
}

fm_task_inbox_busy_max() {
  local m=${FM_TASK_INBOX_BUSY_MAX:-$FM_TASK_INBOX_BUSY_MAX_DEFAULT}
  case "$m" in ''|*[!0-9]*) m=$FM_TASK_INBOX_BUSY_MAX_DEFAULT ;; esac
  # Check the length before numeric comparison so oversized input cannot overflow.
  if [ "${#m}" -gt 9 ] || [ "$m" -eq 0 ]; then
    m=$FM_TASK_INBOX_BUSY_MAX_DEFAULT
  fi
  printf '%s' "$m"
}

# Persist before returning "<count> <since-epoch>", so a fresh watcher continues
# the same bounded wait. A removed or acknowledged record is a quiet no-op.
fm_task_inbox_record_busy() {  # <state-dir> <task-id> <record-path>
  local dir base previous count since now
  dir=$(fm_task_inbox_dir "$1" "$2")
  base=${3##*/}
  { IFS=$(printf '\t') read -r previous count since < "$dir/.busy-state"; } 2>/dev/null || true
  [ "${previous:-}" = "$base" ] || { count=0; since=; }
  case "${count:-}" in ''|*[!0-9]*) count=0; since= ;; esac
  [ -f "$3" ] || { printf '0 0'; return 0; }
  now=$(date +%s)
  case "${since:-}" in ''|*[!0-9]*) since=$now ;; esac
  if [ "${#since}" -gt 10 ] || [ "$since" -eq 0 ] || [ "$since" -gt "$now" ]; then
    since=$now
  fi
  since=$((10#$since))
  count=$((count + 1))
  if ! { printf '%s\t%s\t%s\n' "$base" "$count" "$since" > "$dir/.busy-state"; } 2>/dev/null; then
    [ -f "$3" ] || { printf '0 0'; return 0; }
    return 1
  fi
  printf '%s %s' "$count" "$since"
}

fm_task_inbox_clear_busy() {  # <state-dir> <task-id>
  local dir
  dir=$(fm_task_inbox_dir "$1" "$2")
  rm -f "$dir/.busy-state" 2>/dev/null
}

fm_task_inbox_dir() {  # <state-dir> <task-id>
  printf '%s/%s.inbox' "$1" "$2"
}

# Serializes a local inbox enqueue with parking the same task.
fm_task_inbox_delivery_lock_path() {  # <state-dir> <task-id>
  printf '%s/.%s.inbox-delivery.lock' "$1" "$2"
}

fm_task_inbox_handled_dir() {  # <state-dir> <task-id>
  printf '%s/%s.inbox/handled' "$1" "$2"
}

# Acknowledge records by moving each into handled/ and writing its receipt line,
# "received [at=<epoch>]: <NNN.msg> handled", to handled/receipts.log. The script
# writes the receipt, so a worker spends no turn and no status line on one. The
# receipt deliberately stays out of the task's status file: there every line is
# either a supervisor wake or a change to the worker's recorded state, and a
# receipt is neither. A record already in handled/ is a quiet success with no
# second receipt. Returns 0 when every name was acknowledged, 1 when any name
# was not a record of this inbox or could not be moved.
fm_task_inbox_ack() {  # <inbox-dir> <NNN.msg>...
  local dir=$1 name handled rc=0
  shift
  handled="$dir/handled"
  [ -d "$dir" ] && [ ! -L "$dir" ] || { echo "error: not a steering inbox: $dir" >&2; return 1; }
  mkdir -p "$handled" 2>/dev/null || { echo "error: cannot create $handled" >&2; return 1; }
  for name in "$@"; do
    name=${name##*/}
    if ! fm_task_inbox_seq_of "$name" >/dev/null; then
      echo "error: not a steering record name: $name" >&2
      rc=1
      continue
    fi
    if [ ! -f "$dir/$name" ] || [ -L "$dir/$name" ]; then
      [ -f "$handled/$name" ] && continue
      echo "error: no such steering record: $dir/$name" >&2
      rc=1
      continue
    fi
    if ! mv -- "$dir/$name" "$handled/$name"; then
      rc=1
      continue
    fi
    printf 'received [at=%s]: %s handled\n' "$(date +%s)" "$name" >> "$handled/receipts.log" \
      || echo "warning: $name acknowledged but its receipt was not written" >&2
  done
  return "$rc"
}

# Numeric sequence of one record basename, or fail for a non-record name.
fm_task_inbox_seq_of() {  # <basename>
  local n=${1%.msg}
  [ "$n" != "$1" ] || return 1
  case "$n" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s' "$((10#$n))"
}

# Next unused sequence, scanning the inbox root AND handled/ so an
# acknowledged sequence is never reissued. Caller must hold .seq.lock.
fm_task_inbox_next_seq() {  # <inbox-dir>
  local dir=$1 max=0 d f n
  for d in "$dir" "$dir/handled"; do
    for f in "$d"/*.msg; do
      [ -e "$f" ] || continue
      n=$(fm_task_inbox_seq_of "${f##*/}") || continue
      [ "$n" -le "$max" ] || max=$n
    done
  done
  printf '%03d' "$((max + 1))"
}

fm_task_inbox_lock_acquire() {  # <lock-path>
  local lock=$1 wait=${FM_TASK_INBOX_LOCK_WAIT_SECS:-$FM_TASK_INBOX_LOCK_WAIT_DEFAULT}
  local deadline probe
  case "$wait" in ''|*[!0-9]*) wait=$FM_TASK_INBOX_LOCK_WAIT_DEFAULT ;; esac
  probe=$(mktemp "${lock%/*}/.lock-probe.XXXXXX") || return 1
  rm -f "$probe" || return 1
  if [ ! -e "$lock" ] && [ ! -L "$lock" ]; then
    fm_lock_try_create "$lock" && return 0
  fi
  deadline=$(( $(date +%s) + wait ))
  while ! fm_lock_try_acquire "$lock"; do
    [ "$(date +%s)" -lt "$deadline" ] || return 1
    sleep 0.1
  done
}

# Write one record into the next sequence slot: temp-write, then atomic
# rename. Prints the record path. Caller must hold .seq.lock.
_fm_task_inbox_write_record_locked() {  # <inbox-dir> <text> [delivery-mode]
  local dir=$1 text=$2 delivery_mode=${3:-} seq tmp rec status=0
  seq=$(fm_task_inbox_next_seq "$dir")
  rec="$dir/$seq.msg"
  tmp=$(mktemp "$dir/.staging.XXXXXX") || return 1
  {
    printf 'schema=%s\n' "$FM_TASK_INBOX_SCHEMA"
    printf 'at=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    case "$text" in
      *$'\n') : ;;
      *) printf 'body-terminator=1\n' ;;
    esac
    case "$delivery_mode" in
      fire-and-forget) printf 'delivery=fire-and-forget\n' ;;
      no-decision) printf 'delivery=no-decision\n' ;;
    esac
    printf -- '--\n'
    case "$text" in
      *$'\n') printf '%s' "$text" ;;
      *) printf '%s\n' "$text" ;;
    esac
  } > "$tmp" && mv "$tmp" "$rec" || status=1
  [ "$status" -eq 0 ] || { rm -f "$tmp"; return 1; }
  printf '%s' "$rec"
}

# Durably enqueue one steer: temp-write, then atomic rename into the next
# sequence slot. Prints the record path. Fails without a partial record.
fm_task_inbox_write() {  # <state-dir> <task-id> <text> [delivery-mode]
  local state=$1 task=$2 text=$3 delivery_mode=${4:-} dir lock rec status=0
  dir=$(fm_task_inbox_dir "$state" "$task")
  mkdir -p "$dir/handled" || return 1
  lock="$dir/.seq.lock"
  fm_task_inbox_lock_acquire "$lock" || return 1
  rec=$(_fm_task_inbox_write_record_locked "$dir" "$text" "$delivery_mode") || status=1
  fm_lock_release "$lock"
  [ "$status" -eq 0 ] || return 1
  printf '%s' "$rec"
}

# Durably enqueue one instruction unless an unhandled record already holds the
# same words. Unlike fm_task_inbox_write_idempotent below, an acknowledged one
# does not count: the same instruction given again later is a new instruction.
# Prints the record path.
fm_task_inbox_write_unless_open() {  # <state-dir> <task-id> <text>
  local dir lock f rec='' status=0
  dir=$(fm_task_inbox_dir "$1" "$2")
  mkdir -p "$dir/handled" || return 1
  lock="$dir/.seq.lock"
  fm_task_inbox_lock_acquire "$lock" || return 1
  for f in "$dir"/*.msg; do
    [ -f "$f" ] || continue
    [ "$(fm_task_inbox_body "$f" 2>/dev/null)" != "$3" ] || { rec=$f; break; }
  done
  [ -n "$rec" ] || rec=$(_fm_task_inbox_write_record_locked "$dir" "$3") || status=1
  fm_lock_release "$lock"
  [ "$status" -eq 0 ] || return 1
  printf '%s' "$rec"
}

# Durably enqueue one steer at most once: when a record with the exact same
# body and delivery mode already exists, unhandled or acknowledged in handled/,
# no new record is written and the existing record's path is printed instead.
# This is the enqueue primitive for a transport that can fail with completion
# unknown (the remote steer leg over ssh): the caller's safe recovery is to run
# the same enqueue again, and this dedup is what makes the re-run land on the
# same record instead of a duplicate the worker would act on twice. Two
# distinct logical requests never collapse in practice because a marked
# secondmate request embeds a per-request correlation token in its body. The
# local plane keeps plain fm_task_inbox_write: its outcome is synchronous, so
# a repeated identical local steer is a deliberate new instruction.
fm_task_inbox_write_idempotent() {  # <state-dir> <task-id> <text> [delivery-mode]
  local state=$1 task=$2 text=$3 delivery_mode=${4:-} dir lock want have f rec='' status=0
  local first_line=${3%%$'\n'*} scan_dir want_mode have_mode
  dir=$(fm_task_inbox_dir "$state" "$task")
  mkdir -p "$dir/handled" || return 1
  lock="$dir/.seq.lock"
  fm_task_inbox_lock_acquire "$lock" || return 1
  if want=$(mktemp "$dir/.dedup.XXXXXX") && have=$(mktemp "$dir/.dedup.XXXXXX"); then
    if printf '%s' "$text" > "$want"; then
      # One grep per directory replaces per-record parsing of unrelated history.
      # Header/other-line hits are harmless: mode and exact body still decide.
      # Empty bodies also match the separator, including empty legacy records.
      [ -n "$text" ] || first_line=--
      while IFS= read -r -d '' f; do
        if [ ! -e "$f" ]; then
          case "$f" in
            "$dir"/*.msg)
              f="$dir/handled/${f##*/}"
              [ -e "$f" ] || continue
              ;;
            *) continue ;;
          esac
        fi
        want_mode=${delivery_mode:-ordinary}
        have_mode=$(fm_task_inbox_delivery_mode "$f")
        [ "$have_mode" = "$want_mode" ] || continue
        if ! fm_task_inbox_body "$f" > "$have" 2>/dev/null; then
          case "$f" in
            "$dir"/*.msg)
              f="$dir/handled/${f##*/}"
              fm_task_inbox_body "$f" > "$have" 2>/dev/null || continue
              ;;
            *) continue ;;
          esac
        fi
        cmp -s "$want" "$have" || continue
        [ ! -e "$dir/handled/${f##*/}" ] || f="$dir/handled/${f##*/}"
        rec=$f
        break
      done < <(
        # Expand handled/ only AFTER scanning pending records: an acknowledgement
        # racing grep must remain visible even if its original path disappeared.
        for scan_dir in "$dir" "$dir/handled"; do
          # A read/argument-limit error must not turn an exact retry into a new
          # request. Fall back to the original scan only on error, not no-match.
          LC_ALL=C grep -lFx --null -- "$first_line" "$scan_dir"/*.msg 2>/dev/null || {
            [ "$?" -eq 1 ] || printf '%s\0' "$scan_dir"/*.msg
          }
        done
      )
    else
      status=1
    fi
    rm -f "$want" "$have"
  else
    rm -f "${want:-}" 2>/dev/null || true
    status=1
  fi
  if [ "$status" -eq 0 ] && [ -z "$rec" ]; then
    rec=$(_fm_task_inbox_write_record_locked "$dir" "$text" "$delivery_mode") || status=1
  fi
  fm_lock_release "$lock"
  [ "$status" -eq 0 ] || return 1
  printf '%s' "$rec"
}

# The exact enqueued text back out of a record.
fm_task_inbox_body() {  # <record-path>
  local meta body_offset synthetic total count
  [ -f "$1" ] || return 1
  meta=$(LC_ALL=C awk '
    $0 == "body-terminator=1" { synthetic=1 }
    { bytes += length($0) + 1 }
    $0 == "--" { printf "%d\t%d\n", bytes, synthetic; exit }
  ' "$1") || return 1
  IFS=$(printf '\t') read -r body_offset synthetic <<EOF
$meta
EOF
  case "$body_offset" in ''|*[!0-9]*) return 1 ;; esac
  total=$(wc -c < "$1") || return 1
  count=$((total - body_offset))
  if [ "$synthetic" = 1 ]; then
    [ "$count" -gt 0 ] || return 1
    count=$((count - 1))
  fi
  dd if="$1" bs=1 skip="$body_offset" count="$count" 2>/dev/null
}

# The constant self-describing doorbell line for the inbox containing a record.
# It names the inbox by the literal "$FM_TASK_INBOX", which bin/fm-spawn.sh
# exports into every launch as the inbox's absolute path, so the worker can
# resolve it from its own environment even after losing its brief context.
# The short `<task>.inbox` name follows as the fallback for a worker launched
# before that export, whose brief carries the full path (bin/fm-dod-lib.sh
# role contract, bin/fm-brief.sh inbox section). No absolute path is printed,
# so the line's length never grows with the home's depth: a long line wraps
# past what a harness composer read can prove, and a Herdr submit then reports
# it did not reach the pane on every re-ring. The leading `: ` is the POSIX
# shell no-op, so the same line typed into a pane whose agent has exited (a
# bare shell) runs nothing; see the dead-pane note in the header. A
# non-printable inbox name fails without output so terminal controls never
# reach the pane's line discipline.
fm_task_inbox_doorbell_line() {  # <record-path>
  local dir=${1%/*} abs name quoted LC_ALL=C
  abs=$(cd "$dir" 2>/dev/null && pwd) || abs=$dir
  abs=${abs%/handled}
  name=${abs##*/}
  case "$name" in
    ''|*[![:print:]]*) return 1 ;;
  esac
  quoted=$(printf '%s' "$name" | sed "s/'/'\\\\''/g")
  printf "%s list \"\$FM_TASK_INBOX\"/*.msg in your '%s' steering inbox, read and act on each in numeric order, then mv each into its handled/." \
    "$FM_TASK_INBOX_DOORBELL_HEAD" "$quoted"
}

# Ring the doorbell, best-effort: one endpoint-liveness pre-check, one advisory
# composer pre-check, then the backend's submit machinery with a minimal retry
# budget, verdict discarded.
# Returns 0 rang, 1 skipped because the composer PROVENLY holds pending text
# and recovery did not proceed (the watcher re-rings later), 2 the backend
# send failed, 3 skipped because the endpoint is positively dead or missing
# (nothing typed; recovery owns the record). No return value is delivery
# proof; the acknowledgement move is the only delivery signal.
# Returns 4, with nothing typed, for a busy agy pane: agy queues text typed
# while it is busy, and the queued line can stay unread for good. The record
# waits for the watcher's ring once the pane is idle. Two cases are still typed:
# a mate parked in its turn-end wait (fm_task_inbox_agy_parked), which reads busy
# for the whole wait and would otherwise never be rung, and a caller that sets
# FM_TASK_INBOX_RING_BUSY=1 because no watcher there rings again.
# The skip is deliberately narrow: only an exact `pending` verdict can defer,
# because there our Enter could submit someone's real half-typed content.
# `pending-unproven` and `unknown` still ring - the worst outcome is a garbled
# CONSTANT line the worker recovers semantically, while skipping on ambiguous
# verdicts would starve a harness whose idle screen the classifier cannot
# positively identify (that classifier is advisory here by design).
# Recovering an unsubmitted doorbell keeps it from blocking every later ring.
# fm_task_inbox_composer_holds decides whether the pending input is that
# doorbell, including the Herdr Claude fallback. The pending path rereads the
# composer before a single Enter retry. "Busy" there needs a native busy verdict
# that the recorded task's shared classifier does not overrule
# (fm_task_inbox_ring_busy).
fm_task_inbox_ring() {  # <backend> <target> <record-path> [expected-label]
  local backend=$1 target=$2 rec=$3 label=${4:-} line cstate verdict
  case "$(fm_backend_agent_state "$backend" "$target" 2>/dev/null || true)" in
    dead|missing) return 3 ;;
  esac
  if ! line=$(fm_task_inbox_doorbell_line "$rec"); then
    return 2
  fi
  [ "${FM_TASK_INBOX_RING_BUSY:-0}" = 1 ] \
    || ! fm_task_inbox_agy_busy "$backend" "$target" "$rec" "$label" || return 4
  cstate=$(fm_backend_composer_state "$backend" "$target" "$label" 2>/dev/null) || cstate=unknown
  case "$cstate" in
    pending)
      fm_task_inbox_composer_holds "$backend" "$target" "$line" "$label" \
        && ! fm_task_inbox_ring_busy "$backend" "$target" "$rec" "$label" \
        || return 1
      fm_backend_send_key "$backend" "$target" Enter "$label" >/dev/null 2>&1 || return 2
      sleep 0.3
      fm_task_inbox_composer_holds "$backend" "$target" "$line" "$label" || return 0
      fm_backend_send_key "$backend" "$target" Enter "$label" >/dev/null 2>&1 || return 2
      return 0
      ;;
  esac
  # Accepted residual race: terminal input and Enter are separate delivery
  # steps, so an agent exiting after the liveness check could leave a bare
  # shell only a suffix; the `: ` prefix protects complete lines only. Do not
  # add process-bound atomic delivery here unless an incident reopens this.
  if ! verdict=$(fm_backend_send_text_submit "$backend" "$target" "$line" 2 0.4 0.3 "$label" 2>/dev/null); then
    return 2
  fi
  # The verdict is read only to report a failed keystroke; every other value
  # (empty, pending, unknown, ...) is deliberately ignored, never proof.
  [ "$verdict" != send-failed ] || return 2
  return 0
}

# Whether the ring's target is busy: the backend's native verdict is busy and,
# when the record's task has metadata, fm-busy-lib.sh's classifier agrees. A
# native read that is not busy never defers, so a stale recorded busy (a manual
# interrupt fires no Stop hook) cannot strand our doorbell. A native busy alone
# does not defer either: a Herdr `working` left over a Claude pane whose hooks
# report idle would keep skipping our doorbell while the watcher's guard calls
# the pane idle and spends the ladder toward a false escalation. The classifier
# gets the same 40-line tail the watcher passes, so its launch-prompt and
# launch-auth checks apply here too. Without metadata the native verdict stands.
fm_task_inbox_ring_busy() {  # <backend> <target> <record-path> [expected-label]
  local dir=${3%/*} state task harness tail40
  [ "$(fm_backend_busy_state "$1" "$2" 2>/dev/null)" = busy ] || return 1
  dir=${dir%/handled}
  task=${dir##*/}
  task=${task%.inbox}
  state=${dir%/*}
  [ -n "$task" ] && [ -f "$state/$task.meta" ] || return 0
  if ! declare -F fm_busy_is_busy >/dev/null; then
    # shellcheck source=/dev/null
    . "$_FM_TASK_INBOX_LIB_DIR/fm-busy-lib.sh" || return 0
  fi
  harness=$(fm_meta_get "$state/$task.meta" harness)
  tail40=$(fm_backend_capture "$1" "$2" 40 "${4:-}" 2>/dev/null) || tail40=
  fm_busy_is_busy "$1" "$2" "$harness" "$task" "$state" "$tail40" 2>/dev/null
}

# Whether the record's task is an agy session at work: busy by the shared
# classifier, and not a mate that is only parked between turns.
fm_task_inbox_agy_busy() {  # <backend> <target> <record-path> [expected-label]
  local dir=${3%/*} state task meta tail40
  dir=${dir%/handled}
  task=${dir##*/}
  task=${task%.inbox}
  state=${dir%/*}
  meta="$state/$task.meta"
  [ -n "$task" ] && [ -f "$meta" ] && [ "$(fm_meta_get "$meta" harness)" = agy ] || return 1
  ! fm_task_inbox_agy_parked "$meta" || return 1
  if ! declare -F fm_busy_classify >/dev/null; then
    # shellcheck source=/dev/null
    . "$_FM_TASK_INBOX_LIB_DIR/fm-busy-lib.sh" || return 1
  fi
  tail40=$(fm_backend_capture "$1" "$2" 40 "${4:-}" 2>/dev/null) || tail40=
  case "$(fm_busy_classify "$1" "$2" agy "$task" "$state" "$tail40" 2>/dev/null)" in
    busy\ *) return 0 ;;
  esac
  return 1
}

# Whether an agy mate is parked in its turn-end wait: the claim that
# bin/fm-turnend-guard-agy.sh writes in the mate's home names a live hook. The
# mate is doing nothing then, though its pane shows the busy footer.
fm_task_inbox_agy_parked() {  # <meta>
  local home owner
  [ "$(fm_meta_get "$1" kind)" = secondmate ] || return 1
  [ -z "$(fm_meta_get "$1" remote_host)" ] || return 1
  home=$(fm_meta_get "$1" home)
  [ -n "$home" ] || return 1
  owner=$(cat "$home/state/.agy-park-owner" 2>/dev/null) || return 1
  owner=${owner%%:*}
  case "$owner" in ''|*[!0-9]*) return 1 ;; esac
  case "$(ps -o args= -p "$owner" 2>/dev/null)" in *fm-turnend-guard-agy*) return 0 ;; esac
  return 1
}

# Whether the composer holds the doorbell described by <line> and nothing else.
# With FM_TASK_INBOX_COMPOSER_REPEATS=1 the same line several times over counts
# too: agy gives back every doorbell queued behind one turn together.
fm_task_inbox_composer_holds() (  # <backend> <target> <line> [expected-label]
  local cap held want input head identity
  local blank_row=$'[^[:space:]][[:space:]]*\n[[:space:]]*\n[[:space:]]*[^[:space:]]'
  fm_backend_source "$1" || return 1
  cap=$(fm_backend_capture "$1" "$2" "$FM_COMPOSER_CAPTURE_LINES" "${4:-}" 2>/dev/null) || return 1
  fm_composer_extract_selected_content styled=0 "$cap" held || return 1
  [ -n "$held" ] || return 1
  held=$(printf '%s' "$held" | tr -d '[:space:]')
  want=$(printf '%s' "$3" | tr -d '[:space:]')
  [ -n "$want" ] || return 1
  [ "$held" != "$want" ] || return 0
  [ "${FM_TASK_INBOX_COMPOSER_REPEATS:-0}" != 1 ] || [ -n "${held//"$want"/}" ] || return 0
  [ "$1" = herdr ] || return 1
  input=$(fm_composer_selected_claude_input "$cap") || return 1
  fm_composer_normalize_spaces_var input
  [[ ! ${input#*❯} =~ $blank_row ]] || return 1
  input=$(printf '%s' "$input" | tr -d '[:space:]')
  input=${input#❯}
  head=${FM_TASK_INBOX_DOORBELL_HEAD//[[:space:]]/}
  [[ $input != "$want" && $input == "$head"* && $want == "$input"* ]] || return 1
  identity=$(fm_backend_herdr_composer_identity "$2" 2>/dev/null) || return 1
  [ "${identity%%$'\t'*}" = claude ]
)

fm_task_inbox_delivery_mode() {  # <record-path>
  local rec=$1 mode
  if [ ! -f "$rec" ]; then
    rec="${rec%/*}/handled/${rec##*/}"
    [ -f "$rec" ] || { printf 'ordinary\n'; return 0; }
  fi
  mode=$(awk '
    $0 == "--" { exit }
    $0 == "delivery=fire-and-forget" { mode="fire-and-forget"; exit }
    $0 == "delivery=no-decision" { mode="no-decision"; exit }
    END { print (mode == "" ? "ordinary" : mode) }
  ' "$rec")
  printf '%s\n' "${mode:-ordinary}"
}

fm_task_inbox_is_fire_and_forget() {  # <record-path>
  [ "$(fm_task_inbox_delivery_mode "$1")" = fire-and-forget ]
}

fm_task_inbox_is_no_decision() {  # <record-path>
  [ "$(fm_task_inbox_delivery_mode "$1")" = no-decision ]
}

# Succeed when the task's inbox holds at least one unhandled record that must
# wake the task (anything other than delivery=no-decision). Used by idle-exit
# so quiet notes never block parking or trigger a relaunch on their own.
fm_task_inbox_has_waking_pending() {  # <state-dir> <task-id>
  local dir f
  dir=$(fm_task_inbox_dir "$1" "$2")
  for f in "$dir"/*.msg; do
    [ -e "$f" ] || continue
    fm_task_inbox_seq_of "${f##*/}" >/dev/null || continue
    fm_task_inbox_is_no_decision "$f" && continue
    return 0
  done
  return 1
}

# Oldest unread message that is owed a doorbell, of any delivery mode that rings.
fm_task_inbox_oldest_waking() {  # <state-dir> <task-id>
  local dir f n best='' best_n=0
  dir=$(fm_task_inbox_dir "$1" "$2")
  for f in "$dir"/*.msg; do
    [ -e "$f" ] || continue
    n=$(fm_task_inbox_seq_of "${f##*/}") || continue
    fm_task_inbox_is_no_decision "$f" && continue
    if [ -z "$best" ] || [ "$n" -lt "$best_n" ]; then best=$f; best_n=$n; fi
  done
  [ -n "$best" ] || return 1
  printf '%s' "$best"
}

# One look at an agy pane for the oldest unread message (header "Queued agy
# doorbell"). Prints `none`, `first <epoch>` for a new or changed screen, `same
# <epoch>` while the unchanged screen is younger than the grace, or `due
# <epoch>`; <epoch> is when this screen was first seen. A message already
# recovered once always reads `none`.
fm_task_inbox_agy_look() {  # <state-dir> <task-id> <record-path> <tail40>
  local dir base sum now prev since old
  dir=$(fm_task_inbox_dir "$1" "$2")
  base=${3##*/}
  prev='' since='' old=''
  { IFS=$(printf '\t') read -r prev since old < "$dir/.agy-look"; } 2>/dev/null || true
  if [ "$prev" = "$base" ] && [ "$old" = tried ]; then printf 'none'; return 0; fi
  if ! printf '%s\n' "$4" | grep -v '^[[:space:]]*$' | tail -n 12 \
    | grep -q 'to edit queued messages'; then
    [ ! -e "$dir/.agy-look" ] || rm -f "$dir/.agy-look" 2>/dev/null || true
    printf 'none'
    return 0
  fi
  sum=$(printf '%s\n' "$4" \
    | LC_ALL=C sed -e $'s/\xe2[\xa0-\xa3][\x80-\xbf]//g' -e 's/[[:space:]]*$//' | cksum | tr ' \t' '--') || sum=
  # A screen that cannot be compared never counts as unchanged.
  case "$sum" in ''|*-0) printf 'none'; return 0 ;; esac
  now=$(date +%s)
  case "$since" in ''|*[!0-9]*) since=$now; old= ;; esac
  if [ "$prev" != "$base" ] || [ "$old" != "$sum" ] || [ "$since" -gt "$now" ]; then
    { printf '%s\t%s\t%s\n' "$base" "$now" "$sum" > "$dir/.agy-look"; } 2>/dev/null \
      || { printf 'none'; return 0; }
    printf 'first %s' "$now"
  elif [ "$((now - since))" -lt "$(fm_task_inbox_grace_secs)" ]; then
    printf 'same %s' "$since"
  else
    printf 'due %s' "$since"
  fi
}

# Spend a message's one recovery, before it is tried, so a crash cannot repeat it.
fm_task_inbox_agy_look_tried() {  # <state-dir> <task-id> <record-path>
  { printf '%s\t0\ttried\n' "${3##*/}" > "$(fm_task_inbox_dir "$1" "$2")/.agy-look"; } 2>/dev/null
}

# Present every pending delivery=no-decision record in <inbox-dir> in one
# batched STEERING NOTES section, in numeric sequence order, and move each
# presented record into handled/ so it is shown once. Prints nothing when none
# are pending. Ordinary and fire-and-forget records are left untouched.
fm_task_inbox_drain_no_decision() {  # <inbox-dir>
  local dir=$1 f n pairs='' seqs='' rec at body prepared
  local -a records=()
  [ -d "$dir" ] || return 0
  for f in "$dir"/*.msg; do
    [ -f "$f" ] || continue
    n=$(fm_task_inbox_seq_of "${f##*/}") || continue
    fm_task_inbox_is_no_decision "$f" || continue
    pairs="${pairs}${n}"$'\t'"${f}"$'\n'
  done
  [ -n "$pairs" ] || return 0
  seqs=$(printf '%s' "$pairs" | LC_ALL=C sort -t "$(printf '\t')" -k1,1n) || return 1
  while IFS=$(printf '\t') read -r n f; do
    [ -n "$f" ] || continue
    records+=("$f")
  done <<EOF
$seqs
EOF
  [ "${#records[@]}" -gt 0 ] || return 0
  prepared=$(mktemp "$dir/.quiet-drain.XXXXXX") || return 1
  if ! {
    printf 'STEERING NOTES (batched no-decision notes from your steering inbox; acknowledged on presentation, no reply required):\n'
    for rec in "${records[@]}"; do
      at=$(awk '$0 == "--" { exit } /^at=/ { sub(/^at=/, ""); print; exit }' "$rec" 2>/dev/null || true)
      body=$(fm_task_inbox_body "$rec") || continue
      printf -- '--- [%s%s] ---\n' "${rec##*/}" "${at:+ at=$at}"
      printf '%s' "$body"
      case "$body" in
        *$'\n') ;;
        *) printf '\n' ;;
      esac
    done
  } > "$prepared"; then
    rm -f -- "$prepared"
    return 1
  fi
  if ! command cat "$prepared"; then
    rm -f -- "$prepared"
    return 1
  fi
  rm -f -- "$prepared"
  mkdir -p "$dir/handled" || return 1
  for rec in "${records[@]}"; do
    [ -f "$rec" ] || continue
    mv -f -- "$rec" "$dir/handled/${rec##*/}" || return 1
  done
}

# Oldest escalation-tracked unhandled record, or fail when none is due. An
# overdue no-decision record counts only when nothing else is pending.
fm_task_inbox_oldest_unhandled() {  # <state-dir> <task-id>
  local dir best='' best_n=0 quiet='' quiet_n=0 f n
  dir=$(fm_task_inbox_dir "$1" "$2")
  for f in "$dir"/*.msg; do
    [ -e "$f" ] || continue
    fm_task_inbox_is_fire_and_forget "$f" && continue
    n=$(fm_task_inbox_seq_of "${f##*/}") || continue
    if fm_task_inbox_is_no_decision "$f"; then
      [ "$(fm_path_age "$f")" -ge "$(fm_task_inbox_quiet_max_secs)" ] || continue
      if [ -z "$quiet" ] || [ "$n" -lt "$quiet_n" ]; then
        quiet=$f
        quiet_n=$n
      fi
      continue
    fi
    if [ -z "$best" ] || [ "$n" -lt "$best_n" ]; then
      best=$f
      best_n=$n
    fi
  done
  best=${best:-$quiet}
  [ -n "$best" ] || return 1
  printf '%s' "$best"
}

# Overdue no-decision records not yet reported by fm_task_inbox_record_quiet_told,
# one path per line in numeric order.
fm_task_inbox_quiet_untold() {  # <state-dir> <task-id>
  local dir told f n
  dir=$(fm_task_inbox_dir "$1" "$2")
  told=$(fm_task_inbox_seq_of "$(cat "$dir/.quiet-told" 2>/dev/null)") || told=0
  for f in "$dir"/*.msg; do
    [ -f "$f" ] || continue
    n=$(fm_task_inbox_seq_of "${f##*/}") || continue
    [ "$n" -gt "$told" ] || continue
    fm_task_inbox_is_no_decision "$f" || continue
    [ "$(fm_path_age "$f")" -ge "$(fm_task_inbox_quiet_max_secs)" ] || continue
    printf '%s\t%s\n' "$n" "$f"
  done | LC_ALL=C sort -n | cut -f2-
}

# Written after the wake is queued, like the escalation marker below.
fm_task_inbox_record_quiet_told() {  # <state-dir> <task-id> <record-path>
  { printf '%s\n' "${3##*/}" > "$(fm_task_inbox_dir "$1" "$2")/.quiet-told"; } 2>/dev/null
}

# Owe a fire-and-forget record its one retry ring (see the header). A newer
# mark replaces an older one: a ring names the whole inbox, not one record.
# "busy" marks a ring put off by a busy agy pane, owed whatever the settings.
fm_task_inbox_mark_retry() {  # <state-dir> <task-id> <record-path> [busy]
  local dir
  dir=$(fm_task_inbox_dir "$1" "$2")
  { printf '%s%s\n' "${3##*/}" "${4:+ $4}" > "$dir/.retry-ring"; } 2>/dev/null
}

# Spend the retry mark after its ring, only while it still names that record:
# a newer mark written meanwhile is owed its own retry and survives. Fails only
# when the processed record's mark stays behind.
fm_task_inbox_clear_retry() {  # <state-dir> <task-id> <record-path>
  local dir
  dir=$(fm_task_inbox_dir "$1" "$2")
  case "$(cat "$dir/.retry-ring" 2>/dev/null)" in
    "${3##*/}"|"${3##*/} busy") ;;
    *) return 0 ;;
  esac
  rm -f "$dir/.retry-ring" 2>/dev/null
}

# The re-ring ladder decision for one task. Prints exactly one of:
#   quiet                     nothing due (healthy, within grace or spacing,
#                             or already escalated for the current oldest)
#   ring <record-path>        one doorbell re-ring is due
#   escalate <record-path> <count>   attempt budget spent; surface as stale
#   retry <record-path>       a fire-and-forget record's one retry ring is due
# An empty inbox also resets the ladder bookkeeping so the next message starts
# a fresh ladder.
fm_task_inbox_due_action() {  # <state-dir> <task-id>
  local dir oldest base now grace max ladder rec_base count last mark
  dir=$(fm_task_inbox_dir "$1" "$2")
  if ! oldest=$(fm_task_inbox_oldest_unhandled "$1" "$2"); then
    # Normally all absent; test first so an idle poll forks no rm per task.
    for mark in "$dir/.ring-state" "$dir/.escalated" "$dir/.busy-state" "$dir/.quiet-told"; do
      if [ -e "$mark" ] || [ -L "$mark" ]; then rm -f "$mark" 2>/dev/null || true; fi
    done
    # A queued doorbell may name a fire-and-forget record, which the ladder skips.
    if [ -e "$dir/.agy-look" ] && ! fm_task_inbox_oldest_waking "$1" "$2" >/dev/null; then
      rm -f "$dir/.agy-look" 2>/dev/null || true
    fi
    # The one retry ring exists only while config/wait-no-turns is present, or
    # for a ring a busy agy pane put off. Otherwise a mark is left untouched and
    # the inbox stays quiet.
    base=
    [ ! -e "$dir/.retry-ring" ] || base=$(cat "$dir/.retry-ring" 2>/dev/null || true)
    if [ "$base" != "${base% busy}" ] \
      || [ -e "${FM_CONFIG_OVERRIDE:-${FM_HOME:-}/config}/wait-no-turns" ]; then
      base=${base% busy}
      if ! fm_task_inbox_seq_of "$base" >/dev/null || [ ! -f "$dir/$base" ]; then
        rm -f "$dir/.retry-ring" 2>/dev/null || true
      elif [ "$(fm_path_age "$dir/.retry-ring")" -ge "$(fm_task_inbox_grace_secs)" ]; then
        printf 'retry %s' "$dir/$base"
        return 0
      fi
    fi
    printf 'quiet'
    return 0
  fi
  base=${oldest##*/}
  grace=$(fm_task_inbox_grace_secs)
  if [ "$(fm_path_age "$oldest")" -lt "$grace" ]; then
    printf 'quiet'
    return 0
  fi
  count=0
  last=0
  ladder=$(cat "$dir/.ring-state" 2>/dev/null || true)
  IFS=$(printf '\t') read -r rec_base count last <<EOF
$ladder
EOF
  if [ -n "$rec_base" ] && [ "$rec_base" != "$base" ]; then
    count=0
    last=0
  fi
  case "$count" in ''|*[!0-9]*) count=0 ;; esac
  case "$last" in ''|*[!0-9]*) last=0 ;; esac
  if [ "$(cat "$dir/.escalated" 2>/dev/null || true)" = "$base" ]; then
    printf 'quiet'
    return 0
  fi
  max=$(fm_task_inbox_ring_max)
  if [ "$count" -ge "$max" ]; then
    printf 'escalate %s %s' "$oldest" "$count"
    return 0
  fi
  now=$(date +%s)
  if [ "$((now - last))" -lt "$grace" ]; then
    printf 'quiet'
    return 0
  fi
  printf 'ring %s' "$oldest"
}

# Advance the ladder after a delivery attempt. A failed ring or a composer-
# protected skip still consumes budget so neither an unreadable pane nor a
# permanently blocked composer can retry silently forever. A positively dead or
# missing endpoint never enters the ladder: the watcher escalates it directly.
# A concurrently removed inbox is a successful no-op; otherwise failure means
# the caller must surface the unwritable ladder while the record remains
# unhandled.
fm_task_inbox_record_ring() {  # <state-dir> <task-id> <record-path>
  local dir base ladder rec_base count last
  dir=$(fm_task_inbox_dir "$1" "$2")
  base=${3##*/}
  count=0
  ladder=$(cat "$dir/.ring-state" 2>/dev/null || true)
  IFS=$(printf '\t') read -r rec_base count last <<EOF
$ladder
EOF
  [ "$rec_base" = "$base" ] || count=0
  case "$count" in ''|*[!0-9]*) count=0 ;; esac
  [ -d "$dir" ] || return 0
  if ! { printf '%s\t%s\t%s\n' "$base" "$((count + 1))" "$(date +%s)" > "$dir/.ring-state"; } 2>/dev/null; then
    [ -d "$dir" ] || return 0
    return 1
  fi
}

# Mark the current oldest as escalated after its stale wake is durably queued,
# suppressing another wake on later polls. Wake-before-marker ordering favors
# at-least-once recovery: a crash or marker failure can cause a rare duplicate;
# stuck-crewmate-recovery owns the message from here.
fm_task_inbox_record_escalated() {  # <state-dir> <task-id> <record-path>
  local dir
  dir=$(fm_task_inbox_dir "$1" "$2")
  [ -d "$dir" ] || return 0
  if ! { printf '%s\n' "${3##*/}" > "$dir/.escalated"; } 2>/dev/null; then
    [ -d "$dir" ] || return 0
    return 1
  fi
}
