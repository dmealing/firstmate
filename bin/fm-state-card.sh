#!/usr/bin/env bash
# fm-state-card.sh - print this home's state card: the compact, capped
# projection of its home summary that a fresh decision conversation reads in
# place of a long supervisor transcript.
#
# Usage: fm-state-card.sh [--summary <file>] [--now <epoch>] [--told]
#
# CONTRACT (this header is the one owner of the card's format).
#   Source: the `fm-fleet-snapshot.sh --secondmate-home-summary` document. With
#   --summary the card projects that file; otherwise it takes a fresh local
#   snapshot with the summary's decision, hold, queue, and worker bounds lifted
#   to 5000, so counts and the newest-first order see every record rather than
#   the published summary's first 20. Further read-only inputs: the first
#   non-blank lines of config/branch-prompt-include.md as the standing rules,
#   the tail of state/branch-outcomes.jsonl as the last decisions, the first
#   line of state/pace-line as the pace verdict (not recorded when absent), and
#   the first [at=] stamp of each live worker's state/<id>.status as the start
#   of its age. Posture comes from state/.afk (attended when absent).
#   Sections and caps, each cap counting the section's own heading line:
#     header (estate, UTC date, posture, pace, counts)  3 lines
#     Waiting on the captain (count, newest with keys)    6 lines, see below
#     Standing rules                                     10 lines
#     Live workers (id, kind, state, doing, age)          8 lines
#     Blocked or waiting on something else                5 lines
#     Queue head                                          3 lines
#     Last decisions                                      5 lines
#     Notice misses in last 7 days (omitted when 0)       4 lines
#   --told, which the decision worker and the replay pass, takes the last
#   decisions from the decision journal as well as the outcome store and says
#   of each whether the captain was told (fm_decision_history in
#   bin/fm-decision-lib.sh); decisions after --now are left out.
#   Every line is cut to 150 characters and the whole card to 6,000. No
#   question bodies, report text, or history beyond those lines. A section
#   heading says how many of its items are not listed.
#   Past-due rule: a captain-held item whose recorded hold-until date has
#   arrived is always named, oldest date first and ahead of the other waiting
#   items: the first five with their question, the rest by name in extra lines.
#   Then at least two other waiting items follow. Only that date field counts; a
#   date in an item's prose is never read. The section comes first so that the
#   cut at 6,000 falls on the others.
#   Each item counts once: a captain-held row is listed only under Waiting on
#   the captain, and a worker with an open status decision (needs-decision or
#   blocked) only by that decision, never again as a parked or blocked worker.
#   14-day rule, in every section: an open decision or hold whose age is at
#   least 14 days and that has no hold-until date leaves the card and is
#   counted as left off; it stays on Quarterdeck's Waiting list. A status
#   decision put off to a later date leaves too, until that date. A backlog
#   hold ages by hold_age_days, a status decision by its opened_epoch; an
#   unknown age stays on the card.
#   Determinism: the card is a pure function of its inputs and --now (default
#   the current time), and prints only the UTC date, never the time of day, so
#   it is byte-identical while the records are unchanged.
#   tests/fm-state-card.test.sh holds the caps and byte-identical output.
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
MAX_AGE_DAYS=14
SNAPSHOT_BOUND=5000

usage() {
  sed -n '2,${/^#/!q;p;}' "$0" | sed 's/^# \{0,1\}//'
}

die() { printf 'fm-state-card.sh: %s\n' "$*" >&2; exit 2; }

SUMMARY_FILE='' NOW='' TOLD=0
while [ $# -gt 0 ]; do
  case "$1" in
    --summary) [ $# -ge 2 ] || die '--summary needs a file'; SUMMARY_FILE=$2; shift 2 ;;
    --now) [ $# -ge 2 ] || die '--now needs an epoch'; NOW=$2; shift 2 ;;
    --told) TOLD=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown argument: $1" ;;
  esac
done
[ -n "$NOW" ] || NOW=$(date +%s)
case "$NOW" in ''|*[!0-9]*) die "--now must be a whole epoch, got: $NOW" ;; esac

