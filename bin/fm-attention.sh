#!/usr/bin/env bash
# fm-attention.sh - one-release compatibility wrapper for bin/fm-quarterdeck.sh.
#
# Usage: same as bin/fm-quarterdeck.sh (docs/quarterdeck.md).
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec "$SCRIPT_DIR/fm-quarterdeck.sh" "$@"
