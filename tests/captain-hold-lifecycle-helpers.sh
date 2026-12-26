#!/usr/bin/env bash
# tests/captain-hold-lifecycle-helpers.sh - shared setup for the captain question
# suites: tests/fm-captain-hold-lifecycle.test.sh,
# tests/fm-captain-hold-answers.test.sh, tests/fm-captain-hold-channels.test.sh,
# tests/fm-captain-hold-reconcile.test.sh, and
# tests/fm-captain-hold-records.test.sh.
#
# Source this from a captain question test file:
#   # shellcheck source=tests/captain-hold-lifecycle-helpers.sh
#   . "$(dirname "${BASH_SOURCE[0]}")/captain-hold-lifecycle-helpers.sh"
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$ROOT/bin/fm-timeout-lib.sh"

TEARDOWN="$ROOT/bin/fm-teardown.sh"
BEARINGS="$ROOT/bin/fm-bearings-snapshot.sh"
TMP_ROOT=$(fm_test_tmproot fm-captain-hold)
TASKS_AXI_BIN=$(command -v tasks-axi || true)

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }
command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; exit 0; }

# shellcheck source=tests/captain-hold-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/captain-hold-helpers.sh"

# Every fresh home asks the same capability questions of the same tasks-axi, and
# the parent walks ask who launched the suite. Answer both once.
replay_tasks_axi_probes "$TMP_ROOT/replaybin"
fm_fake_blind_ancestry "$TMP_ROOT/replaybin"
export PATH="$TMP_ROOT/replaybin:$PATH"