if [ -n "$SUMMARY_FILE" ]; then
  summary=$(cat -- "$SUMMARY_FILE") || die "cannot read summary: $SUMMARY_FILE"
else
  summary=$(FM_SNAPSHOT_SECONDMATE_DECISIONS=$SNAPSHOT_BOUND \
    FM_SNAPSHOT_SECONDMATE_QUEUED=$SNAPSHOT_BOUND \
    FM_SNAPSHOT_SECONDMATE_CHILDREN=$SNAPSHOT_BOUND \
    "$SCRIPT_DIR/fm-fleet-snapshot.sh" --secondmate-home-summary) || die 'home summary snapshot failed'
fi
printf '%s' "$summary" | jq -e '.schema == "fm-secondmate-home-summary.v1"' >/dev/null 2>&1 \
  || die 'summary is not an fm-secondmate-home-summary.v1 document'

posture=attended
if [ -e "$STATE/.afk" ]; then
  case "$(head -n 1 "$STATE/.afk" 2>/dev/null)" in quiet) posture=quiet ;; *) posture=away ;; esac
fi

rules=''
[ -f "$CONFIG/branch-prompt-include.md" ] && rules=$(grep -v '^[[:space:]]*$' "$CONFIG/branch-prompt-include.md" 2>/dev/null)
outcomes=''
[ -f "$STATE/branch-outcomes.jsonl" ] && outcomes=$(tail -n 50 "$STATE/branch-outcomes.jsonl" 2>/dev/null)
history=''
if [ "$TOLD" = 1 ]; then
  # shellcheck source=bin/fm-decision-lib.sh
  . "$SCRIPT_DIR/fm-decision-lib.sh"
  history=$(fm_decision_history "$STATE" "$((NOW + 1))" | tail -n 4)
fi
pace=''
[ -f "$STATE/pace-line" ] && pace=$(head -n 1 "$STATE/pace-line" 2>/dev/null)
notice_misses=''
if [ -f "$STATE/fleet-ledger.jsonl" ]; then
  notice_misses=$(grep -aF '"event":"notice.missed"' "$STATE/fleet-ledger.jsonl" 2>/dev/null | LC_ALL=C tr -d '\000' || true)
