#!/usr/bin/env bash
# fm-tasks-axi.sh - run tasks-axi against THIS home's backlog from any working directory.
#
# Usage: fm-tasks-axi.sh [<tasks-axi command> [args...]]
#        fm-tasks-axi.sh --help
#
# Every routine firstmate backlog read or mutation goes through this command
# rather than a bare `tasks-axi`; `fm-tasks-axi.sh <command> --help` prints
# tasks-axi's own help. Arguments reach tasks-axi as given, apart from one
# rewrite that keeps file arguments meaning what the caller meant: a relative
# value of `--to` or any `--*-file` flag (`--body-file`, `--relation-file`, ...)
# is made absolute against the caller's working directory, because tasks-axi
# starts from the backlog root instead. `--report` stays as given: tasks-axi
# stores it verbatim as a link, which lifecycle transitions record relative to
# that same root.
#
# In a home the Plan copies (bin/fm-plan-parent-lib.sh owns that test), `add` of
# a new row takes exactly one of:
#   --epic <key>                          an existing epic, or a task whose epic to share
#   --new-epic "<name>" --initiative <key>  a new epic under an existing initiative
#   --unsorted "<why>"                    its place is unclear
# and records the row in the Plan under that parent. With none it refuses before
# writing. If the Plan write fails the row stays, the finishing command is
# printed, and the exit is 1. A row that already exists needs no flag, and neither
# does a captain question (`--kind captain`); with --epic and no reason flag its
# row keeps the epic as an `Epic: <key>` body line, and the Plan files it there
# once it is asked. Elsewhere `add` is unchanged.
# These flags never reach tasks-axi. The Plan's project for the row's repository
# (fm_plan_project_of in bin/fm-plan-parent-lib.sh) becomes the task's project.
# When the Plan has none, one line on stderr says so and the task has no
# project. A new feature with no such project, or with no --repo, is refused
# before the row is written, once any project of the Plan asks for documents or
# sizes, since those rules are found through the project.
#
# Every successful backlog change, `add` included, then starts
# bin/fm-plan-refresh.sh, which copies it to the Plan in the background. In a
# home that writes its questions to the Plan, a successful `unhold` also lifts
# the hold bin/fm-captain-hold.sh put there (bin/fm-quarterdeck.sh work-release).
#
# `add` also takes the Plan's reason flags - at most one of --asked "<words, or
# card or note id>", --right-away "<the captain's words>" (opens Fix right away;
# --asked alone will stop opening it), --piece-of <task, card or note id>,
# --bug "<what is broken>", or --urgent "<why it cannot wait>" - plus --type
# <work type> (defaulting to bug with --bug or --urgent) and --size-hours
# <number>, the rough size in agent hours, which it forwards to the Plan
# write and keeps from tasks-axi, never recording a task as approved unless a
# reason was given. work-axi add --help owns their values and when the Plan
# takes a new task straight in or holds it back as a waiting idea. When the Plan
# reports the new task is held back, the backlog row stays and one plain line on
# stderr says so and names those options. Without a reason, --unsorted files an
# idea the Plan does not take, and so do --epic and --new-epic under a parent
# that is closed or that the Plan does not count as approved; each is refused
# before the backlog row, so a refused add leaves no row to finish. A task the
# Plan already holds is moved or annotated instead.
#
# In such a home `done` (or `close`) of a `--kind captain` row first makes its
# Plan task research that is done once accepted (bin/fm-captain-hold.sh
# plan-closes); a Plan that cannot be written never blocks the close.
#
# In such a home a successful `done` (or `close`) also passes the worker's check
# answers to the Plan (bin/fm-plan-checks-lib.sh), which never changes the exit
# status.
#
# `show` (including `view`) and `list` decode stored captain-hold reasons
# through bin/fm-hold-reason-lib.sh, which owns the field-only decoding contract.
# Decoded reasons use quoted strings so embedded line breaks remain intact.
# `ready` lists dispatchable work in this home's explicit queue order
# (data/queue-order) first and then highest priority first, the order firstmate
# dispatches it in (fm_tasks_axi_ready_by_priority in bin/fm-tasks-axi-lib.sh
# owns it); with --include-held, held rows follow the explicit queue order too.
# When neither priorities nor the queue order can be read it prints tasks-axi's
# own order. In a home the Plan copies, only the tasks the Plan lists as ready
# (`work-axi ready`) are listed, in its order. When that list cannot be read, the
# order above stands and `ready` still leaves out any task stopped by an open
# non-capacity Plan hold on the task, its epic, or its initiative
# (bin/fm-plan-start-lib.sh owns that rule); if the Plan's holds cannot be read
# either, a warning goes to stderr and the listing keeps tasks-axi's rows intact.
#
# Why it exists: a bare `tasks-axi` resolves the tracked `.tasks.toml` paths
# against its working directory, so from the code root it forks the queue
# whenever the home lives elsewhere; docs/configuration.md ("Backlog backend")
# owns that rationale.
#
# Addressing is bin/fm-backlog-transition-lib.sh's fm_backlog_tasks_axi_addressing,
# the same resolution the lifecycle transitions use: tasks-axi runs from the
# configured data directory's parent, so that home's own `.tasks.toml` (or
# tasks-axi's built-in defaults, which keep the archive beside the backlog)
# supplies the adapter, done_keep, and the archive path; a markdown backlog is
# additionally pinned to `<data>/backlog.md` through TASKS_AXI_FILE. The
# environment carries the pin rather than a trailing --file so the no-command
# dashboard works too. A configured non-markdown adapter is addressed by that
# root alone, so an inherited TASKS_AXI_FILE is cleared for it.
#
# The data directory is FM_DATA_OVERRIDE, else $FM_HOME/data, else the code
# root's data/ (FM_HOME unset keeps the single-home layout unchanged).
#
# Refusals (exit 2, nothing run):
#   - an `add` the parent rule above does not accept;
#   - tasks-axi missing from PATH;
#   - a caller-supplied --file, because this command owns the addressing and
#     tasks-axi would silently let the last --file win;
#   - `add` (or its `create` alias) with --start, so neither spelling places a
#     row In flight without the dispatch artifacts bin/fm-spawn.sh creates -
#     the task record, status file, and inbox that go with the row - which such
#     a row would lack, counting as live work nobody is doing that nothing
#     later would notice (`start <id>` stays a documented direct transition);
#   - `unhold`, `done` (or its `close` alias), `rm` (or its `delete` alias),
#     a `hold` without `--kind captain`, or a `hold --kind captain` whose
#     `--reason` differs from the stored question, on a task under an open
#     captain hold (`state != done` and `hold_kind = captain`), leaving
#     everything unchanged and printing the exact `bin/fm-captain-hold.sh`
#     command to use; a pause hold (`hold_kind = parked`) that asks nothing is
#     unaffected;
#   - a `hold` that tasks-axi would refuse (unknown flags, extra arguments,
#     missing or blank --reason, parentheses or a line break in --reason,
#     invalid --kind or --until), so no refused hold is ever written to the
#     Plan;
#   - a `hold --kind external` without `--until` and without a task it waits
#     for (either `blocked_by` in the backlog or a Plan dependency), naming
#     both ways to give it an end;
#   - with questions in the Plan (docs/quarterdeck.md), a `hold` of kind parked
#     or future that names nothing to end it: a later day in `--until`, or the
#     captain's own words in `--asked`. The hold is then saved to the Plan with
#     that end as well; `--asked` is not given to tasks-axi. A `load` or
#     captain hold needs neither;
#   - a data directory that cannot be resolved, or whose backend configuration
#     cannot be read (bin/fm-tasks-axi-lib.sh owns that diagnostic);
#   - a markdown `<data>/backlog.md` that is itself a symlink, because the
#     first write would replace the link with a private copy, exactly the fork
#     this command exists to prevent. Lifecycle transitions refuse the same file.
# A write whose title exceeds 70 characters prints one warning line to stderr
# and still runs tasks-axi with its own exit status: the wrapper never refuses
# and never shortens a title (AGENTS.md section 10 owns the plain-job-title
# convention). The title is read the way tasks-axi reads it: --title, or for
# add its first positional with --mint and its second without it.
#
# Otherwise the exit status is tasks-axi's own, unless decoding a read fails;
# in that case the decoder's nonzero status is returned.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
# shellcheck source=bin/fm-tasks-axi-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
# shellcheck source=bin/fm-queue-order-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-queue-order-lib.sh"
# shellcheck source=bin/fm-backlog-transition-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
# shellcheck source=bin/fm-hold-reason-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-hold-reason-lib.sh"
# shellcheck source=bin/fm-plan-parent-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-plan-parent-lib.sh"
# shellcheck source=bin/fm-plan-start-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-plan-start-lib.sh"
# shellcheck source=bin/fm-plan-checks-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-plan-checks-lib.sh"
# shellcheck source=bin/fm-quarterdeck-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-quarterdeck-lib.sh"

