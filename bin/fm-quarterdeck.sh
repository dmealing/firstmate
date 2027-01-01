#!/usr/bin/env bash
# fm-quarterdeck.sh - publish this home's captain calls to Quarterdeck.
#
# Usage:
#   fm-quarterdeck.sh publish <task-id> [created-row]
#   fm-quarterdeck.sh settle <task-id> <occurrence> [--reason <reason>] [--by <by>] [--decision <decision>] [--words <words>]
#   fm-quarterdeck.sh work-hold <task-id> <reason> [--kind <kind>] [--until YYYY-MM-DD] [--asked <words> | --stopped-by-team]
#   fm-quarterdeck.sh work-release <task-id> [<kind>]
#   fm-quarterdeck.sh note <task-id>
#   fm-quarterdeck.sh fyi [--author <author>] <id> <title> < <body>
#   fm-quarterdeck.sh sync
#   fm-quarterdeck.sh serve
#   fm-quarterdeck.sh listen [--start]
#   fm-quarterdeck.sh start
#   fm-quarterdeck.sh siblings <origin-task-id>
#   fm-quarterdeck.sh result [--response <id>] <key> <line>
#   fm-quarterdeck.sh reply <task-id> <answer>
#   fm-quarterdeck.sh url
#
# Opt-in per home: every command exits 0 doing nothing unless
# config/quarterdeck exists, so a producer that calls this pays one file
# test when Quarterdeck is off. docs/quarterdeck.md owns the contract, the
# item fields, and the flag file's optional settings; docs/configuration.md
# owns the flag entry.
#
# Quarterdeck is a view. The backlog owns every captain call, so anything this
# script writes to Quarterdeck can be rebuilt from the backlog by `sync`, and a
# failure here never changes the backlog. It talks to Quarterdeck only through
# its AXI command (resolved by fm_quarterdeck_cli in
# bin/fm-quarterdeck-lib.sh) and its --json output and exit codes; it never
# reads or writes Quarterdeck's own files and never calls its HTTP API.
#
# publish  Upsert the item for one task's current captain call, keyed
#          fm:<home-id>:<task-id>:<occurrence>:<stamp>, and retire any older
#          card for that task (with its recorded resolution, or as superseded
#          by the new card under the acting supervisor when an older kept card
#          has no resolution). A task that is not an open captain call publishes
#          nothing, and neither does a call whose card the captain already
#          replied to in words. bin/fm-captain-hold.sh calls this after `hold`, with
#          `created-row` only when that hold itself added the backlog row, so
#          Quarterdeck knows the row is the question and not a job. The mark is
#          kept in the item's record until a command that offers `--made-row`
#          has it; without that flag the question is sent all the same. When
#          the page command declares `--topic` and `--topic-title`, a call that
#          records an origin (unless held with `--unrelated`) carries it as its
#          topic so one origin's questions share a card.
# settle   Retire every item this home published for <task-id> up to and
#          including <occurrence>: an answered item not yet acknowledged is
#          acknowledged first, then the item is resolved, passing `--reason`,
#          `--by`, and `--decision` when `resolve --help` declares those flags
#          and falling back cleanly when it does not. A supervisor settle
#          (any `--by` other than `captain`) requires `--decision` with what
#          was decided as one short sentence the captain can read.
#          bin/fm-captain-hold.sh calls this whenever it publishes a `resolved`
#          parent line.
#          With `questions=plan`, `--words` is the captain's full answer; it is
#          written to the Plan first, or a supervisor's close is, and then the
#          item is retired. While the Plan is away the record stays for sync.
# work-hold, work-release
#          With `questions=plan`, record a hold on a task in the Plan with what
#          ends it, or lift its holds of one kind (`parked` unless named);
#          without it, do nothing. A task the Plan does not know is left
#          to the Plan refresh. A refusal by the Plan exits 2.
# note     Refresh one task's item after a reconcile note, replacing its result
#          line with `still open (checked <date>): <note>`.
# fyi      Post one FYI item that asks nothing, keyed fm-news:<home-id>:<id>,
#          so a repeat of the same id updates it, and record its author in the
#          fleet ledger (`fyi.posted`). It has no backlog record behind it, so
#          sync never touches it. bin/fm-decision.sh calls this and keeps the
#          words until this exits 0. The legacy `news` subcommand is refused
#          with or without --asks-nothing and names `fyi` and `fm-captain-hold`.
# sync     The completeness guarantee, run by the supervision cycle: make sure
#          the answer listener is registered, publish every open captain call
#          whose item changed or is missing from Quarterdeck (retiring any
#          older card for that live hold with its recorded resolution, or as
#          superseded by the new card under the acting supervisor), resolve an
#          item of a task that is no longer an open captain call only when a
#          resolution is recorded for that item's occurrence (without one the
#          item stays up and one `check: card-unrecorded <id>` notification
#          reports it, unless the captain already replied on that card; an
#          undecidable check leaves it alone), and, with
#          `auto-recheck-days=N`, file one re-check request per aged call at
#          most every N days, raising one `check: reconcile-request <id>`
#          notification for each newly filed request. Run by hand, it also
#          regroups the open calls by topic right after an update, keeping
#          their age, answers, and drafts.
# serve    Make sure exactly one machine-wide Quarterdeck server is up: adopt
#          an active user service, start an installed one, reuse a healthy
#          listener on the port, otherwise start the web command detached under
#          a machine-wide lock and without this home's own settings
#          (fm_quarterdeck_without_home). Prints `page: <url>`, then the
#          remote line `url` describes when there is one.
# listen   Bind and register this home's answer listener
#          (bin/fm-procevent-quarterdeck.sh, source `quarterdeck-<home-id>`)
#          when it is not registered yet; the supervision cycle starts it.
#          With --start it also starts that listener when it is not running and keeps it
#          running, for a home whose own supervision cycle is stopped
#          (bin/fm-idle-exit.sh).
# start    Session start: serve, then sync. Each step is best-effort.
# siblings Raise one `check: hold-sibling <id>` notification for each open
#          captain call whose recorded origin is <origin-task-id>, so a call
#          left behind when its originating work is cleaned up is re-checked
#          instead of lingering. bin/fm-teardown.sh calls this at cleanup.
# result   Write one line saying what this home did with the captain's answer
#          onto the item at <key>. When the page command offers a `result`
#          command, the line goes there as `--text <line>` where that command
#          declares the flag - the current page command requires it and refuses
#          a positional line - and positionally where it does not, with
#          `--response <id>` when that command declares it, and `--status`
#          when it declares that: `failed` when the line says `not applied:
#          ...`, `done` otherwise. Otherwise it becomes the body's final
#          `Result: <line>` line, replacing any
#          earlier one: written directly, so it also works after the item was
#          resolved, and kept on the record of a still-open item so a later
#          publish keeps it. bin/fm-procevent-quarterdeck.sh calls this; a
#          result Quarterdeck does not take is reported on stderr with the page
#          command's own error, and the caller stays non-fatal.
# reply    Put the team's answer to the captain's comment on the card he wrote
#          on, as the result line of that comment, and clear the card's `owed`
#          mark once the page (or, with `questions=plan`, the waiting file) has
#          it. The task and its hold stay as they are. A failed reply keeps the
#          mark, so running it again finishes it; with nothing owed it exits 1
#          and changes nothing. A comment sent meanwhile stays owed.
# url      Print the Quarterdeck link when the flag is on; print nothing
#          otherwise. The first line is always the bare link: the `url=`
#          setting when there is one, else the localhost link. Without that
#          setting, and only while Tailscale is up, a second line reads
#          `remote (while Tailscale is up): <url>`.
#
# With `questions=plan` in config/quarterdeck, publish, settle and result write
# the Plan directly through bin/fm-plan-questions-lib.sh, which owns the
# waiting file used while the Plan is away, and sync first reads that file
# back. Each command to the Plan is then bounded at 5 seconds. sync reads left
# over lines back after the setting is removed, too.
#
# Every command that writes to the page or listens first claims this home's id on
# the ledger (fm_quarterdeck_claim); a home whose id another home owns does
# neither and exits 1 with one error.
#
# Item state lives under state/quarterdeck/: one record per published key with
# its digest, close mode (done for a decision-only task, release for a work
# item held for the captain), the result line the listener attached, and
# `captain_replied` once the captain wrote words on the card, after which that
# key is never published again, and `owed` with the response id of a comment that
# waits for the team's answer. A card that ends by anyone but the captain while
# `owed` is set raises one `check: comment-unanswered` notification. Exit
# status: 0 on success, 1 when Quarterdeck could not be reached or updated
# (callers report and continue), 2 on usage errors.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"

die() { printf 'fm-quarterdeck: %s\n' "$1" >&2; exit 1; }
usage() { sed -n '2,/^set -u$/p' "${BASH_SOURCE[0]}" | sed '$d; s/^# \{0,1\}//'; exit 2; }

