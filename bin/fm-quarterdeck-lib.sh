#!/usr/bin/env bash
# fm-quarterdeck-lib.sh - shared helpers for opt-in Quarterdeck.
#
# Sourced, never executed. bin/fm-quarterdeck.sh (the publisher, sync, and web
# server keeper) and bin/fm-procevent-quarterdeck.sh (the answer listener) both
# need the same reading of the flag file, the same home identity, the same CLI
# name, and the same item keys, so those live here once.
# docs/quarterdeck.md owns the contract these helpers implement.
#
#   fm_quarterdeck_config_file <config-dir>
#       Prints the active flag file path: config/quarterdeck when present, else
#       the one-release compatibility alias config/attention-ledger when
#       present; returns 1 when neither exists.
#
#   fm_quarterdeck_enabled <config-dir>
#       0 when config/quarterdeck or config/attention-ledger exists, 1 else.
#
#   fm_quarterdeck_conf <config-dir> <key>
#       Prints the last `<key>=<value>` setting in the active flag file,
#       trimmed, or nothing. The flag file's presence turns Quarterdeck on; its
#       optional lines tune it. Blank lines and `#` comments are ignored.
#
#   fm_quarterdeck_home_id <home> <config-dir>
#       Prints this home's id: the flag file's `home-id=` when set, else the
#       second mate identity in <home>/.fm-secondmate-home, else `main`.
#
#   fm_quarterdeck_label <home> <config-dir>
#       Prints the display label: the flag file's `label=`, else the home id.
#
#   fm_quarterdeck_cli <config-dir>
#       Prints Quarterdeck's AXI command: the flag file's `cli=` when set and on
#       PATH, else the first of `firstmate-quarterdeck` and `attention-axi` on
#       PATH. Returns 1 when none is installed.
#
#   fm_quarterdeck_generation <record-json>
#       Prints `<occurrence>:<stamp>` for one fleet-snapshot backlog record: the
#       count of its resolution records plus one (bin/fm-captain-hold.sh's
#       parent-channel counter), and its hold-set timestamp compacted to digits
#       (0 without one), so every hold lifecycle gets a new key.
#
#   fm_quarterdeck_call_generation <state> <record-json>
#       The generation to key the record's current call by: the record's own
#       generation, except that when this home already published an item for
#       the same task under the same non-zero hold-set stamp, that item's
#       generation. `answer` and `park` write their resolution record before
#       the task leaves the captain hold, so an interrupted one raises the
#       counter while the stamp, and so the call, stay the same.
#
#   fm_quarterdeck_same_call <occurrence> <stamp> <generation>
#       0 when an item keyed <occurrence>:<stamp> is for the call <generation>
#       names: the same non-zero hold-set stamp, or for a hold with no stamp
#       the same counter. Only a new hold lifecycle writes a new stamp.
#
#   fm_quarterdeck_key <home-id> <task-id> <generation>
#       Prints `fm:<home-id>:<task-id>:<occurrence>:<stamp>`.
#
#   fm_quarterdeck_parse_key <key>
#       Splits a key into FM_QUARTERDECK_KEY_HOME, FM_QUARTERDECK_KEY_TASK,
#       FM_QUARTERDECK_KEY_OCCURRENCE, and FM_QUARTERDECK_KEY_STAMP; returns 1
#       for anything else.
#
#   fm_quarterdeck_parse_notice <key>
#       Splits a notice's key, `fm-news:<home-id>:<id>`, into
#       FM_QUARTERDECK_KEY_HOME and FM_QUARTERDECK_NOTICE_ID; returns 1 for
#       anything else. A notice has no per-key record.
#
#   fm_quarterdeck_source_id <home-id>
#       Prints the answer listener's process-event source id,
#       `quarterdeck-<home-id>`.
#
#   fm_quarterdeck_legacy_source_id <home-id>
#       Prints the legacy pre-rename source id, `attention-<home-id>`, kept for
#       one release so already-registered listeners keep working without
#       duplication.
#
#   fm_quarterdeck_items_dir <state>, fm_quarterdeck_rec_path <state> <key>
#       The per-key item records under state/quarterdeck/items/, one
#       `<task>.<occurrence>.<stamp>.rec` file of `field=value` lines per
#       published key. Any legacy records under state/attention/items/ are
#       migrated automatically under the home-local lock.
#
#   fm_quarterdeck_rec_get <rec-file> <field>, fm_quarterdeck_rec_set <rec-file> <field> <value>
#       Read the last value of a field, or atomically replace it (one line).
#
#   fm_quarterdeck_lock <state>, fm_quarterdeck_unlock <state>
#       The home-local lock every record update takes. Hold it only around
#       record and page updates, never across a bin/fm-captain-hold.sh call,
#       because that script calls back into Quarterdeck while it holds a task's
#       control lock. The caller must have sourced bin/fm-wake-lib.sh.