usage() {
  awk '
    NR == 1 { next }
    /^#/ { sub(/^# ?/, ""); print; next }
    { exit }
  ' "$0"
}

fail() {
  printf 'fm-tasks-axi: %s\n' "$*" >&2
  exit 2
}

# write_title_of <command> [args...]
# Print the title an add/create/update/edit call will write, or nothing when
# the call carries no title the wrapper can read. It mirrors tasks-axi's own
# parsing: a value flag consumes its value, tokens that do not start with '-'
# are positionals, add reads its title from --title or from the first
# positional with --mint and the second without it, and update/edit read it
# from --title alone.
write_title_of() {
  local cmd=$1; shift
  local title='' title_seen=0 mint='' p1='' p2='' n=0 arg=''
  case "$cmd" in
    add|create)
      while [ "$#" -gt 0 ]; do
        arg=$1; shift
        case "$arg" in
          --title)
            [ "$#" -gt 0 ] || return 0
            if [ "$title_seen" = 0 ]; then title=$1; title_seen=1; fi
            shift
            ;;
          --title=*)
            if [ "$title_seen" = 0 ]; then title=${arg#*=}; title_seen=1; fi
            ;;
          --mint) mint=1 ;;
          --kind|--repo|--body|--body-file|--pr|--report|--priority|--blocked-by|--prefix)
            [ "$#" -gt 0 ] && shift
            ;;
          -*) : ;;
          *)
            n=$((n+1))
            case "$n" in
              1) p1=$arg ;;
              2) p2=$arg ;;
            esac
            ;;
        esac
      done
      if [ "$title_seen" = 0 ]; then
        if [ "$mint" = 1 ]; then title=$p1; else title=$p2; fi
      fi
      ;;
    update|edit)
      while [ "$#" -gt 0 ]; do
        arg=$1; shift
        case "$arg" in
          --title)
            [ "$#" -gt 0 ] || return 0
            if [ "$title_seen" = 0 ]; then title=$1; title_seen=1; fi
            shift
            ;;
          --title=*)
            if [ "$title_seen" = 0 ]; then title=${arg#*=}; title_seen=1; fi
            ;;
        esac
      done
      ;;
  esac
  if [ -n "$title" ]; then printf '%s' "$title"; fi
  return 0
}

