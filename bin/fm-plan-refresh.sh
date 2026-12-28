#!/usr/bin/env bash
# fm-plan-refresh.sh - copy this home's records into the Quarterdeck Plan now.
#
# Usage: fm-plan-refresh.sh
#
# Starts `work-axi import <home> --home <label> --json` in the
# background and returns at once, so a change this home just recorded shows in
# the Plan without waiting for Quarterdeck's own timed refresh, which stays the
# backstop. Called after their own records are written by bin/fm-tasks-axi.sh
# (every successful backlog change), bin/fm-spawn.sh, bin/fm-teardown.sh, and
# bin/fm-captain-hold.sh (every recorded hold, answer, pause, and release).
#
# It can never change its caller: it always exits 0, prints nothing, and the
# background run has its own session, no inherited descriptors, and none of the
# caller's locks. A home the Plan does not copy (bin/fm-plan-parent-lib.sh owns
# that test) is left alone.
#
# One import runs per home at a time. state/.plan-refresh.wanted marks a change
# not yet copied; the run clears it before each import and imports again while
# it is back, so any number of changes during a run cost one more run and the
# last is never missed. state/.plan-refresh.lock names the running worker, and a
# dead worker's lock is reclaimed. A 30-second limit bounds each import. A
# failed import adds one line to state/plan-refresh.log, which is trimmed to its
# newest lines, and is not retried here. After its imports finish, the worker
# runs `work-axi check <home> --home <label> --json` once (also
# bounded at 30 seconds) and logs any differing lines whose field is `project`,
# `project.name`, `project.origin`, `project.list`, `estate`, `estate.folder`,
# or `approval`, naming each differing item; a reported difference is not a
# failed refresh.
#
# Both calls read work-axi's default question ledger (QUARTERDECK_HOME, the one
# this home's Quarterdeck uses), so a held task whose question is there is not
# reported as having none. A home whose questions live in the Plan
# (`questions=plan`, bin/fm-quarterdeck-lib.sh) adds `--no-ledger` to both.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"

refresh_start() {
  local label home state fd
  local -a detach=()
  # The worker runs from /, so a relative config or ledger folder is made
  # absolute here; sourcing the Quarterdeck library does that for the ledger.
  # shellcheck source=bin/fm-quarterdeck-lib.sh disable=SC1091
  . "$SCRIPT_DIR/fm-quarterdeck-lib.sh"
  local config=${FM_CONFIG_OVERRIDE:-$FM_HOME/config}
  case "$config" in /*) ;; *) config=$PWD/$config ;; esac
  # shellcheck source=bin/fm-plan-parent-lib.sh disable=SC1091
  . "$SCRIPT_DIR/fm-plan-parent-lib.sh"
  label=$(fm_plan_home_label "$FM_HOME" "$DATA") || return 0
  home=$(cd "$FM_HOME" && pwd) && state=$(cd "$STATE" && pwd) || return 0
  : > "$state/.plan-refresh.wanted" || return 0
  if command -v setsid >/dev/null 2>&1; then
    detach=(setsid)
  elif command -v perl >/dev/null 2>&1; then
    # shellcheck disable=SC2016 # Perl expands @ARGV.
    detach=(perl -MPOSIX -e 'POSIX::setsid(); exec @ARGV')
  fi
  (
    cd / || exit 0
    # An open lock file or pipe of the caller must not outlive it here.
    for fd in /dev/fd/*; do
      fd=${fd##*/}
      case "$fd" in 0|1|2|255|*[!0-9]*) ;; *) eval "exec $fd>&-" ;; esac
    done
    FM_HOME=$home FM_STATE_OVERRIDE=$state FM_CONFIG_OVERRIDE=$config \
      ${detach[@]+"${detach[@]}"} "$SCRIPT_DIR/fm-plan-refresh.sh" --_worker "$label" &
  )
}

refresh_log() {  # <text>
  local log="$STATE/plan-refresh.log" lines
  [ ! -L "$log" ] || return 0
  printf '[%s] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$1" >> "$log" || return 0
  lines=$(wc -l < "$log")
  [ "$lines" -gt 400 ] || return 0
  tail -n 200 "$log" > "$log.tmp" && mv -f -- "$log.tmp" "$log"
}

