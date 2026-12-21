#!/usr/bin/env bash
# fm-attention-lib.sh - one-release compatibility wrapper for
# bin/fm-quarterdeck-lib.sh.
#
# Sourced, never executed. Exposes the legacy fm_attention_* helpers and
# FM_ATTENTION_KEY_* variables backed by bin/fm-quarterdeck-lib.sh so external
# callers keep working for one release (docs/quarterdeck.md).

_FM_ATTENTION_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/fm-quarterdeck-lib.sh
. "$_FM_ATTENTION_LIB_DIR/fm-quarterdeck-lib.sh"
unset _FM_ATTENTION_LIB_DIR

# shellcheck disable=SC2034  # Read by legacy callers that source this library.
FM_ATTENTION_KEY_HOME=
# shellcheck disable=SC2034
FM_ATTENTION_KEY_TASK=
# shellcheck disable=SC2034
FM_ATTENTION_KEY_OCCURRENCE=
# shellcheck disable=SC2034
FM_ATTENTION_KEY_STAMP=

fm_attention_slug_valid() { fm_quarterdeck_slug_valid "$@"; }
fm_attention_conf() { fm_quarterdeck_conf "$@"; }
fm_attention_home_id() { fm_quarterdeck_home_id "$@"; }
fm_attention_label() { fm_quarterdeck_label "$@"; }
fm_attention_cli() { fm_quarterdeck_cli "$@"; }
fm_attention_generation() { fm_quarterdeck_generation "$@"; }
fm_attention_call_generation() { fm_quarterdeck_call_generation "$@"; }
fm_attention_same_call() { fm_quarterdeck_same_call "$@"; }
fm_attention_key() { fm_quarterdeck_key "$@"; }

fm_attention_parse_key() {  # <key>
  FM_ATTENTION_KEY_HOME=
  FM_ATTENTION_KEY_TASK=
  FM_ATTENTION_KEY_OCCURRENCE=
  FM_ATTENTION_KEY_STAMP=
  fm_quarterdeck_parse_key "$@" || return 1
  # shellcheck disable=SC2034
  FM_ATTENTION_KEY_HOME=$FM_QUARTERDECK_KEY_HOME
  # shellcheck disable=SC2034
  FM_ATTENTION_KEY_TASK=$FM_QUARTERDECK_KEY_TASK
  # shellcheck disable=SC2034
  FM_ATTENTION_KEY_OCCURRENCE=$FM_QUARTERDECK_KEY_OCCURRENCE
  # shellcheck disable=SC2034
  FM_ATTENTION_KEY_STAMP=$FM_QUARTERDECK_KEY_STAMP
}

fm_attention_source_id() { fm_quarterdeck_source_id "$@"; }
fm_attention_items_dir() { fm_quarterdeck_items_dir "$@"; }
fm_attention_rec_path() { fm_quarterdeck_rec_path "$@"; }
fm_attention_rec_get() { fm_quarterdeck_rec_get "$@"; }
fm_attention_rec_set() { fm_quarterdeck_rec_set "$@"; }
fm_attention_lock() { fm_quarterdeck_lock "$@"; }
fm_attention_unlock() { fm_quarterdeck_unlock "$@"; }