case "${1:-}" in
  -h|--help)
    usage
    exit 0
    ;;
esac

CAPTAIN=0 EPIC='' NEW_EPIC='' INITIATIVE='' UNSORTED='' PARENT_FLAGS=0 ADD=0
REASON_FLAGS=() WORK_TYPE='' SIZE_HOURS=''
case "${1:-}" in
  add|create)
    ADD=1
    REST=()
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --epic|--new-epic|--initiative|--unsorted|--epic=*|--new-epic=*|--initiative=*|--unsorted=*)
          flag=${1%%=*}
          if [ "$flag" = "$1" ]; then
            [ "$#" -gt 1 ] || fail "$flag needs a value"
            value=$2
            shift
          else
            value=${1#*=}
          fi
          [ -n "$value" ] || fail "$flag needs a value"
          case "$flag" in
            --epic) EPIC=$value ;;
            --new-epic) NEW_EPIC=$value ;;
            --initiative) INITIATIVE=$value ;;
            --unsorted) UNSORTED=$value ;;
          esac
          [ "$flag" = --initiative ] || PARENT_FLAGS=$((PARENT_FLAGS + 1))
          ;;
        --asked|--right-away|--piece-of|--bug|--urgent|--type|--size-hours|--asked=*|--right-away=*|--piece-of=*|--bug=*|--urgent=*|--type=*|--size-hours=*)
          flag=${1%%=*}
          if [ "$flag" = "$1" ]; then
            [ "$#" -gt 1 ] || fail "$flag needs a value"
            value=$2
            shift
          else
            value=${1#*=}
          fi
          case "$value" in *[![:space:]]*) ;; *) fail "$flag needs a value" ;; esac
          if [ "$flag" = --type ]; then
            WORK_TYPE=$value
          elif [ "$flag" = --size-hours ]; then
            [[ "$value" =~ ^([0-9]+\.?[0-9]*|\.[0-9]+)$ ]] || fail "--size-hours needs a number of agent hours"
            SIZE_HOURS=$value
          else
            REASON_FLAGS+=("$flag" "$value")
          fi
          ;;
        --kind=captain) CAPTAIN=1; REST+=("$1") ;;
        --kind) [ "${2:-}" != captain ] || CAPTAIN=1; REST+=("$1") ;;
        *) REST+=("$1") ;;
      esac
      shift
    done
    set -- "${REST[@]}"
    ;;
esac

CALLER_DIR=$(pwd)

