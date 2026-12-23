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
# writing. If the Plan write fails the row stays and the finishing commands are
# printed. A row that already exists needs no flag. Elsewhere `add` is unchanged.
# These flags never reach tasks-axi.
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

EPIC='' NEW_EPIC='' INITIATIVE='' UNSORTED='' PARENT_FLAGS=0 ADD=0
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

THREE_CHOICES="pass exactly one of --epic <key>, --new-epic \"<name>\" --initiative <key>, or --unsorted \"<why its place is unclear>\"
  list epics: work-axi list --level epic --home $PLAN_LABEL
  list initiatives: work-axi list --level initiative --home $PLAN_LABEL"
[ "$PARENT_FLAGS" -le 1 ] || fail "$THREE_CHOICES"
if [ -n "$NEW_EPIC" ] || [ -n "$INITIATIVE" ]; then
  [ -n "$NEW_EPIC" ] && [ -n "$INITIATIVE" ] || fail "--new-epic and --initiative go together; $THREE_CHOICES"
fi
if [ "$PARENT_FLAGS" = 0 ]; then
  # Re-adding an existing row files nothing new.
  case " $* " in
    *" --mint "*) ;;
    *) ! tasks-axi show "${2:-}" >/dev/null 2>&1 || exec tasks-axi "${ARGS[@]}" ;;
  esac
  fail "a new task names its epic: $THREE_CHOICES"
fi

# Check the parent before writing. A Plan that cannot be read does not block the
# row; the write below then fails and prints how to finish.
epic='' make_epic=0
if [ -n "$EPIC" ]; then
  plan_rc=0
  fm_plan_epic_of "$EPIC" || plan_rc=$?
  [ "$plan_rc" != 1 ] || fail "--epic $EPIC names no epic (nor a task in one); $THREE_CHOICES"
  epic=${FM_PLAN_EPIC:-$EPIC}
elif [ -n "$NEW_EPIC" ]; then
  plan_rc=0
  fm_plan_show "$INITIATIVE" || plan_rc=$?
  if [ "$plan_rc" = 1 ] || { [ "$plan_rc" = 0 ] && [ "$(jq -r .item.level <<<"$FM_PLAN_JSON")" != initiative ]; }; then
    fail "--initiative $INITIATIVE is not an initiative; $THREE_CHOICES"
  fi
  epic=$(printf '%s' "$NEW_EPIC" | tr '[:upper:]' '[:lower:]' | tr -cs '[:alnum:]' '-')
  epic=${epic#-}
  epic=${epic%-}
  [ -n "$epic" ] || fail "--new-epic needs a name with letters or digits"
  make_epic=1
  if fm_plan_show "$epic"; then
    [ "$(jq -r '"\(.item.level) \(.parent.key)"' <<<"$FM_PLAN_JSON")" = "epic $INITIATIVE" ] \
      || fail "$epic is already in the Plan and is not an epic of $INITIATIVE; use --epic or another name"
    make_epic=0
  fi
fi

out=$(tasks-axi "${ARGS[@]}")
rc=$?
printf '%s\n' "$out"
[ "$rc" -eq 0 ] || exit "$rc"
if [[ " $* " == *" --json "* ]]; then
  id=$(jq -r '.task.id // empty' <<<"$out")
  title=$(jq -r '.task.title // empty' <<<"$out")
  kind=$(jq -r '.task.kind // empty' <<<"$out")
else
  id=$(sed -n 's/^  id: //p' <<<"$out" | head -1)
  title=$(sed -n 's/^  title: //p' <<<"$out" | head -1)
  [[ "$title" != \"* ]] || title=$(jq -r . <<<"$title" 2>/dev/null || printf '%s' "$title")
  kind=$(sed -n 's/^  kind: //p' <<<"$out" | head -1)
fi

finish=()
if [ -z "$id" ]; then
  printf 'fm-tasks-axi: the row is added, but its id could not be read, so the Plan was not written; move it with work-axi move <id> --parent <epic>\n' >&2
  exit 0
fi
if [ "$make_epic" = 1 ] && ! work-axi add epic "$epic" --parent "$INITIATIVE" --name "$NEW_EPIC" --home "$PLAN_LABEL" --by firstmate >/dev/null; then
  finish+=("$(printf 'work-axi add epic %q --parent %q --name %q --home %q' "$epic" "$INITIATIVE" "$NEW_EPIC" "$PLAN_LABEL")")
fi
if [ "${#finish[@]}" -gt 0 ] || ! fm_plan_record "$PLAN_LABEL" "$id" "$title" "$kind" "$epic"; then
  command="$(printf 'work-axi add task %q --name %q --home %q' "$id" "${title:0:120}" "$PLAN_LABEL")"
  [ -z "$epic" ] || command="$command $(printf -- '--parent %q' "$epic")"
  finish+=("$command")
  printf 'fm-tasks-axi: the row is added, but the Plan was not written. Finish with:\n' >&2
  printf '  %s\n' "${finish[@]}" >&2
elif [ -n "$UNSORTED" ]; then
  work-axi note "$id" "Unsorted: $UNSORTED" --by firstmate >/dev/null \
    || printf 'fm-tasks-axi: could not note why %s is unsorted; run: work-axi note %q %q\n' "$id" "$id" "Unsorted: $UNSORTED" >&2
fi
exit 0
