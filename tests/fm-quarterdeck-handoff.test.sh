#!/usr/bin/env bash
# tests/fm-quarterdeck-handoff.test.sh - Quarterdeck replies handed to a session:
# notices, closed homes, and questions a turn ends on.
set -u

# shellcheck source=tests/quarterdeck-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/quarterdeck-helpers.sh"

# Everything the captain does to a stopped team is applied in its own records,
# waits in its own queue, and starts its session: each kind of press here is the
# only thing that happened in its home.
test_what_the_captain_does_starts_a_stopped_team() {
  local press home main key=fm:testhome:pick:1:$STAMP capture before note caps="wait response result-text snooze"
  for press in answer 'done' backlog drop already_done someday now comment recheck reopen notice plan-button; do
    home=$(page_home "stopped-$press")
    main=$(close_home "$home")
    tasks_in "$home" add pick "Pick a route" --kind ship --repo sample >/dev/null || fail "could not add the task"
    FAKE_QUARTERDECK_CAPS=$caps captain "$home" hold pick --reason "North or south?" --needs decision --option north --option south --recommend north >/dev/null \
      || fail "hold failed"
    rm -f -- "$home/state/.wake-queue"
    assert_equals "" "$(main_home_tick "$main" "$home")" "the session started with nothing to do ($press)"
    assert_present "$main/state/mate.idle-exit" "a quiet tick ended the stop ($press)"
    case "$press" in
      answer) page_cli "$home" answer "$key" "use the blue one" ;;
      comment) comment_on "$home" "$key" "why not east?" ;;
      notice)
        printf 'Body.\n' | FAKE_QUARTERDECK_CAPS=$caps quarterdeck "$home" fyi crash "Title" || fail "could not post the notice"
        FAKE_QUARTERDECK_CAPS=$caps page_cli "$home" answer fm-news:testhome:crash "Fix it" ;;
      reopen)
        printf 'It shipped.\n' > "$home/evidence.txt"
        FAKE_QUARTERDECK_CAPS=$caps captain "$home" reconcile close pick --evidence-file "$home/evidence.txt" --by mate >/dev/null || fail "reconcile failed"
        FAKE_QUARTERDECK_CAPS=$caps page_cli "$home" reopen "$key" "look again" ;;
      # Quarterdeck sends a Plan button as one note through the team's own inbox command.
      plan-button)
        note=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
          "$ROOT/bin/fm-inbox.sh" note "The captain pressed Put on hold on pick") || fail "the note was refused: $note" ;;
      *) FAKE_QUARTERDECK_ACTION=$press page_cli "$home" answer "$key" "$(page_text "$press")" ;;
    esac
    if [ "$press" != plan-button ]; then
      rm -f -- "$home/state/.wake-queue"
      arm_listener "$home"
      FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome >/dev/null
    fi
    assert_closed_home_starts "$main" "$home" "$press"
    [ "$press" != answer ] || assert_contains "$(tasks_in "$home" show pick --full)" "Answer: use the blue one" "the stopped team's record lacks the answer"
    [ "$press" != notice ] || assert_contains "$(inbox_notes "$home")" "Fix it" "the reply is not in the stopped team's inbox"
    [ "$press" != answer ] || {
      # The started session sees the same capture again.
      capture=$(find "$home/state" -type f -name '*.result' -exec grep -l 'use the blue one' {} + | head -n 1)
      [ -n "$capture" ] || fail "no capture was kept to replay"
      before=$(tasks_in "$home" show pick --full)
      replay_capture "$home" "$(cat "$capture")" >/dev/null 2>&1 || true
      assert_equals "$before" "$(tasks_in "$home" show pick --full)" "the started session applied the answer again"
      assert_equals 1 "$(grep -c 'procevent quarterdeck' "$home/state/.wake-queue")" "the started session was handed the answer twice"
    }
  done
  pass "an answer, comment, re-check, Drop, reopening, notice reply or Plan button starts a stopped team, with the words in its queue"
}

# What the page itself sends for a press with no typed words.
page_text() {  # <action>
  case "$1" in
    backlog) echo "Backlog" ;;
    drop) echo "Drop" ;;
    already_done) echo "Already done" ;;
    someday) echo "Not sure" ;;
    now) echo "Do it now" ;;
    recheck) echo "Check if this is still open" ;;
    done) echo "Done" ;;
  esac
}

# An answer whose start is refused or fails keeps its queued row, and the main
# home picks the stopped session up: its tick after a refusal, its liveness check
# (told by the missing record) after a failure.
test_an_answer_whose_start_did_not_work_is_left_for_the_main_home() {
  local how home main out key=fm:testhome:pick:1:$STAMP caps="wait response result-text snooze"
  for how in refused cut failed; do
    home=$(page_home "start-$how")
    main=$(close_home "$home")
    FAKE_QUARTERDECK_CAPS=$caps captain "$home" hold pick --title "Pick" --reason "North or south?" --repo sample --option north --option south --recommend north >/dev/null \
      || fail "hold failed"
    rm -f -- "$home/state/.wake-queue"
    page_cli "$home" answer "$key" north
    arm_listener "$home"
    if [ "$how" = failed ]; then
      : > "$main/control.fail"
    else
      # Another action holds the mate's lane.
      mkdir "$main/state/.idle-exit-mate.lock"
      printf '%s\n' "$$" > "$main/state/.idle-exit-mate.lock/pid"
    fi
    FM_IDLE_EXIT_ACTION_SECS=1 FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome >/dev/null
    assert_contains "$(tasks_in "$home" show pick --full)" "Answer: north" "the answer was not applied ($how)"
    assert_contains "$(cat "$home/state/.wake-queue" 2>/dev/null)" "procevent quarterdeck" "the queued row was lost ($how)"
    if [ "$how" = failed ]; then
      assert_equals "mate relaunch" "$(cat "$main/control.log" 2>/dev/null)" "the failed start was not asked for once"
      assert_absent "$main/state/mate.idle-exit" "a failed start kept the session from the liveness check"
    else
      assert_absent "$main/control.log" "a refused start reached the session"
      assert_present "$main/state/mate.idle-exit" "a refused start ended the stop"
      if [ "$how" = cut ]; then
        # The action that held the lane died halfway and left its lock.
        bash -c 'printf "%s\n" "$$"' > "$main/state/.idle-exit-mate.lock/pid"
      else
        rm -rf -- "${main:?}/state/.idle-exit-mate.lock"
      fi
      out=$(main_home_tick "$main" "$home")
      assert_equals "mate relaunch" "$out" "the tick did not start the session after a refusal"
    fi
  done
  pass "an answer whose start was refused, cut off or failed stays queued and is left for the main home"
}

