#!/usr/bin/env bash
# What a supervisor session waits on from the captain when its turn ends.
#
# A question asked only in chat is easy to miss, so in a home that publishes to
# Quarterdeck (docs/quarterdeck.md) the session says at the end of
# each turn what it waits on, or that it waits on nothing. Nothing here reads
# the session's words to guess whether it asked something.
#
# A question is an ordinary captain hold (bin/fm-captain-hold.sh hold), so the
# hold's item is the only one: answering it on the page reaches this home like
# any other captain answer, and `fm-captain-hold.sh answer` closes it when the
# answer came in chat.
#
# Usage:
#   fm-turn-wait.sh on <call>...
#       This turn ends waiting on these captain calls. Each must be open and
#       ready to ask (`fm-captain-hold.sh ready`), and is published again if the
#       page does not have it. The home's answer listener is registered if it
#       was not, so an idle home hears the answer too. A call is a task id in this home, or
#       <secondmate>/<task-id> for a question a local secondmate's own page
#       already carries, so relaying it never makes a second item.
#   fm-turn-wait.sh nothing
#       This turn ends waiting on nothing from the captain.
#   fm-turn-wait.sh check [--continued]
#       For turn-end hooks. Exit 0 lets the turn end and uses up its
#       declaration; exit 2 prints what to do, because nothing was declared.
#       --continued says the harness cannot be held again: never exit 2.
#       A turn it lets end first starts the home's answer listener if that is
#       down, so answers given meanwhile are collected. This is bounded, and a
#       listener that cannot be started never holds the turn.
#   fm-turn-wait.sh reset
#       For prompt hooks: a new prompt starts, so an earlier declaration that
#       no turn end used up is void.
#
# `on` and `nothing` refuse while a call declared earlier is still open and not
# named again: the captain may have answered it in chat, and that answer must
# be recorded before the session moves on.
#
# `check` applies only to the main session of a primary or secondmate home with
# the flag. It stands aside for task workers, for branch and decision actors,
# for a session that does not hold the home's session lock, and after
# FM_TURN_WAIT_MAX_BLOCKS (default 2) misses in a row, so a session can always
# end. Its message starts with "TURN NOT DECLARED", which adapters read to pick
# their lead-in.
#
# Records, under state/turn-wait/:
#   declared  the unused declaration: `nothing`, or one call per line
#   asked     calls declared earlier that may still be open
#   misses    turn ends held in a row without a declaration
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
DIR="$STATE/turn-wait"
HOLD="$SCRIPT_DIR/fm-captain-hold.sh"
MAX_BLOCKS=${FM_TURN_WAIT_MAX_BLOCKS:-2}
case "$MAX_BLOCKS" in ''|*[!0-9]*) MAX_BLOCKS=2 ;; esac

die() { printf 'fm-turn-wait: %s\n' "$1" >&2; exit 1; }
usage() { sed -n '2,/^set -u$/p' "${BASH_SOURCE[0]}" | sed '$d; s/^# \{0,1\}//'; exit "${1:-2}"; }

publishes() { [ -e "$1/quarterdeck" ]; }  # <config-dir>

# Only the home's own main session is asked, whichever hook runs this.
applies() {
  publishes "$CONFIG" && [ -z "${FM_TASK_ID:-}" ] || return 1
  case "${FM_SUPERVISION_ACTOR:-main}" in main) ;; *) return 1 ;; esac
  # shellcheck source=bin/fm-primary-scope-lib.sh
  . "$SCRIPT_DIR/fm-primary-scope-lib.sh"
  fm_primary_scope_matches "$FM_ROOT" "$STATE" || return 1
  # shellcheck source=bin/fm-session-lock-lib.sh
  . "$SCRIPT_DIR/fm-session-lock-lib.sh"
  ! fm_session_lock_foreign_owner_live "$STATE"
}

write_record() {  # <name>, content on stdin
  local tmp
  mkdir -p "$DIR" && tmp=$(mktemp "$DIR/.$1.XXXXXX") || return 1
  if cat > "$tmp" && mv -f "$tmp" "$DIR/$1"; then return 0; fi
  rm -f -- "$tmp"
  return 1
}

# Run the hold tool for one call, in the home that owns it.
hold_for() {  # <call> <subcommand>
  local call=$1 mate home
  case "$call" in
    */*)
      mate=${call%%/*}
      case "$mate${call#*/}" in *[!A-Za-z0-9._-]*) die "not a call: $call" ;; esac
      home=$(sed -n 's/^home=//p' "$STATE/$mate.meta" 2>/dev/null | tail -1)
      if [ -z "$home" ] || ! publishes "$home/config"; then
        die "$mate has no page of its own here; hold its question in this home and name that task"
      fi
      env -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE FM_HOME="$home" \
        "$HOLD" "$2" "${call#*/}"
      ;;
    *) "$HOLD" "$2" "$call" ;;
  esac
}

