#!/usr/bin/env bash
# fm-validation-admit.sh - say whether this host has the headroom to start a
# new no-mistakes validation run now, optionally waiting until it does.
#
# Usage:
#   fm-validation-admit.sh [--wait <seconds>] [--interval <seconds>] [-- <test command>...]
#
# A worker runs it immediately before the `no-mistakes axi run` that starts a
# NEW run (never before reattaching to a run that already exists), as its
# generated instructions say. It is not a run queue: it keeps no order, no
# waiting list, and no per-project or per-home state. A deferral is advice
# with a bounded wait, never a stop: the worker starts its run once this
# returns, whatever the verdict, so a host that stays busy delays a start but
# never strands it. The one exception is the capped project below.
#
# Start spacing (with --wait only): the 1-minute load average lags a freshly
# started run by about a minute, so load alone cannot see a start that just
# happened. One machine-wide file holds the time of the latest reserved start
# slot, kept in ${FM_VALIDATION_START_FILE:-${XDG_STATE_HOME:-$HOME/.local/state}/firstmate/validation-start}
# and read and updated only under the portable lock of bin/fm-wake-lib.sh. A
# run reserves the slot FM_VALIDATION_START_SPACING seconds (default 90) after
# the recorded one, clamped to the end of its own remaining wait, waits until
# it, then judges load. A missing, unreadable, or malformed file, or one dated
# past the end of the remaining wait, never blocks a run: it admits as if no
# run had started. When the lock cannot be taken within 5 seconds the run
# skips spacing and judges load at once.
#
# Headroom is this host's own 1-minute load average and available memory
# (bin/fm-host-probe-lib.sh): the run defers while load1 is over the load
# limit (default 2.5 times the logical core count) or available memory
# (MemAvailable on Linux) is under the memory floor (default 8 GB). A probe
# that cannot be read is not judged, so an unprobeable host admits.
#
# Settings: optional home-local config/validation-admit (under
# FM_CONFIG_OVERRIDE or FM_HOME/config) with optional key=value lines:
#   max-load1=<number>      override the 1-minute load limit
#   min-avail-gb=<number>   override the minimum available memory in GB
# Blank lines and # comments are ignored; an absent, unreadable, or unusable
# value keeps its default so a broken file never blocks a start.
#
# Without --wait it judges once. With --wait it first sleeps a random 0 to
# interval/2 seconds, then waits out the start spacing, then judges; while
# deferred it sleeps interval plus a random 0 to interval/2 seconds (at least
# 1) and judges again, until it admits or the summed sleep reaches the wait.
# --interval defaults to 60 and may be 0.
#
# Output: one line on stdout:
#   validation-admit: <admit|defer> reason=<ok|load|memory|load,memory>
#     load1=<X|unknown> cores=<N|unknown> max_load1=<X|unknown>
#     avail_gb=<X|unknown> min_avail_gb=<X> waited_s=<N>
# (one physical line).
#
# Capped project (temporary, off unless a machine-wide setting names one;
# bin/fm-validation-cap-lib.sh owns the setting and the rules): in a worktree of
# that project only, after the line above, the start also waits for the one
# machine-wide slot and for memory. That wait is not advice and --wait does not
# bound it, except in a home with config/wait-no-turns, whose workers block in
# the foreground and must get a return. It prints one "validation-cap: wait"
# line each time the reason changes and a final "validation-cap: go" line. When
# it returns still waiting, the last line is "validation-cap: wait", the exit
# status is 75, and the worker must run this again instead of starting its run.
#
# Test command: for the capped project's tests run by hand, outside a validation
# run. Without --wait it takes no start-spacing slot and does not wait on load
# (with --wait, the spacing and load wait above come first, as for any start).
# It then waits for the one capped-project slot, and for memory as a capped
# start does, with no time limit - even in a home with config/wait-no-turns -
# replacing, and later restoring, any live go claim of its own branch - then
# runs the command with the caller's own LC_ALL restored (set or unset, as the
# caller had it; the script's own LC_ALL=C used above never reaches the
# command) and exits with
# the command's status; the command keeps the slot until it ends, however it
# ends. The one bound is a home with config/wait-no-turns when --wait is
# passed: there the wait is bounded by --wait, the command has not run while
# it is still waiting, and the exit status is then 75.
#
# Environment: FM_HOME, FM_ROOT_OVERRIDE, and FM_CONFIG_OVERRIDE resolve
# config/validation-admit; FM_VALIDATION_START_FILE and
# FM_VALIDATION_START_SPACING set the start-spacing file and window.
#
# Exit status: 0 admit, 75 defer (still deferred when --wait ran out) or a
# capped project still waiting, 2 a usage error.
set -u
fm_had_lc_all=0 fm_caller_lc_all=''
if [ "${LC_ALL+x}" = x ]; then fm_had_lc_all=1; fm_caller_lc_all=$LC_ALL; fi
export LC_ALL=C

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/fm-host-probe-lib.sh
. "$SCRIPT_DIR/fm-host-probe-lib.sh"
# shellcheck source=bin/fm-validation-cap-lib.sh
. "$SCRIPT_DIR/fm-validation-cap-lib.sh"

FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
ADMIT_CONFIG="$CONFIG/validation-admit"

DEFAULT_LOAD_PER_CORE=2.5
DEFAULT_MIN_AVAIL_GB=8

usage() { echo "usage: fm-validation-admit.sh [--wait <seconds>] [--interval <seconds>] [-- <test command>...]" >&2; exit 2; }

is_num() {  # non-negative decimal
  case "${1:-}" in ''|*[!0-9.]*|*.*.*|.*|*.) return 1 ;; esac
}

trim() {
  local s=$1
  s=${s#"${s%%[![:space:]]*}"}
  s=${s%"${s##*[![:space:]]}"}
  printf '%s' "$s"
}

load_config() {
  local line key val
  cfg_max_load1=''
  cfg_min_avail_gb=$DEFAULT_MIN_AVAIL_GB
  [ -f "$ADMIT_CONFIG" ] && [ -r "$ADMIT_CONFIG" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%%#*}
    line=$(trim "$line")
    [ -n "$line" ] || continue
    case "$line" in *=*) ;; *) continue ;; esac
    key=$(trim "${line%%=*}")
    val=$(trim "${line#*=}")
    is_num "$val" || continue
    case "$key" in
      max-load1) cfg_max_load1=$val ;;
      min-avail-gb) cfg_min_avail_gb=$val ;;
    esac
  done < "$ADMIT_CONFIG"
}

wait_s=
interval=60
while [ "$#" -gt 0 ]; do
  case "$1" in
    -h|--help) sed -n '2,/^set -u/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
    --wait) [ "$#" -ge 2 ] || usage; wait_s=$2; shift 2 ;;
    --interval) [ "$#" -ge 2 ] || usage; interval=$2; shift 2 ;;
    --) shift; [ "$#" -gt 0 ] || usage; break ;;
    *) usage ;;
  esac
done
if [ -n "$wait_s" ]; then fm_host_probe_uint "$wait_s" || usage; fi
fm_host_probe_uint "$interval" || usage

# judge: sets verdict, reason, max_load1, avail_gb, min_avail_gb from a fresh probe.
judge() {
  local reasons=''
  load1='' cores='' probe_avail_gb=''
  fm_host_probe
  avail_gb=${probe_avail_gb:-unknown}
  min_avail_gb=$(awk -v m="$cfg_min_avail_gb" 'BEGIN{printf "%.2f", m}')
  max_load1=unknown
  if [ -n "$cfg_max_load1" ]; then
    max_load1=$(awk -v m="$cfg_max_load1" 'BEGIN{printf "%.2f", m}')
  elif [ "$cores" != unknown ]; then
    max_load1=$(awk -v c="$cores" -v f="$DEFAULT_LOAD_PER_CORE" 'BEGIN{printf "%.2f", c * f}')
  fi
  if [ "$load1" != unknown ] && [ "$max_load1" != unknown ] && awk -v a="$load1" -v b="$max_load1" 'BEGIN{exit !(a > b)}'; then
    reasons=load
  fi
  if [ "$avail_gb" != unknown ] && awk -v a="$avail_gb" -v b="$min_avail_gb" 'BEGIN{exit !(a < b)}'; then
    reasons="${reasons:+$reasons,}memory"
  fi
  if [ -n "$reasons" ]; then
    verdict=defer reason=$reasons
  else
    verdict=admit reason=ok
  fi
}

