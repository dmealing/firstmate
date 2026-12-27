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
#   fm_quarterdeck_questions_in_plan <config-dir>
#       0 when Quarterdeck is on and its flag file says `questions=plan`, so
#       questions, answers and holds are written straight to the Plan.
#
#   fm_quarterdeck_home_id <home> <config-dir>
#       Prints this home's id: the flag file's `home-id=` when set, else the
#       second mate identity in <home>/.fm-secondmate-home, else `main`.
#
#   fm_quarterdeck_ledger
#       Prints the resolved directory of the ledger this environment writes to:
#       QUARTERDECK_HOME, else the page command's default.
#
#   fm_quarterdeck_ledger_is_default
#       0 when that is the default ledger, the one the installed user units and
#       the shared port serve.
#
#   fm_quarterdeck_claim <home> <home-id>
#       Let <home> use <home-id> on the current ledger, claiming it when nobody
#       has. One home owns one id per ledger, recorded as the owner's resolved
#       path in <ledger>.homes/<home-id>, beside the ledger so the record can
#       never describe a different one. A record whose directory is gone is
#       taken over. Returns 0 when <home> owns the id, 1 when another existing
#       home does (one error on stderr names it and the ways out), and 2, with
#       nothing printed, when that cannot be determined. Publish and listen
#       only on 0. The caller must have sourced bin/fm-wake-lib.sh.
#
#   fm_quarterdeck_label <home> <config-dir>
#       Prints the display label: the flag file's `label=`, else the home id.
#
#   fm_quarterdeck_cli <config-dir>
#       Prints Quarterdeck's AXI command: the flag file's `cli=` when set and on
#       PATH, else the first of `firstmate-quarterdeck` and `attention-axi` on
#       PATH. Returns 1 when none is installed.
#
#   fm_quarterdeck_without_home <command> [<args>...]
#       Replaces the calling shell, so call it in a subshell or background job,
#       with the command without the caller's home settings, listed once in
#       FM_QUARTERDECK_HOME_SETTINGS: every variable that bin/fm-inbox.sh and
#       the scripts it loads read to choose a home, state, data, config, or code
#       folder. The page serves every home, so a page that kept them would send
#       the captain's notes to the home that happened to start it.
#
#   fm_quarterdeck_actor <home>
#       Prints who is closing a card when the captain is not: `dispatcher` for
#       the unattended dispatcher, else the second mate identity in
#       <home>/.fm-secondmate-home, else `firstmate`.
#
#   fm_quarterdeck_resolve <cli> <seconds> <key> [<reason>] [<by>] [<decision>]
#       Runs `<cli> resolve <key>`, adding `--reason`, `--by`, and `--decision`
#       only when `resolve --help` declares them, probed once per process. The
#       caller must have sourced bin/fm-timeout-lib.sh.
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
#       counter while the stamp, and so the call, stay the same. A hold with no
#       stamp reuses only an item that records the same occurrence. An
#       item whose occurrence records a replaced question is never reused.
#       An item the captain replied to in words is the call for as long as the
#       task asks that exact question, whatever its stamp and occurrence.
#
#   fm_quarterdeck_question <question>
#       The form of a question an item record keeps, for exact comparison.
#
#   fm_quarterdeck_replied <state> <task-id> <question>
#       Prints `<key-occurrence>:<stamp>` of the item of <task-id> on which the
#       captain replied to exactly <question>, 1 when there is none.
#
#   fm_quarterdeck_call_occurrence <key-occurrence>
#       The call's own occurrence behind a key occurrence. A key of 1000 or
#       more is a card an earlier version published again for the same call:
#       the call's occurrence times 1000, plus a count.
#
#   fm_quarterdeck_replaced <record-json> <occurrence>
#       0 when the record's resolution for <occurrence> is the reconcile
#       bin/fm-captain-hold.sh writes for a replaced question, 1 else.
#
#   fm_quarterdeck_answer_pending <rec-file> <show-json>
#       0 when the shown item holds a captain answer this home has not applied
#       (answered and unacknowledged, or deferred for a retry), 1 when it does
#       not, 2 when the status cannot be read.
#
#   fm_quarterdeck_task_answers <state> <config-dir> <seconds> <task-id>
#       0 when none of the task's items holds a pending answer, 1 when one
#       does, 2 when an item's status cannot be read. The caller must have
#       sourced bin/fm-timeout-lib.sh.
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
#   fm_quarterdeck_card_open <state> <task-id> [<occurrence>]
#       0 when this home records an open Quarterdeck item for <task-id> (and
#       <occurrence>, when given) under state/quarterdeck/items/ (or the legacy
#       state/attention/items/), 1 else.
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

