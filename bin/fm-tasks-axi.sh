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
#   - tasks-axi missing from PATH;
#   - a caller-supplied --file, because this command owns the addressing and
#     tasks-axi would silently let the last --file win;
#   - `add` (or its `create` alias) with --start, so neither spelling places a
#     row In flight without the dispatch artifacts bin/fm-spawn.sh creates -
#     the task record, status file, and inbox that go with the row - which such
#     a row would lack, counting as live work nobody is doing that nothing
#     later would notice (`start <id>` stays a documented direct transition);
#   - `done` (or its `close` alias) on a captain question carrying neither a
#     recorded captain answer nor a supersession pointer, and `prune` when any
#     row it would archive is such a question; when `done`/`close` on another
#     task would archive one through Done retention, archiving is skipped with
#     `--no-prune` and a plain reason on stderr;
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

cd "$FM_BACKLOG_AXI_ROOT" || fail "cannot enter the backlog root $FM_BACKLOG_AXI_ROOT"

has_help_arg() {
  local a
  for a in "$@"; do
    case "$a" in -h|--help) return 0 ;; esac
  done
  return 1
}

guard_archive_args() {
  local sub=${1:-} abs_data a next_opt='' target_id='' no_prune=0 keep='' state='done' show rc
  shift || return 0
  has_help_arg "$@" && return 0
  abs_data=$(fm_backlog_data_absolute "$DATA") || return 0
  case "$sub" in
    done|close)
      for a in "$@"; do
        if [ -n "$next_opt" ]; then
          [ "$next_opt" != keep ] || keep=$a
          next_opt=''
          continue
        fi
        case "$a" in
          --no-prune) no_prune=1 ;;
          --keep) next_opt=keep ;;
          --keep=*) keep=${a#--keep=} ;;
          --pr|--report|--note|--backend) next_opt=skip ;;
          --*) ;;
          *)
            [ -n "$target_id" ] || target_id=$a
            ;;
        esac
      done
      if [ -n "$target_id" ]; then
        rc=0
        show=$(fm_backlog_row_show "$abs_data" "$target_id" --full) || rc=$?
        if [ "$rc" -eq 0 ]; then
          if fm_backlog_show_is_unanswered_captain_question "$show"; then
            fail "refusing to close captain question $target_id with neither a recorded captain answer nor a replacement pointer; use bin/fm-captain-hold.sh answer $target_id --decision-file <path> or bin/fm-captain-hold.sh supersede $target_id --by <replacement-id>"
          fi
        elif ! printf '%s\n' "$show" | grep -q '^code: NOT_FOUND$'; then
          fail "could not read $target_id before closing: $(printf '%s\n' "$show" | sed -n '1p')"
        fi
      fi
      if [ "$no_prune" = 0 ] && [ -n "$FM_BACKLOG_AXI_FILE" ]; then
        [ -n "$keep" ] || keep=$(fm_backlog_markdown_done_keep "$FM_BACKLOG_AXI_ROOT")
        case "$keep" in
          ''|*[!0-9]*) ;;
          *)
            if ! fm_backlog_unanswered_archive_candidates "$abs_data" "done" "$keep" "$target_id"; then
              ARGS+=(--no-prune)
              printf 'fm-tasks-axi: skipped Done archiving because captain question %s has neither a recorded answer nor a replacement pointer\n' \
                "$FM_BACKLOG_ARCHIVE_BLOCKED_IDS" >&2
            fi
            ;;
        esac
      fi
      ;;
    prune)
      for a in "$@"; do
        if [ -n "$next_opt" ]; then
          case "$next_opt" in
            keep) keep=$a ;;
            state) state=$a ;;
          esac
          next_opt=''
          continue
        fi
        case "$a" in
          --keep) next_opt=keep ;;
          --keep=*) keep=${a#--keep=} ;;
          --state) next_opt=state ;;
          --state=*) state=${a#--state=} ;;
          --backend) next_opt=skip ;;
        esac
      done
      if [ -n "$FM_BACKLOG_AXI_FILE" ]; then
        [ -n "$keep" ] || keep=$(fm_backlog_markdown_done_keep "$FM_BACKLOG_AXI_ROOT")
        case "$keep" in
          ''|*[!0-9]*) ;;
          *)
            if ! fm_backlog_unanswered_archive_candidates "$abs_data" "$state" "$keep"; then
              fail "refusing to archive unanswered captain question $FM_BACKLOG_ARCHIVE_BLOCKED_IDS (no recorded answer or replacement pointer); record the answer with bin/fm-captain-hold.sh answer or point to its replacement with bin/fm-captain-hold.sh supersede"
            fi
            ;;
        esac
      fi
      ;;
  esac
}

case "${1:-}" in
  done|close|prune)
    guard_archive_args "${ARGS[@]+"${ARGS[@]}"}"
    ;;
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
exec tasks-axi ${ARGS[@]+"${ARGS[@]}"}
