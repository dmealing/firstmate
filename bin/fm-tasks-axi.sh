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
# a new task needs all of the following, and one refusal names everything that is
# missing or wrong before the backlog row or the Plan item is written:
#
#   Its place, exactly one of:
#     --epic <key>                          an existing epic, or a task whose epic to share
#     --new-epic "<name>" --initiative <key>  a new epic under an existing initiative
#     --unsorted "<why>"                    its place is unclear
#   Its write-up:
#     --description "<what is wanted and why>"  plain words, `-` reads stdin; a
#                                           --body alone is not one
#     --criterion "<check>"                 a check a person can answer yes or no; repeatable
#   Why it is allowed in, exactly one of:
#     --asked "<words, or card or note id>"   the captain asked for it
#     --piece-of <task, card or note id>      a piece of work the captain approved
#     --bug "<what is broken>"                a bug
#     --urgent "<what broke, why it cannot wait>"  an urgent break
#
# An approved epic is not a reason, and neither is a yes from the main firstmate.
# Anything else is an idea: it takes --benefit "<what the captain gets>",
# --source <link> and --size <small|medium|large> in place of a reason, needs a
# clear place, and waits for the captain's yes. These are work-axi's own flags;
# work-axi add --help owns their values. --type <work type> is forwarded too, and
# is bug by default with --bug or --urgent.
#
# An installed work-axi whose `add` has no --piece-of and --bug cannot carry
# those two reasons, and approves an idea because of its epic, so all three are
# refused there.
#
# If work-axi refuses the values it is given, the new row is removed again and the
# exit is 2. If the Plan write fails for another reason the row stays, the
# finishing command is printed, and the exit is 1. A row that already exists needs
# none of this without place flags, a task the Plan already holds is only moved or
# annotated, and a captain question (`--kind captain`) is exempt. Elsewhere `add`
# asks for nothing. In every home a description given without a body becomes the
# row's body, checks included; the other flags above never reach tasks-axi.
#
# `show` (including `view`) and `list` decode stored captain-hold reasons
# through bin/fm-hold-reason-lib.sh, which owns the field-only decoding contract.
# Decoded reasons use quoted strings so embedded line breaks remain intact.
# `ready` lists dispatchable work highest priority first, the order firstmate
# dispatches it in (fm_tasks_axi_ready_by_priority in bin/fm-tasks-axi-lib.sh
# owns it); when the priorities cannot be read it prints tasks-axi's own order.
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
#   - a data directory that cannot be resolved, or whose backend configuration
#     cannot be read (bin/fm-tasks-axi-lib.sh owns that diagnostic);
#   - a markdown `<data>/backlog.md` that is itself a symlink, because the
#     first write would replace the link with a private copy, exactly the fork
#     this command exists to prevent. Lifecycle transitions refuse the same file.
# Otherwise the exit status is tasks-axi's own, unless decoding a read fails;
# in that case the decoder's nonzero status is returned.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
# shellcheck source=bin/fm-tasks-axi-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
# shellcheck source=bin/fm-backlog-transition-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
# shellcheck source=bin/fm-hold-reason-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-hold-reason-lib.sh"
# shellcheck source=bin/fm-plan-parent-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-plan-parent-lib.sh"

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

case "${1:-}" in
  -h|--help)
    usage
    exit 0
    ;;
esac

CAPTAIN=0 EPIC='' NEW_EPIC='' INITIATIVE='' UNSORTED='' PARENT_FLAGS=0 ADD=0
DESCRIPTION='' BODY_GIVEN=0 CRITERIA=() REASONS=() WORK_TYPE=''
IDEA_FLAGS=() PLAN_BENEFIT='' PLAN_SOURCE='' PLAN_SIZE=''
case "${1:-}" in
  add|create)
    ADD=1
    REST=()
    while [ "$#" -gt 0 ]; do
      flag=${1%%=*}
      case "$flag" in
        --epic|--new-epic|--initiative|--unsorted|--description|--criterion|--type|\
        --asked|--piece-of|--bug|--urgent|--benefit|--source|--size|--body|--body-file|--kind)
          if [ "$flag" = "$1" ]; then
            [ "$#" -gt 1 ] || fail "$flag needs a value"
            value=$2
            shift
          else
            value=${1#*=}
          fi
          case "$flag" in
            --body|--body-file|--kind) ;;
            *) [[ "$value" =~ [^[:space:]] ]] || fail "$flag needs a value" ;;
          esac
          case "$flag" in
            --epic) EPIC=$value; PARENT_FLAGS=$((PARENT_FLAGS + 1)) ;;
            --new-epic) NEW_EPIC=$value; PARENT_FLAGS=$((PARENT_FLAGS + 1)) ;;
            --unsorted) UNSORTED=$value; PARENT_FLAGS=$((PARENT_FLAGS + 1)) ;;
            --initiative) INITIATIVE=$value ;;
            --description) DESCRIPTION=$value ;;
            --criterion) CRITERIA+=("$value") ;;
            --type) WORK_TYPE=$value ;;
            --asked|--piece-of|--bug|--urgent) REASONS+=("$flag" "$value") ;;
            --benefit) PLAN_BENEFIT=$value; IDEA_FLAGS+=("$flag" "$value") ;;
            --source) PLAN_SOURCE=$value; IDEA_FLAGS+=("$flag" "$value") ;;
            --size) PLAN_SIZE=$value; IDEA_FLAGS+=("$flag" "$value") ;;
            --body|--body-file) BODY_GIVEN=1; REST+=("$flag" "$value") ;;
            --kind) [ "$value" != captain ] || CAPTAIN=1; REST+=("$flag" "$value") ;;
          esac
          ;;
        *) REST+=("$1") ;;
      esac
      shift
    done
    if [ "$DESCRIPTION" = - ]; then
      DESCRIPTION=$(cat)
    fi
    if [ "$BODY_GIVEN" = 0 ] && [ -n "$DESCRIPTION" ]; then
      body=$DESCRIPTION
      [ "${#CRITERIA[@]}" -eq 0 ] || body+=$'\n\nDone when:'$(printf '\n- %s' "${CRITERIA[@]}")
      REST+=(--body "$body")
    fi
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
        --pr|--report|--note|--keep|--backend|--until)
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