# A snooze asks for nothing now.
test_a_snooze_leaves_a_stopped_team_stopped() {
  local home main caps="wait response result-text snooze"
  home=$(page_home stopped-snooze)
  main=$(close_home "$home")
  FAKE_QUARTERDECK_CAPS=$caps captain "$home" hold pick --title "Pick" --reason "North or south?" --repo sample --option north --option south --recommend north >/dev/null \
    || fail "hold failed"
  FAKE_QUARTERDECK_CAPS=$caps page_cli "$home" snooze "fm:testhome:pick:1:$STAMP" --until 2099-02-03
  rm -f -- "$home/state/.wake-queue"
  arm_listener "$home"
  FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome >/dev/null
  assert_contains "$(tasks_in "$home" show pick --full)" "2099-02-03" "the snooze was not recorded"
  assert_equals "" "$(main_home_tick "$main" "$home")" "a snooze started the stopped session"
  pass "a snooze is recorded and leaves a stopped team stopped"
}

# The call the main home's idle tick makes: the listener outlives its bounded
# caller, a second call adds no second listener, and an answer given later is
# applied with nothing else running in the home.
test_a_started_listener_serves_a_closed_home() {
  local home key i=0
  home=$(page_home closed-listen)
  key=fm:testhome:pick-route:1:$STAMP
  close_home "$home" >/dev/null
  fm_test_track_procevent_home "$home" "$home/procevent-claims"
  captain "$home" hold pick-route --title "Pick a route" --reason "North or south?" --repo sample --option north --option south --recommend north >/dev/null \
    || fail "hold failed"
  export FM_QUARTERDECK_WAIT_SECONDS=2 FM_QUARTERDECK_POLL_SECONDS=1
  rm -f -- "$home/state/.wake-queue"
  for _ in 1 2; do
    page_env "$home" fm_run_timed 15 env PATH="$home/fakebin:$PATH" REAL_TASKS_AXI="$TASKS_AXI_BIN" FM_ROOT_OVERRIDE="$ROOT" \
      FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
      FM_PROCEVENT_CLAIM_ROOT="$home/procevent-claims" "$ROOT/bin/fm-quarterdeck.sh" listen --start >/dev/null \
      || fail "the listener did not start"
  done
  unset FM_QUARTERDECK_WAIT_SECONDS FM_QUARTERDECK_POLL_SECONDS
  page_cli "$home" answer "$key" north
  while [ "$(item_status "$home" "$key")" != closed ] && [ "$i" -lt 300 ]; do sleep 0.1; i=$((i + 1)); done
  assert_contains "$(tasks_in "$home" show pick-route --full)" "Answer: north" "the started listener did not apply the answer"
  while [ ! -s "$home/state/.wake-queue" ] && [ "$i" -lt 400 ]; do sleep 0.1; i=$((i + 1)); done
  assert_contains "$(cat "$home/state/.wake-queue" 2>/dev/null)" "procevent quarterdeck" "the later answer queued nothing in the closed home"
  pass "a listener started for a closed home applies a later answer by itself"
}

# A notice reply already handed over is not handed over again by the session
# that comes back before the notice is closed.
test_a_closed_homes_notice_reply_is_handed_over_once() {
  local home main caps="wait response result-text" key=fm-news:testhome:crash
  home=$(page_home closed-notice)
  main=$(close_home "$home")
  printf 'Body.\n' | FAKE_QUARTERDECK_CAPS=$caps quarterdeck "$home" fyi crash "Title" || fail "could not post the notice"
  FAKE_QUARTERDECK_CAPS=$caps page_cli "$home" answer "$key" "Fix it"
  cp "$home/fakebin/firstmate-quarterdeck" "$home/page-command"
  cat > "$home/fakebin/firstmate-quarterdeck" <<SH
#!/usr/bin/env bash
case "\${1:-}" in ack) [ "\${2:-}" = --help ] || exit 1 ;; esac
exec "$home/page-command" "\$@"
SH
  chmod +x "$home/fakebin/firstmate-quarterdeck"
  arm_listener "$home"
  FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome >/dev/null
  assert_contains "$(inbox_notes "$home")" "Fix it" "the reply never reached the closed home's inbox"
  [ "$(item_status "$home" "$key")" = answered ] || fail "the fixture did not leave the notice unacknowledged"
  rm -f -- "$main/state/mate.idle-exit" "$home/once.done"
  mv -- "$home/page-command" "$home/fakebin/firstmate-quarterdeck"
  FM_QUARTERDECK_RETRY_SECONDS=0 FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome >/dev/null
  [ "$(item_status "$home" "$key")" = closed ] || fail "the returning session did not close the notice"
  assert_equals 1 "$(inbox_notes "$home" | grep -c 'Fix it')" "the returning session was handed the same reply again"
  pass "a notice reply taken while a home is closed is not handed over again when it opens"
}