# shellcheck disable=SC2034  # Read by the scripts that source this library.
FM_QUARTERDECK_KEY_HOME=
# shellcheck disable=SC2034
FM_QUARTERDECK_KEY_TASK=
# shellcheck disable=SC2034
FM_QUARTERDECK_KEY_OCCURRENCE=
# shellcheck disable=SC2034
FM_QUARTERDECK_KEY_STAMP=
# shellcheck disable=SC2034
FM_QUARTERDECK_NOTICE_ID=

fm_quarterdeck_slug_valid() {  # <value>
  case "${1-}" in
    ''|.*|*[!A-Za-z0-9._-]*) return 1 ;;
  esac
  [ "${#1}" -le 128 ]
}

fm_quarterdeck_config_file() {  # <config-dir>
  if [ -e "$1/quarterdeck" ]; then
    printf '%s/quarterdeck\n' "$1"
  elif [ -e "$1/attention-ledger" ]; then
    printf '%s/attention-ledger\n' "$1"
  else
    return 1
  fi
}

fm_quarterdeck_enabled() {  # <config-dir>
  [ -e "$1/quarterdeck" ] || [ -e "$1/attention-ledger" ]
}

fm_quarterdeck_conf() {  # <config-dir> <key>
  local file
  file=$(fm_quarterdeck_config_file "$1") || return 0
  [ -f "$file" ] || return 0
  awk -v key="$2" '
    /^[[:space:]]*(#|$)/ { next }
    {
      line = $0
      sub(/^[[:space:]]+/, "", line)
      split(line, parts, "=")
      name = parts[1]
      sub(/[[:space:]]+$/, "", name)
      if (name != key) next
      value = substr(line, index(line, "=") + 1)
      sub(/^[[:space:]]+/, "", value)
      sub(/[[:space:]]+$/, "", value)
      found = value
    }
    END { if (found != "") print found }
  ' "$file"
}

fm_quarterdeck_home_id() {  # <home> <config-dir>
  local id marker="$1/.fm-secondmate-home"
  id=$(fm_quarterdeck_conf "$2" home-id)
  if [ -z "$id" ] && [ -f "$marker" ] && [ ! -L "$marker" ]; then
    id=$(head -1 "$marker" 2>/dev/null || true)
  fi
  [ -n "$id" ] || id=main
  fm_quarterdeck_slug_valid "$id" || return 1
  [ "${#id}" -le 54 ] || return 1
  printf '%s\n' "$id"
}

fm_quarterdeck_label() {  # <home> <config-dir>
  local label
  label=$(fm_quarterdeck_conf "$2" label)
  [ -n "$label" ] || label=$(fm_quarterdeck_home_id "$1" "$2") || return 1
  printf '%s\n' "$label"
}

fm_quarterdeck_cli() {  # <config-dir>
  local configured name
  configured=$(fm_quarterdeck_conf "$1" cli)
  for name in $configured firstmate-quarterdeck attention-axi; do
    case "$name" in */*|-*) continue ;; esac
    if command -v "$name" >/dev/null 2>&1; then
      printf '%s\n' "$name"
      return 0
    fi
  done
  return 1
}

fm_quarterdeck_generation() {  # <record-json>
  jq -r '
    (([.body_lines[]? | select(test("^Resolution recorded by fm-(captain|decision)-hold\\.$"))] | length) + 1 | tostring)
    + ":" + ((.hold_set // "") | gsub("[^0-9]"; "") | if . == "" then "0" else . end)' <<<"$1"
}

fm_quarterdeck_call_generation() {  # <state> <record-json>
  local generation task stamp file name occ best=''
  generation=$(fm_quarterdeck_generation "$2") || return 1
  stamp=${generation#*:}
  if [ "$stamp" != 0 ]; then
    task=$(jq -r '.id // empty' <<<"$2")
    for file in "$(fm_quarterdeck_items_dir "$1")/$task".*."$stamp".rec "$1/attention/items/$task".*."$stamp".rec; do
      [ -e "$file" ] || continue
      name=${file##*/}
      name=${name%".$stamp.rec"}
      occ=${name##*.}
      [ "${name%.*}" = "$task" ] || continue
      case "$occ" in ''|*[!0-9]*) continue ;; esac
      if [ -z "$best" ] || [ "$occ" -lt "$best" ]; then best=$occ; fi
    done
  fi
  if [ -n "$best" ]; then
    printf '%s:%s\n' "$best" "$stamp"
  else
    printf '%s\n' "$generation"
  fi
}

fm_quarterdeck_same_call() {  # <occurrence> <stamp> <generation>
  if [ "$2" != 0 ]; then
    [ "$2" = "${3#*:}" ]
  else
    [ "${3#*:}" = 0 ] && [ "$1" = "${3%%:*}" ]
  fi
}

fm_quarterdeck_key() {  # <home-id> <task-id> <generation>
  printf 'fm:%s:%s:%s\n' "$1" "$2" "$3"
}