cd "$FM_BACKLOG_AXI_ROOT" || fail "cannot enter the backlog root $FM_BACKLOG_AXI_ROOT"
case "${1:-}" in
  show|view|list)
    set -o pipefail
    tasks-axi ${ARGS[@]+"${ARGS[@]}"} | fm_hold_reason_decode_stream
    exit $?
    ;;
  ready)
    ready_rc=0
    ready_out=$(tasks-axi ${ARGS[@]+"${ARGS[@]}"}) || ready_rc=$?
    if [ "$ready_rc" -eq 0 ] && priorities=$(tasks-axi list --state queued --fields priority 2>/dev/null); then
      ready_out=$(fm_tasks_axi_ready_by_priority "$ready_out" "$priorities")
    fi
    [ -z "$ready_out" ] || printf '%s\n' "$ready_out"
    exit "$ready_rc"
    ;;
esac

[ -n "$PLAN_LABEL" ] || exec tasks-axi ${ARGS[@]+"${ARGS[@]}"}

# The id given, unless tasks-axi mints one.
given_id=${2:-}
case " $* " in *" --mint "*) given_id= ;; esac
case "$given_id" in -*) given_id= ;; esac
row_existed=0
[ -z "$given_id" ] || ! tasks-axi show "$given_id" >/dev/null 2>&1 || row_existed=1

if [ "$PARENT_FLAGS" = 0 ]; then
  # A captain question is not work, so it needs no place, and re-adding an
  # existing row files nothing new.
  [ "$CAPTAIN" = 0 ] && [ "$row_existed" = 0 ] || exec tasks-axi "${ARGS[@]}"
fi

# Everything is checked before the first write, and one message names it all. A
# Plan that cannot be read does not block the row; the write below then fails
# and prints how to finish.
PROBLEMS=() PLACE_PROBLEM=0 place=()
if [ "$PARENT_FLAGS" != 1 ]; then
  PROBLEMS+=("a new task names its epic with exactly one place") PLACE_PROBLEM=1
elif [ -n "$INITIATIVE" ] && [ -z "$NEW_EPIC" ] || [ -z "$INITIATIVE" ] && [ -n "$NEW_EPIC" ]; then
  PROBLEMS+=("--new-epic and --initiative go together") PLACE_PROBLEM=1
elif [ -n "$EPIC" ]; then
  plan_rc=0
  fm_plan_epic_of "$EPIC" || plan_rc=$?
  if [ "$plan_rc" = 1 ]; then
    PROBLEMS+=("--epic $EPIC names no epic (nor a task in one)") PLACE_PROBLEM=1
  fi
  place=(--parent "${FM_PLAN_EPIC:-$EPIC}")
elif [ -n "$NEW_EPIC" ]; then
  plan_rc=0
  fm_plan_show "$INITIATIVE" || plan_rc=$?
  if [ "$plan_rc" = 1 ] || { [ "$plan_rc" = 0 ] && [ "$(jq -r .item.level <<<"$FM_PLAN_JSON")" != initiative ]; }; then
    PROBLEMS+=("--initiative $INITIATIVE is not an initiative") PLACE_PROBLEM=1
  fi
  place=(--new-epic "$NEW_EPIC" --initiative "$INITIATIVE")
else
  place=(--unsorted "$UNSORTED")
fi

PLAN_HOLDS=0
if [ -n "$given_id" ] && fm_plan_show "$given_id"; then
  PLAN_HOLDS=1
  if ! fm_plan_is_task_of "$PLAN_LABEL"; then
    PROBLEMS+=("the Plan already holds $given_id as another item; use another id")
  fi
fi