# What the captain does on one of this home's own notices reaches firstmate as
# one instruction that carries the notice, and the notice closes.
test_what_the_captain_does_on_a_notice_reaches_firstmate() {
  local home caps arrives notes id item
  for arrives in '' 1; do
    caps="wait response result-text"
    home=$(page_home "notices${arrives:-0}")
    for id in crash later check other; do
      printf 'Body of %s.\n' "$id" | FAKE_QUARTERDECK_CAPS=$caps quarterdeck "$home" fyi "$id" "Title of $id" \
        || fail "could not post the notice $id"
    done
    printf 'Not ours.\n' | page_env "$home" "$home/fakebin/firstmate-quarterdeck" add fm-news:otherhome:x \
      --session testhome --kind info --title "Someone else's" --body -
    FAKE_QUARTERDECK_CAPS=$caps page_cli "$home" answer fm-news:testhome:crash "You need to fix this problem!"
    FAKE_QUARTERDECK_CAPS=$caps page_cli "$home" snooze fm-news:testhome:later --until 2099-02-03
    FAKE_QUARTERDECK_CAPS=$caps page_cli "$home" answer fm-news:testhome:check "Check if this is still open" --action recheck
    FAKE_QUARTERDECK_CAPS=$caps page_cli "$home" answer fm-news:otherhome:x "hello"
    : > "$home/page.log"
    arm_listener "$home"
    FAKE_QUARTERDECK_ARRIVES_IN_WAIT=$arrives FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome >/dev/null
    notes=$(inbox_notes "$home")
    [ "$(find "$home/state/inbox" -maxdepth 1 -name '*.note' | wc -l)" -eq 3 ] || fail "three replies did not make three notes: $notes"
    assert_contains "$notes" "The captain's words: You need to fix this problem!" "the reply on a notice never reached firstmate: $notes"
    assert_contains "$notes" "Title of crash" "the instruction does not name its notice: $notes"
    assert_contains "$notes" "Body of crash." "the instruction lost the notice's body: $notes"
    assert_contains "$notes" "until 2099-02-03" "the snooze on a notice never reached firstmate: $notes"
    assert_contains "$notes" "asked on Quarterdeck for this notice to be checked again" "the re-check on a notice never reached firstmate: $notes"
    [ "$(grep -c "$(printf '\tcheck\tinbox:')" "$home/state/.wake-queue")" -eq 3 ] || fail "the notes did not wake firstmate once each"
    [ "$(grep -Fc 'procevent quarterdeck' "$home/state/.wake-queue" || true)" -eq 0 ] \
      || fail "notice replies also added a duplicate procevent wake: $(cat "$home/state/.wake-queue")"
    for id in crash later check; do
      item=$(page_item "$home" "fm-news:testhome:$id")
      jq -e '.status == "closed" and (.result | length) > 0 and .ackedResponse == .responseId' <<<"$item" >/dev/null \
        || fail "the notice $id was not acknowledged, given a result, and closed: $item"
    done
    [ "$(jq -r .status <<<"$(page_item "$home" fm-news:testhome:other)")" = open ] || fail "a notice nobody touched was closed"
    [ "$(jq -r .status <<<"$(page_item "$home" fm-news:otherhome:x)")" = answered ] || fail "another home's notice was taken"
  done
  pass "a reply, snooze, or re-check on a notice reaches firstmate with the notice, and the notice closes"
}

turn_wait() {  # <home> <args...>
  local home=$1
  shift
  page_env "$home" env PATH="$home/fakebin:$PATH" REAL_TASKS_AXI="$TASKS_AXI_BIN" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    FM_PROCEVENT_CLAIM_ROOT="$home/procevent-claims" "$ROOT/bin/fm-turn-wait.sh" "$@" 2>&1
}

open_items() {  # <home>
  jq '[.[] | select(.status != "closed" and .status != "resolved")] | length' "$1/page.json"
}

test_a_question_a_turn_ends_on_is_one_item() {
  local home out item
  home=$(page_home turn-wait)
  out=$(turn_wait "$home" on ask-route) && fail "a question nobody recorded was accepted"
  assert_contains "$out" "record the question first with hold" "the refusal does not say how to record it: $out"
  # Simulate an older incomplete hold created before Quarterdeck was enabled.
  mv "$home/config/quarterdeck" "$home/config/quarterdeck.off"
  captain "$home" hold ask-route --title "Pick a route" --reason "North or south?" --repo sample \
    --option "north => faster" >/dev/null || fail "hold failed"
  mv "$home/config/quarterdeck.off" "$home/config/quarterdeck"
  out=$(turn_wait "$home" on ask-route) && fail "a question without options and a recommendation was accepted"
  assert_contains "$out" "at least two --option values and a --recommend value" "the refusal does not name what is missing: $out"
  captain "$home" hold ask-route --reason "North or south?" --option "north => faster" --option "south => cheaper" \
    --recommend "north, because time matters more" >/dev/null || fail "completing the question failed"
  turn_wait "$home" on ask-route >/dev/null || fail "a complete question was refused"
  # Asking it again on a later turn, even after the page lost it.
  turn_wait "$home" on ask-route >/dev/null || fail "the question could not be declared again"
  [ "$(open_items "$home")" = 1 ] || fail "one question made more than one item: $(cat "$home/page.json")"
  rm -f "$home/page.json"
  turn_wait "$home" on ask-route >/dev/null || fail "the question could not be declared after the page lost it"
  item=$(page_item "$home" "fm:testhome:ask-route:1:$STAMP")
  [ "$(jq -c .options <<<"$item")" = '["north","south"]' ] || fail "the item lost its options: $item"
  assert_contains "$(jq -r .body <<<"$item")" "north, because time matters more" "the item lost its recommendation: $item"

  # An answer in chat has to be recorded before the session moves on.
  out=$(turn_wait "$home" nothing) && fail "an open question was dropped without its answer"
  assert_contains "$out" "still waiting on the captain: ask-route" "the refusal does not name the question: $out"
  printf 'north\n' > "$home/answer.txt"
  captain "$home" answer ask-route --decision-file "$home/answer.txt" --source "captain chat" >/dev/null || fail "recording the chat answer failed"
  [ "$(open_items "$home")" = 0 ] || fail "the chat answer left the item open: $(cat "$home/page.json")"
  turn_wait "$home" nothing >/dev/null || fail "an answered question still held the session"
  pass "a question a turn ends on is one complete item, and a chat answer closes it"
}