fm_quarterdeck_parse_key() {  # <key>
  local key=${1-} rest home task occurrence stamp
  FM_QUARTERDECK_KEY_HOME=
  FM_QUARTERDECK_KEY_TASK=
  FM_QUARTERDECK_KEY_OCCURRENCE=
  FM_QUARTERDECK_KEY_STAMP=
  case "$key" in fm:*:*:*:*) ;; *) return 1 ;; esac
  rest=${key#fm:}
  home=${rest%%:*}
  rest=${rest#*:}
  task=${rest%%:*}
  rest=${rest#*:}
  occurrence=${rest%%:*}
  stamp=${rest#*:}
  fm_quarterdeck_slug_valid "$home" || return 1
  fm_quarterdeck_slug_valid "$task" || return 1
  case "$occurrence" in ''|*[!0-9]*|0*) return 1 ;; esac
  case "$stamp" in ''|*[!0-9]*) return 1 ;; esac
  # shellcheck disable=SC2034  # Read by the scripts that source this library.
  FM_QUARTERDECK_KEY_HOME=$home
  # shellcheck disable=SC2034
  FM_QUARTERDECK_KEY_TASK=$task
  # shellcheck disable=SC2034
  FM_QUARTERDECK_KEY_OCCURRENCE=$occurrence
  # shellcheck disable=SC2034
  FM_QUARTERDECK_KEY_STAMP=$stamp
}

fm_quarterdeck_parse_notice() {  # <key>
  local rest
  FM_QUARTERDECK_KEY_HOME=
  FM_QUARTERDECK_NOTICE_ID=
  case "${1-}" in fm-news:*:*) ;; *) return 1 ;; esac
  rest=${1#fm-news:}
  fm_quarterdeck_slug_valid "${rest%%:*}" || return 1
  fm_quarterdeck_slug_valid "${rest#*:}" || return 1
  # shellcheck disable=SC2034  # Read by the scripts that source this library.
  FM_QUARTERDECK_KEY_HOME=${rest%%:*}
  # shellcheck disable=SC2034
  FM_QUARTERDECK_NOTICE_ID=${rest#*:}
}

fm_quarterdeck_source_id() {  # <home-id>
  printf 'quarterdeck-%s\n' "$1"
}

fm_quarterdeck_legacy_source_id() {  # <home-id>
  printf 'attention-%s\n' "$1"
}

fm_quarterdeck_items_dir() { printf '%s/quarterdeck/items\n' "$1"; }

fm_quarterdeck_rec_path() {  # <state> <key>
  fm_quarterdeck_parse_key "$2" || return 1
  printf '%s/%s.%s.%s.rec\n' "$(fm_quarterdeck_items_dir "$1")" \
    "$FM_QUARTERDECK_KEY_TASK" "$FM_QUARTERDECK_KEY_OCCURRENCE" "$FM_QUARTERDECK_KEY_STAMP"
}

fm_quarterdeck_rec_get() {  # <rec-file> <field>
  [ -f "$1" ] || return 0
  sed -n "s/^$2=//p" "$1" | tail -1
}

fm_quarterdeck_rec_set() {  # <rec-file> <field> <value>
  local file=$1 field=$2 value tmp
  value=$(printf '%s' "$3" | tr '\n\r\t' '   ')
  tmp=$(umask 077; mktemp "$file.XXXXXX") || return 1
  if { [ ! -f "$file" ] || grep -v "^$field=" "$file"; printf '%s=%s\n' "$field" "$value"; } > "$tmp" \
    && mv -f -- "$tmp" "$file"; then
    return 0
  fi
  rm -f -- "$tmp"
  return 1
}

fm_quarterdeck_migrate_items() {  # <state> (caller holds fm_quarterdeck_lock)
  local legacy_dir="$1/attention/items" items_dir file base
  [ -d "$legacy_dir" ] || return 0
  items_dir=$(fm_quarterdeck_items_dir "$1")
  (umask 077; mkdir -p "$items_dir") || return 1
  for file in "$legacy_dir"/*.rec; do
    [ -e "$file" ] || continue
    base=${file##*/}
    if [ ! -e "$items_dir/$base" ]; then
      mv -f -- "$file" "$items_dir/$base" || return 1
    else
      rm -f -- "$file" || true
    fi
  done
  rmdir "$legacy_dir" 2>/dev/null || true
  rmdir "$1/attention" 2>/dev/null || true
}

fm_quarterdeck_lock() {  # <state>
  (umask 077; mkdir -p "$(fm_quarterdeck_items_dir "$1")") || return 1
  fm_lock_acquire_wait_max "$1/quarterdeck/.lock" \
    "${FM_QUARTERDECK_LOCK_SECONDS:-${FM_ATTENTION_LOCK_SECONDS:-30}}" || return 1
  if ! fm_quarterdeck_migrate_items "$1"; then
    fm_quarterdeck_unlock "$1"
    return 1
  fi
}

fm_quarterdeck_unlock() {  # <state>
  fm_lock_release "$1/quarterdeck/.lock" 2>/dev/null || true
}
