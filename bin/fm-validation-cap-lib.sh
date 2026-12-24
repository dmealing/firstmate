#!/usr/bin/env bash
# fm-validation-cap-lib.sh - temporary cap: one validation run at a time, on
# this whole machine, for one named project.
#
# Temporary: one project's test step needs so much memory that several at once
# push the machine into swap. Delete this file, its call in
# bin/fm-validation-admit.sh, and the docs that name it once that project's own
# fix lands.
#
# Setting: the machine-wide file
# ${FM_VALIDATION_CAP_FILE:-${XDG_CONFIG_HOME:-$HOME/.config}/firstmate/validation-cap}
# holds repo=<owner>/<name>. File present: that project is capped for every home
# on this machine. File absent: no cap. A worktree belongs to the project when
# its git origin names that repository, over ssh or https. An optional second
# line, local=<absolute path>, adds the worktrees whose origin is exactly that
# local folder.
#
# A start waits while any of these is true, and never cancels anything:
#   slot      Another run of the project is active and has not finished its test
#             step, or another caller was told to go and its run has not
#             appeared yet. A run past its tests (waiting on document, lint,
#             push, PR, or CI) does not hold the slot. A run waiting at a
#             question before or in its tests does, because answering it starts
#             tests without passing here; after CAP_PARKED_MAX seconds
#             unanswered it is treated as abandoned and stops holding.
#   memory    The kernel reports memory pressure (macOS
#             kern.memorystatus_vm_pressure_level at 2 or more), available
#             memory is under the floor, or the machine writes CAP_SWAP_MB or
#             more to swap within CAP_SAMPLE seconds. Swap space in use is not
#             judged: macOS keeps it high long after a shortage ends. An
#             unreadable probe is not judged.
#   database  The no-mistakes run database cannot be read.
#   state     The lock or the claim beside the start file is unusable.
#
# Slot claim: a go writes <start file>.cap-claim under the start-file lock
# (bin/fm-validation-admit.sh), which closes the gap between the check and the
# run's appearance. The claim ends when a run on the claimed branch appears,
# when the claiming session dies, or after CAP_CLAIM_MAX seconds. The caller's
# own branch never blocks itself.
#
# Test command: tests run by hand never appear in the run database, so a claim
# made with hold belongs to the calling process instead. It lasts exactly as
# long as that process, with no time limit, and blocks every other caller. A
# hold that replaces the caller's own live go claim is brought back, with its
# original time, process and branch, once fm_validation_cap_release names its
# claim file, its own line, and the earlier line to restore - but only while
# the claim file still shows the hold as that caller's own.
#
# Memory notice: the first memory hold writes <start file>.cap-memory and leaves
# one machine note in the caller's firstmate inbox (bin/fm-inbox.sh). The hold
# ends, with one more note to that same home, at the first check that finds
# memory fine and the last short reading CAP_SETTLE seconds old, so a brief dip
# does not repeat the pair.
#
# Source it with cap_bin set to the directory of the Firstmate scripts, then
# call these directly, never in a command substitution:
#   fm_validation_cap_on              0 when the setting names a project
#                                     (sets cap_repo and cap_local)
#   fm_validation_cap_applies <dir>   0 when <dir> is a worktree of that project
#   fm_validation_cap_try <dir> claim|hold
#       sets cap_verdict (go|wait), cap_reason, and the printable cap_line; a
#       hold also sets cap_claim, cap_own_claim, and cap_prior for release.
#   fm_validation_cap_release <claim file> <own line> <earlier line>
#       after a held test command ends, restores the earlier line (or clears
#       the file when there was none) while the claim file still matches the
#       own line.

# The sourcing script sets cap_bin and reads the cap_ results; fm_host_probe sets host_os.
# shellcheck disable=SC2034,SC2154
CAP_PARKED_MAX=1800
CAP_CLAIM_MAX=900
CAP_SETTLE=300
CAP_SAMPLE=3
CAP_SWAP_MB=64