case "${1:-}" in
  publish|settle|work-hold|work-release|note|fyi|news|sync|serve|listen|start|siblings|result|reply|url) ;;
  -h|--help|help) usage ;;
  *) usage ;;
esac
COMMAND=$1
shift
if [ ! -e "$CONFIG/quarterdeck" ]; then
  exit 0
fi

# shellcheck source=bin/fm-quarterdeck-lib.sh
. "$SCRIPT_DIR/fm-quarterdeck-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-plan-parent-lib.sh
. "$SCRIPT_DIR/fm-plan-parent-lib.sh"
# shellcheck source=bin/fm-tasks-axi-lib.sh
. "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
# shellcheck source=bin/fm-backlog-transition-lib.sh
. "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
# shellcheck source=bin/fm-plan-questions-lib.sh
. "$SCRIPT_DIR/fm-plan-questions-lib.sh"
# shellcheck source=bin/fm-hold-reason-lib.sh
. "$SCRIPT_DIR/fm-hold-reason-lib.sh"

PLAN_ON=0
! fm_quarterdeck_questions_in_plan "$CONFIG" || PLAN_ON=1
ITEMS_DIR=$(fm_quarterdeck_items_dir "$STATE")
CLI_TIMEOUT=${FM_QUARTERDECK_CLI_TIMEOUT:-20}
[ "$PLAN_ON" = 0 ] || CLI_TIMEOUT=$FM_PLAN_WRITE_TIMEOUT
HOME_ID=
LABEL=
CLI=
CAP_PROBED=0
CAP_ACTION_KIND=0
CAP_ACTIONS=0
CAP_SNOOZE=0
CAP_RAISED_AT=0
CAP_DOCUMENT=0
CAP_TOPIC=0
CAP_MADE_ROW=0
CAP_ABOUT=0
CAP_CONTEXT=0
# An older Quarterdeck without --needs-words still gets the card, unmarked.
CAP_NEEDS_WORDS=0
CAP_ASK_NEEDS_WORDS=0
STANDARD_ACTIONS='backlog someday recheck'

home_identity() {
  local rc=0
  HOME_ID=$(fm_quarterdeck_home_id "$FM_HOME" "$CONFIG") \
    || die "cannot determine this home's id; set home-id= in config/quarterdeck"
  fm_quarterdeck_claim "$FM_HOME" "$HOME_ID" || rc=$?
  [ "$rc" -ne 1 ] || exit 1
  [ "$rc" -eq 0 ] || die "cannot check which home owns the id $HOME_ID in $(fm_quarterdeck_ledger).homes; nothing was published"
  LABEL=$(fm_quarterdeck_label "$FM_HOME" "$CONFIG") || LABEL=$HOME_ID
}

need_cli() {
  [ -n "$CLI" ] && return 0
  # A question still has to be saved while the page command is missing.
  CLI=$(fm_quarterdeck_cli "$CONFIG") || [ "$PLAN_ON" = 1 ] \
    || die "the Quarterdeck command is not installed (firstmate-quarterdeck, or cli= in config/quarterdeck)"
}

axi() { [ -n "$CLI" ] || return 127; fm_run_timed "$CLI_TIMEOUT" "$CLI" "$@"; }

# Pass only flags the installed command declares, so this works with the
# current page command and starts using action items, standard answers, and
# snoozing as soon as the command offers them.
probe_capabilities() {
  local help offered action
  [ "$CAP_PROBED" = 1 ] && return 0
  CAP_PROBED=1
  help=$(axi add --help 2>/dev/null) || return 0
  case "$help" in *'--kind'*action*) CAP_ACTION_KIND=1 ;; esac
  case "$help" in
    *'--action '*)
      CAP_ACTIONS=1
      offered=${help#*'--action '}
      offered=${offered%%$'\n'*}
      offered=${offered#*\(}
      offered=${offered%%\)*}
      offered=" ${offered//,/ } "
      for action in now next drop already_done; do
        case "$offered" in *" $action "*) STANDARD_ACTIONS="$STANDARD_ACTIONS $action" ;; esac
      done
      ;;
  esac
  case "$help" in *'--snoozed-until'*) CAP_SNOOZE=1 ;; esac
  case "$help" in *'--raised-at'*) CAP_RAISED_AT=1 ;; esac
  case "$help" in *'--document'*) CAP_DOCUMENT=1 ;; esac
  ! fm_quarterdeck_help_has_topic "$help" || CAP_TOPIC=1
  case "$help" in *'--made-row'*) CAP_MADE_ROW=1 ;; esac
  case "$help" in *'--about'*) CAP_ABOUT=1 ;; esac
  case "$help" in *'--context'*) CAP_CONTEXT=1 ;; esac
  case "$help" in *'--needs-words'*) CAP_NEEDS_WORDS=1 ;; esac
  [ "$PLAN_ON" = 1 ] \
    && case "$(fm_run_timed "$FM_PLAN_WRITE_TIMEOUT" work-axi ask --help </dev/null 2>/dev/null)" in *'--needs-words'*) CAP_ASK_NEEDS_WORDS=1 ;; esac
}

lock_items() { fm_quarterdeck_lock "$STATE" || die "another Quarterdeck update is still running"; }
unlock_items() { fm_quarterdeck_unlock "$STATE"; }

rec_path() { fm_quarterdeck_rec_path "$STATE" "$1"; }
rec_get() { fm_quarterdeck_rec_get "$@"; }
rec_set() { fm_quarterdeck_rec_set "$@"; }

# Every structured backlog record goes into ALL_RECORDS, so an item can name
# the tasks its call blocks; the open captain calls are the selection publish
# and sync act on. The records also live in ALL_RECORDS_FILE for the duration
# of the command: a home with a large backlog holds more records than one
# command-line argument can carry, so item_json reads them through --slurpfile
# instead of passing them as a single --argjson argument.
ALL_RECORDS='[]'
ALL_RECORDS_FILE=
load_records() {
  ALL_RECORDS=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" FM_CONFIG_OVERRIDE="$CONFIG" \
    "$SCRIPT_DIR/fm-fleet-snapshot.sh" --contribution-input 2>/dev/null \
    | jq -c '[.backlog.records[]? | select(.structured == true)]') || return 1
  [ -n "$ALL_RECORDS" ] || return 1
  local items_dir
  items_dir=$(fm_quarterdeck_items_dir "$STATE")
  mkdir -p "$items_dir" || return 1
  ALL_RECORDS_FILE=$(mktemp "$items_dir/all-records.XXXXXX") || return 1
  printf '%s\n' "$ALL_RECORDS" > "$ALL_RECORDS_FILE" || return 1
  trap 'rm -f -- "$ALL_RECORDS_FILE"' EXIT
}
captain_records() {
  jq -c '[.[] | select(.hold_kind == "captain" and .state != "done")]' <<<"$ALL_RECORDS"
}