FM_QUARTERDECK_HOME_SETTINGS=(
  FM_HOME FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE
  FM_ROOT STATE DATA CONFIG FM_WAKE_QUEUE FM_WAKE_QUEUE_LOCK
)

fm_quarterdeck_without_home() {  # <command> [<args>...]
  unset "${FM_QUARTERDECK_HOME_SETTINGS[@]}"
  exec "$@"
}

# A separate ledger must hold whichever page command is installed and wherever
# it is run from: the legacy command and server read only ATTENTION_AXI_HOME,
# and a relative path would name a new ledger in each directory.
if [ -n "${QUARTERDECK_HOME:-}" ]; then
  case "$QUARTERDECK_HOME" in /*) ;; *) QUARTERDECK_HOME="$PWD/$QUARTERDECK_HOME" ;; esac
  export QUARTERDECK_HOME ATTENTION_AXI_HOME="$QUARTERDECK_HOME"
fi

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

fm_quarterdeck_questions_in_plan() {  # <config-dir>
  fm_quarterdeck_enabled "$1" && [ "$(fm_quarterdeck_conf "$1" questions)" = plan ]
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

fm_quarterdeck_actor() {  # <home>
  local id=''
  if [ "${FM_SUPERVISION_ACTOR:-}" = decision ]; then
    printf 'dispatcher\n'
    return 0
  fi
  if [ -f "$1/.fm-secondmate-home" ] && [ ! -L "$1/.fm-secondmate-home" ]; then
    id=$(head -1 "$1/.fm-secondmate-home" 2>/dev/null || true)
  fi
  case "$id" in
    ''|*[!A-Za-z0-9._-]*) printf 'firstmate\n' ;;
    *) printf '%s\n' "$id" ;;
  esac
}

FM_QUARTERDECK_RESOLVE_HELP_PROBED=0
FM_QUARTERDECK_RESOLVE_HELP=''

fm_quarterdeck_resolve() {  # <cli> <seconds> <key> [<reason>] [<by>] [<decision>]
  local cli=$1 seconds=$2 reason=${4:-} by=${5:-} decision=${6:-}
  local -a args=(resolve "$3")
  if [ "$FM_QUARTERDECK_RESOLVE_HELP_PROBED" = 0 ]; then
    FM_QUARTERDECK_RESOLVE_HELP_PROBED=1
    FM_QUARTERDECK_RESOLVE_HELP=$(fm_run_timed "$seconds" "$cli" resolve --help 2>/dev/null) \
      || FM_QUARTERDECK_RESOLVE_HELP=''
  fi
  case "$FM_QUARTERDECK_RESOLVE_HELP" in
    *'--reason'*) [ -z "$reason" ] || args+=(--reason "$(printf '%s' "$reason" | tr '\t\r\n' '   ' | cut -c1-300)") ;;
  esac
  case "$FM_QUARTERDECK_RESOLVE_HELP" in
    *'--by'*) [ -z "$by" ] || args+=(--by "$(printf '%s' "$by" | tr '\t\r\n' '   ' | cut -c1-128)") ;;
  esac
  case "$FM_QUARTERDECK_RESOLVE_HELP" in
    *'--decision'*) [ -z "$decision" ] || args+=(--decision "$(printf '%s' "$decision" | tr '\t\r\n' '   ' | cut -c1-300)") ;;
  esac
  fm_run_timed "$seconds" "$cli" "${args[@]}" >/dev/null 2>&1
}

fm_quarterdeck_real_dir() { (CDPATH='' cd -P -- "$1" 2>/dev/null && pwd -P); }

fm_quarterdeck_ledger() {
  local dir=${QUARTERDECK_HOME:-${XDG_DATA_HOME:-$HOME/.local/share}/firstmate-quarterdeck} parent
  while [ "$dir" != "${dir%/}" ] && [ "$dir" != / ]; do dir=${dir%/}; done
  # Before the ledger exists its parent is resolved, so the answer stays the
  # same once the page command has created it.
  fm_quarterdeck_real_dir "$dir" && return 0
  parent=$(fm_quarterdeck_real_dir "${dir%/*}/") || parent=${dir%/*}
  printf '%s/%s\n' "${parent%/}" "${dir##*/}"
}

