#!/usr/bin/env bash
# Tests for the opt-in attention page: publishing captain calls from the hold
# tool, settling and syncing them, the hold tool's --needs/--option/park and
# re-ask guard, and the answer listener's return path through the keyed intake.
# The page command is a fake on PATH that keeps its items in one JSON file.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$ROOT/bin/fm-timeout-lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-attention)
TASKS_AXI_BIN=$(command -v tasks-axi || true)

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }
command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; exit 0; }

# shellcheck source=tests/captain-hold-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/captain-hold-helpers.sh"

# The fake page command. FAKE_ATTENTION_CAPS lists the optional features its
# help declares (action, actions, snooze, wait); every call is logged.
write_fake_page() {  # <home>
  local home=$1
  cat > "$home/fakebin/attention-axi" <<'SH'
#!/usr/bin/env bash
store=${FAKE_ATTENTION_STORE:?}
log=${FAKE_ATTENTION_LOG:?}
printf '%s\n' "$*" >> "$log"
[ -f "$store" ] || printf '[]\n' > "$store"
caps=" ${FAKE_ATTENTION_CAPS:-} "
cmd=${1:-}
shift || true
case "$cmd ${1:-}" in
  "add --help")
    printf 'flags:\n'
    case "$caps" in *" action "*) printf '  --kind <v>  question, action, or info\n' ;; *) printf '  --kind <v>  question or info\n' ;; esac
    case "$caps" in *" actions "*) printf '  --action <v>  a standard answer\n' ;; esac
    case "$caps" in *" snooze "*) printf '  --snoozed-until <v>  date\n' ;; esac
    exit 0 ;;
  "wait --help") case "$caps" in *" wait "*) exit 0 ;; *) exit 2 ;; esac ;;
esac
save() { printf '%s\n' "$1" > "$store.tmp" && mv "$store.tmp" "$store"; }
case "$cmd" in
  add)
    key=$1; shift
    item=$(jq -c --arg k "$key" '[.[] | select(.key == $k)][0] // {key:$k,status:"open",acknowledged:false,answer:null,options:[],links:[],actions:[]}' "$store")
    item=$(jq -c '.options = [] | .links = [] | .actions = []' <<<"$item")
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --body) if [ "$2" = - ]; then v=$(cat); else v=$2; fi; item=$(jq -c --arg v "$v" '.body = $v' <<<"$item"); shift 2 ;;
        --option) item=$(jq -c --arg v "$2" '.options += [$v]' <<<"$item"); shift 2 ;;
        --link) item=$(jq -c --arg v "$2" '.links += [{url:$v}]' <<<"$item"); shift 2 ;;
        --action) item=$(jq -c --arg v "$2" '.actions += [$v]' <<<"$item"); shift 2 ;;
        --snoozed-until) item=$(jq -c --arg v "$2" '.snoozedUntil = $v' <<<"$item"); shift 2 ;;
        --kind|--session|--label|--title)
          f=${1#--}; [ "$f" = label ] && f=sessionLabel
          item=$(jq -c --arg f "$f" --arg v "$2" '.[$f] = $v' <<<"$item"); shift 2 ;;
        --json) shift ;;
        *) echo "unknown flag $1" >&2; exit 2 ;;
      esac
    done
    save "$(jq -c --arg k "$key" --argjson it "$item" '[.[] | select(.key != $k)] + [$it]' "$store")"
    ;;
  show)
    item=$(jq -c --arg k "$1" '[.[] | select(.key == $k)][0] // empty' "$store")
    [ -n "$item" ] || { echo "error: no item with key $1"; exit 1; }
    jq -cn --argjson it "$item" '{item:$it}' ;;
  list)
    session=''; status=open
    while [ "$#" -gt 0 ]; do
      case "$1" in --session) session=$2; shift 2 ;; --status) status=$2; shift 2 ;; *) shift ;; esac
    done
    jq -c --arg s "$session" --arg st "$status" '
      [.[] | select($s == "" or .session == $s)
           | select($st == "all" or (.status as $x | $st | split(",") | index($x)))]
      | {count:length,total:length,items:.}' "$store" ;;
  answer)
    save "$(jq -c --arg k "$1" --arg a "$2" --arg act "${FAKE_ATTENTION_ACTION:-}" '
      map(if .key == $k then .status = "answered" | .answer = $a | .acknowledged = false
            | .answeredAt = (now | todate) | (if $act != "" then .answerAction = $act else del(.answerAction) end)
          else . end)' "$store")" ;;
  snooze)
    save "$(jq -c --arg k "$1" --arg u "$3" 'map(if .key == $k then .snoozedUntil = $u else . end)' "$store")" ;;
  ack)
    save "$(jq -c --arg k "$1" 'map(if .key == $k then .acknowledged = true else . end)' "$store")" ;;
  resolve)
    save "$(jq -c --arg k "$1" 'map(if .key == $k then .status = "closed" | .closedBy = "session" else . end)' "$store")" ;;
  *) echo "unknown command $cmd" >&2; exit 2 ;;
