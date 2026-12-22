#!/usr/bin/env bash
# Behavioral coverage for bin/fm-state-card.sh: byte-identical output while the
# records are unchanged, the per-section and whole-card caps, the 14-day rule,
# and newest-first ordering of the captain's waiting list.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

CARD="$ROOT/bin/fm-state-card.sh"
TMP_ROOT=$(fm_test_tmproot fm-state-card)
trap fm_test_cleanup EXIT
command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }

NOW=1800000000
DAY=86400

# make_home <dir> <live> <asks> <holds> <queued> <rules> <outcomes>
make_home() {
  local dir=$1 live=$2 asks=$3 holds=$4 queued=$5 rules=$6 outcomes=$7 long i
  mkdir -p "$dir/state" "$dir/config"
  long=$(printf 'word %.0s' $(seq 1 80))
  jq -n --argjson now "$NOW" --argjson day "$DAY" --arg long "$long" \
    --argjson live "$live" --argjson asks "$asks" --argjson holds "$holds" --argjson queued "$queued" '
    {schema:"fm-secondmate-home-summary.v1",hold_classifier_schema:"fm-captain-hold-buckets.v1",
     generated:"2027-01-15T08:00:00Z",generated_epoch:$now,home:"/srv/homes/estate-a",
     valid:true,reason:null,invalidity:{kind:null,ids:[]},state:"captain_decision",
     active_children:[range(0;$live) | {id:("w\(.)"),kind:"ship",state:"working",doing:("doing \(.) " + $long)}],
     decisions_open:[range(0;$asks) | {id:"estate-a",key:("ask-\(.)"),verb:"needs-decision",
       summary:("question \(.) " + $long),reason:null,opened_epoch:($now - (. * 3600)),source:"status"}],
     holds:[range(0;$holds) | {id:("h\(.)"),title:"held",reason:("held \(.) " + $long),source:"backlog"}],
     queued:[range(0;$queued) | {id:("q\(.)"),title:("queued \(.) " + $long),hold_kind:null,unresolved_blocker_ids:[]}],
     landed:[],endpoints:[],
     counts:{active_children:$live,decisions_open:$asks,holds:$holds,queued:$queued,landed:0,endpoints:0},
     omitted:[]}' > "$dir/summary.json"
  : > "$dir/config/branch-prompt-include.md"
  for i in $(seq 1 "$rules"); do printf 'Rule %s: %s\n\n' "$i" "$long" >> "$dir/config/branch-prompt-include.md"; done
  : > "$dir/state/branch-outcomes.jsonl"
  for i in $(seq 1 "$outcomes"); do
    jq -cn --argjson i "$i" --arg long "$long" \
      '{seq:$i,epoch:$i,task:"estate-a",wake:"w",verdict:"routine",summary:("outcome \($i) " + $long),silent:false}' \
      >> "$dir/state/branch-outcomes.jsonl"
  done
}

card() {  # <home-dir> [extra args...]
  local dir=$1
  shift
  FM_STATE_OVERRIDE="$dir/state" FM_CONFIG_OVERRIDE="$dir/config" \
    bash "$CARD" --summary "$dir/summary.json" --now "$NOW" "$@"
}

# section_lines <card-file> <heading-prefix>: lines of one section, heading included.
section_lines() {
  awk -v h="$2" 'index($0, h) == 1 { on = 1 } on && $0 == "" { exit } on { n++ } END { print n + 0 }' "$1"
}

test_byte_identical_while_records_unchanged() {
  local home="$TMP_ROOT/same" a b c
  make_home "$home" 3 4 2 2 3 6
  a=$(card "$home" | od -c) || fail "card failed"
  b=$(TZ=Pacific/Kiritimati LC_ALL=C card "$home" | od -c) || fail "card failed under another zone"
  [ "$a" = "$b" ] || fail "the card changed between runs over unchanged records"
  touch "$home/summary.json" "$home/state/branch-outcomes.jsonl"
  c=$(card "$home" | od -c)
  [ "$a" = "$c" ] || fail "touching the records without changing them changed the card"
  jq '.active_children[0].doing = "something else"' "$home/summary.json" > "$home/next.json"
  mv "$home/next.json" "$home/summary.json"
  c=$(card "$home" | od -c)
  [ "$a" != "$c" ] || fail "a changed record left the card unchanged"
  pass "the card is byte-identical while its records are unchanged and changes when they do"
}