absolute_from_caller() {  # <path-value>
  case "$1" in
    ''|-|/*) printf '%s' "$1" ;;
    *) printf '%s/%s' "$CALLER_DIR" "$1" ;;
  esac
}

ARGS=()
path_value_next=0
for arg in "$@"; do
  if [ "$path_value_next" = 1 ]; then
    ARGS+=("$(absolute_from_caller "$arg")")
    path_value_next=0
    continue
  fi
  case "$arg" in
    --file|--file=*)
      fail "this command always addresses this home's backlog at $DATA; drop --file, or run tasks-axi directly for another backlog"
      ;;
    --start)
      case "${1:-}" in
        add|create)
          fail "add --start would place a row In flight with no dispatch record; add it Queued and let bin/fm-spawn.sh start it"
          ;;
      esac
      ARGS+=("$arg")
      ;;
    --to|--*-file)
      ARGS+=("$arg")
      path_value_next=1
      ;;
    --to=*|--*-file=*)
      ARGS+=("${arg%%=*}=$(absolute_from_caller "${arg#*=}")")
      ;;
    *)
      ARGS+=("$arg")
      ;;
  esac
done

command -v tasks-axi >/dev/null 2>&1 || fail "tasks-axi is not on PATH; run bin/fm-bootstrap.sh for the install command"

FM_BACKLOG_TRANSITION_ERROR=
if ! fm_backlog_tasks_axi_addressing "$DATA"; then
  fail "${FM_BACKLOG_TRANSITION_ERROR:-data directory cannot be resolved: $DATA}"
fi

if [ -n "$FM_BACKLOG_AXI_FILE" ]; then
  if [ -L "$FM_BACKLOG_AXI_FILE" ]; then
    fail "$FM_BACKLOG_AXI_FILE is a symlink; a tasks-axi write would replace it with a regular file and fork the backlog - make it this home's real file"
  fi
fi

# Guard every command that would silently end an open captain hold. Pause holds (hold_kind = parked) and already-closed tasks pass
# through unchanged.
case "${1:-}" in
  unhold|done|close|rm|delete|hold)
    guard_cmd=$1
    guard_help=0
    guard_id=''
    guard_kind=''
    guard_kind_next=0
    guard_reason=''
    guard_reason_given=0
    guard_reason_next=0
    guard_skip_next=0
    guard_after_dash=0
    guard_idx=0
    for arg in "${ARGS[@]+"${ARGS[@]}"}"; do
      guard_idx=$((guard_idx + 1))
      [ "$guard_idx" -gt 1 ] || continue
      if [ "$guard_kind_next" = 1 ]; then
        guard_kind_next=0
        guard_kind=$arg
        continue
      fi
      if [ "$guard_reason_next" = 1 ]; then
        guard_reason_next=0
        guard_reason=$arg
        guard_reason_given=1
        continue
      fi
      if [ "$guard_skip_next" = 1 ]; then
        guard_skip_next=0
        continue
      fi
      if [ "$guard_after_dash" = 1 ]; then
        [ -n "$guard_id" ] || guard_id=$arg
        continue
      fi
      case "$arg" in
        -h|--help)
          guard_help=1
          break
          ;;
        --)
          guard_after_dash=1
          ;;
        --kind)
          guard_kind_next=1
          ;;
        --kind=*)
          guard_kind=${arg#*=}
          ;;
        --reason)
          guard_reason_next=1
          ;;
        --reason=*)
          guard_reason=${arg#*=}
          guard_reason_given=1
          ;;
        --pr|--report|--note|--keep|--backend|--until|--asked)
          guard_skip_next=1
          ;;
        -*)
          ;;
        *)
          [ -n "$guard_id" ] || guard_id=$arg
          ;;
      esac
    done
    if [ "$guard_help" = 0 ] && [ -n "$guard_id" ] \
      && { [ "$guard_cmd" != hold ] || [ "$guard_kind" != captain ] || [ "$guard_reason_given" = 1 ]; }; then
      guard_open=0
      if fm_backlog_row_probe "$DATA" "$guard_id"; then
        guard_state=${FM_BACKLOG_ROW_STATE%% *}
        if [ "$guard_state" != "done" ] && [ "$FM_BACKLOG_ROW_HOLD_KIND" = captain ]; then
          if [ "$guard_cmd" != hold ] || [ "$guard_kind" != captain ]; then
            guard_open=1
          elif [ "$guard_reason_given" = 1 ]; then
            if ! guard_show=$(fm_backlog_row_show "$DATA" "$guard_id"); then
              fail "cannot read hold reason for $guard_id"
            fi
            guard_existing_raw=$(printf '%s\n' "$guard_show" | fm_hold_reason_decode_stream \
              | sed -n 's/^  hold_reason: *//p' | head -1)
            case "$guard_existing_raw" in
              '"'*) guard_existing_json=$guard_existing_raw ;;
              ''|-) guard_existing_json='""' ;;
              *) guard_existing_json=$(jq -Rn --arg v "$guard_existing_raw" '$v') ;;
            esac
            guard_new_json=$(jq -cn --arg r "$guard_reason" '{records:[{hold_reason:$r}]}' \
              | fm_hold_reason_decode_stream json | jq -c '.records[0].hold_reason') \
              || guard_new_json=$(jq -Rn --arg v "$guard_reason" '$v')
            [ "$guard_existing_json" = "$guard_new_json" ] || guard_open=1
          fi
        fi
      elif [ "$FM_BACKLOG_ROW_RESULT" != not_found ]; then
        if [ -z "$FM_BACKLOG_AXI_FILE" ] || [ -e "$FM_BACKLOG_AXI_FILE" ]; then
          fail "cannot check whether $guard_id has an open captain hold: ${FM_BACKLOG_ROW_ERROR:-backlog probe failed}"
        fi
      fi
      if [ "$guard_open" = 1 ]; then
        guard_release=''
        [ "$guard_cmd" != unhold ] || guard_release=1
        fail "$(fm_captain_hold_open_refusal "$guard_id" "$guard_release")"
      fi
    fi
    ;;
esac

# 0 when <id> waits for another task in this backlog (`blocked_by`) or the Plan (`needs`).
hold_waits_for_task() {  # <task-id>
  local show blocked_by
  if show=$(fm_backlog_row_show "$DATA" "$1" 2>/dev/null); then
    blocked_by=$(printf '%s\n' "$show" | sed -n 's/^  blocked_by: *//p' | head -1)
    case "$blocked_by" in
      ''|none|-|'"-"'|'""') ;;
      *) return 0 ;;
    esac
  fi
  if fm_plan_home_label "$FM_HOME" "$DATA" >/dev/null 2>&1 && fm_plan_show "$1" 2>/dev/null; then
    jq -e '(.taskStatus.unmet_dependencies // 0) > 0' <<<"$FM_PLAN_JSON" >/dev/null 2>&1 && return 0
  fi
  return 1
}