esac
SH
  chmod +x "$home/fakebin/attention-axi"
}

page_home() {  # <name> [flag-file-lines]
  local home
  home=$(make_home "$1")
  write_fake_page "$home"
  if [ "$#" -ge 2 ]; then
    printf '%s\n' "$2" > "$home/config/attention-ledger"
  else
    printf 'home-id=testhome\nlabel=Test home\nurl=http://127.0.0.1:4999/\n' > "$home/config/attention-ledger"
  fi
  printf '%s\n' "$home"
}

page_env() {  # <home> <cmd...>
  local home=$1
  shift
  FAKE_ATTENTION_STORE="$home/page.json" FAKE_ATTENTION_LOG="$home/page.log" \
    FM_ATTENTION_CLI_TIMEOUT=10 "$@"
}

captain() {  # <home> <args...>
  local home=$1
  shift
  page_env "$home" run_captain "$home" "$@"
}

attention() {  # <home> <args...>
  local home=$1
  shift
  page_env "$home" env PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" "$ROOT/bin/fm-attention.sh" "$@"
}

# The item's body ends with exactly one result line, the given one.
assert_result() {  # <home> <task> <line>
  local body
  body=$(jq -r '.body' <<<"$(page_item "$1" "fm:testhome:$2:1")")
  [ "$(tail -n 1 <<<"$body")" = "Result: $3" ] || fail "the $2 item does not end with its result: $body"
  [ "$(grep -c '^Result: ' <<<"$body")" = 1 ] || fail "the $2 item carries more than one result line: $body"
}

page_item() {  # <home> <key>
  jq -c --arg k "$2" '[.[] | select(.key == $k)][0] // empty' "$1/page.json" 2>/dev/null
}

page_cli() {  # <home> <args...>
  local home=$1
  shift
  page_env "$home" "$home/fakebin/attention-axi" "$@" >/dev/null
}

test_flag_absent_touches_nothing() {
  local home
  home=$(make_home flag-off)
  write_fake_page "$home"
  captain "$home" hold off-call --title "Off call" --reason "captain must decide" --repo sample \
    --needs action --option yes >/dev/null || fail "hold failed with the page off"
  [ ! -e "$home/page.log" ] || fail "the page command ran with the flag absent: $(cat "$home/page.log")"
  [ ! -e "$home/state/attention" ] || fail "attention state was written with the flag absent"
  [ -z "$(attention "$home" url)" ] || fail "url printed a link with the flag absent"
  pass "with the flag absent the hold path never reaches the page"
}

test_hold_publishes_an_item_with_context() {
  local home item body
  home=$(page_home publish)
  captain "$home" hold pick-route --title "Pick a route" --reason "captain must pick north or south" \
    --repo sample --option "north => faster, costs more" --option south >/dev/null || fail "hold failed"
  (cd "$home" && tasks-axi add later-step "Ship the widget" --kind ship --repo sample --blocked-by pick-route) >/dev/null \
    || fail "could not add the blocked task"
  attention "$home" sync || fail "sync failed"
  item=$(page_item "$home" fm:testhome:pick-route:1)
  [ -n "$item" ] || fail "no item was published: $(cat "$home/page.json" 2>/dev/null)"
  [ "$(jq -r '.session' <<<"$item")" = testhome ] || fail "wrong session: $item"
  [ "$(jq -r '.sessionLabel' <<<"$item")" = "Test home" ] || fail "wrong label: $item"
  [ "$(jq -r '.kind' <<<"$item")" = question ] || fail "wrong kind: $item"
  [ "$(jq -c '.options' <<<"$item")" = '["north","south"]' ] || fail "options lost or kept consequences: $item"
  body=$(jq -r '.body' <<<"$item")
  assert_contains "$body" "captain must pick north or south" "the body lost the question"
  assert_contains "$body" "Context" "the body has no context block"
  assert_contains "$body" "Estate: Test home; project: sample" "the context lost the estate and project"
  assert_contains "$body" "Task: pick-route - Pick a route" "the context lost the task"
  assert_contains "$body" "- north: faster, costs more" "the context lost the option consequence"
  assert_contains "$body" "Waiting since: " "the context lost the waiting date"
  assert_contains "$body" "- later-step (Ship the widget)" "the context does not name the task this call blocks"
  pass "a hold publishes one keyed item with options and a structured context block"
}

