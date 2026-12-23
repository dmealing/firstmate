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
exec tasks-axi ${ARGS[@]+"${ARGS[@]}"}