# From its date on, tasks-axi calls a put-off call "held: no"; it is still the
# captain's open question, on the card it always had.
test_a_question_put_off_to_a_day_that_has_come_can_be_waited_on() {
  local home out
  home=$(page_home turn-wait-day-came)
  captain "$home" hold ask-route --title "Pick a route" --reason "North or south?" --repo sample \
    --option north --option south --recommend north >/dev/null || fail "hold failed"
  captain "$home" hold ask-route --reason "North or south?" --until 2026-01-02 >/dev/null || fail "putting the question off failed"
  assert_contains "$(tasks_in "$home" show ask-route --full)" "held: no" "the fixture's day has not come"
  captain "$home" ready ask-route >/dev/null || fail "a question whose day has come is not ready to wait on"
  turn_wait "$home" on ask-route >/dev/null || fail "the turn could not wait on a question whose day has come"
  out=$(turn_wait "$home" nothing) && fail "a question whose day has come was dropped without its answer"
  assert_contains "$out" "ask-route" "the refusal does not name the question: $out"
  turn_wait "$home" on ask-route >/dev/null || fail "the call the refusal named could not be named"
  assert_equals 1 "$(jq length "$home/page.json")" "the put-off question got a second card"

  tasks_in "$home" add stopped-work "Build it" --kind ship --repo sample >/dev/null || fail "could not add stopped-work"
  tasks_in "$home" hold stopped-work --reason "waits for a part" --kind external >/dev/null || fail "the other pause failed"
  ! captain "$home" ready stopped-work >/dev/null 2>&1 || fail "a pause that is not the captain's is ready to wait on"
  printf 'north\n' > "$home/answer.txt"
  captain "$home" answer ask-route --decision-file "$home/answer.txt" --source "captain chat" >/dev/null || fail "the answer failed"
  ! captain "$home" ready ask-route >/dev/null 2>&1 || fail "a finished question is ready to wait on"
  pass "a question put off to a day that has come can be waited on, on its own card"
}

test_a_declared_question_answered_on_the_page_reaches_the_session() {
  local home show
  home=$(page_home turn-wait-page)
  captain "$home" hold ask-route --title "Pick a route" --reason "North or south?" --repo sample \
    --option north --option south --recommend north >/dev/null || fail "hold failed"
  ! bash -c '. "$1/bin/fm-supervision-lib.sh"; fm_supervision_needed "$2"' _ "$ROOT" "$home/state" \
    || fail "the fixture home already needs a watcher"
  turn_wait "$home" on ask-route >/dev/null || fail "a complete question was refused"
  bash -c '. "$1/bin/fm-supervision-lib.sh"; fm_supervision_needed "$2"' _ "$ROOT" "$home/state" \
    || fail "an idle home that asked a question has nothing listening for its answer"
  page_cli "$home" answer "fm:testhome:ask-route:1:$STAMP" south
  arm_listener "$home"
  run_listener_once "$home" quarterdeck-testhome >/dev/null
  show=$(tasks_in "$home" show ask-route --full)
  assert_contains "$show" "Answer: south" "the page answer was not recorded: $show"
  assert_contains "$(cat "$home/state/.wake-queue" 2>/dev/null)" "procevent quarterdeck quarterdeck-testhome" \
    "the page answer did not wake the session"
  turn_wait "$home" nothing >/dev/null || fail "a question answered on the page still held the session"
  pass "a declared question answered on the page reaches the session and stops being asked"
}

# A home with a question on the page whose answer listener stopped by itself:
# the owner lease it depends on ran out, as it does when the computer sleeps.
listening_home() {  # <name>
  local home
  home=$(page_home "$1")
  fm_test_track_procevent_home "$home" "$home/procevent-claims"
  captain "$home" hold pick-route --title "Pick a route" --reason "North or south?" --repo sample --option north --option south --recommend north >/dev/null \
    || fail "hold failed"
  FM_PROCEVENT_OWNER_LEASE_SECONDS=3 FM_PROCEVENT_OWNER_CHECK_SECONDS=1 FM_QUARTERDECK_WAIT_SECONDS=2 FM_QUARTERDECK_POLL_SECONDS=1 \
    FM_ROOT_OVERRIDE="$ROOT" quarterdeck "$home" listen --start >/dev/null || fail "the listener did not start"
  printf '%s\n' "$home"
}

