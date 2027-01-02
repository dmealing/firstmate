#!/usr/bin/env bash
# tests/fm-quarterdeck-plan.test.sh - questions, answers and holds written
# straight to the Quarterdeck Plan (`questions=plan`), and the waiting file that
# keeps them while the Plan is away. The Plan is the stand-in work-axi from
# tests/quarterdeck-helpers.sh.
set -u

# Found before the helpers put a tripwire in its place.
REAL_WORK_AXI=$(command -v work-axi || true)
# shellcheck source=tests/quarterdeck-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/quarterdeck-helpers.sh"

QUESTION='Which route should the widget take?'

add_work() {  # <home> <id>
  tasks_in "$1" add "$2" "Build $2" --kind ship --repo sample >/dev/null || fail "could not add $2"
}

ask_on() {  # <home> <id>
  in_plan "$1" captain hold "$2" --reason "$QUESTION" --needs decision \
    --option 'north => takes a week' --option 'south => ships today' --recommend south
}

# The list command an agent uses, on this home.
run_list_command() {  # <home> <args...>
  local home=$1
  shift
  page_env "$home" env PATH="$home/fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" FM_PLAN_REFRESH=0 "$ROOT/bin/fm-tasks-axi.sh" "$@"
}

answer_file() {  # <home> <words>
  printf 'Answer: %s\n' "$2" > "$1/decision.txt"
  printf '%s\n' "$1/decision.txt"
}

waiting_kinds() {  # <home>
  jq -r 'select(.args != null) | .kind' "$1/state/plan-waiting.jsonl" 2>/dev/null | tr '\n' ' '
}

asks_count() { jq 'length' "$1/page.json"; }

test_question_lands_on_its_work() {
  local home item key log
  home=$(plan_home on-work work-a)
  add_work "$home" work-a
  ask_on "$home" work-a >/dev/null || fail "the hold failed"
  key="fm:testhome:work-a:1:$STAMP"
  item=$(page_item "$home" "$key")
  [ "$(jq -r '.work' <<<"$item")" = work-a ] || fail "the question is not on its work: $item"
  [ "$(jq -r '.question' <<<"$item")" = "$QUESTION" ] || fail "the question changed: $item"
  [ "$(jq -c '.meanings' <<<"$item")" = '["north=takes a week","south=ships today"]' ] \
    || fail "the options lost their meanings: $item"
  [ "$(jq -c '.context | fromjson | .options[0]' <<<"$item")" = '{"label":"north","meaning":"takes a week"}' ] \
    || fail "the page update would wipe the meanings: $item"
  log=$(cat "$home/plan.log")
  assert_not_contains "$log" $'\nadd ' "the question was filed as a task"
  [ "$(jq -r 'keys | join(" ")' "$home/plan.json")" = work-a ] || fail "the question made work"
  ask_on "$home" work-a >/dev/null || fail "the repeated hold failed"
  in_plan "$home" quarterdeck sync >/dev/null 2>&1 || fail "sync failed"
  [ "$(asks_count "$home")" = 1 ] || fail "a repeat made a second question"
  [ "$(grep -c '^ask ' "$home/plan.log")" = 1 ] || fail "a repeat asked again"
  [ ! -s "$home/state/plan-waiting.jsonl" ] || fail "the waiting file was used with the Plan up"
  pass "a question lands on the work it is about, with its meanings, once, and makes no task"
}

test_question_row_uses_its_origin() {
  local home out
  home=$(plan_home origin work-a)
  add_work "$home" work-a
  out=$(in_plan "$home" captain hold which-route --title "Pick a route" --reason "$QUESTION" --repo sample --origin work-a \
    --needs decision --option north --option south --recommend north 2>&1) || fail "the hold failed: $out"
  [ "$(jq -r '.work' <<<"$(page_item "$home" "fm:testhome:which-route:1:$STAMP")")" = work-a ] \
    || fail "a separate question is not on its origin's work"
  assert_not_contains "$(cat "$home/plan.log")" $'\nadd ' "the question row was recorded as Plan work"
  pass "a question with its own list line lands on the work it came from"
}

test_plan_away_then_back() {
  local home out key queue lines
  home=$(plan_home away work-a)
  add_work "$home" work-a
  key="fm:testhome:work-a:1:$STAMP"
  printf '%s\n' '{"v":1,"kind":"session-end","key":"other","reason":"x","at":"2026-01-01T00:00:00Z"}' > "$home/state/plan-waiting.jsonl"
  : > "$home/plan-down"
  out=$(ask_on "$home" work-a 2>&1) || fail "the hold failed with the Plan away: $out"
  assert_contains "$out" "show it to the captain now" "nobody was told to show the question: $out"
  queue=$(cat "$home/state/.wake-queue" 2>/dev/null || true)
  assert_contains "$queue" "plan-waiting work-a" "the waiting question woke nobody: $queue"
  [ "$(waiting_kinds "$home")" = 'question ' ] || fail "the question does not wait: $(cat "$home/state/plan-waiting.jsonl")"
  ask_on "$home" work-a >/dev/null 2>&1 || fail "the repeated hold failed"
  in_plan "$home" quarterdeck sync >/dev/null 2>&1 || true
  [ "$(waiting_kinds "$home")" = 'question ' ] || fail "a repeat waits twice"
  in_plan "$home" captain answer work-a --decision-file "$(answer_file "$home" 'south, and tell the team')" --source 'captain chat' >/dev/null 2>&1 \
    || fail "the answer failed with the Plan away"
  [ "$(waiting_kinds "$home")" = 'question hold answer ' ] || fail "the answer does not wait behind its question: $(waiting_kinds "$home")"
  rm -f -- "$home/plan-down"
  in_plan "$home" quarterdeck sync >/dev/null 2>&1 || fail "sync failed after the Plan came back"
  [ "$(asks_count "$home")" = 1 ] || fail "the Plan holds $(asks_count "$home") questions"
  [ "$(jq -r '.answer' <<<"$(page_item "$home" "$key")")" = 'south, and tell the team' ] \
    || fail "the answer was lost: $(page_item "$home" "$key")"
  [ "$(waiting_kinds "$home")" = '' ] || fail "lines were left waiting"
  assert_contains "$(plan_open_holds "$home" work-a)" "the question on it is settled" "the hold on the settled work was lost"
  assert_contains "$(cat "$home/state/plan-waiting.jsonl")" session-end "another writer's line was removed"
  lines=$(jq -r 'select(.key == "'"$key"'") | .kind + ":" + .outcome' "$home/state/plan-waiting.log.jsonl" | tr '\n' ' ')
  [ "$lines" = 'question:waiting answer:waiting question:applied answer:applied ' ] || fail "the log is wrong: $lines"
  in_plan "$home" quarterdeck sync >/dev/null 2>&1 || fail "a second sync failed"
  [ "$(asks_count "$home")" = 1 ] || fail "a second read-back doubled the question"
  pass "a question and its answer given while the Plan is away reach it once, in order, and every use is logged"
}

test_slow_or_missing_plan_waits() {
  local home out
  home=$(plan_home slow work-a)
  add_work "$home" work-a
  : > "$home/plan-slow"
  out=$(FM_PLAN_WRITE_TIMEOUT=1 ask_on "$home" work-a 2>&1) || fail "the hold failed with a slow Plan: $out"
  assert_contains "$out" "took over 1 seconds" "the wait does not say why: $out"
  [ "$(waiting_kinds "$home")" = 'question ' ] || fail "the question does not wait for a slow Plan"
  rm -f -- "$home/plan-slow"
  home=$(plan_home unlisted work-a)
  add_work "$home" work-a
  printf '{"fleetHomes":[]}\n' > "$home/ledger/config.json"
  out=$(ask_on "$home" work-a 2>&1) || fail "the hold failed for an unlisted home: $out"
  assert_contains "$out" "this home is not in the Plan" "the wait does not name the missing home: $out"
  pass "a question waits when the Plan is slow or does not know this home"
}

test_failing_line_stays() {
  local home file
  home=$(plan_home failing work-a)
  file="$home/state/plan-waiting.jsonl"
  jq -cn '{v:1,kind:"answer",key:"fm:testhome:gone:1:1",reason:"x",at:"t",args:["answer","fm:testhome:gone:1:1","--answer","yes"]},
    {v:1,kind:"hold",key:"work:work-a",reason:"x",at:"t",args:["hold","work-a","parked","--reason","later"]}' > "$file"
  if in_plan "$home" quarterdeck sync >/dev/null 2>&1; then fail "sync hid a line it could not apply"; fi
  [ "$(waiting_kinds "$home")" = 'answer ' ] || fail "the failing line did not stay alone: $(cat "$file")"
  [ "$(plan_open_holds "$home" work-a)" = later ] || fail "a failing line stopped the ones after it"
  pass "a line the Plan refuses stays in the file and does not stop the others"
}

test_settling_leaves_work_open() {
  local home show decision id
  home=$(plan_home settle work-a work-b)
  for id in work-a work-b; do
    add_work "$home" "$id"
    ask_on "$home" "$id" >/dev/null || fail "the hold failed"
  done
  decision=$(answer_file "$home" south)
  in_plan "$home" captain answer work-a --decision-file "$decision" --source 'captain chat' >/dev/null || fail "the answer failed"
  show=$(tasks_in "$home" show work-a --full)
  assert_contains "$show" "state: queued" "settling the question closed or started its work: $show"
  assert_contains "$show" "hold_kind: future" "the settled work may start by itself: $show"
  assert_contains "$show" "hold_until: $(jq -r '."work-a".holds[-1].until' "$home/plan.json")" "the list and the Plan hold the settled work until different days: $show"
  assert_contains "$(plan_open_holds "$home" work-a)" "the question on it is settled" "the Plan does not hold the work"
  [ "$(jq -r '.answer' <<<"$(page_item "$home" "fm:testhome:work-a:1:$STAMP")")" = south ] || fail "the answer is not in the Plan"
  in_plan "$home" captain answer work-a --decision-file "$decision" --source 'captain chat' >/dev/null || fail "the same answer twice failed"
  [ "$(tasks_in "$home" show work-a --full | grep -o 'Resolution mode:' | wc -l)" -eq 1 ] || fail "the repeated answer was recorded twice"
  [ "$(plan_open_holds "$home" work-a | wc -l)" -eq 1 ] || fail "the repeated answer held the work twice"
  in_plan "$home" run_tasks unhold work-a >/dev/null || fail "the work could not be freed"
  [ -z "$(plan_open_holds "$home" work-a)" ] || fail "freed work is still held in the Plan"
  in_plan "$home" captain answer work-b --decision-file "$decision" --source 'captain chat' --release >/dev/null || fail "the release failed"
  show=$(tasks_in "$home" show work-b --full)
  assert_contains "$show" "held: no" "the release left the work held: $show"
  [ -z "$(plan_open_holds "$home" work-b)" ] || fail "released work is held in the Plan"
  pass "settling a question leaves its work open and held until firstmate acts, and a repeat changes nothing"
}

run_tasks() {  # <home> <args...>
  local home=$1
  shift
  page_env "$home" env PATH="$home/fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" "$ROOT/bin/fm-tasks-axi.sh" "$@"
}

test_question_only_row_closes() {
  local home
  home=$(plan_home only-row work-a)
  add_work "$home" work-a
  in_plan "$home" captain hold which-route --title "Pick a route" --reason "$QUESTION" --repo sample --origin work-a \
    --needs decision --option north --option south --recommend north >/dev/null || fail "the hold failed"
  in_plan "$home" captain answer which-route --decision-file "$(answer_file "$home" north)" --source 'captain chat' >/dev/null || fail "the answer failed"
  assert_contains "$(tasks_in "$home" show which-route --full)" "state: done" "a line that is only a question stayed open"
  assert_contains "$(tasks_in "$home" show work-a --full)" "state: queued" "the origin's work changed"
  pass "a list line that is only a question closes with its answer"
}