# nap <base>: sleep base plus a random 0..interval/2 seconds, adding it to waited.
nap() {
  local s=$(( $1 + (interval > 1 ? RANDOM % (interval / 2 + 1) : 0) ))
  [ -n "$wait_s" ] && [ $((waited + s)) -gt "$wait_s" ] && s=$((wait_s - waited))
  [ "$s" -gt 0 ] && sleep "$s"
  waited=$((waited + s))
}

# space_start: under the start lock, reserve the next machine-wide start slot
# within the remaining wait, then sleep until it.
space_start() {
  local lock="$START_FILE.lock" now limit last='' slot
  # shellcheck source=bin/fm-wake-lib.sh
  . "$SCRIPT_DIR/fm-wake-lib.sh" >/dev/null 2>&1 || return 0
  fm_lock_acquire_wait_max "$lock" 5 2>/dev/null || return 0
  now=$(date +%s)
  limit=$((now + wait_s - waited))
  [ ! -f "$START_FILE" ] || { IFS= read -r last < "$START_FILE"; } 2>/dev/null || last=
  fm_host_probe_uint "$last" && [ "$last" -le "$limit" ] || last=0
  slot=$((last + spacing))
  [ "$slot" -gt "$now" ] || slot=$now
  [ "$slot" -le "$limit" ] || slot=$limit
  printf '%s\n' "$slot" 2>/dev/null > "$START_FILE"
  fm_lock_release "$lock" 2>/dev/null
  [ "$slot" -gt "$now" ] || return 0
  sleep $((slot - now))
  waited=$((waited + slot - now))
}

# cap_wait <claim|hold>: hold a capped project's start until it may go; 1 when
# still waiting.
cap_wait() {
  local said=''
  cap_bin=$SCRIPT_DIR cap_verdict='' cap_reason='' cap_line='' cap_claim='' cap_own_claim='' cap_prior=''
  # Asked again on every pass, so turning the setting off releases a waiting run.
  while fm_validation_cap_applies "$PWD"; do
    fm_validation_cap_try "$PWD" "$1"
    [ "$cap_reason" = "$said" ] || printf '%s\n' "$cap_line"
    said=$cap_reason
    [ "$cap_verdict" = wait ] || return 0
    if [ -e "$CONFIG/wait-no-turns" ] && { [ "$1" != hold ] || [ -n "$wait_s" ]; }; then
      [ -n "$wait_s" ] && [ "$waited" -lt "$wait_s" ] || return 1
      nap "$(( interval > 0 ? interval : 1 ))"
    elif [ -n "$wait_s" ] || [ "$1" = hold ]; then
      sleep $(( (interval > 0 ? interval : 1) + (interval > 1 ? RANDOM % (interval / 2 + 1) : 0) ))
    else
      return 1
    fi
  done
}

START_FILE="${FM_VALIDATION_START_FILE:-${XDG_STATE_HOME:-$HOME/.local/state}/firstmate/validation-start}"
spacing=${FM_VALIDATION_START_SPACING:-90}
fm_host_probe_uint "$spacing" || spacing=90
load_config

waited=0
if [ -n "$wait_s" ]; then
  nap 0
  mkdir -p "$(dirname "$START_FILE")" 2>/dev/null && space_start
fi
judge
while [ "$verdict" = defer ] && [ -n "$wait_s" ] && [ "$waited" -lt "$wait_s" ]; do
  nap "$(( interval > 0 ? interval : 1 ))"
  judge
done

printf 'validation-admit: %s reason=%s load1=%s cores=%s max_load1=%s avail_gb=%s min_avail_gb=%s waited_s=%s\n' \
  "$verdict" "$reason" "$load1" "$cores" "$max_load1" "$avail_gb" "$min_avail_gb" "$waited"
if [ "$#" -gt 0 ]; then
  cap_wait hold || exit 75
  claim_file=$cap_claim own_claim=$cap_own_claim prior_claim=$cap_prior
  if [ "$fm_had_lc_all" = 1 ]; then
    LC_ALL="$fm_caller_lc_all" "$@"; rc=$?
  else
    env -u LC_ALL "$@"; rc=$?
  fi
  fm_validation_cap_release "$claim_file" "$own_claim" "$prior_claim"
  exit "$rc"
fi
cap_wait claim || exit 75
[ "$verdict" = admit ] || exit 75
exit 0