# The answer is given only once the listener and everything it ran are gone.
answer_while_the_listener_is_down() {  # <home>
  local home=$1 pid i=0
  pid=$(sed -n 2p "$home/procevent-claims/quarterdeck-testhome.claim")
  [ -n "$pid" ] || fail "the fixture listener never ran"
  while kill -0 -- "-$pid" 2>/dev/null; do
    [ "$i" -lt 300 ] || fail "the fixture listener never stopped"
    sleep 0.1; i=$((i + 1))
  done
  page_cli "$home" answer "fm:testhome:pick-route:1:$STAMP" north
}

assert_answer_arrives_once() {  # <home>
  local home=$1 i=0
  while [ "$(item_status "$home" "fm:testhome:pick-route:1:$STAMP")" != closed ] && [ "$i" -lt 150 ]; do sleep 0.1; i=$((i + 1)); done
  # Two more rounds of the listener, which must not deliver it again.
  sleep 3
  assert_equals 1 "$(tasks_in "$home" show pick-route --full | grep -c 'Answer: north')" "the answer given while the listener was down was not recorded exactly once"
  assert_equals 1 "$(find "$home/state/procevent-inbox" -name '*.result' | wc -l | tr -d ' ')" "the answer was not captured exactly once"
}

end_turn() {  # <home>
  local root
  turn_wait "$1" nothing >/dev/null || fail "the turn could not be declared"
  # The turn-end check skips a linked worktree, which this suite may run from.
  root="$1/primary-root"
  git init -q "$root" || fail "could not set up the primary root"
  : > "$root/AGENTS.md"
  ln -s "$ROOT/bin" "$root/bin"
  FM_ROOT_OVERRIDE="$root" FM_QUARTERDECK_WAIT_SECONDS=2 FM_QUARTERDECK_POLL_SECONDS=1 turn_wait "$1" check >/dev/null \
    || fail "the turn could not end"
}

test_a_listener_lost_during_a_turn_is_back_by_its_end() {
  local home
  home=$(listening_home lost-midturn)
  turn_wait "$home" reset
  answer_while_the_listener_is_down "$home"
  end_turn "$home"
  assert_answer_arrives_once "$home"
  pass "a listener that dies during a turn is started again by its end, and the answer arrives once"
}

test_a_listener_down_before_a_turn_is_back_by_its_end() {
  local home
  home=$(listening_home lost-before)
  answer_while_the_listener_is_down "$home"
  turn_wait "$home" reset
  end_turn "$home"
  assert_answer_arrives_once "$home"
  pass "a listener already down when a turn begins is started again by its end, and the answer arrives once"
}

# The second mate's session is open but idle, so no turn ends in its home. The
# main home's watcher runs the tick; exits are off to leave only the listener.
test_an_idle_second_mates_listener_restarts_by_itself() {
  local home main
  home=$(listening_home lost-idle)
  main=$(make_home lost-idle-main)
  printf 'secondmates=off\n' > "$main/config/idle-exit"
  printf 'kind=secondmate\nhome=%s\n' "$home" > "$main/state/mate.meta"
  answer_while_the_listener_is_down "$home"
  page_env "$home" env PATH="$home/fakebin:$PATH" REAL_TASKS_AXI="$TASKS_AXI_BIN" FM_ROOT_OVERRIDE="$ROOT" \
    FM_HOME="$main" FM_STATE_OVERRIDE="$main/state" FM_DATA_OVERRIDE="$main/data" FM_CONFIG_OVERRIDE="$main/config" \
    FM_PROCEVENT_CLAIM_ROOT="$home/procevent-claims" FM_QUARTERDECK_WAIT_SECONDS=2 FM_QUARTERDECK_POLL_SECONDS=1 \
    "$ROOT/bin/fm-idle-exit.sh" tick >/dev/null || fail "the tick failed"
  assert_answer_arrives_once "$home"
  assert_absent "$main/state/mate.idle-exit" "keeping an open home listening recorded it as stopped"
  pass "an idle second mate's listener starts again by itself, and the answer arrives once"
}

test_a_relayed_secondmate_question_stays_one_item() {
  local home mate out
  home=$(page_home turn-wait-main)
  mate=$(page_home turn-wait-mate 'home-id=matehome')
  printf 'home=%s\n' "$mate" > "$home/state/mate.meta"
  captain "$mate" hold ask-mate --title "Mate asks" --reason "Yes or no?" --repo sample \
    --option yes --option no --recommend yes >/dev/null || fail "hold failed"
  turn_wait "$home" on mate/ask-mate >/dev/null || fail "a question the secondmate published was refused"
  [ ! -s "$home/page.json" ] || [ "$(open_items "$home")" = 0 ] || fail "relaying the question made a second item"
  rm -f "$mate/config/quarterdeck"
  out=$(turn_wait "$home" on mate/ask-mate) && fail "a question on no page was accepted"
  assert_contains "$out" "hold its question in this home" "the refusal does not say where to ask it: $out"
  pass "a question relayed from a secondmate's own page stays one item"
}

test_a_notice_reply_is_kept_until_it_is_handed_over() {
  local home caps="wait response result-text" key=fm-news:testhome:crash
  home=$(page_home notice-retry)
  printf 'Body.\n' | FAKE_QUARTERDECK_CAPS=$caps quarterdeck "$home" fyi crash "Title" || fail "could not post the notice"
  FAKE_QUARTERDECK_CAPS=$caps page_cli "$home" answer "$key" "Fix it"
  # A file where the inbox directory belongs: the note cannot be written.
  : > "$home/state/inbox"
  arm_listener "$home"
  FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome >/dev/null
  [ "$(jq -r '"\(.status) \(.acknowledged)"' <<<"$(page_item "$home" "$key")")" = "answered false" ] \
    || fail "a reply that was not handed over was acknowledged or closed"
  rm -f -- "$home/state/inbox"
  rm -f -- "$home/once.done"
  FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome >/dev/null
  [ ! -d "$home/state/inbox" ] || fail "a failed hand-over was retried before the retry time"
  rm -f -- "$home/once.done"
  FM_QUARTERDECK_RETRY_SECONDS=0 FAKE_QUARTERDECK_CAPS=$caps run_listener_once "$home" quarterdeck-testhome >/dev/null
  assert_contains "$(inbox_notes "$home")" "Fix it" "the retry did not hand the reply over"
  [ "$(jq -r .status <<<"$(page_item "$home" "$key")")" = closed ] || fail "the retried reply left its notice open"
  pass "a notice reply that could not be handed over stays on the page and is retried"
}

