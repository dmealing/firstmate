#!/usr/bin/env bash
# Shared helpers for tests that drive a real remote job worker.

# Bash 5.2 (the hosted Ubuntu runners' shell) drops a trapped signal that lands
# while it is parsing a command substitution: the trap never runs and stderr
# gains "trap: line N: unexpected EOF". A TERM-stopped worker substitutes on
# every loop, so call this after each TERM: it sends another only for a signal
# bash reports it lost, and returns once the worker exited or [done-file] exists.
# The caller's own assertion judges the outcome.
await_term() {  # <pid> <worker-stderr> [done-file]
  local pid=$1 err=$2 done_file=${3:-} answered=0 lost deadline=$((SECONDS + 10))
  while [ "$SECONDS" -lt "$deadline" ]; do
    case "$(ps -o state= -p "$pid" 2>/dev/null)" in ''|Z*) return 0 ;; esac
    [ -z "$done_file" ] || [ ! -e "$done_file" ] || return 0
    lost=$(grep -c 'trap: line [0-9]*: unexpected EOF' "$err" 2>/dev/null) || true
    if [ "${lost:-0}" -gt "$answered" ]; then
      answered=$lost
      kill -TERM "$pid" 2>/dev/null || true
    fi
    sleep 0.05
  done
}