# Build the item for one record as a JSON object, from structured fields only.
# The body leads with the question, then a Context block under fixed headings
# (docs/quarterdeck.md owns the layout); nothing is guessed from prose, and
# a call with nothing more recorded says so.
item_json() {  # <record-json> <result>
  jq -c --arg result "$2" --arg home_label "$LABEL" \
    --slurpfile all "$ALL_RECORDS_FILE" '
    . as $r
    | ([.body_lines[]?] | to_entries
        | map(select((.value | test("^Captain hold reconciled: "))
            and (.value | sub("^Captain hold reconciled: "; "")) >= ($r.hold_set // ""))) | last) as $note
    | ($r.hold_options // []) as $options
    | ($r.hold_option_consequences // []) as $consequences
    | ([$all[0][] | select((.blocked_by_ids // []) | index($r.id)) | select(.state != "done")
        | "- " + .id + (if .title then " (" + .title + ")" else "" end)]) as $blocks
    | (if $r.hold_unrelated then "" else ($r.hold_topic // $r.hold_origin // "") end) as $topic
    | ([$r.links[]? | select(test("^https?://"))] | unique) as $links
    | ([
        (if $r.hold_note then "Task note: " + $r.hold_note else empty end),
        (if ($options | length) > 0 then
           "Options:",
           ($options | to_entries[]
             | "- " + .value + (($consequences[.key] // "") as $c | if $c == "" then "" else ": " + $c end))
         else empty end),
        (if $r.hold_recommendation then $r.hold_recommendation else empty end),
        (if ($blocks | length) > 0 then "Blocks:", $blocks[] else empty end),
        (if $note then
           "Re-checked " + ($note.value | sub("^Captain hold reconciled: "; "") | sub("T.*$"; ""))
           + (($r.body_lines[$note.key + 2] // "") as $n | if $n == "" then "" else ": " + $n end)
         else empty end),
        (if $r.report_path or ($links | length) > 0 then
           "Links:",
           (if $r.report_path then "- Report: " + $r.report_path else empty end),
           ($links[] | if test("/pull/[0-9]+|/merge_requests/[0-9]+") then "- PR: " + .
                       elif test("/session/") then "- Review board: " + .
                       else "- Link: " + . end)
         else empty end)
      ]) as $more
    | {
        title: ($r.title // $r.id),
        kind: (if $r.hold_needs == "action" then "action" else "question" end),
        mode: (if $r.kind == "captain" then "done" else "release" end),
        options: $options,
        meanings: [$options | to_entries[] | {label: .value, meaning: ($consequences[.key] // "")}
          + (.value as $o | if ($r.hold_needs_words // []) | index([$o]) then {needsWords: true} else {} end)],
        recommendation: (($r.hold_recommendation // "") | sub("^Recommendation: *"; "")),
        works: ([(if $r.kind == "captain" then empty else $r.id end), $r.hold_origin | select((. // "") != "")] | unique_by(. != $r.id)),
        links: $links,
        documents: ($r.hold_documents // []),
        topic: $topic,
        topic_title: (if $r.hold_unrelated then ""
                      elif ($r.hold_topic_title // "") != "" then $r.hold_topic_title
                      else ([$all[0][] | select(.id == $topic) | .title // "" | select(. != "" and . != $topic)][0] // "") end),
        body: ([
          ($r.hold_reason // ""),
          "",
          (if $r.hold_goes_ahead == null then empty
           elif $r.hold_goes_ahead == [] then "No follow-up jobs come from this.", ""
           else "These follow-up jobs go ahead without a yes from you:", ($r.hold_goes_ahead[] | "- " + .), "" end),
          "Context",
          ("Estate: " + $home_label + (if $r.repo then "; project: " + $r.repo else "" end)),
          ("Task: " + $r.id + (if $r.title then " - " + $r.title else "" end)),
          (if $r.hold_set then "Waiting since: " + ($r.hold_set | sub("T.*$"; "")) else empty end),
          (if ($more | length) > 0 then $more[] else "No more context recorded." end),
          (if $result != "" then "", "Result: " + $result else empty end)
        ] | join("\n"))
      }' <<<"$1"
}

# The keys Quarterdeck holds for this home, so an item the page lost is published
# again although its content did not change.
PAGE_KEYS=
PAGE_LISTED=0
PUBLISH_ERROR=

list_page_keys() {
  local json
  if json=$(axi list --session "$HOME_ID" --status all --json 2>/dev/null) \
    && PAGE_KEYS=$(jq -r '.items[].key' <<<"$json" 2>/dev/null); then
    PAGE_LISTED=1
  fi
}

# Save one question, or its new date, to the Plan before the page is updated.
# Returns 0 when the Plan has it and 3 when it is in the waiting file, which is
# then said once so the question still reaches the captain now.
plan_question() {  # <task-id> <key> <record-file> <item-json> <question> <until> <page-args>...
  local id=$1 key=$2 file=$3 item=$4 question=$5 until=$6 body rc=0 value fallback
  local -a ask=()
  shift 6
  if [ "$(rec_get "$file" planned)" = 1 ]; then
    [ -n "$until" ] && [ "$until" != "$(rec_get "$file" snoozed)" ] || return 0
    fm_plan_write snooze "$key" '{}' snooze "$key" --until "$until" --by session
    return
  fi
  body=$(jq -r '.body' <<<"$item")
  ask=(--key "${key#"fm:$HOME_ID:"}" --public-key "$key" --title "$(jq -r '.title' <<<"$item")" --question "$question" --context "$body" --by firstmate)
  [ "$(jq -r '.kind' <<<"$item")" != action ] || ask+=(--needs action)
  # work-axi splits an option at its first `=` and refuses an empty meaning.
  while IFS= read -r value; do
    ask+=(--option "$value")
  done < <(jq -r '.meanings[] | (.label | gsub("="; "-")) + "=" + (if .meaning == "" then .label else .meaning end)' <<<"$item")
  if [ "$CAP_ASK_NEEDS_WORDS" = 1 ]; then
    while IFS= read -r value; do ask+=(--needs-words "$value"); done \
      < <(jq -r '.meanings[] | select(.needsWords) | .label | gsub("="; "-")' <<<"$item")
  fi
  while IFS= read -r value; do ask+=(--link "$value"); done < <(jq -r '.links[]' <<<"$item")
  while IFS= read -r value; do ask+=(--document "$value"); done < <(jq -r '.documents[]' <<<"$item")
  value=$(jq -r '.recommendation' <<<"$item")
  [ -z "$value" ] || ask+=(--recommendation "$value")
  [ -z "$until" ] || ask+=(--until "$until")
  fallback=$(jq -cn --arg body "$body" '$ARGS.positional | .[index("--body") + 1] = $body' --args -- "$@") || return 1
  fm_plan_write question "$key" \
    "$(jq -c --argjson fallback "$fallback" '{work: .works, fallback: $fallback}' <<<"$item")" "${ask[@]}" || rc=$?
  case "$rc" in
    0) rec_set "$file" about "$FM_PLAN_WRITE_WORK" && rec_set "$file" planned 1 || return 1 ;;
    2)
      PUBLISH_ERROR=${FM_PLAN_REFUSAL_ERROR:-$FM_PLAN_WRITE_ERROR}
      return 2
      ;;
    3)
      if [ -z "$(rec_get "$file" waiting_told)" ]; then
        printf 'actionable: the Plan is away (%s), so the question on %s is not on Quarterdeck yet; show it to the captain now. It is saved in state/plan-waiting.jsonl and goes to the Plan by itself.\n' \
          "$FM_PLAN_WRITE_ERROR" "$id" >&2
        fm_wake_append check "plan-waiting:$key" \
          "check: plan-waiting $id: the Plan is away, so this captain question is not on Quarterdeck yet; show it to the captain now" \
          >/dev/null && rec_set "$file" waiting_told 1
      fi
      ;;
  esac
  return "$rc"
}

# Upsert one record's item when its content changed. Caller holds the lock.
publish_record() {  # <record-json>
  local record=$1 id generation key file item digest kind body title mode sent result document
  local today pending recorded keep_snooze raised_at topic heading='' sibling stored question rc about
  local was_published=0 axi_rc=0 axi_out=''
  local -a args=()
  PUBLISH_ERROR=
  id=$(jq -r '.id' <<<"$record")
  fm_quarterdeck_slug_valid "$id" || return 0
  generation=$(fm_quarterdeck_call_generation "$STATE" "$record")
  key=$(fm_quarterdeck_key "$HOME_ID" "$id" "$generation")
  file=$(rec_path "$key") || return 1
  [ -z "$(rec_get "$file" digest)" ] || was_published=1
  # The captain already replied on this card; only a new question asks again.
  [ -z "$(rec_get "$file" captain_replied)" ] || return 0
  result=$(rec_get "$file" result)
  item=$(item_json "$record" "$result") || return 1
  probe_capabilities
  title=$(jq -r '.title' <<<"$item")
  body=$(jq -r '.body' <<<"$item")
  kind=$(jq -r '.kind' <<<"$item")
  mode=$(jq -r '.mode' <<<"$item")
  [ "$kind" != action ] || [ "$CAP_ACTION_KIND" = 1 ] || kind=question
  args=(add "$key" --session "$HOME_ID" --label "$LABEL" --kind "$kind" --title "$title" --body -)
  while IFS= read -r option; do
    [ -z "$option" ] || args+=(--option "$option")
  done < <(jq -r '.options[]' <<<"$item")
  if [ "$CAP_NEEDS_WORDS" = 1 ]; then
    while IFS= read -r option; do args+=(--needs-words "$option"); done \
      < <(jq -r '.meanings[] | select(.needsWords) | .label' <<<"$item")
  fi
  while IFS= read -r link; do
    [ -z "$link" ] || args+=(--link "$link")
  done < <(jq -r '.links[]' <<<"$item")
  if [ "$CAP_DOCUMENT" = 1 ]; then
    while IFS= read -r document; do
      [ -z "$document" ] || args+=(--document "$document")
    done < <(jq -r '.documents[]' <<<"$item")
  fi
  if [ "$CAP_ACTIONS" = 1 ]; then
    for action in $STANDARD_ACTIONS; do args+=(--action "$action"); done
  fi
  # The command keeps a field an update omits, so a removed date is cleared by
  # sending one that has passed.
  sent=''
  keep_snooze=0
  if [ "$CAP_SNOOZE" = 1 ]; then
    sent=$(jq -r '.hold_until // ""' <<<"$record")
    # A Later the listener could not apply yet keeps the captain's date on the
    # page for its retry, unless firstmate has since re-dated the hold itself.
    pending=$(rec_get "$file" snooze_deferred)
    recorded=$(rec_get "$file" snoozed)
    if [ -n "$pending" ] && [ "$pending" != "$recorded" ] && { [ -z "$sent" ] || [ "$sent" = "$recorded" ]; }; then
      keep_snooze=1
      sent=''
    elif [ -z "$sent" ]; then
      sent=$recorded
      today=$(date +%Y-%m-%d)
      [[ -z "$sent" || ! "$sent" > "$today" ]] || sent=$today
    fi
    [ -z "$sent" ] || args+=(--snoozed-until "$sent")
  fi
  raised_at=''
  if [ "$CAP_RAISED_AT" = 1 ]; then
    raised_at=$(jq -r '.hold_set // ""' <<<"$record")
    [ -z "$raised_at" ] || args+=(--raised-at "$raised_at")
  fi
  # An empty topic takes the question off a card it was once grouped on. An
  # origin that has left the backlog keeps the heading last sent to any item of
  # this topic, and no heading is ever the raw task id.
  if [ "$CAP_TOPIC" = 1 ]; then
    topic=$(jq -r '.topic' <<<"$item")
    args+=(--topic "$topic")
    if [ -n "$topic" ]; then
      heading=$(jq -r '.topic_title' <<<"$item")
      if [ -z "$heading" ]; then
        heading='Related questions'
        for sibling in "$ITEMS_DIR"/*.rec; do
          [ -e "$sibling" ] || continue
          stored=$(rec_get "$sibling" heading)
          case "$stored" in "$topic "*) heading=${stored#* }; break ;; esac
        done
      fi
      args+=(--topic-title "$heading")
    fi
  fi
  if [ "$CAP_MADE_ROW" = 1 ] && [ "$(rec_get "$file" created_row)" = 1 ]; then
    args+=(--made-row)
  fi
  if [ "$PLAN_ON" = 1 ]; then
    # The Plan drops an option's meaning when a later update leaves it out.
    [ "$CAP_CONTEXT" = 0 ] || args+=(--context "$(jq -c --arg question "$(jq -r '.hold_reason // ""' <<<"$record")" \
      '{question: $question, options: .meanings} + (if .recommendation == "" then {} else {recommendation: .recommendation} end)' <<<"$item")")
  fi
  question=$(fm_quarterdeck_question "$(jq -r '.hold_reason // ""' <<<"$record")")
  digest=$(printf '%s\n' "${args[@]}" "$body" "$question" | cksum | tr -d ' ')
  if [ "$(rec_get "$file" digest)" = "$digest" ] \
    && { [ "$PAGE_LISTED" = 0 ] || grep -Fxq -- "$key" <<<"$PAGE_KEYS"; }; then
    return 0
  fi
  if [ "$PLAN_ON" = 1 ]; then
    rc=0
    plan_question "$id" "$key" "$file" "$item" "$(jq -r '.hold_reason // .title // ""' <<<"$record")" \
      "$(jq -r '.hold_until // ""' <<<"$record")" "${args[@]}" || rc=$?
    if [ "$rc" -eq 2 ]; then
      [ "$was_published" = 1 ] || rm -f -- "$file"
      return 2
    fi
    # Waiting is not a failure: the next sync finishes the page.
    if [ "$rc" -eq 3 ]; then
      rec_set "$file" key "$key" && rec_set "$file" mode "$mode" && rec_set "$file" question "$question" || return 1
      return 0
    fi
    [ "$rc" -eq 0 ] || return 1
    rec_set "$file" key "$key" && rec_set "$file" mode "$mode" && rec_set "$file" question "$question" || return 1
    about=$(rec_get "$file" about)
    [ "$CAP_ABOUT" = 0 ] || [ -z "$about" ] || args+=(--about "$about")
  fi
  axi_rc=0
  axi_out=$(printf '%s\n' "$body" | axi "${args[@]}" 2>&1) || axi_rc=$?
  if [ "$axi_rc" -ne 0 ]; then
    PUBLISH_ERROR=$(fm_plan_format_error "$axi_out" "$CLI exited $axi_rc")
    if fm_plan_is_refusal "$axi_rc" "$axi_out"; then
      if [ "$was_published" = 0 ]; then
        # The Plan took what the page turned down, so nobody would see it there.
        [ "$PLAN_ON" = 0 ] || fm_plan_write withdraw "$key" '{}' withdraw "$key" --reason 'the page refused the question' \
          --by firstmate --decision 'Not asked: the page refused the question.' || true
        rm -f -- "$file"
      fi
      return 2
    fi
    return 1
  fi
  rec_set "$file" key "$key" && rec_set "$file" mode "$mode" && rec_set "$file" question "$question" \
    && { [ "$CAP_SNOOZE" = 0 ] || [ "$keep_snooze" = 1 ] \
      || { { [ "$sent" = "$recorded" ] || rec_set "$file" snooze_deferred ''; } && rec_set "$file" snoozed "$sent"; }; } \
    && { [ "$CAP_TOPIC" = 0 ] || { rec_set "$file" heading "$topic $heading" && rec_set "$file" topic "$topic" && rec_set "$file" topic_title "$heading"; }; } \
    && rec_set "$file" digest "$digest"
}

# Save the end of one question to the Plan: the captain's words as its answer,
# or a supervisor's close as a withdrawal. Returns 0 when the Plan has it, 3
# when it waits.
plan_close() {  # <key> <reason> <by> <decision> <words> <rec-file>
  local show
  if [ "$3" = captain ]; then
    fm_plan_write answer "$1" '{}' answer "$1" --answer "${5:-${4:-$2}}"
    return
  fi
  if show=$(axi show "$1" --json 2>/dev/null); then
    [ "$(jq -r '.item.status // empty' <<<"$show")" = open ] || return 0
    # A comment not on the task yet keeps its card up until the listener has it.
    ! fm_quarterdeck_answer_pending "$6" "$show" || return 3
  fi
  fm_plan_write withdraw "$1" '{}' withdraw "$1" --reason "${2:-$4}" --by "$3" --decision "${4:-$2}"
}

# Say once that a card ends while the captain's comment on it has no answer.
report_owed_end() {  # <rec-file> <by>
  local key
  [ "$2" != captain ] && [ -n "$(rec_get "$1" owed)" ] && [ -z "$(rec_get "$1" owed_reported)" ] || return 0
  key=$(rec_get "$1" key)
  fm_quarterdeck_parse_key "$key" || return 0
  fm_wake_append check "comment-unanswered:$key" \
    "check: comment-unanswered $FM_QUARTERDECK_KEY_TASK: its card is closing by ${2:-this home} while the captain's comment on it has no answer; read the comment on the task, and tell the captain the answer" \
    >/dev/null && rec_set "$1" owed_reported 1
}

# Retire one published key and forget it. Caller holds the lock.
retire_key() {  # <rec-file> [<reason>] [<by>] [<decision>] [<words>]
  local file=$1 reason=${2:-} by=${3:-} decision=${4:-} key status acknowledged show pending=0 rc=0
  key=$(rec_get "$file" key)
  [ -n "$key" ] || { rm -f -- "$file"; return 0; }
  if [ "$PLAN_ON" = 1 ] && [ -n "$by" ]; then
    plan_close "$key" "$reason" "$by" "$decision" "${5:-}" "$file" || rc=$?
    # Kept for the next sync, which finishes it once the Plan has the line.
    [ "$rc" -ne 3 ] || return 0
    [ "$rc" -eq 0 ] || return 1
  fi
  if ! show=$(axi show "$key" --json 2>&1); then
    # An item the page no longer knows needs no retirement; any other failure
    # keeps the record so the next sync retries.
    case "$show" in
      *"no item with key"*) report_owed_end "$file" "$by" || return 1; rm -f -- "$file"; return 0 ;;
    esac
    return 1
  fi
  fm_quarterdeck_answer_pending "$file" "$show" || pending=$?
  [ "$pending" -ne 2 ] || return 1
  [ "$pending" -ne 0 ] || [ "$by" = captain ] || return 0
  report_owed_end "$file" "$by" || return 1
  status=$(jq -r '.item.status // empty' <<<"$show" 2>/dev/null)
  acknowledged=$(jq -r '.item.acknowledged // false' <<<"$show" 2>/dev/null)
  if [ "$status" = answered ] && [ "$acknowledged" != true ]; then
    axi ack "$key" >/dev/null 2>&1 || return 1
  fi
  if [ "$status" != closed ]; then
    fm_quarterdeck_resolve "$CLI" "$CLI_TIMEOUT" "$key" "$reason" "$by" "$decision" || return 1
  fi
  rm -f -- "$file"
}

retire_key_with_cause() {  # <rec-file> <by\treason\tdecision>
  local file=$1 cause=$2 by rest reason decision
  by=${cause%%$'\t'*}
  rest=${cause#*$'\t'}
  reason=${rest%%$'\t'*}
  decision=${rest#*$'\t'}
  retire_key "$file" "$reason" "$by" "$decision"
}

# Derive "<by>\t<reason>\t<decision>" from the resolution block for
# <occurrence> in ALL_RECORDS_FILE (blocks are prepended newest-first), and
# print nothing when no resolution is recorded for <occurrence>. When no
# decision text was recorded, the third field is empty.
retire_cause_from_records() {  # <task-id> <occurrence>
  local actor
  actor=$(fm_quarterdeck_actor "$FM_HOME")
  jq -rn --arg id "$1" --argjson occurrence "$2" --arg actor "$actor" --slurpfile all "$ALL_RECORDS_FILE" '
    def clean: tostring | gsub("[\\t\\r\\n]+"; " ") | sub("^ +"; "") | sub(" +$"; "");
    def first_after($blk; $heading):
      ([range(0; $blk | length) | select($blk[.] == $heading)][0]) as $i
      | if $i == null then "" else ([$blk[$i + 1:][] | clean | select(. != "")][0] // "") end;
    ([$all[0][] | select(.id == $id)][0].body_lines // []) as $lines
    | [range(0; $lines | length)
        | select($lines[.] | test("^Resolution recorded by fm-(captain|decision)-hold\\.$"))] as $starts
    | if $occurrence < 1 or ($starts | length) < $occurrence then empty
      else
        (($starts | length) - $occurrence) as $idx
        | $lines[$starts[$idx] + 1 : ($starts[$idx + 1] // ($lines | length))] as $blk
        | ([$blk[] | select(startswith("Resolution mode: ")) | sub("^Resolution mode: "; "") | clean][0] // "") as $mode
        | ([$blk[] | select(startswith("Answer source: ")) | sub("^Answer source: "; "") | clean][0] // "") as $src
        | ([$blk[] | select(startswith("Reconciled by: ")) | sub("^Reconciled by: "; "") | clean][0] // "") as $rby
        | ([$blk[] | select(startswith("Superseded by: ")) | sub("^Superseded by: "; "") | clean][0] // "") as $sby
        | ([$blk[] | select(startswith("Selected answer: ")) | sub("^Selected answer: "; "") | clean][0] // "") as $sel
        | ([$blk[] | select(startswith("Answer as shown to the captain: ")) | sub("^Answer as shown to the captain: "; "") | clean][0] // "") as $shown
        | ([$blk[] | select(startswith("Answer: ")) | sub("^Answer: "; "") | clean][0] // "") as $ans
        | first_after($blk; "Reconciliation evidence:") as $ev
        | first_after($blk; "Captain decision:") as $cdec
        | (if $sel != "" then $sel elif $shown != "" then $shown elif $ans != "" then $ans else $cdec end) as $cap_dec
        | (if $sby != "" then ([$all[0][] | select(.id == $sby)][0].title // "" | clean) else "" end) as $stitle
        | if $mode == "reconciled" then
            (if $rby != "" then $rby else $actor end) + "\treconciled" + (if $ev != "" then ": " + $ev else "" end) + "\t" + $ev
          elif $mode == "superseded" then
            (if $rby != "" then $rby else $actor end) + "\tsuperseded" + (if $sby != "" then " by " + $sby else "" end) + "\t" + (if $stitle != "" then "Superseded by: " + $stitle else "" end)
          elif $mode == "forge-closed" or $mode == "forge-released" then
            "pr-settlement\t" + (if $ev != "" then $ev else $mode end) + "\t" + $ev
          elif $mode == "parked" then
            "captain\tparked by captain" + (if $src != "" then " (" + $src + ")" else "" end) + "\t" + $cap_dec
          elif $mode == "released" then
            "captain\tcaptain released" + (if $src != "" then " (" + $src + ")" else "" end) + "\t" + $cap_dec
          elif $mode == "repaired" then
            "captain\tcaptain answered (repaired" + (if $src != "" then "; " + $src else "" end) + ")\t" + $cap_dec
          else
            "captain\tcaptain answered" + (if $src != "" then " (" + $src + ")" else "" end) + "\t" + $cap_dec
          end
      end
  '
}

# Keep a card that no resolution covers, and report it once.
report_unrecorded() {  # <rec-file> <task-id>
  local remedy rec_occ
  [ -z "$(rec_get "$1" unrecorded_reported)" ] || return 0
  # The captain already replied on that card and nothing is owed on it: nothing
  # is missing, and the kept record keeps the question from being asked again.
  [ -z "$(rec_get "$1" captain_replied)" ] || [ -n "$(rec_get "$1" owed)" ] || return 0
  rec_occ=$(rec_get "$1" occurrence)
  [ -n "$rec_occ" ] || rec_occ=$REC_OCCURRENCE
  if [ -n "$(rec_get "$1" owed)" ]; then
    remedy="the captain's comment on it has no answer, so answer on the card with bin/fm-quarterdeck.sh reply $2 \"<answer>\""
  elif jq -e --arg id "$2" 'any(.[]; .id == $id and .state == "done" and .hold_kind == "captain")' \
    <<<"$ALL_RECORDS" >/dev/null; then
    remedy="the task is closed, so record the captain's answer with bin/fm-captain-hold.sh answer $2 --decision-file <path> --source \"<where>\""
  else
    remedy="the task is no longer held for the captain, so first hold it again with bin/fm-captain-hold.sh hold $2 --reason \"<question>\" --needs action --no-follow-ups (or --goes-ahead \"<job>\" for each job that goes ahead, or --needs decision --option \"<A>\" --option \"<B>\" --recommend \"<A>\"; add --new-question if it already records a resolution; reopen it first if closed), which records a reconcile for this question and closes this card"
  fi
  fm_wake_append check "card-unrecorded:$(rec_get "$1" key)" \
    "check: card-unrecorded $2: its captain card stays up because the live backlog records no resolution for it; $remedy; if the Done archive already shows its resolution, run bin/fm-quarterdeck.sh settle $2 $rec_occ --reason \"<why>\" --by <actor> --decision \"<what was decided>\"" \
    >/dev/null && rec_set "$1" unrecorded_reported 1
}

# Retire older item records for <record> once its current card <new-key> is
# recorded on disk. An older occurrence retires only with its own recorded
# resolution, which supplies the cause; one without it stays up. Caller holds the lock and has loaded ALL_RECORDS_FILE.
retire_older_for_current() {  # <record-json> <new-key>
  local record=$1 new_key=$2 id generation new_file file rec_occ cause rc=0
  id=$(jq -r '.id' <<<"$record")
  fm_quarterdeck_slug_valid "$id" || return 0
  new_file=$(rec_path "$new_key") || return 0
  [ -f "$new_file" ] || return 0
  generation=$(fm_quarterdeck_generation "$record")
  for file in "$ITEMS_DIR/$id".*.rec; do
    [ -e "$file" ] || continue
    rec_name "$file" && [ "$REC_ID" = "$id" ] && [ "$file" != "$new_file" ] || continue
    rec_occ=$(rec_get "$file" occurrence)
    [ -n "$rec_occ" ] || rec_occ=$REC_OCCURRENCE
    if fm_quarterdeck_same_call "$rec_occ" "$REC_STAMP" "$generation"; then
      fm_quarterdeck_replaced "$record" "$rec_occ" || continue
    else
      [ "$REC_STAMP" -lt "${generation#*:}" ] \
        || { [ "${generation#*:}" = 0 ] && [ "$rec_occ" -lt "${generation%:*}" ]; } \
        || continue
    fi
    cause=$(retire_cause_from_records "$id" "$rec_occ") || { rc=1; continue; }
    [ -z "$cause" ] || retire_key_with_cause "$file" "$cause" || rc=1
  done
  return "$rc"
}

# The result line a reconcile note leaves behind: what the re-check found.
note_result() {  # <record-json>
  jq -r '[.body_lines[]?] as $lines
    | ([range(0; $lines | length) | select($lines[.] | test("^Captain hold reconciled: "))] | last) as $i
    | if $i == null then empty
      else "still open (checked " + ($lines[$i] | sub("^Captain hold reconciled: "; "") | sub("T.*$"; "")) + "): "
        + ($lines[$i + 2] // "")
      end' <<<"$1"
}

publish_task() {  # <task-id> [note|created-row]
  local id=$1 records record key file='' result pub_rc=0
  fm_quarterdeck_slug_valid "$id" || die "invalid task id: $id"
  home_identity
  need_cli
  lock_items
  load_records || { unlock_items; die "cannot read this home's backlog"; }
  records=$(captain_records)
  record=$(jq -c --arg id "$id" '[.[] | select(.id == $id)][0] // empty' <<<"$records")
  [ -n "$record" ] || { unlock_items; return 0; }
  if [ "${2:-}" = note ]; then
    result=$(note_result "$record")
    key=$(fm_quarterdeck_key "$HOME_ID" "$id" "$(fm_quarterdeck_call_generation "$STATE" "$record")")
    file=$(rec_path "$key")
    [ -z "$result" ] || rec_set "$file" result "$result" \
      || { unlock_items; die "cannot record the re-check result for $id"; }
  elif [ "${2:-}" = created-row ]; then
    # Never worth losing the question over: without the mark the row stays a task.
    key=$(fm_quarterdeck_key "$HOME_ID" "$id" "$(fm_quarterdeck_call_generation "$STATE" "$record")")
    { file=$(rec_path "$key") && rec_set "$file" created_row 1; } || true
  fi
  list_page_keys
  publish_record "$record" || pub_rc=$?
  if [ "$pub_rc" -eq 2 ]; then
    [ -z "$file" ] || [ -n "$(rec_get "$file" digest)" ] || rm -f -- "$file"
    unlock_items
    printf 'fm-quarterdeck: Quarterdeck refused the question on %s: %s; correct the question and ask again\n' "$id" "${PUBLISH_ERROR:-refused}" >&2
    exit 2
  elif [ "$pub_rc" -ne 0 ]; then
    unlock_items
    if [ -n "$PUBLISH_ERROR" ]; then
      die "Quarterdeck did not accept $id: $PUBLISH_ERROR"
    fi
    die "Quarterdeck did not accept $id"
  fi
  key=$(fm_quarterdeck_key "$HOME_ID" "$id" "$(fm_quarterdeck_call_generation "$STATE" "$record")")
  retire_older_for_current "$record" "$key" || { unlock_items; die "Quarterdeck did not retire an older card for $id"; }
  unlock_items
}

# Split a record file name into REC_ID, REC_OCCURRENCE, and REC_STAMP. A task id
# may itself contain dots, so the two numeric fields come off the end.
rec_name() {  # <rec-file>
  local name=${1##*/}
  name=${name%.rec}
  REC_STAMP=${name##*.}
  name=${name%.*}
  REC_OCCURRENCE=${name##*.}
  REC_ID=${name%.*}
  case "$REC_OCCURRENCE:$REC_STAMP" in *[!0-9:]*|:*|*:) return 1 ;; esac
}

cmd_settle() {
  local id='' occ='' reason='' by='' decision='' full_words='' by_low='' file rec_occ cause rc=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --reason) [ "$#" -ge 2 ] || usage; reason=$2; shift 2 ;;
      --by) [ "$#" -ge 2 ] || usage; by=$2; shift 2 ;;
      --decision) [ "$#" -ge 2 ] || usage; decision=$2; shift 2 ;;
      --words) [ "$#" -ge 2 ] || usage; full_words=$2; shift 2 ;;
      -*) usage ;;
      *)
        if [ -z "$id" ]; then id=$1
        elif [ -z "$occ" ]; then occ=$1
        else usage
        fi
        shift
        ;;
    esac
  done
  [ -n "$id" ] && [ -n "$occ" ] || usage
  fm_quarterdeck_slug_valid "$id" || die "invalid task id: $id"
  case "$occ" in ''|*[!0-9]*) die "invalid occurrence: $occ" ;; esac
  by_low=$(printf '%s' "$by" | tr '[:upper:]' '[:lower:]')
  if [ -n "$by" ] && [ "$by_low" != captain ] && [ -z "$(printf '%s' "$decision" | tr -d '[:space:]')" ]; then
    die "closing a captain question as $by requires --decision \"<what was decided>\": write what was decided as one short sentence the captain can read"
  fi
  home_identity
  need_cli
  lock_items
  for file in "$ITEMS_DIR/$id".*.rec; do
    [ -e "$file" ] || continue
    rec_name "$file" && [ "$REC_ID" = "$id" ] || continue
    rec_occ=$(rec_get "$file" occurrence)
    [ -n "$rec_occ" ] || rec_occ=$REC_OCCURRENCE
    [ "$rec_occ" -le "$occ" ] || continue
    if [ "$rec_occ" -eq "$occ" ]; then
      retire_key "$file" "$reason" "$by" "$decision" "$full_words" || rc=1
      continue
    fi
    [ -n "$ALL_RECORDS_FILE" ] || load_records || continue
    cause=$(retire_cause_from_records "$id" "$rec_occ") && [ -n "$cause" ] || continue
    retire_key_with_cause "$file" "$cause" || rc=1
  done
  unlock_items
  [ "$rc" -eq 0 ] || die "Quarterdeck did not retire every item for $id"
}

save_work_hold() {  # <task-id> <work-axi-args>...
  local id=$1 rc=0
  shift
  local -a args=("$@")
  [ "$PLAN_ON" = 1 ] || return 0
  fm_quarterdeck_slug_valid "$id" || die "invalid task id: $id"
  fm_plan_write "${args[0]}" "work:$id" '{}' "${args[@]}" || rc=$?
  if [ "$rc" -eq 2 ]; then
    printf 'fm-quarterdeck: the hold on %s was refused: %s\n' "$id" "${FM_PLAN_REFUSAL_ERROR:-$FM_PLAN_WRITE_ERROR}" >&2
    exit 2
  fi
  [ "$rc" -eq 0 ] || [ "$rc" -eq 3 ] || die "the hold on $id could not be saved: $FM_PLAN_WRITE_ERROR"
}

cmd_work_hold() {  # <task-id> <reason> [--kind <kind>] [--until <day>] [--asked <words> | --stopped-by-team]
  local id=$1 kind=parked
  local -a rest=()
  local reason=$2
  shift 2
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --stopped-by-team) rest+=("$1") ;;
      --kind) [ "$#" -ge 2 ] || usage; kind=$2; shift ;;
      --until|--asked) [ "$#" -ge 2 ] || usage; rest+=("$1" "$2"); shift ;;
      *) usage ;;
    esac
    shift
  done
  save_work_hold "$id" hold "$id" "$kind" --reason "$reason" ${rest[@]+"${rest[@]}"}
}

cmd_sync() {
  local records record file id key current_keys open_rc rc=0 days stamp now due entry fresh=' ' rec_occ cause
  local -a recheck=() pending=()
  local pub_rc refused=0
  home_identity
  # Before anything that needs Quarterdeck, so answers are heard even when the
  # flag was turned on mid-session or an earlier registration failed.
  ( cmd_listen ) >/dev/null || rc=1
  if ! fm_plan_read_back; then
    printf 'fm-quarterdeck: records still wait for the Plan in state/plan-waiting.jsonl: %s\n' "$FM_PLAN_WRITE_ERROR" >&2
    rc=1
  fi
  need_cli
  "$SCRIPT_DIR/fm-permission.sh" sweep >/dev/null || rc=1
  lock_items
  load_records || { unlock_items; die "cannot read this home's backlog"; }
  records=$(captain_records)
  list_page_keys
  current_keys=$(jq -r '.[] | .id' <<<"$records")
  while IFS= read -r record; do
    [ -n "$record" ] || continue
    pub_rc=0
    publish_record "$record" || pub_rc=$?
    if [ "$pub_rc" -eq 0 ]; then
      id=$(jq -r '.id' <<<"$record")
      if fm_quarterdeck_slug_valid "$id"; then
        key=$(fm_quarterdeck_key "$HOME_ID" "$id" "$(fm_quarterdeck_call_generation "$STATE" "$record")")
        retire_older_for_current "$record" "$key" || rc=1
      fi
    elif [ "$pub_rc" -eq 2 ]; then
      id=$(jq -r '.id' <<<"$record")
      printf 'fm-quarterdeck: Quarterdeck refused the question on %s: %s; correct the question and ask again\n' "$id" "${PUBLISH_ERROR:-refused}" >&2
      if fm_quarterdeck_slug_valid "$id"; then
        key=$(fm_quarterdeck_key "$HOME_ID" "$id" "$(fm_quarterdeck_call_generation "$STATE" "$record")")
        # shellcheck disable=SC2034 # Read by fm_plan_report_refusal in bin/fm-plan-questions-lib.sh.
        FM_PLAN_REFUSAL_ERROR=${PUBLISH_ERROR:-refused}
        fm_plan_report_refusal "$(jq -cn --arg key "$key" --arg q "$(jq -r '.hold_reason // .title // ""' <<<"$record")" \
          '{kind: "question", key: $key, args: ["--question", $q]}')" || rc=1
      fi
      refused=1
    else
      [ -z "$PUBLISH_ERROR" ] || printf 'fm-quarterdeck: %s\n' "$PUBLISH_ERROR" >&2
      rc=1
    fi
  done < <(jq -c '.[]' <<<"$records")
  for file in "$ITEMS_DIR"/*.rec; do
    [ -e "$file" ] || continue
    rec_name "$file" || continue
    id=$REC_ID
    if printf '%s\n' "$current_keys" | grep -Fxq -- "$id"; then
      # Older cards for a live captain hold whose replacement published were
      # already retired above; leave this call (or any card whose replacement
      # failed to publish) alone.
      continue
    else
      open_rc=0
      FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" FM_CONFIG_OVERRIDE="$CONFIG" \
        "$SCRIPT_DIR/fm-captain-hold.sh" open "$id" >/dev/null 2>&1 || open_rc=$?
      # 0 is still an open call the snapshot did not list (another backend
      # shape): leave it. 2 cannot tell: leave it. Only 1 may retire.
      [ "$open_rc" -eq 1 ] || continue
    fi
    rec_occ=$(rec_get "$file" occurrence)
    [ -n "$rec_occ" ] || rec_occ=$REC_OCCURRENCE
    cause=$(retire_cause_from_records "$id" "$rec_occ") || { rc=1; continue; }
    if [ -z "$cause" ] && [ -n "$(rec_get "$file" key)" ]; then
      report_unrecorded "$file" "$id" || rc=1
      continue
    fi
    retire_key_with_cause "$file" "$cause" || rc=1
  done
  days=$(fm_quarterdeck_conf "$CONFIG" auto-recheck-days)
  case "$days" in ''|*[!0-9]*|0) days='' ;; esac
  if [ -n "$days" ]; then
    now=$(date +%s)
    while IFS= read -r id; do
      [ -n "$id" ] || continue
      record=$(jq -c --arg id "$id" '[.[] | select(.id == $id)][0]' <<<"$records")
      key=$(fm_quarterdeck_key "$HOME_ID" "$id" "$(fm_quarterdeck_call_generation "$STATE" "$record")")
      file=$(rec_path "$key") || continue
      [ -f "$file" ] || continue
      stamp=$(rec_get "$file" rechecked_at)
      case "$stamp" in ''|*[!0-9]*) stamp=0 ;; esac
      due=$((stamp + days * 86400))
      [ "$now" -ge "$due" ] || continue
      recheck+=("$id")
      [ -e "$STATE/reconcile-requests/$id.request" ] || fresh+="$id "
      pending+=("$id $file")
    done < <(jq -r '.[] | select(.hold_bucket == "aged") | .id' <<<"$records")
  fi
  unlock_items
  if [ "${#recheck[@]}" -gt 0 ]; then
    # Outside the lock: the request intake takes each task's control lock.
    json=$(printf '%s\n' "${recheck[@]}" \
      | FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" FM_CONFIG_OVERRIDE="$CONFIG" \
        "$SCRIPT_DIR/fm-captain-hold.sh" reconcile-requests --source-id "$(fm_quarterdeck_source_id "$HOME_ID")" \
          --source "Quarterdeck's automatic re-check after $days days" 2>/dev/null) || rc=1
    lock_items
    for entry in "${pending[@]}"; do
      id=${entry%% *}
      file=${entry#* }
      grep -Fxq -- "reconcile: $id" <<<"$json" || continue
      case "$fresh" in
        *" $id "*)
          fm_wake_append check "reconcile-request:$id" \
            "check: reconcile-request $id: this aged captain call has a new re-check request; re-check whether it is still open" \
            >/dev/null || rc=1
          ;;
      esac
      [ ! -f "$file" ] || rec_set "$file" rechecked_at "$now" || rc=1
    done
    unlock_items
  fi
  [ -z "$FM_PLAN_STILL_HELD" ] || die "a refused question still holds:$FM_PLAN_STILL_HELD; lift each from the backlog root with: tasks-axi unhold <task>"
  [ "$rc" -eq 0 ] || die "some Quarterdeck updates did not apply; the next sync retries them"
  [ "$refused" = 0 ] || die "Quarterdeck refused a question; correct the question and ask again"
}

# --- the page server --------------------------------------------------------

page_port() {
  local port
  port=$(fm_quarterdeck_conf "$CONFIG" port)
  case "$port" in ''|*[!0-9]*) port=${QUARTERDECK_WEB_PORT:-4380} ;; esac
  printf '%s\n' "$port"
}

page_url() {
  local url
  url=$(fm_quarterdeck_conf "$CONFIG" url)
  printf '%s\n' "${url:-http://127.0.0.1:$(page_port)/}"
}

# The labelled remote line, or nothing. `tailscale ip` still prints an address
# while Tailscale is stopped, so only the reported backend state proves it is up.
page_remote_line() {
  local host
  [ -z "$(fm_quarterdeck_conf "$CONFIG" url)" ] || return 0
  command -v tailscale >/dev/null 2>&1 || return 0
  host=$(fm_run_timed 3 tailscale status --json --peers=false 2>/dev/null \
    | jq -r 'select(.BackendState == "Running")
        | [.TailscaleIPs[]? | select(test("^[0-9.]+$"))][0] // empty' 2>/dev/null) || return 0
  [ -n "$host" ] || return 0
  printf 'remote (while Tailscale is up): http://%s:%s/\n' "$host" "$(page_port)"
}

port_healthy() {  # <port>
  (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null
}

user_unit_state() {  # <unit>
  command -v systemctl >/dev/null 2>&1 || return 1
  fm_run_timed 5 systemctl --user is-active "$1" 2>/dev/null | head -1
}

user_unit_installed() {  # <unit>
  command -v systemctl >/dev/null 2>&1 || return 1
  fm_run_timed 5 systemctl --user cat "$1" >/dev/null 2>&1
}

web_command() {
  local name
  for name in $(fm_quarterdeck_conf "$CONFIG" web) firstmate-quarterdeck-web; do
    case "$name" in */*|-*) continue ;; esac
    if command -v "$name" >/dev/null 2>&1; then
      printf '%s\n' "$name"
      return 0
    fi
  done
  return 1
}

ensure_server() {
  local port unit units web runtime lock state waited
  local -a detach=()
  port=$(page_port)
  if fm_quarterdeck_ledger_is_default; then
    units=$(fm_quarterdeck_conf "$CONFIG" unit)
    [ -n "$units" ] || units=firstmate-quarterdeck-web.service
  else
    # The user units and the shared port serve the default ledger.
    units=''
    [ "$port" != 4380 ] || die "a separate QUARTERDECK_HOME needs its own server port; set port= in config/quarterdeck"
  fi
  for unit in $units; do
    state=$(user_unit_state "$unit" || true)
    [ "$state" = active ] && return 0
  done
  for unit in $units; do
    user_unit_installed "$unit" || continue
    fm_run_timed 10 systemctl --user start "$unit" >/dev/null 2>&1 || continue
    return 0
  done
  port_healthy "$port" && return 0
  web=$(web_command) || die "the Quarterdeck server is not installed (firstmate-quarterdeck-web, or web= in config/quarterdeck)"
  runtime=${FM_QUARTERDECK_RUNTIME_DIR:-${XDG_RUNTIME_DIR:-/tmp}}
  lock="$runtime/fm-quarterdeck-web-$port.lock"
  if ! mkdir "$lock" 2>/dev/null; then
    # Another home is starting it; a lock older than a minute is abandoned.
    if [ -n "$(find "$lock" -maxdepth 0 -mmin +1 2>/dev/null)" ]; then
      rmdir "$lock" 2>/dev/null || true
      mkdir "$lock" 2>/dev/null || return 0
    else
      return 0
    fi
  fi
  if port_healthy "$port"; then
    rmdir "$lock" 2>/dev/null || true
    return 0
  fi
  # A new session, so the page outlives a caller whose process group is stopped.
  if command -v setsid >/dev/null 2>&1; then
    detach=(setsid)
  elif command -v perl >/dev/null 2>&1; then
    # shellcheck disable=SC2016 # Perl expands @ARGV.
    detach=(perl -MPOSIX -e 'POSIX::setsid(); exec @ARGV')
  fi
  QUARTERDECK_WEB_PORT=$port \
    fm_quarterdeck_without_home ${detach[@]+"${detach[@]}"} nohup "$web" </dev/null >/dev/null 2>&1 &
  waited=0
  while [ "$waited" -lt 50 ] && ! port_healthy "$port"; do
    sleep 0.1
    waited=$((waited + 1))
  done
  rmdir "$lock" 2>/dev/null || true
  port_healthy "$port" || die "the Quarterdeck server did not come up on port $port"
}

cmd_serve() {
  ensure_server
  printf 'page: %s\n' "$(page_url)"
  page_remote_line
}

cmd_listen() {
  local source_id registered home start='' rc=0
  [ "${1:-}" != --start ] || { start=1; shift; }
  [ "$#" -eq 0 ] || usage
  home_identity
  source_id=$(fm_quarterdeck_source_id "$HOME_ID")
  # `list` also renews the owner lease the running listener depends on.
  registered=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-procevent.sh" list 2>/dev/null \
    | awk -v id="$source_id" '$1 == id { print $1; exit }')
  if [ -z "$registered" ]; then
    register_listener "$source_id"
    registered=$source_id
  fi
  [ -n "$start" ] || return 0
  # 3 is a listener that is already up for an earlier registration.
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" FM_CONFIG_OVERRIDE="$CONFIG" \
    "$SCRIPT_DIR/fm-procevent.sh" ensure-listening "$registered" >/dev/null || rc=$?
  [ "$rc" -eq 0 ] || [ "$rc" -eq 3 ] || die "the answer listener $registered did not start"
}

register_listener() {  # <source-id>
  local source_id=$1 home
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" FM_CONFIG_OVERRIDE="$CONFIG" \
    "$SCRIPT_DIR/fm-captain-hold.sh" bind "$source_id" >/dev/null \
    || die "cannot bind the answer listener $source_id"
  home=$FM_HOME
  FM_HOME="$home" FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-procevent.sh" register quarterdeck "$source_id" -- \
    "$SCRIPT_DIR/fm-procevent-quarterdeck.sh" poll --home "$home" --state "$STATE" --config "$CONFIG" \
    >/dev/null || die "cannot register the answer listener $source_id"
  printf 'listening: %s\n' "$source_id"
}

cmd_start() {
  local rc=0
  ( cmd_serve ) || rc=1
  ( cmd_sync ) || rc=1
  return "$rc"
}

cmd_siblings() {
  local origin=${1:-} id
  fm_quarterdeck_slug_valid "$origin" || die "invalid task id: $origin"
  load_records || die "cannot read this home's backlog"
  while IFS= read -r id; do
    fm_quarterdeck_slug_valid "$id" || continue
    fm_wake_append check "hold-sibling:$id:$origin" \
      "check: hold-sibling $id: its origin $origin was cleaned up; re-check whether this captain call is still open" \
      >/dev/null || die "cannot queue the sibling notice for $id"
  done < <(captain_records | jq -r --arg o "$origin" \
    '.[] | select(.id != $o) | select(any(.body_lines[]?; . == "Captain hold origin: " + $o)) | .id')
}

cmd_result() {
  local response='' key line file show body help err rc status
  local -a extra=() line_arg=()
  if [ "${1:-}" = --response ]; then
    response=${2:-}
    shift 2 || usage
  fi
  [ "$#" -eq 2 ] || usage
  key=$1
  line=$2
  fm_quarterdeck_parse_key "$key" || fm_quarterdeck_parse_notice "$key" || die "invalid item key: $key"
  line=$(printf '%s' "$line" | tr '\t\r\n' '   ')
  [ -n "$line" ] || die "empty result line"
  home_identity
  need_cli
  if [ "$PLAN_ON" = 1 ] && fm_quarterdeck_parse_key "$key" && ! fm_plan_reachable; then
    rc=0
    status='done'
    case "$line" in 'not applied: '*) status=failed ;; esac
    fm_plan_write result "$key" '{}' result "$key" --result "$status" --text "$line" --by firstmate || rc=$?
    [ "$rc" -eq 0 ] || [ "$rc" -eq 3 ] || die "the result for $key could not be saved: $FM_PLAN_WRITE_ERROR"
    return 0
  fi
  file=$(rec_path "$key") || file=''
  if help=$(axi result --help 2>/dev/null); then
    # Quarterdeck shows the result itself; the body stays the question. Pass the
    # line as --text where the command declares it - the current page command
    # requires it and refuses a positional one - and positionally where it does
    # not, so an older command still takes the line.
    case "$help" in *'--response'*) [ -z "$response" ] || extra=(--response "$response") ;; esac
    case "$help" in *'--status'*) case "$line" in
      'not applied: '*) extra+=(--status failed) ;;
      *) extra+=(--status 'done') ;;
    esac ;; esac
    case "$help" in
      *'--text'*) line_arg=(--text "$line") ;;
      *) line_arg=("$line") ;;
    esac
    if ! err=$(axi result "$key" "${extra[@]+"${extra[@]}"}" "${line_arg[@]}" 2>&1 >/dev/null); then
      die "Quarterdeck did not take the result for $key: ${err:-the page command failed}"
    fi
    return 0
  fi
  lock_items
  [ ! -f "$file" ] || rec_set "$file" result "$line"
  if ! show=$(axi show "$key" --json 2>&1); then
    unlock_items
    case "$show" in *"no item with key"*) return 0 ;; esac
    die "Quarterdeck did not show $key"
  fi
  # Drop an earlier result line and the blank line before it, then append.
  body=$(jq -r '.item.body // ""' <<<"$show" | awk '
    { lines[NR] = $0 }
    END {
      n = NR
      if (n > 0 && lines[n] ~ /^Result: /) { n--; if (n > 0 && lines[n] == "") n-- }
      for (i = 1; i <= n; i++) print lines[i]
    }')
  if ! err=$(printf '%s\n\nResult: %s\n' "$body" "$line" \
    | axi add "$key" --session "$HOME_ID" --label "$LABEL" --body - 2>&1 >/dev/null); then
    unlock_items
    die "Quarterdeck did not take the result for $key: ${err:-the page command failed}"
  fi
  unlock_items
}

cmd_reply() {  # <task-id> <answer>
  local id=$1 file key owed found=0
  fm_quarterdeck_slug_valid "$id" || die "invalid task id: $id"
  [ -n "$(printf '%s' "$2" | tr -d '[:space:]')" ] || die "empty answer"
  for file in "$ITEMS_DIR/$id".*.rec; do
    [ -e "$file" ] && rec_name "$file" && [ "$REC_ID" = "$id" ] || continue
    owed=$(rec_get "$file" owed)
    [ -n "$owed" ] || continue
    found=1
    key=$(rec_get "$file" key)
    # Outside the lock: result takes it. A failure exits here, still owed.
    if [ "$owed" = unnamed ]; then cmd_result "$key" "$2"; else cmd_result --response "$owed" "$key" "$2"; fi
    lock_items
    [ "$(rec_get "$file" owed)" != "$owed" ] || rec_set "$file" owed '' \
      || { unlock_items; die "the answer is on the card, but its owed mark for $id could not be cleared; run this again"; }
    unlock_items
  done
  [ "$found" = 1 ] || die "no comment on task $id waits for an answer; nothing was changed"
  printf 'answered on the card: %s\n' "$id"
}

cmd_news() {
  die "fm-quarterdeck.sh news is retired and posts nothing. For an FYI that asks nothing, run: bin/fm-quarterdeck.sh fyi <id> <title>. For anything needing a decision or action, run: bin/fm-captain-hold.sh hold <task-id> --title '<title>' --reason '<question>' --needs decision|action --option '<choice> => <consequence>' --option '<choice> => <consequence>' --recommend '<choice>'"
}

cmd_fyi() {  # [--author <author>] <id> <title>, body on stdin
  local author='' key
  if [ "${1:-}" = --author ]; then
    [ "$#" -ge 2 ] || usage
    author=$2
    shift 2
  fi
  [ "$#" -eq 2 ] || usage
  case "$1" in ''|*[!A-Za-z0-9._-]*) usage ;; esac
  [ -n "$2" ] || usage
  home_identity
  need_cli
  if [ -z "$author" ]; then
    if [ "${FM_SUPERVISION_ACTOR:-}" = decision ]; then
      author=dispatcher
    else
      author=$HOME_ID
    fi
  fi
  key="fm-news:$HOME_ID:$1"
  axi add "$key" --session "$HOME_ID" --label "$LABEL" --kind info --title "$2" --body - >/dev/null 2>&1 \
    || die "Quarterdeck did not take the fyi item $1"
  if [ -e "$CONFIG/fleet-ledger" ]; then
    FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG" \
      "$SCRIPT_DIR/fm-fleet-ledger.sh" fyi_posted "$key" "$2" "$author" >/dev/null 2>&1 || true
  fi
}

case "$COMMAND" in
  fyi) cmd_fyi "$@" ;;
  news) cmd_news "$@" ;;
  result) cmd_result "$@" ;;
  reply) [ "$#" -eq 2 ] || usage; cmd_reply "$@" ;;
  siblings) [ "$#" -eq 1 ] || usage; cmd_siblings "$1" ;;
  publish)
    case "$#:${2:-}" in 1:|2:created-row) ;; *) usage ;; esac
    publish_task "$@"
    ;;
  note) [ "$#" -eq 1 ] || usage; publish_task "$1" note ;;
  settle) cmd_settle "$@" ;;
  work-hold) [ "$#" -ge 2 ] || usage; cmd_work_hold "$@" ;;
  work-release) case "$#" in 1|2) save_work_hold "$1" release "$1" --kind "${2:-parked}" ;; *) usage ;; esac ;;
  sync) [ "$#" -eq 0 ] || usage; cmd_sync ;;
  serve) [ "$#" -eq 0 ] || usage; cmd_serve ;;
  listen) cmd_listen "$@" ;;
  start) [ "$#" -eq 0 ] || usage; cmd_start ;;
  url) [ "$#" -eq 0 ] || usage; page_url; page_remote_line ;;
esac