PLAN_FLAGS=()
if [ "$CAPTAIN" = 0 ] && [ "$PLAN_HOLDS" = 0 ]; then
  [[ "$DESCRIPTION" =~ [^[:space:]] ]] \
    || PROBLEMS+=('missing a plain description: --description "<what is wanted and why>"')
  [ "${#CRITERIA[@]}" -gt 0 ] \
    || PROBLEMS+=('missing a check a person can answer yes or no: --criterion "<check>" (repeat for several)')

  needs_reason_flags=
  if [ "${#REASONS[@]}" -gt 2 ]; then
    PROBLEMS+=("give one reason only: --asked, --piece-of, --bug or --urgent")
  elif [ "${#REASONS[@]}" -eq 2 ]; then
    case "${REASONS[0]}" in
      --bug)
        needs_reason_flags="the reason --bug"
        [ "${WORK_TYPE:=bug}" = bug ] || PROBLEMS+=("--bug is only for --type bug")
        ;;
      --urgent)
        case "${WORK_TYPE:=bug}" in
          bug|operation) ;;
          *) PROBLEMS+=("--urgent is only for --type bug or --type operation") ;;
        esac
        ;;
      --piece-of) needs_reason_flags="the reason --piece-of" ;;
    esac
  elif [ "${#IDEA_FLAGS[@]}" -eq 0 ]; then
    PROBLEMS+=('missing the reason it is allowed in (an approved epic is not one): --asked "<the captain'"'"'s words, or the card or note id that holds them>", --piece-of <the approved task, or the card or note id with the yes>, --bug "<what is broken>", or --urgent "<what broke and why it cannot wait>"; an idea that waits for the captain'"'"'s yes takes --benefit, --source and --size instead')
  else
    idea_missing=
    [ -n "$PLAN_BENEFIT" ] || idea_missing="$idea_missing --benefit"
    [ -n "$PLAN_SOURCE" ] || idea_missing="$idea_missing --source"
    [ -n "$PLAN_SIZE" ] || idea_missing="$idea_missing --size"
    [ -z "$idea_missing" ] || PROBLEMS+=("an idea needs$idea_missing, or one of the reasons --asked, --piece-of, --bug, --urgent")
    [ -z "$UNSORTED" ] || PROBLEMS+=('an idea needs a clear place, not --unsorted; only a task with a reason such as --asked can be unsorted')
    needs_reason_flags="an idea that is not recorded as approved"
  fi
  if [ -n "$needs_reason_flags" ] && ! fm_plan_takes_reasons; then
    PROBLEMS+=("the installed work-axi cannot carry $needs_reason_flags (its add has no --piece-of and --bug); update Quarterdeck first")
  fi

  PLAN_FLAGS=(--description "$DESCRIPTION")
  for criterion in ${CRITERIA[@]+"${CRITERIA[@]}"}; do
    PLAN_FLAGS+=(--criterion "$criterion")
  done
  PLAN_FLAGS+=(${REASONS[@]+"${REASONS[@]}"} ${IDEA_FLAGS[@]+"${IDEA_FLAGS[@]}"})
  [ -z "$WORK_TYPE" ] || PLAN_FLAGS+=(--type "$WORK_TYPE")
fi

if [ "${#PROBLEMS[@]}" -gt 0 ]; then
  [ "$PLACE_PROBLEM" = 0 ] || PROBLEMS+=("$(fm_plan_choices "$PLAN_LABEL")")
  fail "nothing was added:$(printf '\n- %s' "${PROBLEMS[@]}")"
fi

out=$(tasks-axi "${ARGS[@]}")
rc=$?
if [ "$rc" -ne 0 ]; then
  printf '%s\n' "$out"
  exit "$rc"
fi
if [[ " $* " == *" --json "* ]]; then
  id=$(jq -r '.task.id // empty' <<<"$out")
  title=$(jq -r '.task.title // empty' <<<"$out")
  kind=$(jq -r '.task.kind // empty' <<<"$out")
else
  id=$(sed -n 's/^  id: //p' <<<"$out" | head -1)
  title=$(tasks-axi show "$id" --full | sed -n 's/^  title: //p' | head -1)
  [[ "$title" != \"* ]] || title=$(jq -r . <<<"$title" 2>/dev/null || printf '%s' "$title")
  kind=$(sed -n 's/^  kind: //p' <<<"$out" | head -1)
fi

if [ -z "$id" ]; then
  printf '%s\n' "$out"
  printf 'fm-tasks-axi: the row is added, but its id could not be read, so the Plan was not written; move it with work-axi move <id> --parent <epic>\n' >&2
  exit 1
fi
plan_rc=0
fm_plan_record "$PLAN_LABEL" "$id" "$title" "$kind" "${place[@]}" ${PLAN_FLAGS[@]+"${PLAN_FLAGS[@]}"} || plan_rc=$?
if [ "$plan_rc" = 2 ] && [ "$row_existed" = 0 ] && tasks-axi rm "$id" >/dev/null; then
  fail "the Plan refused this task, so nothing was added"
fi
printf '%s\n' "$out"
if [ "$plan_rc" = 0 ]; then
  [ "$PLAN_HOLDS" = 0 ] || printf 'fm-tasks-axi: the Plan already held %s, so only its place was updated; its write-up and approval are as they were\n' "$id" >&2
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