test_pause_and_park_reach_the_plan() {
  local home
  home=$(plan_home pause work-a)
  add_work "$home" work-a
  in_plan "$home" captain pause work-a --reason "after the move" --until 2099-01-01 >/dev/null || fail "the pause failed"
  [ "$(plan_open_holds "$home" work-a)" = "after the move" ] || fail "the pause is not in the Plan"
  in_plan "$home" captain pause work-a --reason "after the move" --until 2099-01-01 >/dev/null || fail "the repeated pause failed"
  [ "$(jq '."work-a".holds | length' "$home/plan.json")" = 1 ] || fail "a repeated pause held the work twice"
  in_plan "$home" captain pause work-a --reason "after the sale" --asked "wait for the sale" >/dev/null || fail "the changed pause failed"
  [ "$(plan_open_holds "$home" work-a)" = "after the sale" ] || fail "a changed pause did not replace the old one"
  in_plan "$home" captain pause work-a --reason "our own stop" --until 2099-02-01 >/dev/null || fail "a later pause failed"
  assert_contains "$(plan_open_holds "$home" work-a)" "after the sale" "a team's pause took off the captain's own"
  ask_on "$home" work-a >/dev/null || fail "the hold failed"
  [ -z "$(plan_open_holds "$home" work-a)" ] || fail "the question left the old pause in the Plan"
  pass "a pause is saved to the Plan once, replaced when it changes, and lifted by a question"
}

test_a_pause_without_an_end_is_refused_before_anything_changes() {
  local home before out args
  home=$(plan_home pause-end work-a)
  add_work "$home" work-a
  before=$(cat "$home/data/backlog.md")
  for args in "" "--until 2020-01-01" "--asked "; do
    # shellcheck disable=SC2086 # each case is its own words
    ! out=$(in_plan "$home" captain pause work-a --reason "later" ${args:+${args%% *} "${args#* }"} 2>&1) || fail "a pause with '$args' was taken: $out"
    assert_contains "$out" "--" "the refusal does not say what to give: $out"
  done
  assert_equals "$before" "$(cat "$home/data/backlog.md")" "a refused pause changed the list"
  [ -z "$(plan_open_holds "$home" work-a)" ] || fail "a refused pause reached the Plan"
  pass "a pause that names nothing to end it is refused before anything changes"
}

