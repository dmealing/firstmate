#!/usr/bin/env bash
# fm-task-inbox-ack.sh - acknowledge handled steering-inbox records.
#
# Moves each named record of a task's steering inbox into its handled/
# directory and writes the receipt line for it, so the acknowledgement and its
# receipt come from this script rather than a model turn. A plain
# `mv <inbox>/NNN.msg <inbox>/handled/` remains a valid acknowledgement without
# a receipt. bin/fm-task-inbox-lib.sh (fm_task_inbox_ack) owns the layout, the
# receipt format, and where receipts are kept.
#
# Usage:
#   fm-task-inbox-ack.sh <inbox-dir> <NNN.msg>...
#
# Exit status: 0 when every record was acknowledged (or already was), 1 when any
# name was not a record of that inbox or could not be moved, 2 on a usage error.
set -u

case "${1:-}" in
  -h|--help)
    sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'
    exit 0
    ;;
esac
if [ "$#" -lt 2 ]; then
  echo "usage: fm-task-inbox-ack.sh <inbox-dir> <NNN.msg>..." >&2
  exit 2
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/fm-task-inbox-lib.sh
. "$SCRIPT_DIR/fm-task-inbox-lib.sh"

fm_task_inbox_ack "$@"