# Validate `hold` before touching the Plan, so a hold tasks-axi would refuse
# never lands in the Plan. With questions in the Plan, a pause also names what
# ends it and is saved there first.
PLAN_HOLD=()
if [ "${ARGS[0]:-}" = hold ] && [ "$guard_help" = 0 ]; then
  hold_questions_plan=0
  ! fm_quarterdeck_questions_in_plan "${FM_CONFIG_OVERRIDE:-$FM_HOME/config}" || hold_questions_plan=1
  hold_id='' hold_reason='' hold_reason_given=0 hold_kind='' hold_until=''
  hold_asked='' hold_asked_given=0 hold_next='' hold_after_dash=0
  kept_args=(hold)
  for arg in "${ARGS[@]:1}"; do
    if [ -n "$hold_next" ]; then
      case "$hold_next" in
        --reason) hold_reason=$arg hold_reason_given=1; kept_args+=("$arg") ;;
        --until) hold_until=$arg; kept_args+=("$arg") ;;
        --kind) hold_kind=$arg; kept_args+=("$arg") ;;
        --backend) kept_args+=("$arg") ;;
        --asked) hold_asked=$arg hold_asked_given=1 ;;
      esac
      hold_next=''
      continue
    fi
    if [ "$hold_after_dash" = 1 ]; then
      if [ -z "$hold_id" ]; then
        hold_id=$arg
        kept_args+=("$arg")
      else
        fail "hold takes one task id; unexpected argument: $arg"
      fi
      continue
    fi
    case "$arg" in
      --) hold_after_dash=1; kept_args+=("$arg") ;;
      --reason|--until|--kind|--backend) hold_next=$arg; kept_args+=("$arg") ;;
      --asked) hold_next=--asked ;;
      --reason=*) hold_reason=${arg#*=} hold_reason_given=1; kept_args+=("$arg") ;;
      --until=*) hold_until=${arg#*=}; kept_args+=("$arg") ;;
      --kind=*) hold_kind=${arg#*=}; kept_args+=("$arg") ;;
      --backend=*) kept_args+=("$arg") ;;
      --asked=*) hold_asked=${arg#*=} hold_asked_given=1 ;;
      --json) kept_args+=("$arg") ;;
      -*) fail "unknown flag for hold: $arg" ;;
      *)
        if [ -z "$hold_id" ]; then
          hold_id=$arg
          kept_args+=("$arg")
        else
          fail "hold takes one task id; unexpected argument: $arg"
        fi
        ;;
    esac
  done
  [ -z "$hold_next" ] || fail "$hold_next needs a value"
  [ -n "$hold_id" ] || fail "hold needs a task id"
  [ "$hold_reason_given" = 1 ] || fail "--reason <text> is required"
  case "$hold_reason" in *[![:space:]]*) ;; *) fail "--reason requires a non-empty value" ;; esac
  case "$hold_reason" in *$'\n'*|*$'\r'*) fail "--reason must be a single line" ;; esac
  case "$hold_reason" in *'('*|*')'*) fail "--reason must not contain parentheses" ;; esac
  if [ -n "$hold_kind" ]; then
    case "$hold_kind" in
      captain|external|load|parked|future) ;;
      *) fail "--kind must be one of captain, external, load, parked, future" ;;
    esac
  fi
  if [ -n "$hold_until" ]; then
    [[ "$hold_until" =~ ^[0-9]{4}-(0[1-9]|1[0-2])-(0[1-9]|[12][0-9]|3[01])$ ]] || fail "--until must be YYYY-MM-DD"
  fi
  if [ "$hold_asked_given" = 1 ]; then
    [ "$hold_questions_plan" = 1 ] || fail "unknown flag for hold: --asked"
    case "$hold_asked" in *[![:space:]]*) ;; *) fail "--asked needs the captain's own words" ;; esac
    case "${hold_kind:-parked}" in
      parked|future) ;;
      external)
        fail "an external hold does not take --asked: pass --until YYYY-MM-DD, or name the task it waits for (tasks-axi block $hold_id --by <other task>, or work-axi needs $hold_id <other task>)"
        ;;
      *) fail "--asked is only for parked or future holds" ;;
    esac
  fi
  ARGS=("${kept_args[@]}")
  if [ "$hold_kind" = external ] && [ -z "$hold_until" ]; then
    if ! hold_waits_for_task "$hold_id"; then
      fail "an external hold needs what ends it: pass --until YYYY-MM-DD, or name the task it waits for (tasks-axi block $hold_id --by <other task>, or work-axi needs $hold_id <other task>)"
    fi
  fi
  if [ "$hold_questions_plan" = 1 ] && [ "${FM_BACKLOG_ROW_RESULT:-}" != not_found ] && [ "${guard_state:-}" != "done" ]; then
    case "${hold_kind:-parked}" in
      parked|future)
        if [ -z "$hold_until" ] && [ -z "$hold_asked" ]; then
          fail "a hold needs what ends it: --until YYYY-MM-DD, the day the work is looked at again, or --asked \"<their words>\" when the captain asked for it; when it waits for another task, use: work-axi needs $hold_id <other task>"
        fi
        [ -z "$hold_until" ] || [[ "$hold_until" > "$(date +%Y-%m-%d)" ]] || fail "--until $hold_until has come already: give a later day"
        PLAN_HOLD=(work-hold "$hold_id" "$hold_reason" --kind "${hold_kind:-parked}")
        [ -z "$hold_until" ] || PLAN_HOLD+=(--until "$hold_until")
        if [ -n "$hold_asked" ]; then
          PLAN_HOLD+=(--asked "$hold_asked")
        elif [ "${hold_kind:-parked}" = parked ]; then
          PLAN_HOLD+=(--stopped-by-team)
        fi
        ;;
      external)
        if [ -n "$hold_until" ]; then
          [[ "$hold_until" > "$(date +%Y-%m-%d)" ]] || fail "--until $hold_until has come already: give a later day"
          PLAN_HOLD=(work-hold "$hold_id" "$hold_reason" --kind external --until "$hold_until")
        fi
        ;;
    esac
  fi
fi

if [ -n "$FM_BACKLOG_AXI_FILE" ]; then
  export TASKS_AXI_FILE="$FM_BACKLOG_AXI_FILE"
else
  unset TASKS_AXI_FILE
fi

# Read before the cd, so a relative home still resolves.
PLAN_LABEL=
if [ "$ADD" = 1 ] && [[ " $* " != *" --help "* ]]; then
  PLAN_LABEL=$(fm_plan_home_label "$FM_HOME" "$DATA") || PLAN_LABEL=