test_needs_answer_button_converts_notice_once() {
  local home caps="wait response result-text" key=fm-news:testhome:two-ways plain_key=fm-news:testhome:plain-text
  local stub misses holds held_key
  home=$(page_home needs-answer)
  : > "$home/config/fleet-ledger"
  printf 'Two ways forward, I recommend the first.\n' \
    | FAKE_QUARTERDECK_CAPS=$caps quarterdeck "$home" fyi --author dispatcher two-ways "Two ways forward" \
    || fail "could not post fyi notice"
  printf 'Just a status note.\n' \
    | FAKE_QUARTERDECK_CAPS=$caps quarterdeck "$home" fyi plain-text "Plain note" \
    || fail "could not post plain notice"

  # Stub engine: first call tries to answer as fyi (must be refused), second call
  # returns a real question with options.
  stub="$home/fakebin/claude"
  cat > "$stub" <<SH
#!/usr/bin/env bash
count_file="$home/engine-calls"
n=\$(cat "\$count_file" 2>/dev/null || echo 0)
n=\$((n + 1))
printf '%s\n' "\$n" > "\$count_file"
if [ "\$n" -eq 1 ]; then
  text='DECISION {"verdict":"captain","summary":"still fyi","captain":"Just letting you know.","kind":"fyi","started":[],"follow_ups":[]}'
else
  text='DECISION {"verdict":"captain","summary":"pick a way forward","captain":"There are two ways forward; I recommend the first.","kind":"question","asks":{"question":"Which way forward?","options":[{"choice":"First way","consequence":"ships sooner"},{"choice":"Second way","consequence":"keeps old behavior"}],"recommend":"First way","task":""},"started":[],"follow_ups":[]}'
fi
jq -cn --arg t "\$text" '{type:"result",is_error:false,num_turns:1,total_cost_usd:0,result:\$t}'
SH
  chmod +x "$stub"

  # Plain text "This needs my answer" without structured action must NOT trigger notice.missed.
  FAKE_QUARTERDECK_CAPS=$caps page_cli "$home" answer "$plain_key" "This needs my answer"
  # Structured action="needs-answer" triggers conversion.
  FAKE_QUARTERDECK_CAPS=$caps page_cli "$home" answer "$key" "This needs my answer" --action needs-answer

  arm_listener "$home"
  FM_SUPERVISION_ENGINE_CLAUDE_BIN="$stub" FAKE_QUARTERDECK_CAPS=$caps \
    run_listener_once "$home" quarterdeck-testhome >/dev/null

  assert_equals 2 "$(cat "$home/engine-calls")" "no-fyi conversion did not refuse fyi on try 1 and succeed on try 2"
  misses=$(grep -F '"event":"notice.missed"' "$home/state/fleet-ledger.jsonl" || true)
  assert_equals 1 "$(printf '%s\n' "$misses" | grep -c .)" "expected exactly one notice.missed event: $misses"
  assert_equals "fm-news:testhome:two-ways|Two ways forward|dispatcher" \
    "$(jq -r '[.key, .title, .author] | join("|")' <<<"$misses")" \
    "notice.missed fields wrong: $misses"
  [ "$(jq -r .status <<<"$(page_item "$home" "$key")")" = closed ] \
    || fail "old notice was not resolved after conversion"
  holds=$(grep -c 'Captain hold options:' "$home/data/backlog.md" || true)
  assert_equals 1 "$holds" "expected exactly one held question in backlog"
  held_key=$(jq -r '[.[] | select(.status == "open" and (.key | startswith("fm:testhome:")))] | .[0].key // ""' "$home/page.json")
  [ -n "$held_key" ] || fail "converted question was not published to Quarterdeck"
  assert_equals 1 "$(open_items "$home")" "expected only the new question open on Quarterdeck"
  assert_equals 0 "$(grep -Fc 'procevent quarterdeck' "$home/state/.wake-queue" 2>/dev/null || true)" \
    "needs-answer added a duplicate procevent wake: $(cat "$home/state/.wake-queue" 2>/dev/null)"
  assert_equals 1 "$(grep -F '"event":"decision.made"' "$home/state/fleet-ledger.jsonl" | grep -Fc 'needs-answer-two-ways' || true)" \
    "expected one decision.made journal line for needs-answer conversion"

  # Repeated delivery of the same needs-answer event must NOT create a second miss, question, journal line, or wake.
  rm -f -- "$home/state/.wake-queue"
  FAKE_QUARTERDECK_CAPS=$caps page_cli "$home" answer "$key" "This needs my answer" --action needs-answer
  rm -f -- "$home/once.done"
  FM_SUPERVISION_ENGINE_CLAUDE_BIN="$stub" FAKE_QUARTERDECK_CAPS=$caps \
    run_listener_once "$home" quarterdeck-testhome >/dev/null
  assert_equals 1 "$(grep -Fc '"event":"notice.missed"' "$home/state/fleet-ledger.jsonl")" \
    "repeated delivery logged a second notice.missed"
  assert_equals 1 "$(grep -c 'Captain hold options:' "$home/data/backlog.md")" \
    "repeated delivery created a second held question"
  assert_equals 2 "$(cat "$home/engine-calls")" \
    "repeated delivery ran the decision engine again"
  assert_equals 1 "$(grep -F '"event":"decision.made"' "$home/state/fleet-ledger.jsonl" | grep -Fc 'needs-answer-two-ways' || true)" \
    "repeated delivery wrote a second decision.made journal line"
  [ ! -s "$home/state/.wake-queue" ] \
    || fail "repeated delivery of already-recorded needs-answer woke the home: $(cat "$home/state/.wake-queue")"
  [ "$(jq -r .status <<<"$(page_item "$home" "$key")")" = closed ] \
    || fail "repeated delivery left old notice open"
  pass "needs-answer button converts notice once with one miss, stays quiet once recorded, and ignores plain text without action"
}