test_sparse_call_says_no_more_context() {
  local home body
  home=$(page_home sparse)
  captain "$home" hold bare-call --title "Bare call" --reason "captain must decide" --repo sample >/dev/null \
    || fail "hold failed"
  body=$(jq -r '.body' <<<"$(page_item "$home" fm:testhome:bare-call:1)")
  assert_contains "$body" "No more context recorded." "a sparse call invented context instead of saying so: $body"
  pass "a call with little recorded context says so"
}

test_action_kind_and_capabilities() {
  local home item
  home=$(page_home action-kind)
  captain "$home" hold plug-in --title "Plug in the drive" --reason "captain must plug in the drive" \
    --repo sample --needs action >/dev/null || fail "hold failed"
  item=$(page_item "$home" fm:testhome:plug-in:1)
  [ "$(jq -r '.kind' <<<"$item")" = question ] \
    || fail "an action item was sent although the page command does not offer the kind: $item"
  FAKE_ATTENTION_CAPS="action actions" captain "$home" hold plug-in --reason "captain must plug in the drive now" \
    >/dev/null || fail "repeat hold failed"
  item=$(page_item "$home" fm:testhome:plug-in:1)
  [ "$(jq -r '.kind' <<<"$item")" = action ] || fail "the action kind was not used once offered: $item"
  [ "$(jq -c '.actions' <<<"$item")" = '["backlog","someday","recheck"]' ] \
    || fail "the standard answers were not offered: $item"
  pass "an action call publishes as an action item only when the page command offers it"
}

test_answer_settles_and_new_question_guard() {
  local home decision out item
  home=$(page_home settle)
  captain "$home" hold one-call --title "One call" --reason "captain must choose" --repo sample >/dev/null \
    || fail "hold failed"
  decision="$home/decision.txt"
  printf 'Captain chose the first path.\n' > "$decision"
  captain "$home" answer one-call --decision-file "$decision" --release >/dev/null || fail "answer failed"
  item=$(page_item "$home" fm:testhome:one-call:1)
  [ "$(jq -r '.status' <<<"$item")" = closed ] || fail "the answer did not resolve the item: $item"
  [ ! -e "$home/state/attention/items/one-call.1.rec" ] || fail "the settled record was kept"
  if out=$(captain "$home" hold one-call --reason "captain must choose again" 2>&1); then
    fail "a re-hold of an answered call was accepted without --new-question: $out"
  fi
  assert_contains "$out" "Captain chose the first path." "the refusal did not show the recorded answer: $out"
  captain "$home" hold one-call --reason "captain must choose the next step" --new-question >/dev/null \
    || fail "--new-question did not allow a genuinely new question"
  [ -n "$(page_item "$home" fm:testhome:one-call:2)" ] || fail "the new question did not get a new key"
  pass "an answer settles the item, and re-asking an answered call needs --new-question"
}

test_shape_is_kept_on_repeat_and_dropped_on_new_lifecycle() {
  local home rec
  home=$(page_home shape)
  captain "$home" hold shaped --title "Shaped" --reason "captain must pick" --repo sample \
    --needs action --option a --option b >/dev/null || fail "hold failed"
  captain "$home" hold shaped --reason "captain must pick soon" >/dev/null || fail "repeat hold failed"
  rec=$(page_env "$home" env PATH="$home/fakebin:$PATH" FM_HOME="$home" "$ROOT/bin/fm-fleet-snapshot.sh" --contribution-input \
    | jq -c '.backlog.records[] | select(.id == "shaped") | {hold_needs, hold_options}')
  [ "$rec" = '{"hold_needs":"action","hold_options":["a","b"]}' ] || fail "a repeat hold dropped the shape: $rec"
  (cd "$home" && tasks-axi unhold shaped) >/dev/null || fail "could not unhold"
  captain "$home" hold shaped --reason "captain must pick again" >/dev/null || fail "new hold failed"
  rec=$(page_env "$home" env PATH="$home/fakebin:$PATH" FM_HOME="$home" "$ROOT/bin/fm-fleet-snapshot.sh" --contribution-input \
    | jq -c '.backlog.records[] | select(.id == "shaped") | {hold_needs, hold_options}')
  [ "$rec" = '{"hold_needs":null,"hold_options":[]}' ] || fail "a new hold lifecycle kept the old shape: $rec"
  pass "a repeat hold keeps what it needs and a new lifecycle starts without it"
}