test_section_and_card_caps() {
  local home="$TMP_ROOT/big" out="$TMP_ROOT/big.card" n
  make_home "$home" 30 40 30 20 15 20
  card "$home" > "$out" || fail "card failed on a large home"
  n=$(wc -m < "$out")
  [ "$n" -le 6000 ] || fail "card is $n characters, over the 6,000 cap"
  awk 'length($0) > 150 { exit 1 }' "$out" || fail "a card line exceeds 150 characters"
  [ "$(head -n 3 "$out" | grep -c .)" -eq 3 ] || fail "the header is not three lines"
  [ "$(sed -n 4p "$out")" = "" ] || fail "the header runs past three lines"
  [ "$(section_lines "$out" 'Standing rules')" -le 10 ] || fail "standing rules exceed 10 lines"
  [ "$(section_lines "$out" 'Live workers')" -le 8 ] || fail "live workers exceed 8 lines"
  [ "$(section_lines "$out" 'Waiting on the captain')" -le 6 ] || fail "waiting list exceeds 6 lines"
  [ "$(section_lines "$out" 'Blocked or waiting')" -le 5 ] || fail "blocked section exceeds 5 lines"
  [ "$(section_lines "$out" 'Queue head')" -le 3 ] || fail "queue head exceeds 3 lines"
  [ "$(section_lines "$out" 'Last decisions')" -le 5 ] || fail "last decisions exceed 5 lines"
  assert_contains "$(cat "$out")" "Waiting on the captain (40):" "waiting count is the full count"
  assert_contains "$(cat "$out")" "Live workers (30):" "live count is the full count"
  pass "every section and the whole card stay within their caps on a large home"
}

test_fourteen_day_rule_and_newest_first() {
  local home="$TMP_ROOT/aged" out waiting
  make_home "$home" 0 0 0 0 0 0
  jq --argjson now "$NOW" --argjson day "$DAY" '.decisions_open = [
      {id:"estate-a",key:"old-status",verb:"needs-decision",summary:"old status ask",opened_epoch:($now - 20 * $day),source:"status"},
      {id:"estate-a",key:"new-status",verb:"needs-decision",summary:"new status ask",opened_epoch:($now - 1 * $day),source:"status"},
      {id:"estate-a",key:"unknown-age",verb:"needs-decision",summary:"undated status ask",opened_epoch:null,source:"status"},
      {id:"hold-old",key:"hold-old",verb:"captain-hold",summary:"old backlog hold",hold_until:null,hold_age_days:30,source:"backlog"},
      {id:"hold-dated",key:"hold-dated",verb:"captain-hold",summary:"dated backlog hold",hold_until:"2027-02-01",hold_age_days:30,source:"backlog"},
      {id:"hold-mid",key:"hold-mid",verb:"captain-hold",summary:"mid backlog hold",hold_until:null,hold_age_days:5,source:"backlog"}]' \
    "$home/summary.json" > "$home/next.json"
  mv "$home/next.json" "$home/summary.json"
  out=$(card "$home") || fail "card failed"
  assert_not_contains "$out" "old status ask" "an undated status decision older than 14 days leaves the card"
  assert_not_contains "$out" "old backlog hold" "an undated hold older than 14 days leaves the card"
  assert_contains "$out" "dated backlog hold" "a decision with a hold-until date stays"
  assert_contains "$out" "undated status ask" "a decision of unknown age stays"
  assert_contains "$out" "Waiting on the captain (4):" "the waiting count excludes aged decisions"
  assert_contains "$out" "(2 older than 14 days left off)" "the header discloses aged decisions"
  waiting=$(printf '%s\n' "$out" | awk '/^Waiting on the captain/ { on = 1; next } on && $0 == "" { exit } on')
  assert_equals "new-status hold-mid hold-dated unknown-age" \
    "$(printf '%s\n' "$waiting" | sed -E 's/^- \[([^]]*)\].*/\1/' | tr '\n' ' ' | sed 's/ $//')" \
    "the waiting list is newest first with unknown ages last"
  pass "the 14-day rule removes old undated decisions and the waiting list is newest first"
}