test_a_refused_pause_fails_and_leaves_both_lists_as_they_were() {
  local home before out command why='record the bundle it waits for instead'
  home=$(plan_home pause-refused work-a)
  add_work "$home" work-a
  in_plan "$home" captain pause work-a --reason "after the move" --until 2099-01-01 >/dev/null || fail "the pause failed"
  before=$(cat "$home/data/backlog.md")
  printf 'work-a is finished work and cannot take a parked hold: %s\n' "$why" > "$home/hold-refuse"
  for command in "captain pause work-a" "run_list_command hold work-a --kind parked"; do
    # shellcheck disable=SC2086 # each case is its own words
    ! out=$(in_plan "$home" ${command%% *} ${command#* } --reason "for the bundle" --until 2099-02-01 2>&1) \
      || fail "$command took a refused pause: $out"
    assert_contains "$out" "$why" "$command does not say what to record instead"
    assert_not_contains "$out" "retries" "$command promises a retry of a refused pause"
  done
  assert_equals "$before" "$(cat "$home/data/backlog.md")" "a refused pause changed the list"
  assert_equals "after the move" "$(plan_open_holds "$home" work-a)" "a refused pause changed the Plan"
  [ ! -s "$home/state/plan-waiting.jsonl" ] || fail "a refused pause waits to be tried again"
  pass "a pause the Plan refuses fails in both commands and leaves the earlier hold"
}

test_a_refused_reask_keeps_a_put_off_question_whose_day_came() {
  local home out show
  home=$(plan_home refuse-put-off work-a)
  add_work "$home" work-a
  ask_on "$home" work-a >/dev/null || fail "the hold failed"
  in_plan "$home" captain hold work-a --reason "$QUESTION" --needs decision --until 2020-01-01 >/dev/null || fail "putting it off failed"
  refuse_plan "$home"
  ! out=$(in_plan "$home" captain hold work-a --reason "Which way, after all?" --needs decision \
    --option north --option south --recommend north 2>&1) \
    || fail "a refused question was taken: $out"
  assert_contains "$out" "the earlier question still stands" "the refusal says nothing waits"
  show=$(in_plan "$home" run_list_command show work-a --full)
  assert_contains "$show" "hold_kind: captain" "the earlier question lost its hold"
  assert_contains "$show" "$QUESTION" "the earlier question lost its words"
  assert_contains "$show" "2020-01-01" "the earlier question lost its day"
  pass "a refused second question keeps the put-off question whose day has come"
}

test_a_pause_that_waits_past_its_day_ends() {
  local home
  home=$(plan_home pause-late work-a work-b)
  jq -cn '{v:1,kind:"hold",key:"work:work-a",reason:"x",at:"t",args:["hold","work-a","parked","--reason","soon","--stopped-by-team","--until","2020-01-01"]},
    {v:1,kind:"hold",key:"work:work-b",reason:"x",at:"t",args:["hold","work-b","parked","--reason","old line"]}' > "$home/state/plan-waiting.jsonl"
  in_plan "$home" quarterdeck sync >/dev/null || fail "the sync failed"
  [ ! -s "$home/state/plan-waiting.jsonl" ] || fail "a hold still waits: $(cat "$home/state/plan-waiting.jsonl")"
  assert_contains "$(cat "$home/state/plan-waiting.log.jsonl")" '"outcome":"ended"' "the ended hold is not in the log"
  [ -z "$(plan_open_holds "$home" work-a)" ] || fail "a hold past its day was set"
  jq -e '."work-b".holds == [{id: 1, kind: "parked", reason: "old line", until: ."work-b".holds[0].until, asked: null, released_at: null}] and ."work-b".holds[0].until != null' \
    "$home/plan.json" >/dev/null || fail "a line saved by the version before got no end: $(cat "$home/plan.json")"
  pass "a pause whose day came while it waited is dropped, and an older line gets an end"
}

# The real command, on a scratch database: the stand-in above only repeats its rules.
test_real_plan_takes_every_pause_first_time() {
  local home real id
  real=$REAL_WORK_AXI
  [ -n "$real" ] || { pass "skip: the real Plan test needs work-axi"; return 0; }
  home=$(plan_home real-pause)
  rm -f "$home/work.sqlite"
  printf '#!/usr/bin/env bash\nexec "%s" "$@"\n' "$real" > "$home/fakebin/work-axi"
  real() { WORK_DB_PATH="$home/work.sqlite" QUARTERDECK_HOME="$home/ledger" "$real" "$@"; }
  real home add Test --role first_mate --records-path "$home" >/dev/null || fail "no scratch Plan"
  real add initiative i --name I --home Test --asked "test fixture" >/dev/null || fail "no initiative"
  real add epic e --parent i --name E --home Test --asked "test fixture" >/dev/null || fail "no epic"
  for id in work-pause work-asked work-park work-settled work-listed; do
    add_work "$home" "$id"
    real add task "$id" --parent e --name "$id" --home Test --asked "test fixture" >/dev/null || fail "no task $id"
  done
  tasks_wrapper() { in_plan "$home" run_list_command "$@"; }
  ! tasks_wrapper hold work-listed --reason "later" --kind parked >/dev/null 2>&1 || fail "the list command took a hold with no end"
  tasks_wrapper hold work-listed --reason "later" --kind parked --asked "not this month" >/dev/null || fail "the list command's hold failed"
  open_hold() { real show "$1" --json | jq -c '[.holds[] | select(.released_at == null) | {kind, reason, asked, dated: (.until != null)}]'; }
  in_plan "$home" captain pause work-pause --reason "waits (for the move); then goes on" --until 2099-01-01 >/dev/null || fail "the pause failed"
  in_plan "$home" captain pause work-asked --reason "after the sale" --asked "wait for the sale" >/dev/null || fail "the asked pause failed"
  assert_equals '[{"kind":"parked","reason":"later","asked":"not this month","dated":false}]' "$(open_hold work-listed)" "the list command's hold"
  tasks_wrapper unhold work-listed >/dev/null || fail "the list command's unhold failed"
  assert_equals '[]' "$(open_hold work-listed)" "the lifted hold"
  tasks_wrapper hold work-listed --reason "the supplier" --kind external --until 2099-01-01 >/dev/null || fail "the external hold failed"
  assert_equals '[{"kind":"external","reason":"the supplier","asked":null,"dated":true}]' "$(open_hold work-listed)" "the external hold"
  tasks_wrapper unhold work-listed >/dev/null || fail "lifting the external hold failed"
  assert_equals '[]' "$(open_hold work-listed)" "the lifted external hold"
  tasks_wrapper hold work-listed --reason "the supplier" --kind external --until 2099-01-01 >/dev/null || fail "the second external hold failed"
  in_plan "$home" captain pause work-listed --reason "after the supplier" --until 2099-01-01 >/dev/null || fail "pausing externally held work failed"
  assert_equals '[{"kind":"parked","reason":"after the supplier","asked":null,"dated":true}]' "$(open_hold work-listed)" "the external hold a pause took the place of"
  tasks_wrapper hold work-listed --reason "the supplier" --kind external --until 2099-01-01 >/dev/null || fail "the third external hold failed"
  ask_on "$home" work-listed >/dev/null || fail "asking on externally held work failed"
  assert_equals '[]' "$(open_hold work-listed)" "the external hold a question took the place of"
  ask_on "$home" work-park >/dev/null || fail "asking failed"
  in_plan "$home" captain park work-park --decision-file "$(answer_file "$home" "I may never want this")" --source 'captain chat' >/dev/null || fail "the park failed"
  ask_on "$home" work-settled >/dev/null || fail "asking failed"
  in_plan "$home" captain answer work-settled --decision-file "$(answer_file "$home" north)" --source 'captain chat' >/dev/null || fail "the answer failed"
  assert_equals '[{"kind":"parked","reason":"waits (for the move); then goes on","asked":null,"dated":true}]' "$(open_hold work-pause)" "the pause"
  assert_equals '[{"kind":"parked","reason":"after the sale","asked":"wait for the sale","dated":false}]' "$(open_hold work-asked)" "the captain's pause"
  open_hold work-park | jq -e 'length == 1 and .[0].kind == "parked" and (.[0].reason | test("not sure I ever want this")) and (.[0].asked | test("I may never want this"))' >/dev/null || fail "the park: $(open_hold work-park)"
  open_hold work-settled | jq -e 'length == 1 and .[0].kind == "future" and (.[0].reason | test("question on it is settled")) and .[0].dated' >/dev/null || fail "the settled question: $(open_hold work-settled)"
  [ ! -s "$home/state/plan-waiting.jsonl" ] || fail "something waits for the Plan: $(cat "$home/state/plan-waiting.jsonl")"
  # The next import finds each hold there and sets no second one.
  real import "$home" --home Test --no-ledger >/dev/null || fail "the import failed"
  for id in work-pause work-asked work-park work-settled; do
    [ "$(open_hold "$id" | jq length)" = 1 ] || fail "an import held $id twice: $(open_hold "$id")"
  done
  pass "the real Plan takes a pause, a park and a settled question at the first try, with the reason"
}

# A parked job goes back to planned in the real Plan, and an import leaves it there.
test_real_plan_keeps_a_parked_job_planned() {
  local home real id
  real=$REAL_WORK_AXI
  [ -n "$real" ] || { pass "skip: the real Plan test needs work-axi"; return 0; }
  home=$(plan_home real-park)
  rm -f "$home/work.sqlite"
  printf '#!/usr/bin/env bash\nexec "%s" "$@"\n' "$real" > "$home/fakebin/work-axi"
  real() { WORK_DB_PATH="$home/work.sqlite" QUARTERDECK_HOME="$home/ledger" "$real" "$@"; }
  real home add Test --role first_mate --records-path "$home" >/dev/null || fail "no scratch Plan"
  real add initiative i --name I --home Test --asked "test fixture" >/dev/null || fail "no initiative"
  real add epic e --parent i --name E --home Test --asked "test fixture" >/dev/null || fail "no epic"
  for id in park-review park-pr; do
    add_work "$home" "$id"
    real add task "$id" --parent e --name "$id" --home Test --asked "test fixture" >/dev/null || fail "no task $id"
    real stage "$id" review --evidence "a branch" >/dev/null || fail "no review stage for $id"
    tasks_in "$home" hold "$id" --kind parked --reason "kept for later" >/dev/null || fail "no list hold on $id"
    mkdir -p "$home/data/$id"
    printf -- '- parked_at: 2999-01-01T00:00:00Z\n- reason: kept for later\n- last_status: paused: x\n' > "$home/data/$id/resume.md"
  done
  real project set sample --origin https://github.com/example/sample.git >/dev/null || fail "no project"
  real pr record park-pr --project sample --url https://github.com/example/sample/pull/7 --state open >/dev/null || fail "no pull request on park-pr"
  park() {  # <home> <id>
    # shellcheck disable=SC2016 # The inner shell expands its own arguments.
    QUARTERDECK_HOME="$1/ledger" PATH="$1/fakebin:$PATH" bash -c '. "$1/bin/fm-plan-checks-lib.sh"; fm_plan_checks_park "$2/data" "$2/state" "$3"' _ "$ROOT" "$1" "$2"
  }
  stage() { real show "$1" --json | jq -r .item.stage; }
  for id in park-review park-pr; do in_plan "$home" park "$id" || fail "parking $id failed"; done
  assert_equals planned "$(stage park-review)" "a parked job without a pull request"
  assert_equals review "$(stage park-pr)" "a parked job with an open pull request"
  real import "$home" --home Test --no-ledger >/dev/null || fail "the import failed"
  assert_equals planned "$(stage park-review)" "an import moved the parked job back"
  assert_equals review "$(stage park-pr)" "an import moved the job with a pull request"
  assert_equals "kept for later" "$(real show park-review --json | jq -r '[.holds[] | select(.released_at == null) | .reason] | join("|")')" "the parked job's hold"
  pass "the real Plan keeps a parked job planned after an import, with its reason as the hold"
}

# A job that waits for a bundle stays finished when the bundle's pull request
# merges, because the Plan was given the commits. The Plan takes no pause on such
# finished work: that is said once and does not wait to be tried again.
test_real_plan_finds_a_waiting_job_in_its_bundle() {
  local home real id out url=https://github.com/example/sample/pull/7
  real=$REAL_WORK_AXI
  [ -n "$real" ] || { pass "skip: the real Plan test needs work-axi"; return 0; }
  "$real" wait --help 2>&1 | grep -q -- --bundle || { pass "skip: this work-axi has no wait for a bundle"; return 0; }
  home=$(plan_home real-bundle)
  rm -f "$home/work.sqlite"
  printf '#!/usr/bin/env bash\nexec "%s" "$@"\n' "$real" > "$home/fakebin/work-axi"
  real() { WORK_DB_PATH="$home/work.sqlite" QUARTERDECK_HOME="$home/ledger" "$real" "$@"; }
  real home add Test --role first_mate --records-path "$home" >/dev/null || fail "no scratch Plan"
  real project set sample --origin https://github.com/example/sample.git >/dev/null || fail "no project"
  real add initiative i --name I --home Test --asked "test fixture" >/dev/null || fail "no initiative"
  real add epic e --parent i --name E --home Test --asked "test fixture" >/dev/null || fail "no epic"
  for id in bundle carried left-out; do
    add_work "$home" "$id"
    real add task "$id" --parent e --name "$id" --home Test --project sample --asked "test fixture" >/dev/null || fail "no task $id"
    real stage "$id" review --evidence "a branch" >/dev/null || fail "no review stage for $id"
  done
  real wait carried --bundle bundle --commit abcdef1234 >/dev/null || fail "the wait on the bundle failed"
  real wait left-out --bundle bundle --commit 1234567abc >/dev/null || fail "the second wait failed"
  record() {  # <home>
    # shellcheck disable=SC2016 # The inner shell expands its own arguments.
    QUARTERDECK_HOME="$1/ledger" PATH="$1/fakebin:$PATH" bash -c '. "$1/bin/fm-plan-checks-lib.sh"; fm_plan_checks_pull_request "$2/data" bundle "$3" "$4"' \
      _ "$ROOT" "$1" "$url" abcdef1234abcdef1234abcdef1234abcdef1234
  }
  for id in once again; do
    out=$(in_plan "$home" record 2>&1) && [ -z "$out" ] || fail "recording $id failed: $out"
  done
  # The import tells the Plan of the merge and names no commits.
  real pr record bundle --project sample --url "$url" --state merged >/dev/null || fail "the merge was not recorded"
  stage() { real show "$1" --json | jq -r .item.stage; }
  [ "$(stage carried)" != planned ] || fail "a job the bundle carried was sent back"
  assert_equals planned "$(stage left-out)" "a job the bundle left out"
  in_plan "$home" record 2>/dev/null
  assert_equals merged "$(real show bundle --json | jq -r '.pullRequests[0].state')" "recording after the merge"
  if out=$(in_plan "$home" quarterdeck work-hold carried "kept for later" --stopped-by-team --until 2099-01-01 2>&1); then
    fail "a pause on finished work was taken: $out"
  fi
  assert_contains "$out" "parked hold" "the refusal does not say why"
  [ ! -s "$home/state/plan-waiting.jsonl" ] || fail "the refused pause waits to be tried again"
  pass "the real Plan finds a waiting job in its bundle by commit, and a refused pause is not tried again"
}

test_page_answer_is_heard_once() {
  local home key out show queue
  home=$(plan_home page-answer work-a work-b)
  for id in work-a work-b; do
    add_work "$home" "$id"
    ask_on "$home" "$id" >/dev/null || fail "the hold failed"
  done
  key="fm:testhome:work-a:1:$STAMP"
  in_plan "$home" page_cli answer "$key" north
  in_plan "$home" captain answer work-b --decision-file "$(answer_file "$home" south)" --source 'captain chat' >/dev/null || fail "the answer failed"
  # As if the listener read it before the item was retired.
  jq -c 'map(if .key | contains("work-b") then .status = "answered" | .acknowledged = false else . end)' "$home/page.json" > "$home/page.new" \
    && mv "$home/page.new" "$home/page.json"
  arm_listener "$home"
  out=$(in_plan "$home" run_listener_once quarterdeck-testhome)
  assert_contains "$out" "autohandled: quarterdeck-testhome" "the listener did not apply its capture: $out"
  show=$(tasks_in "$home" show work-a --full)
  assert_contains "$show" "Answer: north" "the page answer was not recorded: $show"
  queue=$(cat "$home/state/.wake-queue" 2>/dev/null || true)
  assert_contains "$queue" "quarterdeck-testhome" "the answer on open work woke nobody: $queue"
  assert_not_contains "$(cat "$home"/state/procevent-inbox/quarterdeck-testhome.*.result)" "work-b" "an answer this home wrote itself was heard back"
  [ "$(tasks_in "$home" show work-b --full | grep -o 'Resolution mode:' | wc -l)" -eq 1 ] || fail "the home's own answer was applied twice"
  pass "an answer pressed on the page is applied once, and this home's own answers are not heard back"
}

test_a_comment_keeps_its_plan_question_open() {
  local home key
  home=$(plan_home comment work-a)
  add_work "$home" work-a
  ask_on "$home" work-a >/dev/null || fail "the hold failed"
  key="fm:testhome:work-a:1:$STAMP"
  arm_listener "$home"
  in_plan "$home" page_cli answer "$key" "Is it ready?" --keep-open
  # Not on the task yet: a close by firstmate must not take the question away.
  in_plan "$home" quarterdeck settle work-a 1 --by firstmate --reason "moot" --decision "not needed" >/dev/null 2>&1
  [ "$(item_status "$home" "$key")" = open ] || fail "an unrecorded comment lost its question"
  in_plan "$home" run_listener_once quarterdeck-testhome >/dev/null
  assert_contains "$(tasks_in "$home" show work-a --full)" "hold_kind: captain" "a comment let the work go"
  assert_contains "$(tasks_in "$home" show work-a --full)" "> Is it ready?" "the comment is not on the work"
  in_plan "$home" quarterdeck sync >/dev/null || fail "sync failed"
  [ "$(jq -r '"\(length) \(.[0].status) \(.[0].result)"' "$home/page.json")" = "1 open null" ] || fail "the comment changed the question: $(cat "$home/page.json")"
  in_plan "$home" quarterdeck reply work-a "Yes, since noon" >/dev/null || fail "the reply failed"
  [ "$(jq -r '"\(length) \(.[0].status) \(.[0].result)"' "$home/page.json")" = "1 open Yes, since noon" ] || fail "the reply is not on the same question"
  FAKE_QUARTERDECK_NOW=2099-01-01T00:00:00Z in_plan "$home" page_cli answer "$key" "And the south?" --keep-open
  rm -f "$home/once.done"
  in_plan "$home" run_listener_once quarterdeck-testhome >/dev/null
  in_plan "$home" quarterdeck settle work-a 1 --by firstmate --reason "moot" --decision "not needed" >/dev/null 2>&1
  [ "$(item_status "$home" "$key")" = closed ] || fail "firstmate could not close the recorded question"
  [ "$(grep -c 'check: comment-unanswered work-a' "$home/state/.wake-queue")" -eq 1 ] || fail "the unanswered comment was not reported once"
  pass "a comment keeps its Plan question open until it is answered, and closing over it is reported"
}

test_drop_on_the_page_leaves_work_open() {
  local home key show
  home=$(plan_home drop work-a)
  add_work "$home" work-a
  ask_on "$home" work-a >/dev/null || fail "the hold failed"
  key="fm:testhome:work-a:1:$STAMP"
  FAKE_QUARTERDECK_ACTION=drop in_plan "$home" page_cli answer "$key" "not needed"
  arm_listener "$home"
  in_plan "$home" run_listener_once quarterdeck-testhome >/dev/null
  show=$(tasks_in "$home" show work-a --full)
  assert_contains "$show" "state: queued" "Drop closed the work by itself: $show"
  assert_contains "$show" "Captain note: not needed" "Drop lost the words: $show"
  assert_contains "$(page_item "$home" "$key")" "the work stays open until firstmate acts on it" "the page claims the work is closed"
  assert_contains "$(cat "$home/state/.wake-queue")" "quarterdeck-testhome" "Drop woke nobody"
  pass "Drop on the page settles the question, says the work is open, and wakes firstmate"
}

test_switching_back_keeps_open_questions() {
  local home key
  home=$(plan_home back work-a work-b)
  add_work "$home" work-a
  add_work "$home" work-b
  ask_on "$home" work-a >/dev/null || fail "the hold failed"
  : > "$home/plan-down"
  ask_on "$home" work-b >/dev/null 2>&1 || fail "the hold failed with the Plan away"
  rm -f -- "$home/plan-down"
  sed -i.bak '/^questions=/d' "$home/config/quarterdeck"
  in_plan "$home" quarterdeck sync >/dev/null 2>&1 || fail "sync failed after switching back"
  [ "$(asks_count "$home")" = 2 ] || fail "switching back left $(asks_count "$home") questions"
  for key in work-a work-b; do
    [ "$(item_status "$home" "fm:testhome:$key:1:$STAMP")" = open ] || fail "switching back lost the question on $key"
  done
  [ "$(waiting_kinds "$home")" = '' ] || fail "a waiting line was stranded by switching back"
  in_plan "$home" captain answer work-a --decision-file "$(answer_file "$home" south)" --source 'captain chat' >/dev/null || fail "the answer failed"
  assert_contains "$(tasks_in "$home" show work-a --full)" "state: done" "switched back, an answer no longer closes the row as before"
  pass "switching back keeps every open question, once, and restores the old closing"
}

test_switched_off_never_calls_the_plan() {
  local home
  home=$(plan_home off work-a)
  sed -i.bak '/^questions=/d' "$home/config/quarterdeck"
  add_work "$home" work-a
  ask_on "$home" work-a >/dev/null || fail "the hold failed"
  in_plan "$home" captain answer work-a --decision-file "$(answer_file "$home" south)" --source 'captain chat' >/dev/null || fail "the answer failed"
  assert_contains "$(tasks_in "$home" show work-a --full)" "state: done" "the answer did not close the row"
  assert_not_contains "$(grep -E '^(ask|answer|hold|release|withdraw|snooze) ' "$home/plan.log" 2>/dev/null)" ' ' "the Plan was written with the switch off"
  [ ! -e "$home/state/plan-waiting.jsonl" ] || fail "the waiting file was made with the switch off"
  pass "with the switch off nothing is written to the Plan and an answer closes as before"
}

test_marked_answer_needs_words() {
  local home key item
  home=$(plan_home words work-a)
  : > "$home/plan-needs-words"
  add_work "$home" work-a
  key="fm:testhome:work-a:1:$STAMP"
  FAKE_QUARTERDECK_CAPS="wait response snooze context about needs-words" in_plan "$home" captain hold work-a --reason "$QUESTION" \
    --needs decision --option 'north => takes a week' --option 'change something' --needs-words 'change something' \
    --recommend north >/dev/null || fail "the marked hold failed"
  item=$(page_item "$home" "$key")
  [ "$(jq -c '.needsWords | unique' <<<"$item")" = '["change something"]' ] \
    || fail "the mark did not reach the Plan or page: $item"
  grep -q -- '--needs-words change something' "$home/plan.log" || fail "the mark did not reach the Plan or page: $item"
  [ "$(jq -c '.context | fromjson | [.options[].needsWords]' <<<"$item")" = '[null,true]' ] \
    || fail "the mark is not on that option only: $item"
  in_plan "$home" captain hold work-a --reason 'Which route now?' >/dev/null || fail "the edited hold failed"
  assert_contains "$(tasks_in "$home" show work-a --full)" 'Captain hold needs words: [\"change something\"]' "an edit lost the mark"
  home=$(plan_home older work-a)
  add_work "$home" work-a
  in_plan "$home" captain hold work-a --reason "$QUESTION" --needs decision --option north --option other \
    --needs-words other --recommend north >/dev/null || fail "an older Quarterdeck refused the marked hold"
  item=$(page_item "$home" "$key")
  [ "$(jq -r '.question' <<<"$item")" = "$QUESTION" ] || fail "an older Quarterdeck did not get the card: $item"
  [ "$(jq -c '.context | fromjson | .options[1]' <<<"$item")" = '{"label":"other","meaning":"","needsWords":true}' ] \
    || fail "the context lost the mark: $item"
  pass "a marked answer reaches Quarterdeck on that option only, survives an edit, and an older Quarterdeck still gets the card"
}

test_overrule_on_open_work_restores_the_question() {
  local home show
  home=$(plan_home overrule work-a)
  add_work "$home" work-a
  ask_on "$home" work-a >/dev/null || fail "the hold failed"
  printf 'the route no longer matters\n' > "$home/evidence.txt"
  in_plan "$home" captain reconcile close work-a --evidence-file "$home/evidence.txt" --by firstmate >/dev/null || fail "the close failed"
  [ -n "$(plan_open_holds "$home" work-a)" ] || fail "the closed question left no hold in the Plan"
  printf 'still ask me\n' > "$home/words.txt"
  in_plan "$home" captain reopen work-a --words-file "$home/words.txt" >/dev/null || fail "the reopen failed"
  show=$(tasks_in "$home" show work-a --full)
  assert_contains "$show" "hold_reason: \"fm-hold-v1:$(printf '%s' "$QUESTION" | base64 | tr -d '\n')\"" "the question was lost: $show"
  [ -z "$(plan_open_holds "$home" work-a)" ] || fail "the reopened question left the work parked in the Plan"
  pass "reopening a question on open work asks the original question and lifts the Plan hold"
}

plan_ready_ids() {  # <home>
  QUARTERDECK_HOME="$1/ledger" PATH="$1/fakebin:$PATH" in_plan "$1" ready_ids_in 2>/dev/null
}

test_ready_follows_the_plan_order() {
  local home
  home=$(plan_home order work-a work-b work-c)
  add_work "$home" work-a
  add_work "$home" work-b
  add_work "$home" work-c
  [ "$(plan_ready_ids "$home")" = 'work-a work-b work-c ' ] || fail "without a Plan order the list changed"
  jq -cn '{ready: [{key: "work-c"}, {key: "work-a"}]}' > "$home/plan-ready.json"
  [ "$(plan_ready_ids "$home")" = 'work-c work-a ' ] \
    || fail "the ready list is not what the Plan lists, in its order: $(plan_ready_ids "$home")"
  jq -cn '{ready: []}' > "$home/plan-ready.json"
  [ -z "$(plan_ready_ids "$home")" ] || fail "a task the Plan does not list as ready is listed: $(plan_ready_ids "$home")"
  printf 'not a list\n' > "$home/plan-ready.json"
  [ "$(plan_ready_ids "$home")" = 'work-a work-b work-c ' ] || fail "an unreadable Plan list changed the ready list: $(plan_ready_ids "$home")"
  pass "the ready list shows only what the Plan lists as ready, in its order, and an unreadable Plan list changes nothing"
}

test_a_taken_back_question_leaves_the_page_and_keeps_the_job() {
  local home key show
  home=$(plan_home take-back work-a)
  tasks_in "$home" add work-a "Build work-a" --kind ship --repo sample --start >/dev/null || fail "add failed"
  ask_on "$home" work-a >/dev/null || fail "the hold failed"
  key="fm:testhome:work-a:1:$STAMP"
  printf 'The widget is gone, so no route is needed.\n' > "$home/evidence.txt"
  in_plan "$home" captain reconcile close work-a --evidence-file "$home/evidence.txt" --by firstmate --release >/dev/null \
    || fail "taking the question back failed"
  assert_equals null "$(jq -r '.answer' <<<"$(page_item "$home" "$key")")" "the page shows an answer nobody gave"
  assert_equals closed "$(jq -r '.status' <<<"$(page_item "$home" "$key")")" "the card is still up"
  show=$(tasks_in "$home" show work-a --full)
  assert_contains "$show" "held: no" "the job is still held: $show"
  assert_contains "$show" "state: in_flight" "the job left its place: $show"
  [ -z "$(plan_open_holds "$home" work-a)" ] || fail "the Plan holds the job: $(plan_open_holds "$home" work-a)"
  pass "a question taken back leaves the page, and its job goes on"
}

test_refused_question_is_not_saved_and_leaves_no_hold() {
  local home out err rc show
  # 1. questions=plan ON, existing work item: work-axi ask refuses with exit 2.
  home=$(plan_home refuse-on-work work-a)
  add_work "$home" work-a
  printf '2\n{"error":"Lavish page Review board has no listener","help":"run bin/fm-procevent-lavish.sh arm <page file>, then ask again"}\n' \
    > "$home/plan-refuse"
  rc=0
  out=$(ask_on "$home" work-a 2>"$home/refuse.err") || rc=$?
  err=$(cat "$home/refuse.err")
  [ "$rc" -ne 0 ] || fail "refused work-axi ask exited 0 (out=$out err=$err)"
  [ -z "$out" ] || fail "refused hold printed task id to stdout: $out"
  assert_contains "$err" "Lavish page Review board has no listener" "stderr omitted refusal reason: $err"
  assert_contains "$err" "fm-procevent-lavish.sh arm" "stderr omitted what to do: $err"
  assert_not_contains "$err" "the Plan is away" "refusal was misreported as the Plan being away: $err"
  [ ! -s "$home/state/plan-waiting.jsonl" ] || fail "refused question was saved to plan-waiting.jsonl: $(cat "$home/state/plan-waiting.jsonl")"
  [ ! -s "$home/state/plan-waiting.log.jsonl" ] || fail "refused question was logged as waiting: $(cat "$home/state/plan-waiting.log.jsonl")"
  assert_not_contains "$(cat "$home/state/.wake-queue" 2>/dev/null || true)" "plan-waiting" "refused question appended a plan-waiting wake"
  show=$(tasks_in "$home" show work-a --full)
  assert_contains "$show" "held: no" "refused question left a hold behind on work-a: $show"
  [ -z "$(find "$home/state/quarterdeck/items" -name '*.rec' 2>/dev/null)" ] \
    || fail "refused question left a quarterdeck .rec file behind"

  # 2. questions=plan ON, existing work item: exit 1 with structured {"refused":true}.
  printf '1\n{"refused":true,"error":"card rejected by validator","help":"fix the attached page first"}\n' \
    > "$home/plan-refuse"
  rc=0
  out=$(ask_on "$home" work-a 2>"$home/refuse-json.err") || rc=$?
  err=$(cat "$home/refuse-json.err")
  [ "$rc" -ne 0 ] || fail "structured-refusal ask exited 0 (out=$out err=$err)"
  [ -z "$out" ] || fail "structured-refusal hold printed stdout: $out"
  assert_contains "$err" "card rejected by validator" "stderr omitted structured refusal reason: $err"
  assert_contains "$err" "fix the attached page first" "stderr omitted structured refusal help: $err"
  [ ! -s "$home/state/plan-waiting.jsonl" ] || fail "structured refusal was saved to plan-waiting.jsonl"
  assert_contains "$(tasks_in "$home" show work-a --full)" "held: no" "structured refusal left a hold behind"

  # 3. Contrast: exit 1 with no refused field (even if message looks similar) still waits.
  printf '1\n{"error":"temporary backend lock"}\n' > "$home/plan-refuse"
  rc=0
  out=$(ask_on "$home" work-a 2>"$home/away.err") || rc=$?
  [ "$rc" -eq 0 ] || fail "transient exit 1 did not save for retry (rc=$rc err=$(cat "$home/away.err"))"
  [ "$(waiting_kinds "$home")" = 'question ' ] || fail "transient exit 1 did not save to plan-waiting.jsonl"
  rm -f -- "$home/plan-refuse"

  # 4. questions=plan ON, new captain-only row via firstmate-quarterdeck fallback refusing (exit 2).
  home=$(plan_home refuse-on-new)
  printf '2\nerror: Lavish page Review board has no listener\nhelp: run bin/fm-procevent-lavish.sh arm <page file>, then ask again\n' \
    > "$home/page-refuse"
  rc=0
  out=$(in_plan "$home" captain hold q-on-new --title "Review board" --reason "$QUESTION" \
    --needs decision --option yes --option no --recommend yes 2>"$home/refuse-new.err") || rc=$?
  err=$(cat "$home/refuse-new.err")
  [ "$rc" -ne 0 ] || fail "refused new captain row exited 0 (out=$out err=$err)"
  [ -z "$out" ] || fail "refused new captain row printed stdout: $out"
  assert_contains "$err" "Lavish page Review board has no listener" "fallback refusal omitted reason: $err"
  assert_contains "$err" "fm-procevent-lavish.sh arm" "fallback refusal omitted what to do: $err"
  [ ! -s "$home/state/plan-waiting.jsonl" ] || fail "fallback refusal was saved to plan-waiting.jsonl"
  if tasks_in "$home" show q-on-new >/dev/null 2>&1; then
    fail "refused new captain row left q-on-new in the backlog"
  fi
  [ -z "$(find "$home/state/quarterdeck/items" -name '*.rec' 2>/dev/null)" ] \
    || fail "fallback refusal left a .rec file behind"

  # 5. questions=plan OFF: refusal on a new row removes it, and refusal on a
  #    previously parked work item restores its parked hold instead of leaving a captain hold.
  home=$(plan_home refuse-off work-parked)
  sed -i.bak '/^questions=/d' "$home/config/quarterdeck"
  add_work "$home" work-parked
  tasks_in "$home" hold work-parked --reason "waiting on upstream" --kind parked --until 2099-05-01 >/dev/null \
    || fail "could not set initial parked hold"
  printf '2\nerror: Lavish page Review board has no listener\nhelp: run bin/fm-procevent-lavish.sh arm <page file>, then ask again\n' \
    > "$home/page-refuse"
  rc=0
  out=$(in_plan "$home" captain hold q-off-new --title "Review board" --reason "$QUESTION" \
    --needs decision --option yes --option no --recommend yes 2>"$home/refuse-off-new.err") || rc=$?
  err=$(cat "$home/refuse-off-new.err")
  [ "$rc" -ne 0 ] || fail "questions=plan OFF refused new row exited 0"
  [ -z "$out" ] || fail "questions=plan OFF refused new row printed stdout: $out"
  assert_contains "$err" "Lavish page Review board has no listener" "questions=plan OFF omitted reason: $err"
  assert_contains "$err" "fm-procevent-lavish.sh arm" "questions=plan OFF omitted what to do: $err"
  if tasks_in "$home" show q-off-new >/dev/null 2>&1; then
    fail "questions=plan OFF refused new row left q-off-new in the backlog"
  fi
  rc=0
  out=$(ask_on "$home" work-parked 2>"$home/refuse-off-parked.err") || rc=$?
  [ "$rc" -ne 0 ] || fail "questions=plan OFF refused existing parked row exited 0"
  show=$(tasks_in "$home" show work-parked --full)
  assert_contains "$show" "hold_kind: parked" "refusal on parked row did not restore hold_kind: $show"
  assert_contains "$show" "hold_until: 2099-05-01" "refusal on parked row did not restore hold_until: $show"
  assert_contains "$show" "waiting on upstream" "refusal on parked row did not restore hold reason: $show"
  pass "a refused question is not queued, leaves no hold behind, exits non-zero, and prints reason and remedy"
}

test_waiting_question_refused_on_read_back_is_dropped_and_reported() {
  local home key queue
  home=$(plan_home refuse-read-back work-a)
  add_work "$home" work-a
  : > "$home/plan-down"
  ask_on "$home" work-a >/dev/null 2>&1 || fail "the hold failed with the Plan away"
  key=$(jq -r 'select(.kind == "question") | .key' "$home/state/plan-waiting.jsonl")
  rm -f -- "$home/plan-down"
  printf '2\n{"error":"Lavish page Review board has no listener"}\n' > "$home/plan-refuse"

  in_plan "$home" quarterdeck sync >/dev/null 2>&1 || fail "sync failed after reporting the refusal"
  in_plan "$home" quarterdeck sync >/dev/null 2>&1 || fail "the next sync failed"
  [ "$(waiting_kinds "$home")" = '' ] || fail "the refused question still waits"
  [ "$(jq -r 'select(.outcome == "refused") | .key' "$home/state/plan-waiting.log.jsonl")" = "$key" ] \
    || fail "the refusal was not logged: $(cat "$home/state/plan-waiting.log.jsonl")"
  assert_contains "$(tasks_in "$home" show work-a --full)" "held: no" "the refused question left its hold"
  queue=$(grep 'plan-refused' "$home/state/.wake-queue" || true)
  [ "$(grep -c . <<<"$queue")" = 1 ] || fail "main was not woken exactly once: $queue"
  assert_contains "$queue" "$key" "the wake omitted the key: $queue"
  assert_contains "$queue" "$QUESTION" "the wake omitted the question: $queue"
  assert_contains "$queue" "Lavish page Review board has no listener" "the wake omitted the reason: $queue"

  rm -f -- "$home/plan-refuse"
  ask_on "$home" work-a >/dev/null 2>&1 || fail "a corrected question was not accepted"
  [ "$(asks_count "$home")" = 1 ] || fail "the corrected question did not reach the Plan"
  assert_contains "$(tasks_in "$home" show work-a --full)" "hold_kind: captain" "the corrected question holds nothing"
  pass "a waiting question refused on read-back is dropped, its hold lifted, and main woken once"
}

test_question_with_origin_adds_no_plan_task() {
  local home out
  home=$(plan_home origin-no-task work-a)
  # Switch questions=plan OFF to prove hold never records a question as a Plan
  # task even without questions=plan.
  sed -i.bak '/^questions=/d' "$home/config/quarterdeck"
  add_work "$home" work-a
  out=$(in_plan "$home" captain hold q-from-origin --title "Pick a route" --reason "$QUESTION" \
    --repo sample --origin work-a --needs decision --option north --option south --recommend north 2>&1) \
    || fail "hold with origin failed: $out"
  assert_not_contains "$(cat "$home/plan.log" 2>/dev/null || true)" "add " \
    "a question with an origin tried to add a task in the Plan: $(cat "$home/plan.log" 2>/dev/null || true)"
  [ "$(jq -r 'keys | join(" ")' "$home/plan.json")" = work-a ] \
    || fail "a question with an origin added a Plan task: $(cat "$home/plan.json")"
  pass "a question with an origin adds no task to the Plan even with questions=plan off"
}

body_of() {  # <home> <id>
  tasks_in "$1" show "$2" --full | sed -n 's/^  body: //p'
}

refuse_plan() { printf '2\n{"error":"Lavish page Review board has no listener"}\n' > "$1/plan-refuse"; }

test_a_refused_waiting_question_takes_its_answer_along() {
  local home wake key
  home=$(plan_home refuse-answered work-a)
  add_work "$home" work-a
  : > "$home/plan-down"
  ask_on "$home" work-a >/dev/null 2>&1 || fail "the hold failed with the Plan away"
  key=$(jq -r 'select(.kind == "question") | .key' "$home/state/plan-waiting.jsonl")
  in_plan "$home" captain answer work-a --decision-file "$(answer_file "$home" 'south, before Friday')" --source 'captain chat' >/dev/null 2>&1 \
    || fail "the answer failed with the Plan away"
  jq -cn --arg k "$key" '{v:1,kind:"snooze",key:$k,reason:"x",at:"t",args:["snooze",$k,"--until","2099-01-01"]},
    {v:1,kind:"withdraw",key:$k,reason:"x",at:"t",args:["withdraw",$k,"--reason","r"]}' >> "$home/state/plan-waiting.jsonl"
  assert_equals 'question hold answer snooze withdraw ' "$(waiting_kinds "$home")" "the records that wait"
  rm -f -- "$home/plan-down"
  refuse_plan "$home"
  in_plan "$home" quarterdeck sync >/dev/null 2>&1 || fail "the sync after the refusal did not end clean"
  assert_equals '' "$(waiting_kinds "$home")" "records of the refused question still wait"
  assert_equals 'question answer snooze withdraw ' "$(jq -r 'select(.outcome == "refused") | .kind' "$home/state/plan-waiting.log.jsonl" | tr '\n' ' ')" \
    "the dropped records in the log"
  wake=$(grep plan-refused "$home/state/.wake-queue")
  assert_contains "$wake" 'south, before Friday' "the wake lost the captain's answer: $wake"
  assert_contains "$wake" 'correct the question and ask again' "the wake names no next step: $wake"
  in_plan "$home" quarterdeck sync >/dev/null 2>&1 || fail "the next sync did not end clean"
  assert_equals 1 "$(grep -c plan-refused "$home/state/.wake-queue")" "a second sync reported it again"
  pass "a refused waiting question takes its saved answer, snooze and withdrawal along, and names the answer"
}

test_an_answer_given_as_its_question_is_refused_is_reported() {
  local home
  home=$(plan_home refuse-while-answering work-a)
  add_work "$home" work-a
  : > "$home/plan-down"
  ask_on "$home" work-a >/dev/null 2>&1 || fail "the hold failed with the Plan away"
  rm -f -- "$home/plan-down"
  refuse_plan "$home"
  in_plan "$home" captain answer work-a --decision-file "$(answer_file "$home" 'south')" --source 'captain chat' >/dev/null 2>&1 \
    || fail "the answer failed"
  assert_equals '' "$(waiting_kinds "$home")" "the answer waits for a question that is gone"
  assert_contains "$(grep plan-refused "$home/state/.wake-queue")" '"south"' "the wake lost the answer"
  assert_contains "$(body_of "$home" work-a)" south "the answer is not on the task"
  in_plan "$home" quarterdeck sync >/dev/null 2>&1 || fail "the next sync did not end clean"
  pass "an answer given while its question is refused is reported, not left waiting"
}

test_no_task_stays_held_for_a_refused_question() {
  local home rc=0 out
  home=$(plan_home refuse-twice work-a work-b)
  add_work "$home" work-a
  tasks_in "$home" update work-a --body "Paint it blue." >/dev/null || fail "no text"
  : > "$home/plan-down"
  ask_on "$home" work-a >/dev/null 2>&1 || fail "the hold failed with the Plan away"
  rm -f -- "$home/plan-down"
  refuse_plan "$home"
  out=$(in_plan "$home" captain hold work-a --reason "Which route, now corrected?" --needs decision \
    --option north --option south --recommend south 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "the corrected question was refused and exited 0"
  assert_contains "$out" 'correct the question and ask again' "the refusal names no next step: $out"
  assert_contains "$(tasks_in "$home" show work-a --full)" "held: no" "the task is held for a refused question"
  assert_equals 'Paint it blue.' "$(body_of "$home" work-a)" "the text after both refusals"
  in_plan "$home" quarterdeck sync >/dev/null 2>&1 || fail "the next sync did not end clean"

  # A newer question's hold outlives the refusal of the older one.
  add_work "$home" work-b
  : > "$home/plan-down"
  rm -f -- "$home/plan-refuse"
  ask_on "$home" work-b >/dev/null 2>&1 || fail "the hold failed with the Plan away"
  tasks_in "$home" hold work-b --kind captain --reason "A newer question?" >/dev/null || fail "no newer question"
  rm -f -- "$home/plan-down"
  refuse_plan "$home"
  in_plan "$home" quarterdeck sync >/dev/null 2>&1 || true
  assert_contains "$(grep 'plan-refused work-b' "$home/state/.wake-queue" | head -1)" 'a newer question for the task decides its hold' \
    "the wake says the wrong thing about the hold"
  pass "no task stays held for a refused question, and a newer question keeps its hold"
}

test_a_sync_keeps_the_hold_of_a_newer_question() {
  local home
  home=$(plan_home refuse-newer work-a)
  add_work "$home" work-a
  : > "$home/plan-down"
  ask_on "$home" work-a >/dev/null 2>&1 || fail "the hold failed with the Plan away"
  # Only the older line is refused: the newer question goes in under its own words.
  tasks_in "$home" hold work-a --kind captain --reason "A newer question?" >/dev/null || fail "no newer question"
  rm -f -- "$home/plan-down"
  refuse_plan "$home"
  cat > "$home/fakebin/work-axi.sh" <<'SH'
#!/usr/bin/env bash
home=$(cd "$(dirname "$0")/.." && pwd)
case " $* " in *'A newer question?'*) rm -f -- "$home/plan-refuse" ;; esac
exec "$home/fakebin/work-axi.real" "$@"
SH
  # One rename, so a Plan refresh still running in the background always finds one.
  cp -p "$home/fakebin/work-axi" "$home/fakebin/work-axi.real"
  chmod +x "$home/fakebin/work-axi.sh"
  mv "$home/fakebin/work-axi.sh" "$home/fakebin/work-axi"
  in_plan "$home" quarterdeck sync >/dev/null 2>&1 || fail "the sync failed"
  assert_contains "$(tasks_in "$home" show work-a --full)" "hold_reason: A newer question?" "the sync lifted a newer question's hold"
  assert_equals 1 "$(asks_count "$home")" "the newer question is not on the page"
  pass "a sync drops the refused question and keeps the hold of the newer one"
}

test_a_hold_that_cannot_be_lifted_is_named() {
  local home rc=0 out
  home=$(plan_home refuse-stuck work-a)
  add_work "$home" work-a
  : > "$home/plan-down"
  ask_on "$home" work-a >/dev/null 2>&1 || fail "the hold failed with the Plan away"
  rm -f -- "$home/plan-down"
  refuse_plan "$home"
  cat > "$home/fakebin/tasks-axi" <<SH
#!/usr/bin/env bash
[ "\$1" != unhold ] || { echo 'error: the list is read only' >&2; exit 1; }
exec "$TASKS_AXI_BIN" "\$@"
SH
  chmod +x "$home/fakebin/tasks-axi"
  out=$(in_plan "$home" quarterdeck sync 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "a hold that stayed left the sync green: $out"
  assert_contains "$out" 'work-a' "the task still held is not named: $out"
  assert_contains "$out" 'tasks-axi unhold work-a' "the command that lifts it is not named: $out"
  assert_contains "$(grep plan-refused "$home/state/.wake-queue")" 'tasks-axi unhold work-a' "the wake does not name the command"
  rc=0
  tasks_in "$home" unhold work-a >/dev/null || fail "could not lift it by hand"
  out=$(ask_on "$home" work-a 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "a refused question whose hold stayed exited 0"
  assert_contains "$out" 'tasks-axi unhold work-a' "the refused hold does not name the command: $out"
  pass "a hold that cannot be lifted fails the command and names the task and what lifts it"
}

test_a_refusal_leaves_the_text_as_it_was() {
  local home before id
  home=$(plan_home refuse-text work-a work-b work-c)
  for id in work-a work-b work-c; do add_work "$home" "$id"; done
  tasks_in "$home" update work-b --body $'First line.\n\nSecond part.' >/dev/null || fail "no text"
  # tasks-axi moves the blank lines between rows on every write.
  list_text() { grep -v '^$' "$home/data/backlog.md"; }
  before=$(list_text)
  refuse_plan "$home"
  for id in work-a work-b; do ask_on "$home" "$id" >/dev/null 2>&1 && fail "$id was not refused"; done
  assert_equals "$before" "$(list_text)" "the list after a direct refusal"
  # The same when the question waited first.
  rm -f -- "$home/plan-refuse"
  : > "$home/plan-down"
  for id in work-a work-b; do ask_on "$home" "$id" >/dev/null 2>&1 || fail "$id did not wait"; done
  rm -f -- "$home/plan-down"
  refuse_plan "$home"
  in_plan "$home" quarterdeck sync >/dev/null 2>&1 || fail "the sync failed"
  assert_equals "$before" "$(list_text)" "the list after a late refusal"
  pass "a refusal leaves a task's text as it was, also an empty one"
}

test_a_question_only_the_page_refuses_leaves_the_plan() {
  local home out rc=0
  home=$(plan_home refuse-page work-a)
  add_work "$home" work-a
  printf '2\nerror: the page takes no such card\n' > "$home/page-refuse"
  out=$(ask_on "$home" work-a 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "the refused question exited 0"
  assert_contains "$out" 'the page takes no such card' "the reason is missing: $out"
  assert_contains "$out" 'correct the question and ask again' "the next step is missing: $out"
  jq -e 'length == 1 and .[0].status == "closed" and .[0].answer == null' "$home/page.json" >/dev/null \
    || fail "the Plan still asks it: $(cat "$home/page.json")"
  assert_contains "$(tasks_in "$home" show work-a --full)" "held: no" "the refused question left its hold"
  pass "a question the Plan took and the page refused is withdrawn from the Plan"
}

test_sync_refusal_lifts_hold_and_wakes_main_while_exit1_keeps_hold() {
  local home out queue
  # Home without questions=plan: hold succeeds while Quarterdeck is down (exit 1).
  home=$(plan_home sync-refuse work-a work-b)
  sed -i.bak '/^questions=/d' "$home/config/quarterdeck"
  add_work "$home" work-a
  add_work "$home" work-b
  : > "$home/plan-down"
  ask_on "$home" work-a >/dev/null 2>&1 || fail "hold while Quarterdeck is down must succeed"
  ask_on "$home" work-b >/dev/null 2>&1 || fail "hold on work-b while Quarterdeck is down must succeed"
  # 1. Transient exit-1 failure on sync keeps both holds and wakes nobody with plan-refused.
  if in_plan "$home" quarterdeck sync >/dev/null 2>&1; then
    fail "sync succeeded while Quarterdeck returned exit 1"
  fi
  assert_contains "$(tasks_in "$home" show work-a --full)" "hold_kind: captain" "exit 1 on sync lifted hold on work-a"
  assert_contains "$(tasks_in "$home" show work-b --full)" "hold_kind: captain" "exit 1 on sync lifted hold on work-b"
  assert_not_contains "$(cat "$home/state/.wake-queue" 2>/dev/null || true)" "plan-refused" \
    "exit 1 on sync falsely emitted a plan-refused wake"
  # 2. Quarterdeck comes back and explicitly refuses with exit 2 on sync:
  #    lifts the hold and wakes main with the refusal reason.
  rm -f -- "$home/plan-down"
  printf '2\nerror: Lavish page Review board has no listener\n' > "$home/page-refuse"
  if out=$(in_plan "$home" quarterdeck sync 2>&1); then
    fail "sync succeeded despite an exit-2 refusal: $out"
  fi
  assert_contains "$out" "Lavish page Review board has no listener" "sync omitted refusal reason: $out"
  assert_contains "$(tasks_in "$home" show work-a --full)" "held: no" "exit-2 refusal on sync did not lift hold on work-a"
  assert_contains "$(tasks_in "$home" show work-b --full)" "held: no" "exit-2 refusal on sync did not lift hold on work-b"
  queue=$(cat "$home/state/.wake-queue" 2>/dev/null || true)
  assert_contains "$queue" "plan-refused work-a" "exit-2 refusal on sync did not wake main for work-a: $queue"
  assert_contains "$queue" "Lavish page Review board has no listener" "sync refusal wake omitted reason: $queue"
  pass "sync lifts the hold and wakes main on an explicit refusal, while exit 1 keeps the hold for retry"
}

test_list_refused_hold_leaves_plan_and_list_unchanged() {
  local home before out
  home=$(plan_home list-refuse-hold work-a work-b)
  add_work "$home" work-a
  add_work "$home" work-b
  in_plan "$home" run_list_command hold work-b --kind parked --reason "earlier pause" --until 2099-01-01 >/dev/null \
    || fail "setting the earlier pause on work-b failed"
  before=$(cat "$home/data/backlog.md")

  for id in work-a work-b; do
    ! out=$(in_plan "$home" run_list_command hold "$id" --kind parked --reason "wait (for move)" --until 2099-02-01 2>&1) \
      || fail "hold with parentheses succeeded on $id: $out"
    assert_contains "$out" "parentheses" "parentheses refusal unclear on $id: $out"

    ! out=$(in_plan "$home" run_list_command hold "$id" --kind parked --reason $'line one\nline two' --until 2099-02-01 2>&1) \
      || fail "hold with newline succeeded on $id: $out"
    assert_contains "$out" "single line" "newline refusal unclear on $id: $out"

    ! out=$(in_plan "$home" run_list_command hold "$id" --kind parked --reason "typo flag" --untill 2099-02-01 2>&1) \
      || fail "hold with unknown flag succeeded on $id: $out"
    assert_contains "$out" "--untill" "unknown flag refusal unclear on $id: $out"

    ! out=$(in_plan "$home" run_list_command hold "$id" --kind parked --reason "extra arg" --until 2099-02-01 extra-arg 2>&1) \
      || fail "hold with extra arg succeeded on $id: $out"
    assert_contains "$out" "extra-arg" "extra argument refusal unclear on $id: $out"
  done

  assert_equals "$before" "$(cat "$home/data/backlog.md")" "a list-refused hold changed backlog.md"
  [ -z "$(plan_open_holds "$home" work-a)" ] || fail "a list-refused hold reached the Plan for work-a"
  assert_equals "earlier pause" "$(plan_open_holds "$home" work-b)" "a list-refused hold replaced the earlier Plan hold on work-b"
  [ ! -s "$home/state/plan-waiting.jsonl" ] || fail "a list-refused hold queued a Plan retry"

  in_plan "$home" run_list_command hold work-a --kind parked --reason "valid pause" --until 2099-02-01 >/dev/null \
    || fail "valid hold after refusals failed"
  assert_equals "valid pause" "$(plan_open_holds "$home" work-a)" "valid hold was not saved to the Plan"
  assert_contains "$(tasks_in "$home" show work-a --full)" "hold_reason: valid pause" "valid hold was not saved to the list"
  pass "a hold the list refuses fails before touching the Plan, preserving both lists with and without an earlier hold"
}

test_external_hold_without_until_or_dependency_is_refused() {
  local home before out
  # 1. With questions=plan
  home=$(plan_home ext-hold-plan work-a work-b)
  add_work "$home" work-a
  add_work "$home" work-b
  before=$(cat "$home/data/backlog.md")
  ! out=$(in_plan "$home" run_list_command hold work-a --kind external --reason "waiting on vendor" 2>&1) \
    || fail "external hold without --until or dependency succeeded: $out"
  assert_contains "$out" "--until" "external hold refusal omitted --until: $out"
  assert_contains "$out" "needs" "external hold refusal omitted task dependency option: $out"
  assert_equals "$before" "$(cat "$home/data/backlog.md")" "refused external hold changed backlog.md"
  [ -z "$(plan_open_holds "$home" work-a)" ] || fail "refused external hold reached the Plan"

  # Giving --until succeeds and saves to Plan and list.
  in_plan "$home" run_list_command hold work-a --kind external --reason "waiting on vendor" --until 2099-02-01 >/dev/null \
    || fail "external hold with --until failed"
  assert_equals "waiting on vendor" "$(plan_open_holds "$home" work-a)" "external hold with --until was not saved to Plan"

  # Waiting on another task allows external hold without --until.
  tasks_in "$home" block work-b --by work-a >/dev/null || fail "blocking work-b failed"
  in_plan "$home" run_list_command hold work-b --kind external --reason "waiting on work-a" >/dev/null \
    || fail "external hold on blocked task failed"

  # 2. Without questions=plan, undated external hold with no dependency is still refused.
  sed -i.bak '/^questions=/d' "$home/config/quarterdeck"
  add_work "$home" work-c
  ! out=$(in_plan "$home" run_list_command hold work-c --kind external --reason "no end" 2>&1) \
    || fail "external hold without questions=plan succeeded with no end: $out"
  assert_contains "$out" "--until" "external hold refusal without questions=plan omitted --until: $out"
  assert_contains "$out" "block" "external hold refusal without questions=plan omitted block option: $out"
  pass "external hold without --until and without a waiting task is refused at once naming both ways"
}

test_real_plan_closes_an_answered_question() {
  local home real id
  real=$REAL_WORK_AXI
  [ -n "$real" ] || { pass "skip: the real Plan answered-question test needs work-axi"; return 0; }
  home=$(plan_home real-question-closes)
  rm -f "$home/work.sqlite"
  printf '#!/usr/bin/env bash\nexec "%s" "$@"\n' "$real" > "$home/fakebin/work-axi"
  real() { WORK_DB_PATH="$home/work.sqlite" QUARTERDECK_HOME="$home/ledger" "$real" "$@"; }
  row() { real show "$1" --json | jq -r '[.parent.key, .item.work_type, .item.stage] | join(" ")'; }
  real home add Test --role first_mate --records-path "$home" >/dev/null || fail "no scratch Plan"
  real project set sample --origin https://github.com/example/sample.git --documents standard --deploy-how none >/dev/null \
    || fail "no project that asks for documents"
  real add initiative i --name I --home Test --asked "test fixture" >/dev/null || fail "no initiative"
  real add epic e --parent i --name E --home Test --asked "test fixture" >/dev/null || fail "no epic"

  # Copied to the Plan while it is open, or not before its answer; with a place, or without.
  in_plan "$home" run_list_command add q-copied "Which route?" --kind captain --repo sample --epic e --body "Some words." >/dev/null \
    || fail "a placed question was refused"
  in_plan "$home" run_list_command add q-late "Which road?" --kind captain --repo sample --epic e >/dev/null \
    || fail "a second placed question was refused"
  in_plan "$home" run_list_command add q-bare "Which way?" --kind captain --repo sample >/dev/null || fail "a question with no place was refused"
  assert_contains "$(tasks_in "$home" show q-copied --full)" "Some words." "the epic replaced the question's own text"
  for id in q-copied q-late q-bare; do
    ask_on "$home" "$id" >/dev/null || fail "asking $id failed"
    [ "$id" != q-copied ] || real import "$home" --home Test --no-ledger >/dev/null || fail "the copy of $id failed"
    in_plan "$home" captain answer "$id" --decision-file "$(answer_file "$home" south)" --source chat >/dev/null \
      || fail "answering $id failed"
  done
  # Cut off after the Plan's half: the Plan has it and a refresh ran, but the row is open.
  in_plan "$home" run_list_command add q-cut "Which path?" --kind captain --repo sample --epic e >/dev/null || fail "no q-cut"
  ask_on "$home" q-cut >/dev/null || fail "asking q-cut failed"
  real add task q-cut --parent e --name "Which path?" --home Test --type research --done-when accepted --asked "test fixture" >/dev/null \
    || fail "no half-written q-cut"
  real import "$home" --home Test --no-ledger >/dev/null || fail "the copy of q-cut failed"
  # Closed while the Plan could not be written, then copied closed.
  in_plan "$home" run_list_command add q-down "Which bridge?" --kind captain --repo sample --epic e >/dev/null || fail "no q-down"
  ask_on "$home" q-down >/dev/null || fail "asking q-down failed"
  mv "$home/fakebin/work-axi" "$home/work-axi.up"
  printf '#!/usr/bin/env bash\necho "the Plan is down" >&2\nexit 1\n' > "$home/fakebin/work-axi"
  chmod +x "$home/fakebin/work-axi"
  in_plan "$home" captain answer q-down --decision-file "$(answer_file "$home" south)" --source chat >/dev/null 2>&1 \
    || fail "a Plan that is down blocked the answer"
  mv -f "$home/work-axi.up" "$home/fakebin/work-axi"
  real import "$home" --home Test --no-ledger >/dev/null || fail "the copy of q-down failed"
  # The same answer again, for these two and for one that closed well.
  for id in q-cut q-down q-copied; do
    in_plan "$home" captain answer "$id" --decision-file "$(answer_file "$home" south)" --source chat >/dev/null \
      || fail "answering $id again failed"
  done
  # A refresh copies it between the answer's look at the Plan and its own copy.
  in_plan "$home" run_list_command add q-race "Which tunnel?" --kind captain --repo sample --epic e >/dev/null || fail "no q-race"
  ask_on "$home" q-race >/dev/null || fail "asking q-race failed"
  # shellcheck disable=SC2016 # the stub expands its own arguments
  printf '#!/usr/bin/env bash\n[ "$1" != import ] || "%s" import "%s" --home Test --no-ledger >/dev/null\nexec "%s" "$@"\n' \
    "$real" "$home" "$real" > "$home/fakebin/work-axi"
  in_plan "$home" captain answer q-race --decision-file "$(answer_file "$home" south)" --source chat >/dev/null \
    || fail "answering q-race failed"
  printf '#!/usr/bin/env bash\nexec "%s" "$@"\n' "$real" > "$home/fakebin/work-axi"
  # The same keyed answer again, after the Plan was down for the first one.
  in_plan "$home" run_list_command add q-keyed "Which ferry?" --kind captain --repo sample --epic e >/dev/null || fail "no q-keyed"
  ask_on "$home" q-keyed >/dev/null || fail "asking q-keyed failed"
  mv "$home/fakebin/work-axi" "$home/work-axi.up"
  printf '#!/usr/bin/env bash\necho "the Plan is down" >&2\nexit 1\n' > "$home/fakebin/work-axi"
  chmod +x "$home/fakebin/work-axi"
  printf 'q-keyed\tsouth\n' | in_plan "$home" captain answers --any-origin --source 'a captured press' >/dev/null 2>&1 \
    || fail "a Plan that is down blocked the keyed answer"
  mv -f "$home/work-axi.up" "$home/fakebin/work-axi"
  real import "$home" --home Test --no-ledger >/dev/null || fail "the copy of q-keyed failed"
  printf 'q-keyed\tsouth\n' | in_plan "$home" captain answers --any-origin --source 'a captured press' >/dev/null \
    || fail "the keyed answer given again failed"
  # Closed by `done`: one released to go on, one never held.
  in_plan "$home" run_list_command add q-released "Which tram?" --kind captain --repo sample --epic e >/dev/null || fail "no q-released"
  ask_on "$home" q-released >/dev/null || fail "asking q-released failed"
  in_plan "$home" captain answer q-released --decision-file "$(answer_file "$home" south)" --source chat --release >/dev/null \
    || fail "releasing q-released failed"
  in_plan "$home" run_list_command "done" q-released >/dev/null || fail "could not finish q-released"
  in_plan "$home" run_list_command add q-unheld "Which lane?" --kind captain --repo sample --epic e >/dev/null || fail "no q-unheld"
  real add task q-unheld --parent e --name "Which lane?" --project sample --home Test --asked "test fixture" >/dev/null \
    || fail "no copy of q-unheld"
  in_plan "$home" run_list_command "done" q-unheld >/dev/null || fail "could not finish q-unheld"
  # A feature finished with no documents, which the Plan must still hold back.
  real add task feat --parent e --name "Build it" --project sample --home Test --asked "test fixture" >/dev/null || fail "no feature"
  add_work "$home" feat
  in_plan "$home" run_list_command "done" feat --pr https://github.com/example/sample/pull/1 >/dev/null || fail "could not finish feat"
  real import "$home" --home Test --no-ledger >/dev/null || fail "the copy failed"

  assert_equals "e research accepted" "$(row q-copied)" "an answered question did not close under its epic"
  assert_equals "e research accepted" "$(row q-late)" "a question copied only once answered did not close under its epic"
  assert_equals "e research accepted" "$(row q-cut)" "an answer cut off halfway did not close once repeated"
  assert_equals "e research accepted" "$(row q-down)" "a question closed while the Plan was down did not close once repeated"
  assert_equals "e research accepted" "$(row q-race)" "a question a refresh added first did not close"
  assert_equals "e research accepted" "$(row q-keyed)" "a repeated keyed answer did not close the question"
  assert_equals "e research accepted" "$(row q-released)" "a released question closed by done did not close"
  assert_equals "e research accepted" "$(row q-unheld)" "a never-held question closed by done did not close"
  assert_equals "unsorted-test research accepted" "$(row q-bare)" "an answered question with no place did not close"
  assert_equals "e feature merged" "$(row feat)" "a feature with no documents was let through"
  pass "a question filed and answered closes in the Plan under its epic, and a feature still needs its documents"
}

# An approved task with no description or done-when line makes Quarterdeck tell
# the team to write it up, so an answered question is never one, at any moment.
test_real_plan_never_asks_to_write_up_an_answer() {
  local home real id step place
  real=$REAL_WORK_AXI
  [ -n "$real" ] || { pass "skip: the real Plan write-up test needs work-axi"; return 0; }
  home=$(plan_home real-question-write-up)
  rm -f "$home/work.sqlite"
  real() { WORK_DB_PATH="$home/work.sqlite" QUARTERDECK_HOME="$home/ledger" "$real" "$@"; }
  # Every write the tools make, followed by a look at each question in the Plan.
  cat > "$home/fakebin/work-axi" <<SH
#!/usr/bin/env bash
[ ! -e "$home/plan-cut" ] || [ "\$1" != "\$(cat "$home/plan-cut")" ] || { echo "cut off" >&2; exit 1; }
"$real" "\$@"
rc=\$?
case "\$1" in show|home|check) exit "\$rc" ;; esac
for id in q-placed q-bare q-import q-edit; do
  "$real" show "\$id" --json 2>/dev/null | jq -r --arg after "\$1" '
    select(.item.closed_as == null and .item.stage == "planned" and .taskStatus.groomed == 0
      and .item.approval_basis != null and .item.approval_basis != "question")
    | "\(.item.key) after \(\$after)"' >> "$home/write-ups"
  echo "\$1" >> "$home/looks"
done
exit "\$rc"
SH
  real home add Test --role first_mate --records-path "$home" >/dev/null || fail "no scratch Plan"
  real add initiative i --name I --home Test --asked "test fixture" >/dev/null || fail "no initiative"
  real add epic e --parent i --name E --home Test --asked "test fixture" >/dev/null || fail "no epic"
  refresh() { WORK_DB_PATH="$home/work.sqlite" QUARTERDECK_HOME="$home/ledger" "$home/fakebin/work-axi" import "$home" --home Test --no-ledger; }
  answer() {  # <id>
    in_plan "$home" captain answer "$1" --decision-file "$(answer_file "$home" south)" --source chat >/dev/null 2>&1 \
      || fail "answering $1 failed"
  }
  for id in q-placed q-bare q-import q-edit; do
    place=()
    [ "$id" != q-placed ] || place=(--epic e)
    in_plan "$home" run_list_command add "$id" "Which route for $id?" --kind captain --repo sample ${place[@]+"${place[@]}"} >/dev/null \
      || fail "no $id"
    ask_on "$home" "$id" >/dev/null || fail "asking $id failed"
    # The refresh after the ask may copy the placed one; the Plan holds back the others.
    [ "$id" = q-placed ] || ! real show "$id" --json >/dev/null 2>&1 || fail "the Plan already knew $id"
  done
  answer q-placed
  answer q-bare
  # Cut off at each of the two writes to the Plan.
  for step in import edit; do
    printf '%s' "$step" > "$home/plan-cut"
    answer "q-$step"
    rm -f "$home/plan-cut"
  done
  # The same answer again, and a refresh before and after it.
  for id in q-placed q-bare q-import q-edit; do
    refresh >/dev/null || fail "the copy failed"
    answer "$id"
  done
  refresh >/dev/null || fail "the copy failed"
  [ -s "$home/looks" ] || fail "no write to the Plan was looked at"
  [ ! -s "$home/write-ups" ] || fail "an answered question waited to be written up: $(tr '\n' ';' < "$home/write-ups")"
  for id in q-placed q-bare q-import q-edit; do
    assert_equals "research accepted" "$(real show "$id" --json | jq -r '[.item.work_type, .item.stage] | join(" ")')" \
      "$id did not close in the Plan"
  done
  pass "no write an answer makes leaves its question in the Plan as work to write up, repeated or cut off"
}

test_real_plan_answer_never_approves_a_design() {
  local home real id out queue
  real=$REAL_WORK_AXI
  [ -n "$real" ] || { pass "skip: the real Plan design-approval test needs work-axi"; return 0; }
  home=$(plan_home real-design-approve)
  rm -f "$home/work.sqlite"
  printf '#!/usr/bin/env bash\nexec "%s" "$@"\n' "$real" > "$home/fakebin/work-axi"
  real() { WORK_DB_PATH="$home/work.sqlite" QUARTERDECK_HOME="$home/ledger" "$real" "$@"; }
  approvals() { real show "$1" --json | jq '[.decisions[] | select(.needs == "approval" and .approval == "approved")] | length'; }
  stage_of() { real show "$1" --json | jq -r .item.stage; }
  real home add Test --role first_mate --records-path "$home" >/dev/null || fail "no scratch Plan"
  real add initiative i --name I --home Test --asked "test fixture" >/dev/null || fail "no initiative"
  real add epic e --parent i --name E --home Test --asked "test fixture" >/dev/null || fail "no epic"
  for id in des-typed des-press des-build des-unasked des-old des-pressed; do
    add_work "$home" "$id"
    real add task "$id" --parent e --type design --name "$id" --home Test --asked "test fixture" >/dev/null || fail "no task $id"
    real stage "$id" "$([ "$id" = des-build ] && echo building || echo review)" >/dev/null || fail "staging $id failed"
    ask_on "$home" "$id" >/dev/null || fail "ask_on $id failed"
    [ "$id" = des-unasked ] \
      || real ask "$id" --key "$id-ok" --public-key "fm:test:$id:ok" --needs approval --home Test --question "Approve $id?" >/dev/null \
      || fail "no approval question on $id"
  done

  # A yes to another card of the task leaves its approval open and names it,
  # typed through answer or taken in from a keyed channel, at any stage.
  for id in des-typed des-press des-build; do
    if [ "$id" = des-press ]; then
      out=$(printf '%s\tYes\t\trelease\n' "$id" | in_plan "$home" captain answers --any-origin --source 'a captured press') \
        || fail "the keyed yes on $id failed: $out"
    else
      out=$(in_plan "$home" captain answer "$id" --decision-file "$(answer_file "$home" "Yes.")" --source 'captain chat' --release) \
        || fail "answering $id failed"
      assert_equals 1 "$(grep -c "fm:test:$id:ok is still open" <<<"$out")" "the yes on $id did not say once that its approval stays open: $out"
    fi
    queue=$(cat "$home/state/.wake-queue" 2>/dev/null || true)
    assert_contains "$queue" "review-open $id: this answer approves nothing; its approval question fm:test:$id:ok is still open" \
      "the team was not told that the approval of $id stays open"
    assert_equals 0 "$(approvals "$id")" "a yes to another card approved $id"
    assert_equals open "$(real show "$id" --json | jq -r '.decisions[] | select(.needs == "approval") | .state')" \
      "a yes to another card closed the approval question of $id"
  done
  assert_equals review "$(stage_of des-typed)" "a yes to another card moved des-typed"

  # With no approval question at all, the team is told to ask one.
  out=$(in_plan "$home" captain answer des-unasked --decision-file "$(answer_file "$home" "Yes")" --source 'captain chat' --release) \
    || fail "answering des-unasked failed"
  assert_contains "$out" "work-axi ask des-unasked --key <new-key> --needs approval" "the missing approval question is not asked for: $out"
  assert_not_contains "$out" "work-axi stage des-unasked accepted" "the team is sent to a stage the Plan refuses: $out"
  assert_equals 0 "$(approvals des-unasked)" "a yes approved a design nobody asked about"

  # An approval already on record does not turn a yes to another card into a
  # finish, with every check settled or with one the worker answered.
  real criterion add des-old "The page loads" >/dev/null || fail "no check on des-old"
  for id in des-old des-pressed; do
    tasks_in "$home" "done" "$id" >/dev/null || fail "closing the $id row failed"
    real answer "$id-ok" --home Test --answer "Yes" --approval approved --by human >/dev/null || fail "no older approval on $id"
    mkdir -p "$home/data/$id"
    printf '1\tmet\tloaded it\n' > "$home/data/$id/checks.tsv"
    out=$(in_plan "$home" captain answer "$id" --decision-file "$(answer_file "$home" "Yes")" --source 'captain chat') \
      || fail "answering $id failed"
    assert_equals review "$(stage_of "$id")" "a yes to another card finished $id on an older approval"
    assert_contains "$out" "approval was already on record before this answer" "the older approval of $id is not named: $out"
  done

  pass "an answer to a card never approves a design or finishes it, and names the approval that is still open"
}

test_answered_review_card_prompts_when_still_at_review() {
  local home real id out queue
  real=$REAL_WORK_AXI
  [ -n "$real" ] || { pass "skip: the real Plan review-prompt test needs work-axi"; return 0; }
  home=$(plan_home real-review-prompt)
  rm -f "$home/work.sqlite"
  printf '#!/usr/bin/env bash\nexec "%s" "$@"\n' "$real" > "$home/fakebin/work-axi"
  real() { WORK_DB_PATH="$home/work.sqlite" QUARTERDECK_HOME="$home/ledger" "$real" "$@"; }
  real home add Test --role first_mate --records-path "$home" >/dev/null || fail "no scratch Plan"
  real add initiative i --name I --home Test --asked "test fixture" >/dev/null || fail "no initiative"
  real add epic e --parent i --name E --home Test --asked "test fixture" >/dev/null || fail "no epic"

  for id in rev-open rev-building rev-done rev-live rev-unread; do
    add_work "$home" "$id"
  done
  real add task rev-open --parent e --type research --done-when accepted --name rev-open --home Test --asked "test fixture" >/dev/null
  real stage rev-open review >/dev/null
  real add task rev-building --parent e --type research --done-when accepted --name rev-building --home Test --asked "test fixture" >/dev/null
  real stage rev-building building >/dev/null
  real add task rev-done --parent e --type research --done-when accepted --name rev-done --home Test --asked "test fixture" >/dev/null
  real stage rev-done accepted --evidence "already accepted" >/dev/null
  real add task rev-live --parent e --type bug --done-when live --name rev-live --home Test --bug "crash" >/dev/null
  real stage rev-live review >/dev/null
  real add task rev-unread --parent e --type research --done-when accepted --name rev-unread --home Test --asked "test fixture" >/dev/null
  real stage rev-unread review >/dev/null

  for id in rev-open rev-building rev-done rev-live rev-unread; do
    ask_on "$home" "$id" >/dev/null || fail "ask_on $id failed"
  done

  # 1. At review with done_when=accepted -> prints prompt line and queues wake.
  out=$(in_plan "$home" captain answer rev-open --decision-file "$(answer_file "$home" "Make the smaller version")" --source 'captain chat' 2>&1) \
    || fail "answering rev-open failed: $out"
  assert_contains "$out" "still at review" "missing review-open prompt for rev-open: $out"
  assert_contains "$out" "work-axi stage rev-open accepted" "missing stage command for rev-open: $out"
  queue=$(cat "$home/state/.wake-queue" 2>/dev/null || true)
  assert_contains "$queue" "review-open rev-open" "missing review-open wake for rev-open: $queue"

  # 2. Other stage (building), already accepted, or done_when=live -> no prompt line.
  for id in rev-building rev-done rev-live; do
    out=$(in_plan "$home" captain answer "$id" --decision-file "$(answer_file "$home" "Looks fine")" --source 'captain chat' 2>&1) \
      || fail "answering $id failed: $out"
    assert_not_contains "$out" "still at review" "unexpected review-open prompt for $id: $out"
  done

  # 3. Failed Plan read never blocks the answer.
  cat > "$home/fakebin/work-axi" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  show) echo "error: database is locked" >&2; exit 1 ;;
  *) exit 0 ;;
esac
SH
  chmod +x "$home/fakebin/work-axi"
  out=$(in_plan "$home" captain answer rev-unread --decision-file "$(answer_file "$home" "Try again")" --source 'captain chat' 2>&1) \
    || fail "failed Plan read blocked answering rev-unread: $out"
  assert_contains "$out" "answered: rev-unread" "answer did not succeed when Plan read failed: $out"
  assert_not_contains "$out" "still at review" "unreadable Plan wrongly emitted review prompt: $out"
  pass "answering a review card prompts when still at review with done_when=accepted, skips other states, and survives Plan read errors"
}

test_question_lands_on_its_work
test_marked_answer_needs_words
test_question_row_uses_its_origin
test_plan_away_then_back
test_slow_or_missing_plan_waits
test_failing_line_stays
test_settling_leaves_work_open
test_question_only_row_closes
test_pause_and_park_reach_the_plan
test_a_pause_without_an_end_is_refused_before_anything_changes
test_a_refused_pause_fails_and_leaves_both_lists_as_they_were
test_a_refused_reask_keeps_a_put_off_question_whose_day_came
test_a_pause_that_waits_past_its_day_ends
test_real_plan_takes_every_pause_first_time
test_real_plan_keeps_a_parked_job_planned
test_real_plan_finds_a_waiting_job_in_its_bundle
test_page_answer_is_heard_once
test_a_comment_keeps_its_plan_question_open
test_drop_on_the_page_leaves_work_open
test_switching_back_keeps_open_questions
test_switched_off_never_calls_the_plan
test_overrule_on_open_work_restores_the_question
test_ready_follows_the_plan_order
test_a_taken_back_question_leaves_the_page_and_keeps_the_job
test_refused_question_is_not_saved_and_leaves_no_hold
test_waiting_question_refused_on_read_back_is_dropped_and_reported
test_a_refused_waiting_question_takes_its_answer_along
test_an_answer_given_as_its_question_is_refused_is_reported
test_no_task_stays_held_for_a_refused_question
test_a_sync_keeps_the_hold_of_a_newer_question
test_a_hold_that_cannot_be_lifted_is_named
test_a_refusal_leaves_the_text_as_it_was
test_a_question_only_the_page_refuses_leaves_the_plan
test_question_with_origin_adds_no_plan_task
test_sync_refusal_lifts_hold_and_wakes_main_while_exit1_keeps_hold
test_list_refused_hold_leaves_plan_and_list_unchanged
test_external_hold_without_until_or_dependency_is_refused
test_real_plan_closes_an_answered_question
test_real_plan_never_asks_to_write_up_an_answer
test_real_plan_answer_never_approves_a_design
test_answered_review_card_prompts_when_still_at_review
require_no_writes_outside_quarterdeck_home