test_sync_resolves_closed_calls_and_snoozes_dated_ones() {
  local home item
  home=$(page_home sync)
  captain "$home" hold gone-call --title "Gone" --reason "captain must decide" --repo sample >/dev/null || fail "hold failed"
  (cd "$home" && tasks-axi "done" gone-call) >/dev/null || fail "could not close the task directly"
  attention "$home" sync || fail "sync failed"
  [ "$(jq -r '.status' <<<"$(page_item "$home" fm:testhome:gone-call:1)")" = closed ] \
    || fail "sync did not resolve a call closed outside the hold tool"
  FAKE_ATTENTION_CAPS=snooze captain "$home" hold dated-call --title "Dated" --reason "captain revisits" \
    --repo sample --until 2099-01-01 >/dev/null || fail "dated hold failed"
  item=$(page_item "$home" fm:testhome:dated-call:1)
  [ "$(jq -r '.snoozedUntil' <<<"$item")" = 2099-01-01 ] || fail "a dated hold was not published snoozed: $item"
  : > "$home/page.log"
  FAKE_ATTENTION_CAPS=snooze attention "$home" sync || fail "second sync failed"
  if grep -q '^add fm:' "$home/page.log"; then
    fail "an unchanged call was published again: $(cat "$home/page.log")"
  fi
  pass "sync resolves calls closed elsewhere, snoozes dated holds, and skips unchanged items"
}

test_park_records_and_replays() {
  local home decision show out
  home=$(page_home park)
  captain "$home" hold maybe-idea --title "Maybe idea" --reason "captain must decide on the idea" --repo sample \
    >/dev/null || fail "hold failed"
  decision="$home/park.txt"
  printf 'Not sure I ever want this.\n' > "$decision"
  out=$(captain "$home" park maybe-idea --decision-file "$decision") || fail "park failed: $out"
  assert_contains "$out" "parked: maybe-idea" "park did not report the park"
  show=$(tasks_in "$home" show maybe-idea --full)
  assert_contains "$show" "hold_kind: parked" "the task was not parked: $show"
  assert_contains "$show" "Resolution mode: parked" "park recorded no resolution: $show"
  assert_contains "$(page_env "$home" env PATH="$home/fakebin:$PATH" FM_HOME="$home" \
    "$ROOT/bin/fm-fleet-snapshot.sh" --contribution-input \
    | jq -r '.backlog.records[] | select(.id == "maybe-idea") | .hold_reason')" \
    "not sure I ever want this" "the parked reason is missing"
  [ "$(jq -r '.status' <<<"$(page_item "$home" fm:testhome:maybe-idea:1)")" = closed ] \
    || fail "park did not retire the page item"
  out=$(captain "$home" park maybe-idea --decision-file "$decision") || fail "an exact park replay failed: $out"
  assert_contains "$out" "parked: maybe-idea" "a park replay did not report the park"
  pass "park records the answer, parks the task, retires the item, and replays cleanly"
}

# The runner with this home's own claim root, bounded so a regression cannot hang the suite.
run_listener_once() {  # <home> <source-id>
  local home=$1 sid=$2
  page_env "$home" fm_run_timed 60 env \
    PATH="$home/fakebin:$PATH" REAL_TASKS_AXI="$TASKS_AXI_BIN" \
    FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" FM_PROCEVENT_CLAIM_ROOT="$home/procevent-claims" \
    "$ROOT/bin/fm-procevent.sh" start "$sid" 2>&1
}

# A source that runs the real poll once, then fails empty so the runner lets go.
write_once_source() {  # <home>
  local home=$1
  cat > "$home/once-source.sh" <<SH
#!/usr/bin/env bash
if [ ! -e "$home/once.done" ]; then
  : > "$home/once.done"
  FM_ATTENTION_WAIT_SECONDS=2 FM_ATTENTION_POLL_SECONDS=1 exec "$ROOT/bin/fm-procevent-attention.sh" poll \\
    --home "$home" --state "$home/state" --config "$home/config"
fi
exit 3
SH
  chmod +x "$home/once-source.sh"
}