# The calls declared earlier that are still open and not named in "$@".
unsettled() {
  local call named
  while IFS= read -r call; do
    [ -n "$call" ] || continue
    for named in "$@"; do [ "$named" != "$call" ] || continue 2; done
    (hold_for "$call" open) >/dev/null 2>&1 && printf '%s\n' "$call"
  done < <(cat "$DIR/asked" 2>/dev/null)
}

refuse_unsettled() {
  local left
  left=$(unsettled "$@" | paste -sd ' ' -)
  [ -z "$left" ] || die "still waiting on the captain: $left
If the captain answered, record the answer: bin/fm-captain-hold.sh answer <task-id> --decision-file <path> --source \"<where>\"
If it no longer needs an answer, close it with its evidence (captain-hold-lifecycle skill).
If you still wait on it, name it: bin/fm-turn-wait.sh on $left"
}

cmd_on() {
  local call rc
  [ "$#" -gt 0 ] || usage
  publishes "$CONFIG" || die "this home does not publish to the captain's page; nothing to declare"
  for call in "$@"; do (hold_for "$call" ready) || exit 1; done
  refuse_unsettled "$@"
  for call in "$@"; do
    case "$call" in */*) continue ;; esac
    rc=0
    FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" FM_CONFIG_OVERRIDE="$CONFIG" \
      "$SCRIPT_DIR/fm-quarterdeck.sh" publish "$call" </dev/null >/dev/null || rc=$?
    case "$rc" in
      0) ;;
      2) printf 'fm-turn-wait: the page refused %s for the reason above; correct the question and ask again\n' "$call" >&2 ;;
      *) printf 'fm-turn-wait: the page did not take %s yet; the next supervision sync retries it\n' "$call" >&2 ;;
    esac
  done
  # Listening is also what makes an otherwise idle home need a watcher.
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" FM_CONFIG_OVERRIDE="$CONFIG" \
    "$SCRIPT_DIR/fm-quarterdeck.sh" listen </dev/null >/dev/null \
    || printf 'fm-turn-wait: nothing listens for page answers yet; run bin/fm-quarterdeck.sh listen\n' >&2
  printf '%s\n' "$@" | write_record asked || die "cannot record the declaration"
  printf '%s\n' "$@" | write_record declared || die "cannot record the declaration"
  printf 'This turn waits on: %s\n' "$*"
}

cmd_nothing() {
  [ "$#" -eq 0 ] || usage
  refuse_unsettled
  printf 'nothing\n' | write_record declared || die "cannot record the declaration"
  rm -f -- "${DIR:?}/asked"
  printf 'This turn waits on nothing.\n'
}

# The listener can stop by itself, and nothing else in the home may be running
# to notice (docs/quarterdeck.md "Answers coming back").
start_listener() (
  # shellcheck source=bin/fm-timeout-lib.sh
  . "$SCRIPT_DIR/fm-timeout-lib.sh"
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" FM_CONFIG_OVERRIDE="$CONFIG" \
    fm_run_timed 15 "$SCRIPT_DIR/fm-quarterdeck.sh" listen --start
) </dev/null >/dev/null 2>&1

cmd_check() {
  local continued=0 misses
  case "${1:-}" in '') ;; --continued) continued=1 ;; *) usage ;; esac
  applies || return 0
  misses=$(cat "$DIR/misses" 2>/dev/null)
  case "$misses" in ''|*[!0-9]*) misses=0 ;; esac
  if [ -s "$DIR/declared" ] || [ "$continued" -eq 1 ] || [ "$misses" -ge "$MAX_BLOCKS" ]; then
    rm -f -- "${DIR:?}/declared" "${DIR:?}/misses"
    start_listener || true
    return 0
  fi
  # A miss that cannot be counted could hold the session for ever.
  printf '%s\n' $((misses + 1)) | write_record misses 2>/dev/null || return 0
  cat >&2 <<MSG
TURN NOT DECLARED - say what this turn waits on from the captain before it ends.
If it asked the captain anything, each question must be held on Waiting on you with the question in --reason, options, recommendation, and --document for any local file it names (one topic is one card: give its questions the same --origin <task-id>):
  bin/fm-captain-hold.sh hold <task-id> --title "<title>" --reason "<the question>" --option "<choice> => <consequence>" --option "<choice> => <consequence>" --recommend "<choice, and why>"
  bin/fm-turn-wait.sh on <task-id>
Hold the task the question is about if there is one; a question already held needs only the second command.
If the captain answered in chat, record it: bin/fm-captain-hold.sh answer <task-id> --decision-file <path> --source "<where>"
If this turn waits on nothing from the captain: bin/fm-turn-wait.sh nothing
Then end the turn without repeating your reply.
MSG
  return 2
}

cmd=${1:-}
[ "$#" -eq 0 ] || shift
case "$cmd" in
  on) cmd_on "$@" ;;
  nothing) cmd_nothing "$@" ;;
  check) cmd_check "$@" ;;
  reset) ! applies || rm -f -- "${DIR:?}/declared" "${DIR:?}/misses" ;;
  -h|--help) usage 0 ;;
  *) usage ;;
esac