fi
born=$(printf '%s' "$summary" | jq -r '.active_children[]?.id' | while IFS= read -r id; do
  case "$id" in (''|.*|*/*) continue ;; esac
  [ -f "$STATE/$id.status" ] || continue
  at=$(grep -m 1 -o '\[at=[0-9]*[0-9]\]' "$STATE/$id.status" 2>/dev/null | head -n 1)
  at=${at#\[at=}
  [ -z "$at" ] || printf '%s\t%s\n' "$id" "${at%\]}"
done)

printf '%s' "$summary" | jq -r \
  --argjson now "$NOW" --argjson max_age "$MAX_AGE_DAYS" \
  --arg posture "$posture" --arg pace "$pace" --arg born "$born" \
  --arg rules "$rules" --arg outcomes "$outcomes" --arg told "$TOLD" --arg history "$history" \
  --arg notice_misses "$notice_misses" '
  def one: tostring | gsub("[[:space:]]+"; " ") | sub("^ "; "") | sub(" $"; "");
  def cut: if length > 150 then .[:149] + "~" else . end;
  def take($n): .[:$n];
  # Age in days, or null when unknown.
  def age_days:
    if .source == "status" then
      (if (.opened_epoch | type) == "number" then (($now - .opened_epoch) / 86400 | floor) else null end)
    else .hold_age_days end;
  def opened: if .source == "status" then (.opened_epoch // null)
              elif (.hold_age_days | type) == "number" then $now - (.hold_age_days * 86400)
              else null end;
  # Put-off dates come due on the local day of this machine.
  ($now | strflocaltime("%Y-%m-%d")) as $today
  | def past_due: (.hold_until // "") as $d | $d != "" and $d <= $today;
  def aged_out: ((.hold_until // null) == null or (.source == "status" and (past_due | not)))
    and (age_days | type) == "number" and age_days >= $max_age;
  def unlisted($total; $shown): if $total > $shown then " \($total - $shown) not listed here" else "" end;
  def days: if (age_days | type) == "number" then " (\(age_days)d)" else "" end;
  # Names joined into as few 150-character lines as they need.
  def packed($lead): reduce .[] as $n ([]; if length > 0 and (.[-1] + ", " + $n | length) <= 150 then .[-1] += ", " + $n else . + [$lead + $n] end);
  def newest_first: sort_by((opened) as $o | [(if $o == null then 1 else 0 end), -($o // 0), (.key // .id)]);
  . as $s
  | ($s.home // "home" | tostring | split("/") | map(select(. != "")) | last // "home") as $name
  | ([ $born | splits("\n") | select(length > 0) | split("\t") | {key: .[0], value: (.[1] | tonumber)} ] | from_entries) as $first_seen
  | ($s.decisions_open // []) as $decisions
  | [ $decisions[] | select(.verb == "needs-decision" or .verb == "captain-hold") ] as $asks
  | [ $asks[] | select(aged_out | not) ] as $asks_kept
  | ([ $asks_kept[] | select(past_due) ] | sort_by(.hold_until, .key // .id)) as $due
  | ([ $asks_kept[] | select(past_due | not) ] | newest_first | take([5 - ($due | length), 2] | max)) as $asks_shown
  | [ $decisions[] | select(.verb != "needs-decision" and .verb != "captain-hold") ] as $other_decisions
  | [ $other_decisions[] | select(aged_out | not) ] as $other_kept
  | ($s.active_children // []) as $live
  | [ $decisions[] | select(.source != "status") | .id ] as $captain_ids
  | [ $decisions[] | select(.source == "status") | .id ] as $status_ids
  | ([ ($s.queued // [])[] | {key: .id, value: {hold_until: (.hold_until // null), hold_age_days: (.hold_age_days // null)}} ] | from_entries) as $hold_ages
  | [ ($s.holds // [])[]
      | .id as $id
      | select(($captain_ids | index($id)) == null)
      | select(.source != "child-state" or ($status_ids | index($id)) == null)
      | if .source == "backlog" then . + ($hold_ages[$id] // {}) else . end ] as $holds_all
  | [ $holds_all[] | select(aged_out | not) ] as $holds
  | [ ($s.queued // [])[]
      | select((.hold_kind // null) == null and ((.unresolved_blocker_ids // []) | length) == 0) ] as $ready
  | ($s.omitted // [] | map(select(.surface == "decisions_open") | .count) | add // 0) as $decisions_omitted
  | (($asks | length) - ($asks_kept | length)) as $asks_aged
  | (($other_decisions | length) - ($other_kept | length) + ($holds_all | length) - ($holds | length)) as $blocked_aged
  | [ $rules | splits("\n") | select(length > 0) ] as $rule_lines
  | [ $outcomes | splits("\n") | select(length > 0) | (fromjson? // empty)
      | select(type == "object" and .verb != "notice" and .verdict != "notice") ] as $outcome_rows
  | [ $notice_misses | splits("\n") | select(length > 0) | (fromjson? // empty)
      | select(type == "object" and .event == "notice.missed" and (.ts | type) == "number" and .ts >= ($now - 604800) and .ts <= $now) ] as $misses
  | ($misses | group_by(.author // "unknown") | map("\(.[0].author // "unknown") \(length)") | join(", ")) as $miss_authors
  | ($misses | sort_by(-.ts) | take(3) | map("- " + ((.title // .key // "untitled") | one))) as $miss_titles
  | [
      ("State card: " + $name + " on " + ($now | strftime("%Y-%m-%d")) + " UTC"),
      ("Posture: " + $posture + ". Pace: " + (if $pace == "" then "not recorded" else ($pace | one) end) + "."),
      ("Summary: " + ($s.state // "unknown" | tostring) + (if $s.valid == true then "" else " (records disagree: " + ($s.reason // "unknown" | one) + ")" end)
        + "; live " + ($live | length | tostring)
        + ", waiting on captain " + ($asks_kept | length | tostring)
        + (if $asks_aged > 0 then " (" + ($asks_aged | tostring) + " older than " + ($max_age | tostring) + " days left off)" else "" end)
        + (if $decisions_omitted > 0 then " (" + ($decisions_omitted | tostring) + " more not in this summary)" else "" end)
        + ", blocked " + (($other_kept | length) + ($holds | length) | tostring)
        + (if $blocked_aged > 0 then " (" + ($blocked_aged | tostring) + " older than " + ($max_age | tostring) + " days left off)" else "" end)
        + ", queued " + ($s.counts.queued // ($s.queued | length) | tostring) + "."),
      "",
      ("Waiting on the captain (" + ($asks_kept | length | tostring) + "):"
        + (if ($due | length) > 0 then " \($due | length) due, listed first;" else "" end)
        + unlisted(($asks | length) + $decisions_omitted; ($due | length) + ($asks_shown | length))),
      (if ($asks_kept | length) == 0 then "- none" else
        ($due | take(5)[] | "- due " + .hold_until + " [" + (.key // .id | tostring) + "] " + .id + ": " + (.summary // "" | one) + days),
        ($due[5:] | map(.id + (if (.key // .id) == .id then "" else "/" + .key end)) | packed("- also due: ")[]),
        ($asks_shown[] | "- [" + (.key // .id | tostring) + "] " + .id + ": " + (.summary // "" | one) + days) end),
      "",
      ("Standing rules (" + ($rule_lines | length | tostring) + " lines in the home prompt additions):"),
      (if ($rule_lines | length) == 0 then "- none" else ($rule_lines | take(9)[] | "- " + one) end),
      "",
      ("Live workers (" + ($live | length | tostring) + "):" + unlisted($live | length; 7)),
      (if ($live | length) == 0 then "- none" else
        ($live | sort_by(.id) | take(7)[]
         | "- " + .id + " " + (.kind // "task" | tostring) + " " + (.state // "unknown" | tostring)
           + (if (.doing // "") == "" then "" else ": " + (.doing | one | if length > 100 then .[:99] + "~" else . end) end)
           + ($first_seen[.id] as $at | if $at == null then "" else " (" + (($now - $at) / 86400 | floor | tostring) + "d)" end)) end),
      "",
      ("Blocked or waiting on something else (" + (($other_kept | length) + ($holds | length) | tostring) + "):"
        + unlisted(($other_kept | length) + ($holds | length); 4)),
      (if (($other_kept | length) + ($holds | length)) == 0 then "- none" else
        (([ $other_kept | newest_first[] | "- [" + (.key // .id | tostring) + "] " + .id + " " + .verb + ": " + (.summary // "" | one) ]
          + [ $holds[] | "- " + .id + ": " + (.reason // "held" | one) ]) | take(4)[]) end),
      "",
      ("Queue head (" + ($ready | length | tostring) + " ready):"),
      (if ($ready | length) == 0 then "- none" else ($ready | take(2)[] | "- " + .id + ": " + (.title // "" | one)) end),
      "",
      "Last decisions:",
      (if $told == "1" then
        ([ $history | splits("\n") | select(length > 0) | (fromjson? // empty) ]
         | if length == 0 then "- none recorded" else reverse[]
             | "- " + .task + " (captain " + (if .told == "yes" then "told" elif .told == "pending" then "not told yet" else "not told" end) + "): " + (.summary | one) end)
       elif ($outcome_rows | length) == 0 then "- none recorded" else
        ($outcome_rows | .[-4:] | reverse[]
         | "- " + (.task // "fleet" | tostring) + " " + (.verdict // "?" | tostring) + ": " + (.summary // "" | one)) end),
      (if ($misses | length) == 0 then empty else
        "",
        ("Notice misses in last 7 days (" + ($misses | length | tostring) + "): " + $miss_authors),
        $miss_titles[] end)
    ]
  | map(cut) | join("\n")
  | if length > 6000 then .[:5999] + "~" else . end'