arm_listener() {  # <home>
  local home=$1 sid=attention-testhome
  fm_test_track_procevent_home "$home" "$home/procevent-claims"
  captain "$home" bind "$sid" >/dev/null || fail "could not bind the listener"
  write_once_source "$home"
  run_procevent "$home" register attention "$sid" -- "$home/once-source.sh" >/dev/null \
    || fail "could not register the listener"
}

test_listener_applies_page_answers() {
  local home out show queue
  home=$(page_home listener)
  (cd "$home" && tasks-axi add work-a "Build widget" --kind ship --repo sample) >/dev/null || fail "could not add work-a"
  captain "$home" hold pick-route --title "Pick a route" --reason "captain must pick" --repo sample --option north >/dev/null \
    || fail "hold failed"
  captain "$home" hold work-a --reason "captain must say whether to build it" >/dev/null || fail "hold failed"
  captain "$home" hold idea-b --title "Maybe idea" --reason "captain must decide on the idea" --repo sample >/dev/null \
    || fail "hold failed"
  captain "$home" hold check-c --title "Check" --reason "captain must confirm" --repo sample >/dev/null \
    || fail "hold failed"
  page_cli "$home" answer fm:testhome:pick-route:1 north
  FAKE_ATTENTION_ACTION=backlog page_cli "$home" answer fm:testhome:work-a:1 "queue it"
  FAKE_ATTENTION_ACTION=someday page_cli "$home" answer fm:testhome:idea-b:1 "never mind"
  FAKE_ATTENTION_ACTION=recheck page_cli "$home" answer fm:testhome:check-c:1 "is this still open?"
  arm_listener "$home"
  out=$(run_listener_once "$home" attention-testhome)
  assert_contains "$out" "answers-fed: attention-testhome" "the page answers never reached the intake: $out"
  assert_contains "$out" "autohandled: attention-testhome" "the listener did not apply its capture: $out"
  show=$(tasks_in "$home" show pick-route --full)
  assert_contains "$show" "state: done" "the plain answer did not close the decision"
  assert_contains "$show" "Answer: north" "the plain answer lost the captain's choice"
  show=$(tasks_in "$home" show work-a --full)
  assert_contains "$show" "Resolution mode: released" "the Backlog answer did not release the work item: $show"
  assert_contains "$show" "Backlog: queue it" "the Backlog answer text is missing"
  show=$(tasks_in "$home" show idea-b --full)
  assert_contains "$show" "hold_kind: parked" "the someday answer did not park the call: $show"
  [ -n "$(ls "$home/state/reconcile-requests" 2>/dev/null)" ] || fail "the re-check answer filed no request"
  for key in pick-route work-a idea-b; do
    [ "$(jq -r '.status' <<<"$(page_item "$home" "fm:testhome:$key:1")")" = closed ] \
      || fail "the applied answer for $key left its item open"
  done
  for key in pick-route work-a idea-b check-c; do
    [ "$(jq -r '.acknowledged' <<<"$(page_item "$home" "fm:testhome:$key:1")")" = true ] \
      || fail "the answer for $key was never marked received"
  done
  assert_result "$home" pick-route "closed; your answer is recorded"
  assert_result "$home" work-a "released to the backlog; it goes ahead when there is room"
  assert_result "$home" idea-b "parked; it stays in the backlog and is not asked again"
  assert_result "$home" check-c "re-checking whether this is still open"
  queue=$(cat "$home/state/.wake-queue" 2>/dev/null || true)
  assert_contains "$queue" "check: procevent attention attention-testhome 1" "the page answers produced no wake: $queue"
  pass "the listener applies plain, Backlog, someday, and re-check answers from the page"
}