test_needs_answer_conversion_is_not_run_by_the_dispatcher() {
  local home caps="wait response result-text" key=fm-news:testhome:busy stub holder
  home=$(page_home needs-answer-busy)
  : > "$home/config/dispatcher"
  printf 'Pick one.\n' | FAKE_QUARTERDECK_CAPS=$caps quarterdeck "$home" fyi --author dispatcher busy "Busy slots" \
    || fail "could not post fyi notice"
  stub="$home/fakebin/claude"
  cat > "$stub" <<SH
#!/usr/bin/env bash
echo call >> "$home/engine-calls"
jq -cn --arg t 'DECISION {"verdict":"captain","summary":"pick","captain":"Pick one.","kind":"question","asks":{"question":"Which?","options":[{"choice":"A","consequence":"ships A"},{"choice":"B","consequence":"ships B"}],"recommend":"A","task":""},"started":[],"follow_ups":[]}' '{type:"result",is_error:false,num_turns:1,total_cost_usd:0,result:\$t}'
SH
  chmod +x "$stub"
  FAKE_QUARTERDECK_CAPS=$caps page_cli "$home" answer "$key" "This needs my answer" --action needs-answer
  arm_listener "$home"

  FM_STATE_OVERRIDE="$home/state" bash -c '. "$1/bin/fm-wake-lib.sh"; mkdir -p "$2" && chmod 700 "$2" && fm_lock_try_acquire "$2/slot-1" && : > "$3" && exec sleep 60' \
    _ "$ROOT" "$home/slots" "$home/locked" &
  holder=$!
  until [ -e "$home/locked" ]; do kill -0 "$holder" 2>/dev/null || fail "could not take the slot"; sleep 0.1; done
  FM_DISPATCHER_SLOTS=1 FM_DISPATCHER_SLOT_DIR="$home/slots" FM_SUPERVISION_ENGINE_CLAUDE_BIN="$stub" FAKE_QUARTERDECK_CAPS=$caps \
    run_listener_once "$home" quarterdeck-testhome >/dev/null
  kill "$holder"; wait "$holder" 2>/dev/null || true
  [ -d "$home/state/dispatch/events" ] || fail "no conversion event was left to retry"
  [ ! -e "$home/engine-calls" ] || fail "a conversation ran with every slot taken"

  PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" FM_DISPATCHER_SLOT_DIR="$home/slots" FM_SUPERVISION_ENGINE_CLAUDE_BIN="$stub" \
    FM_TEST_HARNESS=claude page_env "$home" bash "$ROOT/bin/fm-dispatcher.sh" once >/dev/null 2>&1 || true
  [ ! -e "$home/engine-calls" ] || fail "the dispatcher ran the listener's conversion event"
  pass "a waiting needs-answer conversion is left to the listener"
}

# A home whose notice <id> the captain marked needs-answer, with an engine that
# prints <engine-text>.
marked_notice_home() {  # <name> <id> <engine-text>
  local home
  home=$(page_home "$1")
  printf 'Pick one.\n' | quarterdeck "$home" fyi --author dispatcher "$2" "Pick one" || return 1
  printf '%s\n' "$3" > "$home/engine-text"
  cat > "$home/fakebin/claude" <<SH
#!/usr/bin/env bash
echo call >> "$home/engine-calls"
jq -Rcn '{type:"result",is_error:false,num_turns:1,total_cost_usd:0,result:input}' "$home/engine-text"
SH
  chmod +x "$home/fakebin/claude"
  page_cli "$home" answer "fm-news:testhome:$2" "This needs my answer" --action needs-answer || return 1
  arm_listener "$home" >/dev/null || return 1
  printf '%s\n' "$home"
}

listen_again() {  # <home>
  rm -f -- "$1/once.done"
  FM_SUPERVISION_ENGINE_CLAUDE_BIN="$1/fakebin/claude" run_listener_once "$1" quarterdeck-testhome >/dev/null 2>&1
}