fi
FINISH_ID=
case "${1:-}" in
  done|close)
    if [ "$guard_help" = 0 ] && [ -n "$guard_id" ] && fm_plan_home_label "$FM_HOME" "$DATA" >/dev/null; then
      FINISH_ID=$guard_id
      FINISH_DATA=$(cd "$DATA" && pwd) || fail "cannot enter $DATA"
      FINISH_STATE=$(cd "${FM_STATE_OVERRIDE:-$FM_HOME/state}" 2>/dev/null && pwd) || FINISH_ID=
    fi
    ;;
esac

cd "$FM_BACKLOG_AXI_ROOT" || fail "cannot enter the backlog root $FM_BACKLOG_AXI_ROOT"
case "${1:-}" in
  add|create|update|edit)
    write_title=$(write_title_of "$@")
    if [ "${#write_title}" -gt 70 ]; then
      printf 'fm-tasks-axi: warning: title is %s characters; file it as a plain job title of 70 characters or fewer and put detail in the body (the write proceeds)\n' "${#write_title}" >&2
    fi
    ;;
esac
case "${1:-}" in
  show|view|list)
    set -o pipefail
    tasks-axi ${ARGS[@]+"${ARGS[@]}"} | fm_hold_reason_decode_stream
    exit $?
    ;;
  ready)
    ready_rc=0 plan_read=0 plan_keys=''
    ready_out=$(tasks-axi ${ARGS[@]+"${ARGS[@]}"}) || ready_rc=$?
    if [ "$ready_rc" -eq 0 ]; then
      queue_order=$(fm_queue_order_read_raw "$DATA" 2>/dev/null || true)
      if plan_label=$(cd "$CALLER_DIR" && FM_PLAN_HOME_LABEL_TIMEOUT=5 fm_plan_home_label "$FM_HOME" "$DATA" 2>/dev/null) \
        && plan_json=$(cd "$CALLER_DIR" && fm_run_timed "${FM_PLAN_READY_TIMEOUT:-10}" work-axi ready --home "$plan_label" --json 2>/dev/null </dev/null) \
        && [ -n "$plan_json" ] \
        && plan_keys=$(jq -er '.ready | map(.key | strings) | join("\n")' <<<"$plan_json" 2>/dev/null); then
        queue_order=$plan_keys$'\n'$queue_order
        plan_read=1
      fi
      priorities=$(tasks-axi list --state queued --fields priority 2>/dev/null) || priorities=
      if [ -n "$priorities" ] || [ -n "$queue_order" ]; then
        ready_out=$(fm_tasks_axi_ready_by_priority "$ready_out" "$priorities" "$queue_order")
      fi
      ready_ids=$(fm_tasks_axi_ready_ids "$ready_out")
      if [ -n "$ready_ids" ]; then
        if [ "$plan_read" = 1 ]; then
          drop_ids=$(grep -vxF -e "$plan_keys" <<<"$ready_ids" || true)
        else
          drop_ids=$(cd "$CALLER_DIR" && fm_plan_ready_held_ids "$FM_HOME" "$DATA" "$ready_ids")
        fi
        if [ -n "$drop_ids" ]; then
          ready_out=$(fm_tasks_axi_ready_drop_ids "$ready_out" "$drop_ids")
        fi
      fi
    fi
    [ -z "$ready_out" ] || printf '%s\n' "$ready_out"
    exit "$ready_rc"
    ;;
esac

case "${1:-}" in
  ''|-*|render|setup|public-followup) exec tasks-axi ${ARGS[@]+"${ARGS[@]}"} ;;
esac

# From the caller's directory, so a relative home still resolves.
plan_refresh() {
  (cd "$CALLER_DIR" && FM_HOME="$FM_HOME" FM_DATA_OVERRIDE="$DATA" "$SCRIPT_DIR/fm-plan-refresh.sh") || true
}

# Run tasks-axi as given and exit with its status.
change_backlog() {
  local rc=0
  # The Plan is asked first, so a hold it refuses never reaches the list.
  if [ "${#PLAN_HOLD[@]}" -gt 0 ] && [ "${guard_state:-done}" != "done" ]; then
    (cd "$CALLER_DIR" && FM_HOME="$FM_HOME" FM_DATA_OVERRIDE="$DATA" \
      "$SCRIPT_DIR/fm-quarterdeck.sh" "${PLAN_HOLD[@]}" >/dev/null) || rc=$?
    case "$rc" in
      0) ;;
      2) fail "$guard_id was not held: the Plan refused it for the reason above" ;;
      *) printf 'fm-tasks-axi: warning: the hold on %s could not be saved to the Plan\n' "$guard_id" >&2 ;;
    esac
    rc=0
  fi
  tasks-axi "${ARGS[@]}" || rc=$?
  if [ "$rc" -eq 0 ]; then
    if [ "${ARGS[0]}" = unhold ] && [ "$guard_help" = 0 ] && [ -n "$guard_id" ]; then
      unhold_kind=parked
      case "$FM_BACKLOG_ROW_HOLD_KIND" in future|external) unhold_kind=$FM_BACKLOG_ROW_HOLD_KIND ;; esac
      (cd "$CALLER_DIR" && FM_HOME="$FM_HOME" FM_DATA_OVERRIDE="$DATA" \
        "$SCRIPT_DIR/fm-quarterdeck.sh" work-release "$guard_id" "$unhold_kind" >/dev/null) \
        || printf 'fm-tasks-axi: warning: the hold on %s may still show in the Plan\n' "$guard_id" >&2
    fi
    plan_refresh
  fi
  exit "$rc"
}

