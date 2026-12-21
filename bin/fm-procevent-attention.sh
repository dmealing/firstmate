#!/usr/bin/env bash
# fm-procevent-attention.sh - one-release compatibility wrapper for
# bin/fm-procevent-quarterdeck.sh.
#
# Kept so homes whose attention-<home-id> listener is still registered keep
# polling, feeding answers, autohandling, and retiring cleanly until they
# switch to quarterdeck-<home-id> (docs/quarterdeck.md).
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec "$SCRIPT_DIR/fm-procevent-quarterdeck.sh" "$@"