fm_quarterdeck_ledger_is_default() {
  [ -n "${QUARTERDECK_HOME:-}" ] || return 0
  [ "$(fm_quarterdeck_ledger)" = "$(QUARTERDECK_HOME='' fm_quarterdeck_ledger)" ]
}

# 0 when the record lets <home> in, 1 when another existing home owns the id,
# 2 when the record cannot be read, 3 when the id is free to take.
fm_quarterdeck_claim_check() {  # <record> <home>
  local owner=''
  [ -e "$1" ] || return 3
  [ -r "$1" ] || return 2
  IFS= read -r owner < "$1" || true
  [ -n "$owner" ] && [ -d "$owner" ] || return 3
  [ "$owner" = "$2" ] || [ "$owner" -ef "$2" ] && return 0
  printf 'fm-quarterdeck: home id "%s" on this Quarterdeck ledger belongs to another home, %s; nothing was published. Point QUARTERDECK_HOME at a separate ledger, or set a different home-id= in config/quarterdeck\n' \
    "${1##*/}" "$owner" >&2
  return 1
}

fm_quarterdeck_claim() {  # <home> <home-id>
  local home ledger dir tmp rc=0
  home=$(fm_quarterdeck_real_dir "$1") || return 2
  ledger=$(fm_quarterdeck_ledger)
  (umask 077; mkdir -p "${ledger%/*}/") 2>/dev/null || return 2
  dir="$(fm_quarterdeck_ledger).homes"
  fm_quarterdeck_claim_check "$dir/$2" "$home" || rc=$?
  [ "$rc" -eq 3 ] || return "$rc"
  (umask 077; mkdir -p "$dir") 2>/dev/null || return 2
  fm_lock_acquire_wait_max "$dir/.lock" "${FM_QUARTERDECK_LOCK_SECONDS:-${FM_ATTENTION_LOCK_SECONDS:-30}}" || return 2
  rc=0
  fm_quarterdeck_claim_check "$dir/$2" "$home" || rc=$?
  if [ "$rc" -eq 3 ]; then
    rc=2
    if tmp=$(umask 077; mktemp "$dir/.claim.XXXXXX" 2>/dev/null); then
      if printf '%s\n' "$home" > "$tmp" && mv -f -- "$tmp" "$dir/$2"; then rc=0; else rm -f -- "$tmp"; fi
    fi
  fi
  fm_lock_release "$dir/.lock" 2>/dev/null || true
  return "$rc"
}

# 0 when the page command's `add --help` text declares the topic flags.
fm_quarterdeck_help_has_topic() {  # <help-text>
  case "$1" in *'--topic '*'--topic-title '*) return 0 ;; *) return 1 ;; esac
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

fm_quarterdeck_question() {  # <question>
  printf '%s' "$(printf '%s' "$1")" | cksum | tr -d ' '
}

fm_quarterdeck_replied() {  # <state> <task-id> <question>
  local file question
  question=$(fm_quarterdeck_question "$3")
  for file in "$(fm_quarterdeck_items_dir "$1")/$2".*.*.rec; do
    [ -n "$(fm_quarterdeck_rec_get "$file" captain_replied)" ] || continue
    [ "$(fm_quarterdeck_rec_get "$file" question)" = "$question" ] || continue
    fm_quarterdeck_parse_key "$(fm_quarterdeck_rec_get "$file" key)" || continue
    [ "$FM_QUARTERDECK_KEY_TASK" = "$2" ] || continue
    printf '%s:%s\n' "$FM_QUARTERDECK_KEY_OCCURRENCE" "$FM_QUARTERDECK_KEY_STAMP"
    return 0
  done
  return 1
}