if [ -n "$FINISH_ID" ]; then
  (cd "$CALLER_DIR" && FM_HOME="$FM_HOME" FM_DATA_OVERRIDE="$DATA" \
    "$SCRIPT_DIR/fm-captain-hold.sh" plan-closes "$FINISH_ID") </dev/null >/dev/null || true
  tasks-axi ${ARGS[@]+"${ARGS[@]}"} || exit $?
  shift
  fm_plan_checks_finish "$FINISH_DATA" "$FINISH_STATE" "$FINISH_ID" "$@"
  plan_refresh
  exit 0
fi

[ -n "$PLAN_LABEL" ] || change_backlog

# The id is the first positional after `add`, wherever the flags sit; --mint has none.
ID='' MINT=0 KIND='' REPO='' value_next=0
for arg in "${ARGS[@]:1}"; do
  case "$value_next" in
    0) ;;
    --kind) KIND=$arg ;;
    --repo) REPO=$arg ;;
  esac
  if [ "$value_next" != 0 ]; then
    value_next=0
    continue
  fi
  case "$arg" in
    --mint) MINT=1 ;;
    --kind=*) KIND=${arg#*=} ;;
    --repo=*) REPO=${arg#*=} ;;
    --kind|--repo|--body|--body-file|--blocked-by|--pr|--report|--priority|--prefix) value_next=$arg ;;
    -*) ;;
    *) [ -n "$ID" ] || ID=$arg ;;
  esac
done

THREE_CHOICES=$(fm_plan_choices "$PLAN_LABEL")
[ "$PARENT_FLAGS" -le 1 ] || fail "$THREE_CHOICES"
if [ -n "$NEW_EPIC" ] || [ -n "$INITIATIVE" ]; then
  [ -n "$NEW_EPIC" ] && [ -n "$INITIATIVE" ] || fail "--new-epic and --initiative go together; $THREE_CHOICES"
fi
if [ "$PARENT_FLAGS" = 0 ]; then
  # A captain question is not work, so it needs no place.
  [ "$CAPTAIN" = 0 ] || change_backlog
  # Re-adding an existing row files nothing new.
  [ "$MINT" = 1 ] || ! tasks-axi show "$ID" >/dev/null 2>&1 || change_backlog
  fail "a new task names its epic: $THREE_CHOICES"
fi

[ "${#REASON_FLAGS[@]}" -le 2 ] || fail "give one reason only: --asked, --right-away, --piece-of, --bug or --urgent"
PLAN_FLAGS=()
if [ "${#REASON_FLAGS[@]}" -eq 2 ]; then
  case "${REASON_FLAGS[0]}" in
    --bug)
      [ "${WORK_TYPE:=bug}" = bug ] || fail "--bug is only for --type bug"
      ;;
    --urgent)
      case "${WORK_TYPE:=bug}" in
        bug|operation) ;;
        *) fail "--urgent is only for --type bug or --type operation" ;;
      esac
      ;;
  esac
  PLAN_FLAGS+=("${REASON_FLAGS[@]}")
fi
[ -z "$WORK_TYPE" ] || PLAN_FLAGS+=(--type "$WORK_TYPE")
[ -z "$SIZE_HOURS" ] || PLAN_FLAGS+=(--size-hours "$SIZE_HOURS")

# 1 when the Plan item in FM_PLAN_JSON is closed or its approval is not one of
# <basis>, so the Plan would take a new task under it only as an idea.
plan_parent_approves() {  # <basis>...
  jq -e '.item | .closed_as == null and .closed_at == null and (.approval_basis | IN($ARGS.positional[]))' \
    --args "$@" <<<"$FM_PLAN_JSON" >/dev/null
}

# Check the parent before writing. A Plan that cannot be read does not block the
# row; the write below then fails and prints how to finish.
files_idea=0
if [ -n "$EPIC" ]; then
  plan_rc=0
  fm_plan_epic_of "$EPIC" || plan_rc=$?
  [ "$plan_rc" != 1 ] || fail "--epic $EPIC names no epic (nor a task in one); $THREE_CHOICES"
  if [ "$plan_rc" = 0 ] && fm_plan_show "$FM_PLAN_EPIC"; then
    plan_parent_approves earlier asked captain parent || files_idea=1
  fi
  place=(--parent "${FM_PLAN_EPIC:-$EPIC}")
elif [ -n "$NEW_EPIC" ]; then
  plan_rc=0
  fm_plan_show "$INITIATIVE" || plan_rc=$?
  if [ "$plan_rc" = 1 ] || { [ "$plan_rc" = 0 ] && [ "$(jq -r .item.level <<<"$FM_PLAN_JSON")" != initiative ]; }; then
    fail "--initiative $INITIATIVE is not an initiative; $THREE_CHOICES"
  fi
  [ "$plan_rc" != 0 ] || plan_parent_approves asked captain || files_idea=1
  place=(--new-epic "$NEW_EPIC" --initiative "$INITIATIVE")
else
  files_idea=1
  place=(--unsorted "$UNSORTED")
fi

# A key the Plan already holds is moved or annotated by the Plan write itself,
# so the idea rule does not reach it, and a Plan that cannot be read does not
# block the row.
if [ "${#REASON_FLAGS[@]}" -eq 0 ] && [ "$files_idea" = 1 ]; then
  plan_rc=1
  if [ "$MINT" = 0 ]; then
    plan_rc=0
    fm_plan_show "$ID" || plan_rc=$?
  fi
  [ "$plan_rc" != 1 ] ||
    fail "this files an idea, which the Plan does not take as a new task: place it under an approved, open epic with --epic <key>, or pass one of --asked, --right-away, --piece-of, --type bug --bug, or --urgent"
