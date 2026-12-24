# shellcheck shell=bash
# Shared per-line cap for agent-facing digest lines.
# Usage: . bin/fm-line-cap-lib.sh; fm_cap_line "<line>" [<max>]
#
# ONE OWNER for the bounded-line shape both digests use. The wake digest's
# OPEN DECISIONS section (bin/fm-wake-drain.sh) and the session-start digest's
# per-task status tails (bin/fm-session-start.sh) render the same kind of
# content - an agent-written status line, which AGENTS.md section 8 treats as a
# wake EVENT rather than current state - into a size-bounded view. An agent
# reading both must recognize one truncation marker, and the two caps must not
# drift apart, so the cut and its marker live here.
#
# Callers keep their own composite policy: fm-wake-drain.sh still owns the
# OPEN DECISIONS global byte cap and its "N more omitted" disclosure, and
# fm-session-start.sh still owns how many tail lines it prints per task. This
# file owns only the per-line cut.
#
# The cap counts characters, so a plain-ASCII line - what status lines are in
# practice - is bounded to the same number of bytes, and a multibyte character
# is never cut in half into an invalid sequence.
# Truncation stays recoverable because the session-start digest prints each
# task's full status log path, while every OPEN DECISIONS entry begins with the
# task id that identifies its durable state/<id>.status source.

FM_LINE_CAP_DEFAULT=220
FM_LINE_CAP_SUFFIX=' [truncated]'

# fm_cap_line_var <line> [<max>]: put <line> in FM_LINE_CAP_LINE, cut to <max>
# characters with FM_LINE_CAP_SUFFIX in place of the tail when it is longer. A
# line at or under the cap is kept unchanged, marker and all bytes intact.
# This is the rule itself. It assigns rather than prints so a caller that needs
# the value - the wake digest builds its section in a variable to weigh each
# item against a global budget - never pays a command substitution per item on
# a path that runs at the top of every wake-handling turn.
fm_cap_line_var() {
  local line=$1 max=${2:-$FM_LINE_CAP_DEFAULT} keep
  if [ "${#line}" -le "$max" ]; then
    FM_LINE_CAP_LINE=$line
    return 0
  fi
  keep=$((max - ${#FM_LINE_CAP_SUFFIX}))
  [ "$keep" -ge 0 ] || keep=0
  FM_LINE_CAP_LINE="${line:0:$keep}$FM_LINE_CAP_SUFFIX"
}

# fm_cap_line <line> [<max>]: the same cut, printed on stdout, for a caller that
# is streaming lines rather than accumulating them.
fm_cap_line() {
  fm_cap_line_var "$@"
  printf '%s\n' "$FM_LINE_CAP_LINE"
}

# --- written status-line cap --------------------------------------------------
# The cuts above bound how a digest RENDERS a line someone already wrote. This
# one bounds the line a firstmate command WRITES, so a parent's status log never
# carries a wall of text in the first place. A written status line is at most
# FM_STATUS_LINE_CAP_DEFAULT characters including the time stamp its writer adds
# afterwards (status_stamp_width in bin/fm-classify-lib.sh is reserved here, so
# that library must be sourced first). When the line would be longer, the full
# line goes to a detail file under <ref-dir>, named by a digest of its content so
# a retried write names the same file and keeps its retry deduplication, and the
# note is cut to fit with " [truncated] ref=<path>" naming that file.
# Only the note is cut: the head before it (verb and bracketed tags) and the
# suffix after it (a helper's trailing marker) stay byte-exact, because readers
# parse both. If the head and suffix alone leave no room, the line is kept
# whole rather than cutting a structural field. If the detail file cannot be
# written or its ref=<path> would leave no room within the cap, the note is cut
# with the plain digest marker instead, so the line is still bounded and never
# lost.
FM_STATUS_LINE_CAP_DEFAULT=300

# fm_status_cap_note_var <head> <note> <suffix> <ref-dir>: put the written line
# <head><note><suffix>, capped as above, in FM_STATUS_CAP_LINE.
# shellcheck disable=SC2034  # FM_STATUS_CAP_LINE is the result callers read
fm_status_cap_note_var() {
  local head=$1 note=$2 suffix=$3 refdir=$4 line max stampw digest ref marker ref_marker keep tmp
  line="$head$note$suffix"
  stampw=$(status_stamp_width 2>/dev/null) || stampw=0
  case "$stampw" in ''|*[!0-9]*) stampw=0 ;; esac
  max=$((FM_STATUS_LINE_CAP_DEFAULT - stampw))
  if [ "${#line}" -le "$max" ]; then
    FM_STATUS_CAP_LINE=$line
    return 0
  fi
  marker=$FM_LINE_CAP_SUFFIX
  if [ -n "$refdir" ]; then
    digest=$(printf '%s' "$line" | { sha256sum 2>/dev/null || shasum -a 256 2>/dev/null; } | awk '{print substr($1, 1, 16)}')
    if [ -n "$digest" ]; then
      ref="$refdir/$digest.txt"
      ref_marker="$FM_LINE_CAP_SUFFIX ref=$ref"
      keep=$((max - ${#head} - ${#suffix} - ${#ref_marker}))
      if [ "$keep" -ge 0 ] && mkdir -p "$refdir" 2>/dev/null; then
        if [ ! -f "$ref" ]; then
          tmp="$ref.tmp.$$"
          if printf '%s\n' "$line" > "$tmp" 2>/dev/null && mv -f "$tmp" "$ref" 2>/dev/null; then
            :
          else
            rm -f "$tmp" 2>/dev/null
            ref=
          fi
        fi
        [ -z "$ref" ] || marker=$ref_marker
      fi
    fi
  fi
  keep=$((max - ${#head} - ${#suffix} - ${#marker}))
  if [ "$keep" -lt 0 ]; then
    FM_STATUS_CAP_LINE=$line
    return 0
  fi
  FM_STATUS_CAP_LINE="$head${note:0:$keep}$marker$suffix"
}

# fm_status_cap_line_var <line> <ref-dir> [<suffix>]: the same cap for a whole
# status line, splitting its head at the first ": " so only the note after it
# can be cut. <line> excludes <suffix>, the structured trailing fields (pr=,
# mode=, report=), which stay byte-exact after the note.
fm_status_cap_line_var() {
  local line=$1 suffix=${3:-}
  case "$line" in
    *': '*) fm_status_cap_note_var "${line%%: *}: " "${line#*: }" "$suffix" "$2" ;;
    *) fm_status_cap_note_var '' "$line" "$suffix" "$2" ;;
  esac
}