# _cap_slug <git url>: lower-case owner/name.
_cap_slug() {
  printf '%s\n' "$1" | tr '[:upper:]' '[:lower:]' | sed 's#/*$##; s#\.git$##; s#^.*[/:]\([^/:]*/[^/:]*\)$#\1#'
}

# _cap_setting <file> <key>: the first value of that key.
_cap_setting() {
  sed -n "s/^[[:space:]]*$2[[:space:]]*=[[:space:]]*\\([^[:space:]#]*\\).*/\\1/p" "$1" 2>/dev/null | head -1
}

fm_validation_cap_on() {
  local file line
  file=${FM_VALIDATION_CAP_FILE:-${XDG_CONFIG_HOME:-$HOME/.config}/firstmate/validation-cap}
  cap_repo='' cap_local=''
  [ -e "$file" ] || return 1
  # Both values go into a query, so only plain name and path characters pass.
  line=$(_cap_setting "$file" local)
  case "$line" in
    '') ;;
    *[!A-Za-z0-9._/-]*|[!/]*) echo "validation-cap: $file has an unusable local=<absolute path> line, which is ignored" >&2 ;;
    *) cap_local=$line ;;
  esac
  line=$(_cap_setting "$file" repo)
  case "$line" in
    *[!A-Za-z0-9._/-]*|*/*/*|/*|*/) line= ;;
    */*) cap_repo=$(_cap_slug "$line") ;;
  esac
  [ -n "$cap_repo" ] && return 0
  echo "validation-cap: $file has no usable repo=<owner>/<name> line, so no project is capped" >&2
  return 1
}

fm_validation_cap_applies() {
  local url
  fm_validation_cap_on || return 1
  url=$(git -C "$1" remote get-url origin 2>/dev/null) || return 1
  [ -n "$url" ] || return 1
  [ "$url" = "$cap_local" ] || [ "$(_cap_slug "$url")" = "$cap_repo" ]
}

# _cap_memory: sets cap_short (what is short, or empty) and cap_mem (the readings).
_cap_memory() {
  local level='' before='' after='' mb=unknown floor=${cfg_min_avail_gb:-8}
  # shellcheck disable=SC2016 # awk, not the shell, expands these.
  local read_swap='/page size of/{p=$8} /^Swapouts:/{sub(/\./, "", $2); printf "%d", $2 * p / 1048576}'
  cap_short=
  fm_host_probe
  if [ "$host_os" = Darwin ]; then
    level=$(sysctl -n kern.memorystatus_vm_pressure_level 2>/dev/null)
    before=$(vm_stat 2>/dev/null | awk "$read_swap")
    sleep "$CAP_SAMPLE"
    after=$(vm_stat 2>/dev/null | awk "$read_swap")
  fi
  if fm_host_probe_uint "$level"; then
    [ "$level" -lt 2 ] || cap_short="kernel memory pressure"
  else
    level=unknown
  fi
  if [ -n "$probe_avail_gb" ] && awk -v a="$probe_avail_gb" -v b="$floor" 'BEGIN{exit !(a < b)}'; then
    cap_short="${cap_short:+$cap_short, }low available memory"
  fi
  if fm_host_probe_uint "$before" && fm_host_probe_uint "$after"; then
    mb=$((after - before))
    [ "$mb" -lt "$CAP_SWAP_MB" ] || cap_short="${cap_short:+$cap_short, }swap growing"
  fi
  cap_mem="pressure=$level avail_gb=${probe_avail_gb:-unknown} min_avail_gb=$floor swapped_out_mb=$mb"
}

# _cap_runs <db> <since>: one line per run of the capped project, branch last:
#   H|<run id>|<test step status>|<branch>  a run that holds the slot
#   N|||<branch>                            a run created at or after <since>
_cap_runs() {
  local mine="select r.*, t.status as test from runs r join repos p on p.id = r.repo_id
    left join step_results t on t.run_id = r.id and t.step_name = 'test'
    where substr(replace(lower(p.upstream_url) || '|', '.git|', '|'), -$((${#cap_repo} + 2))) in ('/$cap_repo|', ':$cap_repo|')
      or ('$cap_local' <> '' and p.upstream_url = '$cap_local')"
  sqlite3 -readonly -cmd '.timeout 5000' "$1" "
    select 'H|' || id || '|' || coalesce(test, 'not started') || '|' || branch from ($mine)
      where status not in ('completed', 'failed', 'cancelled', 'ci_monitor_interrupted')
        and coalesce(test, '') not in ('completed', 'skipped')
        and (awaiting_agent_since is null or $cap_now - awaiting_agent_since < $CAP_PARKED_MAX);
    select 'N|||' || branch from ($mine) where created_at >= $2;" 2>&1
}

_cap_recent() {  # <epoch> <max age>
  fm_host_probe_uint "$1" && [ "$1" -le "$cap_now" ] && [ $((cap_now - $1)) -lt "$2" ]
}

_cap_pid_sum() { fm_pid_identity "$1" 2>/dev/null | cksum | tr ' ' .; }

# _cap_judge <db> <claim|hold>: decide under the lock. Sets cap_verdict,
# cap_reason, cap_detail, and cap_note (begin|clear, with cap_since and cap_home).
_cap_judge() {
  local rows kind id test branch at='' pid='' sum='' claimed='' last='' life=$CAP_CLAIM_MAX
  cap_verdict='wait'
  cap_note=
  cap_prior=
  [ ! -e "$cap_claim" ] || IFS='|' read -r at pid sum claimed < "$cap_claim"
  # No branch name holds a colon, so a hold: claim never matches a branch below.
  case "$claimed" in hold:*) life=$cap_now ;; esac
  _cap_recent "$at" "$life" || at=
  if [ -n "$at" ] && [ -n "$pid" ]; then
    fm_pid_alive "$pid" && [ "$(_cap_pid_sum "$pid")" = "$sum" ] || at=
  fi
  if ! rows=$(_cap_runs "$1" "${at:-$cap_now}"); then
    cap_reason=database cap_detail="cannot read $1: $(printf '%s' "$rows" | tr '\n' ' ')"
    return
  fi
  while IFS='|' read -r kind id test branch; do
    case "$kind" in
      H) [ "$2" != hold ] && [ -n "$cap_branch" ] && [ "$branch" = "$cap_branch" ] && continue
         cap_reason=slot cap_detail="run $id on $branch has not finished its tests (test step: $test)"
         return ;;
      N) [ "$branch" != "$claimed" ] || at= ;;
    esac
  done <<ROWS
$rows
ROWS
  if [ -n "$at" ] && { [ -z "$cap_branch" ] || [ "$claimed" != "$cap_branch" ]; }; then
    cap_reason=slot cap_detail="${claimed:-another caller} was told to start $((cap_now - at))s ago and its run has not appeared"
    case "$claimed" in hold:*) cap_detail="a test command on ${claimed#hold:} has run for $((cap_now - at))s (process $pid)" ;; esac
    return
  fi
  # Past here, a non-empty $at is this caller's own, still-live go claim.
  [ "$2" != hold ] || [ -z "$at" ] || cap_prior="$at|$pid|$sum|$claimed"

  cap_since='' cap_home=''
  [ ! -e "$cap_hold" ] || IFS='|' read -r cap_since last cap_home < "$cap_hold"
  cap_reason=memory
  if [ -n "$cap_short" ]; then
    cap_detail="$cap_short"
    [ -n "$cap_prior" ] || rm -f "$cap_claim"
    fm_host_probe_uint "$cap_since" && _cap_recent "$last" "$CAP_SETTLE" || cap_since=$cap_now cap_home=$FM_HOME
    printf '%s|%s|%s\n' "$cap_since" "$cap_now" "$cap_home" > "$cap_hold"
    cap_note=begin
    return
  fi
  if _cap_recent "$last" "$CAP_SETTLE"; then
    cap_detail="memory was short $((cap_now - last))s ago and must stay fine for ${CAP_SETTLE}s"
    return
  fi
  claimed=$cap_branch
  if [ "$2" = hold ]; then
    pid=$$ claimed="hold:$cap_branch"
  else
    pid=$(fm_harness_ancestry_pid) || pid=
  fi
  sum=
  [ -z "$pid" ] || sum=$(_cap_pid_sum "$pid")
  if ! printf '%s|%s|%s|%s\n' "$cap_now" "$pid" "$sum" "$claimed" 2>/dev/null > "$cap_claim"; then
    cap_reason=state cap_detail="cannot write $cap_claim"
    return
  fi
  [ "$2" != hold ] || cap_own_claim="$cap_now|$pid|$sum|$claimed"
  if [ -n "$cap_since" ]; then rm -f "$cap_hold"; cap_note=clear; fi
  cap_verdict=go cap_reason=free cap_detail="no other run of $cap_repo is testing"
}

# fm_validation_cap_release <claim file> <own line> <earlier line>: after a
# held test command ends, bring back the own-branch go claim it replaced (or
# clear the hold when there was none), but only while <claim file> still
# holds exactly <own line>, i.e. the slot is still this command's own.
fm_validation_cap_release() {
  local cur
  [ -n "$1" ] && [ -n "$2" ] || return 0
  { IFS= read -r cur < "$1"; } 2>/dev/null
  [ "$cur" = "$2" ] || return 0
  if [ -n "$3" ]; then
    printf '%s\n' "$3" 2>/dev/null > "$1"
  else
    rm -f "$1"
  fi
}

fm_validation_cap_try() {
  local start lock text
  start=${FM_VALIDATION_START_FILE:-${XDG_STATE_HOME:-$HOME/.local/state}/firstmate/validation-start}
  lock="$start.lock" cap_claim="$start.cap-claim" cap_hold="$start.cap-memory" cap_note=
  cap_branch=$(git -C "$1" symbolic-ref --quiet --short HEAD 2>/dev/null) || cap_branch=
  # shellcheck source=bin/fm-wake-lib.sh
  . "$cap_bin/fm-wake-lib.sh"
  # shellcheck source=bin/fm-session-lock-lib.sh
  . "$cap_bin/fm-session-lock-lib.sh"
  # shellcheck source=bin/fm-nm-run-lib.sh
  . "$cap_bin/fm-nm-run-lib.sh"
  _cap_memory
  if mkdir -p "${start%/*}" 2>/dev/null && fm_lock_acquire_wait_max "$lock" 5 2>/dev/null; then
    cap_now=$(date +%s)
    _cap_judge "$(fm_nm_state_db "$1")" "$2"
    fm_lock_release "$lock"
  else
    cap_verdict='wait' cap_reason=state cap_detail="cannot take $lock"
  fi
  if [ -n "$cap_note" ]; then
    case "$cap_note" in
      begin) text="Validation starts for $cap_repo are on hold: $cap_short ($cap_mem). They wait and start by themselves once memory recovers." ;;
      clear) text="Validation starts for $cap_repo are no longer on hold: memory has recovered ($cap_mem)." ;;
    esac
    # One request id per episode, so every held check repeats the note safely.
    FM_HOME=$cap_home "$cap_bin/fm-inbox.sh" note --machine --request-id "validation-cap-$cap_since-$cap_note" -- "$text" >/dev/null 2>&1 ||
      cap_detail="$cap_detail; the memory note to $cap_home failed"
  fi
  cap_line="validation-cap: $cap_verdict reason=$cap_reason repo=$cap_repo $cap_mem - $cap_detail"
}