fi

# The Plan takes a captain question once it is asked, not now, and there is no
# reason to give for it. The row names the epic, where the Plan's copy reads it.
if [ "$CAPTAIN" = 1 ] && [ -n "$EPIC" ] && [ "${#REASON_FLAGS[@]}" -eq 0 ] \
  && { [ "$MINT" = 1 ] || ! fm_plan_show "$ID"; }; then
  body='' rest=()
  set -- "${ARGS[@]}"
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --body) body=${2:-}; shift ;;
      --body=*) body=${1#*=} ;;
      --body-file) body=$(cat -- "${2:-}") || fail "cannot read --body-file ${2:-}"; shift ;;
      --body-file=*) body=$(cat -- "${1#*=}") || fail "cannot read $1" ;;
      *) rest+=("$1") ;;
    esac
    [ "$#" -eq 0 ] || shift
  done
  ARGS=("${rest[@]}" --body "${body:+$body$'\n\n'}Epic: ${place[1]}")
  change_backlog
fi

# Set PLAN_PROJECT for the repository <repo>. Returns 1 when the Plan has none.
# A Plan that cannot be read leaves the name as it is: the write below then
# fails and prints how to finish.
plan_project() {  # <repo>
  local project_rc=0
  PLAN_PROJECT=
  [ -n "$1" ] || return 0
  fm_plan_project_of "${FM_PROJECTS_OVERRIDE:-$FM_HOME/projects}" "$1" || project_rc=$?
  PLAN_PROJECT=$FM_PLAN_PROJECT
  [ "$project_rc" != 2 ] || PLAN_PROJECT=$1
  [ "$project_rc" != 1 ]
}
no_project="the Plan has no project for the repository"
project_help="list them with work-axi project list, or add it with work-axi project set <name> --origin <owner/repo>"

if { [ -z "$REPO" ] || ! plan_project "$REPO"; } && [ "${WORK_TYPE:-feature}" = feature ] && [ "$KIND" != scout ] && [ "$CAPTAIN" = 0 ] \
  && { [ "$MINT" = 1 ] || ! fm_plan_show "$ID"; } && fm_plan_has_rules; then
  [ -n "$REPO" ] || fail "this feature names no repository, so nobody could tell which documents or size it needs; name it with --repo <name>"
  fail "$no_project $REPO, so nobody could tell which documents or size this feature needs; $project_help"
fi

out=$(tasks-axi "${ARGS[@]}")
rc=$?
printf '%s\n' "$out"
[ "$rc" -eq 0 ] || exit "$rc"
# Once the Plan write below is over, so the two do not race for one new row.
trap plan_refresh EXIT
if [[ " $* " == *" --json "* ]]; then
  id=$(jq -r '.task.id // empty' <<<"$out")
  title=$(jq -r '.task.title // empty' <<<"$out")
  kind=$(jq -r '.task.kind // empty' <<<"$out")
  repo=$(jq -r '.task.repo // empty' <<<"$out")
else
  id=$(sed -n 's/^  id: //p' <<<"$out" | head -1)
  title=$(tasks-axi show "$id" --full | sed -n 's/^  title: //p' | head -1)
  [[ "$title" != \"* ]] || title=$(jq -r . <<<"$title" 2>/dev/null || printf '%s' "$title")
  kind=$(sed -n 's/^  kind: //p' <<<"$out" | head -1)
  repo=$(sed -n 's/^  repo: //p' <<<"$out" | head -1)
  case "$repo" in
    -|'"-"') repo='' ;;
    \"*) repo=$(jq -r . <<<"$repo" 2>/dev/null) ;;
  esac
fi

if [ -z "$id" ]; then
  printf 'fm-tasks-axi: the row is added, but its id could not be read, so the Plan was not written; move it with work-axi move <id> --parent <epic>\n' >&2
  exit 1
fi
plan_project "$repo" \
  || printf 'fm-tasks-axi: %s %s, so %s has no project there; %s\n' "$no_project" "$repo" "$id" "$project_help" >&2
if fm_plan_record "$PLAN_LABEL" "$id" "$title" "$kind" "$PLAN_PROJECT" "${place[@]}" ${PLAN_FLAGS[@]+"${PLAN_FLAGS[@]}"}; then
  if [ "${FM_PLAN_HELD_BACK:-0}" = 1 ]; then
    printf 'fm-tasks-axi: the Plan holds %s back because no reason was given; to let it in, pass --asked, --right-away, --piece-of, --type bug --bug, or --urgent\n' "$id" >&2
  fi
  exit 0
fi
printf 'fm-tasks-axi: the row is added, but the Plan was not written. Finish with:\n' >&2
if [ "$FM_PLAN_KEY_TAKEN" = 1 ]; then
  # Another item holds this key, so no Plan write under this id can succeed.
  printf '  bin/fm-tasks-axi.sh rm %q\n  then add it again under an id the Plan does not hold, with%s\n' \
    "$id" "$(printf ' %q' "${place[@]}" ${PLAN_FLAGS[@]+"${PLAN_FLAGS[@]}"})" >&2
else
  printf '  work-axi%s\n' "$(printf ' %q' "${FM_PLAN_ADD[@]}")" >&2
fi
exit 1