fm_quarterdeck_call_generation() {  # <state> <record-json>
  local generation task stamp file name occ best='' best_file='' eff_occ
  generation=$(fm_quarterdeck_generation "$2") || return 1
  stamp=${generation#*:}
  task=$(jq -r '.id // empty' <<<"$2")
  ! fm_quarterdeck_replied "$1" "$task" "$(jq -r '.hold_reason // ""' <<<"$2")" || return 0
  for file in "$(fm_quarterdeck_items_dir "$1")/$task".*."$stamp".rec "$1/attention/items/$task".*."$stamp".rec; do
    [ -e "$file" ] || continue
    name=${file##*/}
    name=${name%".$stamp.rec"}
    occ=${name##*.}
    [ "${name%.*}" = "$task" ] || continue
    case "$occ" in ''|*[!0-9]*) continue ;; esac
    [ "$stamp" != 0 ] || [ "$(fm_quarterdeck_rec_get "$file" occurrence)" = "${generation%:*}" ] || continue
    if [ -z "$best" ] || [ "$occ" -gt "$best" ]; then
      best=$occ
      best_file=$file
    fi
  done
  if [ -n "$best" ]; then
    eff_occ=$(fm_quarterdeck_rec_get "$best_file" occurrence)
    [ -n "$eff_occ" ] || eff_occ=$best
    if ! fm_quarterdeck_replaced "$2" "$eff_occ"; then
      printf '%s:%s\n' "$best" "$stamp"
      return 0
    fi
  fi
  printf '%s\n' "$generation"
}

fm_quarterdeck_call_occurrence() {  # <key-occurrence>
  if [ "$1" -ge 1000 ]; then printf '%s\n' $(($1 / 1000)); else printf '%s\n' "$1"; fi
}

fm_quarterdeck_replaced() {  # <record-json> <occurrence>
  jq -e --argjson occurrence "$2" '
    [.body_lines[]?] as $lines
    | [range(0; $lines | length)
        | select($lines[.] | test("^Resolution recorded by fm-(captain|decision)-hold\\.$"))] as $starts
    | (($starts | length) - $occurrence) as $idx
    | $idx >= 0
      and ($lines[$starts[$idx] : ($starts[$idx + 1] // ($lines | length))] as $blk
        | any($blk[]; . == "Resolution mode: reconciled")
          and any(range(0; $blk | length); $blk[.] == "Reconciliation evidence:"
            and ($blk[. + 1] // "" | test("^Replaced (by a new captain question on this task|question \\()"))))
  ' <<<"$1" >/dev/null
}

fm_quarterdeck_answer_pending() {  # <rec-file> <show-json>
  local state
  state=$(jq -r '.item | select(.status != null) | "\(.status) \(.acknowledged // false)"' <<<"$2" 2>/dev/null) || return 2
  case "$state" in
    '') return 2 ;;
    'answered true') [ -n "$(fm_quarterdeck_rec_get "$1" deferred)" ] ;;
    'answered '*) return 0 ;;
    *) return 1 ;;
  esac
}

fm_quarterdeck_task_answers() {  # <state> <config-dir> <seconds> <task-id>
  local file key cli show rc
  for file in "$(fm_quarterdeck_items_dir "$1")/$4".*.rec "$1/attention/items/$4".*.rec; do
    [ -e "$file" ] || continue
    key=$(fm_quarterdeck_rec_get "$file" key)
    fm_quarterdeck_parse_key "$key" && [ "$FM_QUARTERDECK_KEY_TASK" = "$4" ] || continue
    cli=$(fm_quarterdeck_cli "$2") || return 2
    if ! show=$(fm_run_timed "$3" "$cli" show "$key" --json 2>&1); then
      case "$show" in *"no item with key"*) continue ;; esac
      return 2
    fi
    rc=0
    fm_quarterdeck_answer_pending "$file" "$show" || rc=$?
    [ "$rc" -ne 0 ] || return 1
    [ "$rc" -eq 1 ] || return 2
  done
  return 0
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

fm_quarterdeck_card_open() {  # <state> <task-id> [<occurrence>]
  local f name stamp occ rec_occ
  for f in "$(fm_quarterdeck_items_dir "$1")/$2".*.*.rec "$1/attention/items/$2".*.*.rec; do
    [ -e "$f" ] || continue
    name=${f##*/}
    name=${name%.rec}
    stamp=${name##*.}
    name=${name%.*}
    occ=${name##*.}
    [ "${name%.*}" = "$2" ] || continue
    case "$occ:$stamp" in *[!0-9:]*|:*|*:) continue ;; esac
    rec_occ=$(fm_quarterdeck_rec_get "$f" occurrence)
    [ -n "$rec_occ" ] || rec_occ=$occ
    [ -z "${3:-}" ] || [ "$rec_occ" = "$3" ] || continue
    return 0
  done
  return 1
}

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