test_past_due_items_are_always_named_first() {
  local home="$TMP_ROOT/due" out waiting i
  # Twelve holds a month old whose date has come, behind forty fresher questions.
  make_home "$home" 30 40 30 20 15 20
  jq --argjson now "$NOW" --argjson day "$DAY" '.decisions_open += (
      [range(1;13) | {id:"due-item-\(.)",key:"due-item-\(.)",verb:"captain-hold",summary:"renew credential \(.)",
        hold_until:"2027-01-\(if . < 10 then "0" else "" end)\(.)",hold_age_days:36,source:"backlog"}]
      + [{id:"mate",key:"captain-hold-relay-1",verb:"needs-decision",summary:"relayed hold",hold_until:"2027-01-15",opened_epoch:($now - 40 * $day),source:"status"},
         {id:"mate",key:"captain-hold-later-1",verb:"needs-decision",summary:"put off",hold_until:"2027-01-16",opened_epoch:($now - 40 * $day),source:"status"},
         {id:"prose",key:"prose",verb:"captain-hold",summary:"key expires 2027-01-02",hold_until:null,hold_age_days:36,source:"backlog"}])' \
    "$home/summary.json" > "$home/next.json"
  mv "$home/next.json" "$home/summary.json"
  out=$(card "$home") || fail "card failed"
  waiting=$(printf '%s\n' "$out" | awk '/^Waiting on the captain/ { on = 1 } on && $0 == "" { exit } on')
  for i in 1 2 3 4 5 6 7 8 9 10 11 12; do
    printf '%s\n' "$waiting" | grep -qE "due-item-$i(\]|,|\$)" || fail "past-due item $i is not named: $waiting"
  done
  assert_contains "$waiting" "mate/captain-hold-relay-1" "a relayed hold whose date is today is named"
  assert_equals "- due 2027-01-01 [due-item-1] due-item-1: renew credential 1 (36d)" "$(printf '%s\n' "$waiting" | sed -n 2p)" "the oldest date is first"
  assert_contains "$waiting" "[ask-0]" "the newest other question still follows"
  assert_equals "Waiting on the captain (53): 13 due, listed first; 40 not listed here" "$(printf '%s\n' "$waiting" | head -n 1)" \
    "the heading says how many are due and how many are left off"
  assert_not_contains "$out" "put off" "a relayed hold put off to a later date waits for that date"
  assert_not_contains "$out" "key expires 2027-01-02" "a date in prose does not make an item due"
  [ "${#out}" -le 6000 ] || fail "the card is over its cap"
  out=$(FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" bash "$CARD" --summary "$home/summary.json" --now "$((NOW - 13 * DAY))")
  assert_contains "$out" "): 2 due, listed first" "an item is due from its date on, not before"
  pass "every past-due captain item is named, first, whatever else is waiting"
}

test_posture_and_rejects_foreign_input() {
  local home="$TMP_ROOT/posture" out
  make_home "$home" 0 0 0 0 0 0
  printf 'quiet\n' > "$home/state/.afk"
  printf 'steady\n' > "$home/state/pace-line"
  out=$(card "$home") || fail "card failed"
  assert_contains "$out" "Posture: quiet. Pace: steady." "posture and pace reach the header"
  printf '{"schema":"other"}' > "$home/summary.json"
  if card "$home" >/dev/null 2>&1; then fail "a non-summary document was accepted"; fi
  pass "posture and pace reach the header and a foreign document is refused"
}

test_blocked_counts_once_and_workers_show_age() {
  local home="$TMP_ROOT/once" out
  make_home "$home" 2 0 0 0 0 0
  printf 'working [at=%s]: start\nworking [at=%s]: more\n' "$((NOW - 3 * DAY))" "$NOW" > "$home/state/w0.status"
  jq '.decisions_open = [
        {id:"w1",key:"cred",verb:"blocked",summary:"credential missing",source:"status"},
        {id:"w2",key:"pick",verb:"needs-decision",summary:"which way",opened_epoch:'"$NOW"',source:"status"},
        {id:"held",key:"held",verb:"captain-hold",summary:"pick one",hold_until:null,hold_age_days:1,source:"backlog"}]
      | .holds = [
        {id:"w1",title:"held",reason:"worker blocked",source:"child-state"},
        {id:"w2",title:"held",reason:"worker parked on a question",source:"child-state"},
        {id:"held",title:"held",reason:"captain hold",source:"backlog"},
        {id:"other",title:"held",reason:"waiting on a release",source:"backlog"},
        {id:"stale",title:"held",reason:"an old wait",source:"backlog"}]
      | .queued = [
        {id:"stale",title:"held",hold_kind:"captain",hold_until:null,hold_age_days:30,unresolved_blocker_ids:[]}]' \
    "$home/summary.json" > "$home/next.json"
  mv "$home/next.json" "$home/summary.json"
  out=$(card "$home") || fail "card failed"
  assert_contains "$out" "waiting on captain 2, blocked 2 (1 older than 14 days left off)," "holds, blocked and parked workers count once; an aged hold leaves every section"
  assert_contains "$out" "Blocked or waiting on something else (2):" "the blocked section lists each once"
  assert_not_contains "$out" "worker parked on a question" "a worker with an open question is listed only by that question"
  assert_not_contains "$out" "an old wait" "a hold older than 14 days leaves the blocked section too"
  assert_contains "$out" "(3d)" "a live worker shows its age from its first stamped line"
  pass "blocked work counts once and live workers show their age"
}