live_instructions() { cat "$1"/state/dispatch/live.inbox/*.msg 2>/dev/null; }

ASKING_DECISION='DECISION {"verdict":"captain","summary":"pick","captain":"Pick one.","kind":"question","asks":{"question":"Which?","options":[{"choice":"A","consequence":"ships A"},{"choice":"B","consequence":"ships B"}],"recommend":"A","task":""},"started":[],"follow_ups":[]}'

test_a_handed_over_notice_closes_only_once_its_question_is_on_the_page() {
  local home key=fm-news:testhome:handed question=ask-needs-answer-handed item
  export FAKE_QUARTERDECK_CAPS="wait response result-text resolve-reason"
  home=$(marked_notice_home needs-answer-handed handed 'I could not decide.') || fail "could not set up the marked notice"
  listen_again "$home"
  assert_equals 2 "$(grep -c . "$home/engine-calls")" "the decision was not given its two tries"
  assert_contains "$(live_instructions "$home")" "hold it as captain question $question" "the hand-over does not name the question"
  assert_equals 1 "$(find "$home/state/dispatch/live.inbox" -maxdepth 1 -name '*.msg' | grep -c .)" "the hand-over was told twice"
  item=$(page_item "$home" "$key")
  assert_equals "answered|" "$(jq -r '[.status, .closeReason // ""] | join("|")' <<<"$item")" "the notice closed before its question was asked"

  # Never asked: the notice stays open and the live firstmate is reminded.
  FM_QUARTERDECK_RETRY_SECONDS=0 listen_again "$home"
  assert_contains "$(live_instructions "$home")" "nobody has asked its question yet" "an unasked question was not brought up again"
  assert_equals answered "$(jq -r .status <<<"$(page_item "$home" "$key")")" "an unasked notice closed on a later pass"

  captain "$home" hold "$question" --title "Pick one" --reason "Which?" --needs decision \
    --option "A => ships A" --option "B => ships B" --recommend A >/dev/null || fail "the live firstmate could not ask"
  listen_again "$home"
  item=$(page_item "$home" "$key")
  assert_equals "closed|converted to a held question" "$(jq -r '[.status, .closeReason // ""] | join("|")' <<<"$item")" \
    "the notice did not close once its question was on the page: $item"
  assert_equals 1 "$(open_items "$home")" "the question is not the one open card"
  assert_equals 2 "$(grep -c . "$home/engine-calls")" "the decision ran again"
  unset FAKE_QUARTERDECK_CAPS
  pass "a notice handed to the live firstmate closes only once its question is on the page"
}

test_a_notice_whose_question_could_not_be_asked_stays_open() {
  local home key
  export FAKE_QUARTERDECK_CAPS="wait response result-text resolve-reason"

  # The backlog refuses the question.
  key=fm-news:testhome:unheld
  home=$(marked_notice_home needs-answer-unheld unheld "$ASKING_DECISION") || fail "could not set up the marked notice"
  mv "$home/data/backlog.md" "$home/data/backlog.kept"
  mkdir "$home/data/backlog.md"
  listen_again "$home"
  assert_equals answered "$(jq -r .status <<<"$(page_item "$home" "$key")")" "the notice closed though its question was not held"
  assert_contains "$(live_instructions "$home")" "Notice $key needs an answer and is still open: its question could not be held" \
    "the live firstmate was not told the question was not held"
  rmdir "$home/data/backlog.md"
  mv "$home/data/backlog.kept" "$home/data/backlog.md"
  FM_QUARTERDECK_RETRY_SECONDS=0 listen_again "$home"
  assert_equals closed "$(jq -r .status <<<"$(page_item "$home" "$key")")" "the notice did not close once its question was held"
  assert_equals 1 "$(open_items "$home")" "the retried question is not on the page"

  # The question is held, but the page refuses its card.
  key=fm-news:testhome:unshown
  home=$(marked_notice_home needs-answer-unshown unshown "$ASKING_DECISION") || fail "could not set up the marked notice"
  mv "$home/fakebin/firstmate-quarterdeck" "$home/fakebin/page-real"
  cat > "$home/fakebin/firstmate-quarterdeck" <<SH
#!/usr/bin/env bash
[ "\$1" != add ] || exit 1
exec "$home/fakebin/page-real" "\$@"
SH
  chmod +x "$home/fakebin/firstmate-quarterdeck"
  listen_again "$home"
  captain "$home" open ask-needs-answer-unshown || fail "the question is not held"
  assert_equals answered "$(jq -r .status <<<"$(page_item "$home" "$key")")" "the notice closed though its question is not on the page"
  assert_contains "$(live_instructions "$home")" "the page did not take it" "the live firstmate was not told the page refused the question"
  mv "$home/fakebin/page-real" "$home/fakebin/firstmate-quarterdeck"
  FM_QUARTERDECK_RETRY_SECONDS=0 listen_again "$home"
  assert_equals closed "$(jq -r .status <<<"$(page_item "$home" "$key")")" "the notice did not close once its question was shown"
  assert_equals 1 "$(open_items "$home")" "the held question is not on the page"
  assert_equals 1 "$(grep -c . "$home/engine-calls")" "the decision ran again"
  unset FAKE_QUARTERDECK_CAPS
  pass "a notice whose question could not be asked stays open and the live firstmate is told"
}

test_what_the_captain_does_on_a_notice_reaches_firstmate
test_a_notice_reply_is_kept_until_it_is_handed_over
test_what_the_captain_does_starts_a_stopped_team
test_an_answer_whose_start_did_not_work_is_left_for_the_main_home
test_a_snooze_leaves_a_stopped_team_stopped
test_a_started_listener_serves_a_closed_home
test_a_closed_homes_notice_reply_is_handed_over_once
test_a_question_a_turn_ends_on_is_one_item
test_a_question_put_off_to_a_day_that_has_come_can_be_waited_on
test_a_declared_question_answered_on_the_page_reaches_the_session
test_a_listener_lost_during_a_turn_is_back_by_its_end
test_a_listener_down_before_a_turn_is_back_by_its_end
test_an_idle_second_mates_listener_restarts_by_itself
test_a_relayed_secondmate_question_stays_one_item
test_needs_answer_button_converts_notice_once
test_needs_answer_conversion_is_not_run_by_the_dispatcher
test_a_handed_over_notice_closes_only_once_its_question_is_on_the_page
test_a_notice_whose_question_could_not_be_asked_stays_open
require_no_writes_outside_quarterdeck_home