# Set LEDGER_ARGS to what keeps work-axi off a ledger that owns no questions.
ledger_args() {
  LEDGER_ARGS=()
  ! fm_quarterdeck_questions_in_plan "${FM_CONFIG_OVERRIDE:-$FM_HOME/config}" || LEDGER_ARGS=(--no-ledger)
}

refresh_import() {  # <label>
  local out rc=0
  ledger_args
  out=$(fm_run_timed 30 work-axi import "$FM_HOME" --home "$1" ${LEDGER_ARGS[@]+"${LEDGER_ARGS[@]}"} --json 2>&1) || rc=$?
  if [ "$rc" -eq 124 ]; then
    refresh_log "import stopped at its 30-second limit"
  elif [ "$rc" -ne 0 ]; then
    refresh_log "import failed with exit $rc: $(printf '%s' "$out" | tr '\t\r\n' '   ' | cut -c1-500)"
  fi
}

refresh_check() {  # <label>
  local out rc=0 diffs line
  ledger_args
  out=$(fm_run_timed 30 work-axi check "$FM_HOME" --home "$1" ${LEDGER_ARGS[@]+"${LEDGER_ARGS[@]}"} --json 2>&1) || rc=$?
  if [ "$rc" -eq 124 ]; then
    refresh_log "check stopped at its 30-second limit"
    return 0
  fi
  if [ -n "$out" ] && command -v jq >/dev/null 2>&1 \
    && jq -e 'type == "object" and (.differences | type == "array")' <<<"$out" >/dev/null 2>&1; then
    diffs=$(jq -r '
      .differences[]
      | select((.field // "") | IN("project", "project.name", "project.origin", "project.list", "estate", "estate.folder", "approval"))
      | "check diff [\(.field)] \(.item // "unknown"): file=\(.file // "-" | tostring | gsub("[\t\r\n]+"; " ")) db=\(.db // "-" | tostring | gsub("[\t\r\n]+"; " "))" + (if .issue then " issue=\(.issue | tostring | gsub("[\t\r\n]+"; " "))" else "" end)
    ' <<<"$out" 2>/dev/null) || diffs=
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      refresh_log "$(printf '%s' "$line" | cut -c1-500)"
    done <<<"$diffs"
    return 0
  fi
  if [ "$rc" -ne 0 ]; then
    refresh_log "check failed with exit $rc: $(printf '%s' "$out" | tr '\t\r\n' '   ' | cut -c1-500)"
  fi
}

refresh_worker() {  # <label>
  local wanted="$STATE/.plan-refresh.wanted" lock="$STATE/.plan-refresh.lock" did_import
  [ -d "$STATE" ] || return 0
  # shellcheck source=bin/fm-timeout-lib.sh disable=SC1091
  . "$SCRIPT_DIR/fm-timeout-lib.sh"
  # shellcheck source=bin/fm-quarterdeck-lib.sh disable=SC1091
  . "$SCRIPT_DIR/fm-quarterdeck-lib.sh"
  # shellcheck source=bin/fm-wake-lib.sh disable=SC1091
  . "$SCRIPT_DIR/fm-wake-lib.sh"
  # A mark left between the last look and the release belongs to a worker that
  # already gave up on the lock, so look again after releasing.
  while [ -e "$wanted" ]; do
    fm_lock_try_acquire "$lock" || return 0
    did_import=0
    while [ -e "$wanted" ]; do
      rm -f -- "$wanted" || break 2
      refresh_import "$1"
      did_import=1
    done
    [ "$did_import" -eq 0 ] || refresh_check "$1"
    fm_lock_release "$lock"
  done
  fm_lock_release "$lock"
}

case "${1:-}" in
  '') refresh_start </dev/null >/dev/null 2>&1 ;;
  --_worker) refresh_worker "$2" ;;
  -h|--help) sed -n '2,${/^#/!q;p;}' "$0" | sed 's/^# \{0,1\}//' ;;
  *) printf 'usage: fm-plan-refresh.sh\n' >&2; exit 2 ;;
esac
exit 0