test_told_reads_the_journal_and_says_what_was_delivered() {
  local home="$TMP_ROOT/told" out
  make_home "$home" 1 0 0 0 0 1
  jq -cn --argjson now "$NOW" '
    {ts: ($now - 60), event: "decision.made", task: "w0", decision: "e1", verdict: "captain", summary: "asked", captain: "Blue or green?"},
    {ts: ($now - 30), event: "decision.made", task: "w0", decision: "e2", verdict: "routine", summary: "still building"},
    {ts: ($now + 30), event: "decision.made", task: "w0", decision: "e3", verdict: "routine", summary: "from the future"}' \
    > "$home/state/fleet-ledger.jsonl"
  out=$(card "$home" --told)
  assert_contains "$out" '- w0 (captain told): Blue or green?' "the words the captain got are on the card"
  assert_contains "$out" '- w0 (captain not told): still building' "a silent decision says so"
  assert_not_contains "$out" 'from the future' "a decision after --now is left out"
  assert_not_contains "$(card "$home")" 'Blue or green?' "without --told the card is the outcome store's"
  pass "--told adds the journal and states what reached the captain"
}

test_notice_misses_last_seven_days() {
  local home="$TMP_ROOT/misses" out
  make_home "$home" 0 0 0 0 0 0
  out=$(card "$home") || fail "card failed with no misses"
  assert_not_contains "$out" "Notice misses" "card should omit misses section when there are none"
  jq -cn --argjson now "$NOW" --argjson day "$DAY" '
    {ts: ($now - 8 * $day), event: "notice.missed", task: null, key: "fm-news:h:old", title: "Too old", author: "dispatcher"},
    {ts: ($now - 4 * $day), event: "notice.missed", task: null, key: "fm-news:h:1", title: "Fourth newest", author: "home-a"},
    {ts: ($now - 3 * $day), event: "notice.missed", task: null, key: "fm-news:h:2", title: "Third newest", author: "dispatcher"},
    {ts: ($now - 2 * $day), event: "notice.missed", task: null, key: "fm-news:h:3", title: "Second newest", author: "home-a"},
    {ts: ($now - 1 * $day), event: "notice.missed", task: null, key: "fm-news:h:4", title: "Latest miss", author: "dispatcher"}' \
    > "$home/state/fleet-ledger.jsonl"
  out=$(card "$home") || fail "card failed with misses"
  assert_contains "$out" "Notice misses in last 7 days (4): dispatcher 2, home-a 2" "card should count 7-day misses by author"
  assert_contains "$out" "- Latest miss" "latest miss title missing"
  assert_contains "$out" "- Second newest" "second miss title missing"
  assert_contains "$out" "- Third newest" "third miss title missing"
  assert_not_contains "$out" "Fourth newest" "card should list only the latest 3 miss titles"
  assert_not_contains "$out" "Too old" "misses older than 7 days should be ignored"
  pass "state card shows 7-day notice misses by author and latest 3 titles, and omits when none"
}

fm_test_run \
  test_past_due_items_are_always_named_first \
  test_blocked_counts_once_and_workers_show_age \
  test_byte_identical_while_records_unchanged \
  test_section_and_card_caps \
  test_fourteen_day_rule_and_newest_first \
  test_posture_and_rejects_foreign_input \
  test_told_reads_the_journal_and_says_what_was_delivered \
  test_notice_misses_last_seven_days