test_listener_keeps_a_release_refused_while_away() {
  local home out show body
  home=$(page_home away)
  (cd "$home" && tasks-axi add work-a "Build widget" --kind ship --repo sample) >/dev/null || fail "could not add work-a"
  captain "$home" hold work-a --reason "captain must say whether to build it" >/dev/null || fail "hold failed"
  page_cli "$home" answer fm:testhome:work-a:1 "go ahead"
  printf 'away\n%s\n' "$(date +%s)" > "$home/state/.afk"
  arm_listener "$home"
  out=$(run_listener_once "$home" attention-testhome)
  show=$(tasks_in "$home" show work-a --full)
  assert_contains "$show" "hold_kind: captain" "a release was applied while away: $show $out"
  body=$(jq -r '.body' <<<"$(page_item "$home" fm:testhome:work-a:1)")
  assert_contains "$(tail -n 1 <<<"$body")" "Result: not applied:" "the refused answer shows no reason on the page: $body"
  assert_contains "$body" "it will be retried" "the refused answer does not say it will be retried: $body"
  [ "$(jq -r '.status' <<<"$(page_item "$home" fm:testhome:work-a:1)")" = answered ] \
    || fail "the refused answer did not stay answered on the page"
  [ "$(jq -r '.acknowledged' <<<"$(page_item "$home" fm:testhome:work-a:1)")" = true ] \
    || fail "the refused answer was never marked received"
  # Back from away, a due retry applies the same acknowledged answer.
  rm -f "$home/state/.afk" "$home/once.done"
  FM_ATTENTION_RETRY_SECONDS=0 run_listener_once "$home" attention-testhome >/dev/null
  show=$(tasks_in "$home" show work-a --full)
  assert_contains "$show" "Resolution mode: released" "the retried answer was not applied: $show"
  assert_result "$home" work-a "released; the held work can go ahead"
  pass "a release stays refused while away, the page shows why, and a later retry applies it"
}

test_listener_applies_a_later_snooze() {
  local home show
  home=$(page_home snooze)
  FAKE_ATTENTION_CAPS=snooze captain "$home" hold later-call --title "Later" --reason "captain must decide later" \
    --repo sample >/dev/null || fail "hold failed"
  page_cli "$home" snooze fm:testhome:later-call:1 --until 2099-02-03
  arm_listener "$home"
  FAKE_ATTENTION_CAPS=snooze run_listener_once "$home" attention-testhome >/dev/null
  show=$(tasks_in "$home" show later-call --full)
  assert_contains "$show" "hold_until: 2099-02-03" "the Later answer did not defer the hold: $show"
  assert_contains "$show" "hold_kind: captain" "the Later answer changed the hold kind: $show"
  assert_result "$home" later-call "re-held until 2099-02-03"
  pass "a Later snooze on the page defers the hold with the same reason"
}

test_cleanup_raises_sibling_notices() {
  local home queue
  home=$(page_home siblings)
  (cd "$home" && tasks-axi add origin-task "Origin work" --kind ship --repo sample) >/dev/null || fail "could not add the origin"
  captain "$home" hold side-call --title "Side call" --reason "captain must decide the side call" --repo sample \
    --origin origin-task >/dev/null || fail "hold failed"
  captain "$home" hold other-call --title "Other call" --reason "captain must decide" --repo sample >/dev/null \
    || fail "hold failed"
  attention "$home" siblings origin-task || fail "siblings failed"
  queue=$(cat "$home/state/.wake-queue" 2>/dev/null || true)
  assert_contains "$queue" "check: hold-sibling side-call" "no notice for the call this task originated: $queue"
  case "$queue" in *other-call*) fail "an unrelated call was flagged: $queue" ;; esac
  pass "cleanup asks for a re-check of each open call its task originated"
}

test_serve_adopts_an_active_service() {
  local home out
  home=$(page_home serve)
  cat > "$home/fakebin/systemctl" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$home/systemctl.log"
case "\$*" in
  "--user is-active attention-axi-web.service") echo active; exit 0 ;;
  *) echo inactive; exit 3 ;;
esac
SH
  chmod +x "$home/fakebin/systemctl"
  out=$(attention "$home" serve) || fail "serve failed: $out"
  assert_contains "$out" "page: http://127.0.0.1:4999/" "serve did not print the page link: $out"
  if grep -q ' start ' "$home/systemctl.log"; then
    fail "serve started a service although one was active"
  fi
  pass "serve adopts an active page service and prints the link"
}

test_flag_absent_touches_nothing
test_hold_publishes_an_item_with_context
test_sparse_call_says_no_more_context
test_action_kind_and_capabilities
test_answer_settles_and_new_question_guard
test_shape_is_kept_on_repeat_and_dropped_on_new_lifecycle
test_sync_resolves_closed_calls_and_snoozes_dated_ones
test_park_records_and_replays
test_listener_applies_page_answers
test_listener_keeps_a_release_refused_while_away
test_listener_applies_a_later_snooze
test_cleanup_raises_sibling_notices
test_serve_adopts_an_active_service
