#!/usr/bin/env bash
# tests/fm-quarterdeck.test.sh - publishing captain calls to Quarterdeck:
# item content, options, documents, settling, parking, syncing, and serving.
set -u

# shellcheck source=tests/quarterdeck-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/quarterdeck-helpers.sh"

test_flag_absent_touches_nothing() {
  local home
  home=$(make_home flag-off)
  write_fake_page "$home"
  captain "$home" hold off-call --title "Off call" --reason "captain must decide" --repo sample \
    --needs action --option yes >/dev/null || fail "hold failed with the page off"
  [ ! -e "$home/page.log" ] || fail "the page command ran with the flag absent: $(cat "$home/page.log")"
  [ ! -e "$home/state/quarterdeck" ] || fail "quarterdeck state was written with the flag absent"
  [ -z "$(quarterdeck "$home" url)" ] || fail "url printed a link with the flag absent"
  pass "with the flag absent the hold path never reaches the page"
}

test_hold_publishes_an_item_with_context() {
  local home item body
  home=$(page_home publish)
  captain "$home" hold pick-route --title "Pick a route" --reason "captain must pick north or south" \
    --repo sample --option "north => faster, costs more" --option south --recommend north >/dev/null || fail "hold failed"
  (cd "$home" && tasks-axi add later-step "Ship the widget" --kind ship --repo sample --blocked-by pick-route) >/dev/null \
    || fail "could not add the blocked task"
  quarterdeck "$home" sync || fail "sync failed"
  item=$(page_item "$home" fm:testhome:pick-route:1:"$STAMP")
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

test_documents_reach_the_page_and_stay() {
  local home key picture out
  home=$(page_home documents)
  key="fm:testhome:pick-look:1:$STAMP"
  mkdir -p "$home/data/pick-look"
  picture="$home/data/pick-look/a.png"
  : > "$picture"
  export FAKE_QUARTERDECK_CAPS="documents"
  captain "$home" hold pick-look --title "Pick a look" --reason "Which look?" --option A --option B --recommend A \
    --document "image:Look A=$picture" --document "webpage:Live=https://example.test/b.png" >/dev/null || fail "hold failed"
  out=$(jq -c .documents <<<"$(page_item "$home" "$key")")
  assert_equals "[\"image:Look A=$picture\",\"webpage:Live=https://example.test/b.png\"]" "$out" "the documents did not reach the item"
  captain "$home" hold pick-look --reason "Which look is best?" >/dev/null || fail "repeating the hold failed"
  assert_equals "closed" "$(item_status "$home" "$key")" "changing the question on a repeat hold did not close the old card"
  key="fm:testhome:pick-look:2:$STAMP"
  assert_equals "$out" "$(jq -c .documents <<<"$(page_item "$home" "$key")")" "a repeated hold lost its documents"
  printf '[]\n' > "$home/page.json"
  quarterdeck "$home" sync || fail "sync failed"
  assert_equals "$out" "$(jq -c .documents <<<"$(page_item "$home" "$key")")" "a republished item lost its documents"
  export FAKE_QUARTERDECK_CAPS=""
  printf '[]\n' > "$home/page.json"
  quarterdeck "$home" sync || fail "sync failed for a page without documents"
  [ -n "$(page_item "$home" "$key")" ] || fail "a page without documents lost the question"
  pass "a hold's documents reach the page and survive a republish"
}

# The topic and heading of a page item, as `<topic>|<heading>`.
topic_of() {  # <home> <key>
  jq -r '(.topic // "") + "|" + (if .topic then .topicTitle // "" else "" end)' <<<"$(page_item "$1" "$2")"
}

test_questions_from_one_origin_share_a_topic() {
  local home
  home=$(page_home topic)
  export FAKE_QUARTERDECK_CAPS="topic"
  tasks_in "$home" add report-storage "Storage design report" --kind scout --repo sample >/dev/null || fail "could not add the origin"
  captain "$home" hold storage-q1 --title "Which storage?" --reason "Which storage?" --origin report-storage \
    --option A --option B --recommend A >/dev/null || fail "first hold failed"
  captain "$home" hold storage-q2 --title "Which region?" --reason "Which region?" --origin report-storage \
    --option A --option B --recommend A >/dev/null || fail "second hold failed"
  captain "$home" hold storage-q3 --title "Which lunch?" --reason "Which lunch?" --origin report-storage --unrelated \
    --option A --option B --recommend A >/dev/null || fail "unrelated hold failed"
  captain "$home" hold lone-q --title "Which color?" --reason "Which color?" \
    --option A --option B --recommend A >/dev/null || fail "hold without an origin failed"
  captain "$home" hold ghost-q --title "Which name?" --reason "Which name?" --origin gone-report \
    --option A --option B --recommend A >/dev/null || fail "hold with an unlisted origin failed"
  assert_equals "report-storage|Storage design report" "$(topic_of "$home" "fm:testhome:storage-q1:1:$STAMP")" "first question's topic"
  assert_equals "report-storage|Storage design report" "$(topic_of "$home" "fm:testhome:storage-q2:1:$STAMP")" "second question's topic"
  assert_equals "|" "$(topic_of "$home" "fm:testhome:storage-q3:1:$STAMP")" "an unrelated question got a topic"
  assert_equals "|" "$(topic_of "$home" "fm:testhome:lone-q:1:$STAMP")" "a question with no origin got a topic"
  assert_equals "gone-report|Related questions" "$(topic_of "$home" "fm:testhome:ghost-q:1:$STAMP")" "an origin with no title showed its id"
  assert_not_contains "$(jq -r .body <<<"$(page_item "$home" "fm:testhome:storage-q3:1:$STAMP")")" "Captain hold topic" \
    "the unrelated mark leaked into the card"

  # An origin that has left the backlog keeps the heading already shown.
  tasks_in "$home" rm report-storage >/dev/null || fail "could not remove the origin"
  quarterdeck "$home" sync || fail "sync failed"
  assert_equals "report-storage|Storage design report" "$(topic_of "$home" "fm:testhome:storage-q1:1:$STAMP")" "the heading was lost with its origin"

  # A new question for that same archived origin still joins the topic with
  # the heading the first question was sent with, not the raw origin id.
  captain "$home" hold storage-q4 --title "Which disk?" --reason "Which disk?" --origin report-storage \
    --option A --option B --recommend A >/dev/null || fail "fourth hold failed"
  assert_equals "report-storage|Storage design report" "$(topic_of "$home" "fm:testhome:storage-q4:1:$STAMP")" \
    "a new question for an archived origin did not reuse the heading already sent"
  pass "questions from one origin share a topic and a plain heading"
}

test_unrelated_mark_follows_its_question() {
  local home key show
  home=$(page_home topic-mark)
  export FAKE_QUARTERDECK_CAPS="topic"
  tasks_in "$home" add report-storage "Storage design report" --kind scout --repo sample >/dev/null || fail "could not add the origin"
  captain "$home" hold marked --title "Which storage?" --reason "Which storage?" --origin report-storage \
    --option A --option B --recommend A >/dev/null || fail "hold failed"
  key="fm:testhome:marked:1:$STAMP"
  assert_equals "report-storage|Storage design report" "$(topic_of "$home" "$key")" "the question had no topic to lose"
  captain "$home" hold marked --reason "Which storage?" --unrelated >/dev/null || fail "marking the open question failed"
  assert_equals "|" "$(topic_of "$home" "$key")" "marking an open question left it on the shared card"
  captain "$home" hold marked --reason "Which storage is best?" >/dev/null || fail "changing the question failed"
  key="fm:testhome:marked:2:$STAMP"
  [ -n "$(page_item "$home" "$key")" ] || fail "the changed question has no card"
  assert_equals "|" "$(topic_of "$home" "$key")" "changing the question lost its mark"

  printf 'Settled by the vendor.\n' > "$home/evidence.txt"
  captain "$home" reconcile close marked --evidence-file "$home/evidence.txt" --by firstmate >/dev/null || fail "close failed"
  printf 'Ask me again.\n' > "$home/words.txt"
  captain "$home" reopen marked --words-file "$home/words.txt" >/dev/null || fail "reopen failed"
  show=$(tasks_in "$home" show marked --full)
  assert_equals 1 "$(grep -o 'Captain hold topic: none' <<<"${show%%Resolution recorded by*}" | wc -l | tr -d ' ')" \
    "reopening the question lost its mark: $show"

  (cd "$home" && tasks-axi unhold marked) >/dev/null || fail "could not unhold"
  captain "$home" hold marked --new-question --reason "Which vendor?" --origin report-storage \
    --option A --option B --recommend A >/dev/null || fail "new hold failed"
  assert_equals "report-storage|Storage design report" \
    "$(jq -r '[.[] | select(.key | startswith("fm:testhome:marked:")) | select(.status == "open")] | last | .topic + "|" + .topicTitle' "$home/page.json")" \
    "a new question kept the old mark"
  pass "the unrelated mark stays with its question and ends with it"
}

test_page_without_topics_still_gets_every_question() {
  local home before
  home=$(page_home topic-old)
  export FAKE_QUARTERDECK_CAPS=""
  tasks_in "$home" add report-storage "Storage design report" --kind scout --repo sample >/dev/null || fail "could not add the origin"
  captain "$home" hold storage-q1 --title "Which storage?" --reason "Which storage?" --origin report-storage \
    --option A --option B --recommend A >/dev/null || fail "first hold failed"
  local out rc=0
  out=$(captain "$home" hold storage-q2 --title "Which region?" --reason "Which region?" --origin report-storage \
    --option A --option B --recommend A 2>&1) || rc=$?
  expect_code 3 "$rc" "a second open question on a page that cannot group"
  assert_contains "$out" "already asked: storage-q1 (fm:testhome:storage-q1:1:$STAMP)" "the refusal did not name the first question"
  ! tasks_in "$home" show storage-q2 >/dev/null 2>&1 || fail "a refused question still created its task"
  captain "$home" hold storage-q2 --title "Which region?" --reason "Which region?" --origin report-storage \
    --separate-question --option A --option B --recommend A >/dev/null || fail "separate question was refused"
  captain "$home" hold storage-q3 --title "Which lunch?" --reason "Which lunch?" --origin report-storage --unrelated \
    --option A --option B --recommend A >/dev/null || fail "unrelated hold failed"
  assert_equals "Which lunch?,Which region?,Which storage?" \
    "$(jq -r '[.[] | select(.status == "open") | .title] | sort | join(",")' "$home/page.json")" "an older page lost a question"
  assert_no_grep "--topic" "$home/page.log" "an older page was sent a topic"
  page_cli "$home" answer "fm:testhome:storage-q2:1:$STAMP" "A"
  before=$(jq -cS 'map(del(.topic, .topicTitle)) | sort_by(.key)' "$home/page.json")
  export FAKE_QUARTERDECK_CAPS="topic"
  quarterdeck "$home" sync || fail "sync failed"
  assert_equals "report-storage|Storage design report" "$(topic_of "$home" "fm:testhome:storage-q1:1:$STAMP")" \
    "an upgraded page did not get the topic"
  assert_equals "report-storage|Storage design report" "$(topic_of "$home" "fm:testhome:storage-q2:1:$STAMP")" \
    "the second question is not on the same card"
  assert_equals "|" "$(topic_of "$home" "fm:testhome:storage-q3:1:$STAMP")" \
    "the unrelated question was grouped onto the card"
  assert_equals "$before" "$(jq -cS 'map(del(.topic, .topicTitle)) | sort_by(.key)' "$home/page.json")" \
    "regrouping changed an open item"
  : > "$home/page.log"
  quarterdeck "$home" sync || fail "a repeated sync failed"
  assert_not_contains "$(cat "$home/page.log")" "add fm:" "a repeated sync republished an unchanged item"
  export FAKE_QUARTERDECK_CAPS=""
  pass "a page without topics still gets every question"
}

test_one_reply_to_a_topic_is_one_wake() {
  local home task capture out
  home=$(page_home topic-reply)
  export FAKE_QUARTERDECK_CAPS=topic
  tasks_in "$home" add big-review "Design review" --kind scout --repo sample >/dev/null || fail "could not add big-review"
  for task in rev-a rev-b rev-c; do
    captain "$home" hold "$task" --title "Title of $task" --reason "captain must decide $task" --repo sample --origin big-review \
      --option yes --option no --recommend yes >/dev/null || fail "could not hold $task for big-review"
  done
  page_cli "$home" answer "fm:testhome:rev-a:1:$STAMP" "rethink all of it"
  page_cli "$home" answer "fm:testhome:rev-b:1:$STAMP" "rethink all of it"
  rm -f -- "$home/state/.wake-queue"
  arm_listener "$home"
  # The third answer of the same reply lands after the listener's first look.
  FAKE_QUARTERDECK_LATE="fm:testhome:rev-c:1:$STAMP=rethink all of it" FM_QUARTERDECK_TOPIC_SETTLE_SECONDS=0 \
    run_listener_once "$home" quarterdeck-testhome >/dev/null
  export FAKE_QUARTERDECK_CAPS=""
  for task in rev-a rev-b rev-c; do
    assert_contains "$(tasks_in "$home" show "$task" --full)" "Answer: rethink all of it" "$task did not close with the reply"
  done
  assert_equals 1 "$(grep -c 'procevent quarterdeck' "$home/state/.wake-queue")" "one reply woke firstmate more than once"
  capture=$(find "$home/state" -type f -name '*.result' | head -n 1)
  out=$("$ROOT/bin/fm-procevent-quarterdeck.sh" read "$capture") || fail "the capture could not be read"
  assert_contains "$out" "SAME TOPIC, SAME ANSWER: tasks rev-a, rev-b, rev-c are on one card about Design review (origin big-review)." \
    "the handler is not told the questions share a topic and an answer: $out"
  pass "one reply to a topic closes each question and wakes firstmate once"
}

test_same_answer_to_two_questions_is_not_one_decision() {
  local home capture out
  home=$(page_home topic-two-yes)
  export FAKE_QUARTERDECK_CAPS=topic
  tasks_in "$home" add ops-review "Operations review" --kind scout --repo sample >/dev/null || fail "could not add ops-review"
  captain "$home" hold deploy-prod --title "Deploy to production?" --reason "Deploy to production?" --repo sample --origin ops-review \
    --option yes --option no --recommend yes >/dev/null || fail "could not hold deploy-prod"
  captain "$home" hold drop-db --title "Delete the old database?" --reason "Delete the old database?" --repo sample --origin ops-review \
    --option yes --option no --recommend no >/dev/null || fail "could not hold drop-db"
  page_cli "$home" answer "fm:testhome:deploy-prod:1:$STAMP" "yes"
  page_cli "$home" answer "fm:testhome:drop-db:1:$STAMP" "yes"
  arm_listener "$home"
  FM_QUARTERDECK_TOPIC_SETTLE_SECONDS=0 run_listener_once "$home" quarterdeck-testhome >/dev/null
  export FAKE_QUARTERDECK_CAPS=""
  capture=$(find "$home/state" -type f -name '*.result' | head -n 1)
  out=$("$ROOT/bin/fm-procevent-quarterdeck.sh" read "$capture") || fail "the capture could not be read"
  assert_contains "$out" "task deploy-prod" "the first question is not listed by its task id: $out"
  assert_contains "$out" "task drop-db" "the second question is not listed by its task id: $out"
  assert_contains "$out" "SAME TOPIC, SAME ANSWER: tasks deploy-prod, drop-db" "the shared topic is not named: $out"
  assert_not_contains "$out" "ONE REPLY" "two separate answers were called one reply: $out"
  assert_not_contains "$out" "one decision" "two separate approvals were merged: $out"
  pass "two questions answered alike stay two decisions"
}

test_only_a_created_row_is_marked() {
  local home
  home=$(page_home created-row)
  export FAKE_QUARTERDECK_CAPS="made-row"
  captain "$home" hold pick-a-berth --title "Pick a berth" --reason "Which berth?" --repo sample \
    --option North --option South --recommend North >/dev/null \
    || fail "hold that creates its row failed"
  [ "$(jq -r '.[] | select(.key | contains(":pick-a-berth:")) | .madeRow' "$home/page.json")" = true ] \
    || fail "a question that created its row was sent without the mark: $(cat "$home/page.log")"
  tasks_in "$home" add paint-the-shed "Paint the shed" --kind captain --repo sample >/dev/null \
    || fail "could not file a job"
  captain "$home" hold paint-the-shed --reason "Which colour?" \
    --option North --option South --recommend North >/dev/null || fail "hold on an existing row failed"
  [ "$(jq -r '.[] | select(.key | contains(":paint-the-shed:")) | .madeRow' "$home/page.json")" = null ] \
    || fail "a job that was already there was marked as made by its question"
  # A repeat finds its own row there and still says what the first ask said.
  captain "$home" hold pick-a-berth --reason "Which berth, north or south?" \
    --option North --option South --recommend North >/dev/null || fail "repeated hold failed"
  quarterdeck "$home" sync || fail "sync failed"
  [ "$(jq '[.[] | select(.madeRow)] | length' "$home/page.json")" = 1 ] || fail "sync changed which rows are marked"
  export FAKE_QUARTERDECK_CAPS=""
  pass "only a hold that created its row sends the mark"
}

test_page_without_the_row_mark_still_gets_the_question() {
  local home
  home=$(page_home created-row-older)
  export FAKE_QUARTERDECK_CAPS=""
  captain "$home" hold pick-a-berth --title "Pick a berth" --reason "Which berth?" --repo sample \
    --option North --option South --recommend North >/dev/null \
    || fail "hold failed on an older page"
  [ "$(jq 'length' "$home/page.json")" = 1 ] || fail "an older page did not get the question: $(cat "$home/page.log")"
  assert_no_grep "--made-row" "$home/page.log" "an older page was sent the row mark"
  export FAKE_QUARTERDECK_CAPS="made-row"
  quarterdeck "$home" sync || fail "sync after the page upgrade failed"
  [ "$(jq -r '.[0].madeRow' "$home/page.json")" = true ] || fail "the mark was not sent once the page offered it"
  export FAKE_QUARTERDECK_CAPS=""
  pass "an older page gets the question, and the mark once it offers it"
}

test_picture_paths_and_missing_documents_are_refused() {
  local home out named name
  home=$(page_home document-refusals)
  if out=$(captain "$home" hold pick-look --title "Pick a look" --needs decision \
    --reason "Which look, data/pick-look/a.png or b?" 2>&1); then fail "a picture path in the reason was accepted"; fi
  assert_contains "$out" "--document image:a=$home/data/pick-look/a.png" "the refusal does not say what to run"
  named='Pictures and report: data/qd-second-mates-design (option-1-desktop.png, option-1-phone.png, option-2-desktop.png, option-2-phone.png, report.md)'
  if out=$(captain "$home" hold pick-look --title "Pick a look" --needs decision --reason "$named" 2>&1); then
    fail "bare picture names in the reason were accepted"
  fi
  assert_contains "$out" "bin/fm-captain-hold.sh hold pick-look --title 'Pick a look' --needs decision --reason '$named'" \
    "the refusal does not repeat the command"
  for name in option-1-desktop option-1-phone option-2-desktop option-2-phone; do
    assert_contains "$out" "--document image:$name=$home/data/pick-look/$name.png" "the refusal does not name $name"
  done
  assert_not_contains "$out" "image:report" "the refusal takes the report for a picture"
  for name in "--option=The first, a.png" "--option=First => looks like a.png" "--recommend=Take a.png"; do
    if captain "$home" hold pick-look --title "Pick a look" --needs decision --reason "Which look?" \
      "${name%%=*}" "${name#*=}" >/dev/null 2>&1; then fail "a picture name was accepted in $name"; fi
  done
  if out=$(captain "$home" hold pick-look --title "Pick a look" --needs decision --reason "Which look?" \
    --document "image:Look A=$home/data/absent.png" 2>&1); then fail "a missing document was accepted"; fi
  assert_contains "$out" "does not exist" "the refusal does not say the file is missing"
  if captain "$home" hold pick-look --title "Pick a look" --needs decision --reason "Which look?" \
    --document "$home/data/absent.png" >/dev/null 2>&1; then fail "a document with no type or label was accepted"; fi
  : > "$home/outside.png"
  if out=$(captain "$home" hold pick-look --title "Pick a look" --needs decision --reason "Which look?" \
    --document "image:Look A=$home/outside.png" 2>&1); then fail "a document outside data/ was accepted"; fi
  assert_contains "$out" "copy it to $home/data/pick-look/" "the refusal does not say where to copy the file"
  ! (cd "$home" && tasks-axi show pick-look) >/dev/null 2>&1 || fail "a refused hold left a task behind"
  captain "$home" hold pick-look --title "Pick a look" --needs decision \
    --option Yes --option No --recommend Yes \
    --reason "Is https://example.test/a,b.png the right look, yes/no?" >/dev/null || fail "a picture on the web was refused"
  mkdir -p "$home/data/pick-shot"
  : > "$home/data/pick-shot/option-1-desktop.png"
  for name in option-1-phone option-2-desktop option-2-phone; do : > "$home/data/pick-shot/$name.png"; done
  if out=$(captain "$home" hold pick-shot --title "Pick a shot" --needs decision --reason "$named" \
    --option "Option 1" --option "Option 2" --recommend "Option 1" \
    --document "image:Option 1=$home/data/pick-shot/option-1-desktop.png" 2>&1); then
    fail "a question with one of its four pictures attached was accepted"
  fi
  assert_contains "$out" "file name: option-1-phone.png, option-2-desktop.png, option-2-phone.png." "the refusal does not name the pictures left out"
  assert_contains "$out" "reword the question without the file name" "the refusal does not say what to do when only the name is meant"
  captain "$home" hold pick-shot --title "Pick a shot" --needs decision --reason "$named" \
    --option "Option 1" --option "Option 2" --recommend "Option 1" \
    --document "image:Option 1=$home/data/pick-shot/option-1-desktop.png" \
    --document "image:option-1-phone=$home/data/pick-shot/option-1-phone.png" \
    --document "image:option-2-desktop=$home/data/pick-shot/option-2-desktop.png" \
    --document "image:Option-2-Phone.png=$home/data/pick-shot/option-2-desktop.png" >/dev/null \
    || fail "a question with every picture attached, by file name or by label, was refused"
  captain "$home" hold pick-shot --reason "Is option-1-desktop.png the one?" >/dev/null \
    || fail "a repeated question that keeps its picture was refused"
  if out=$(captain "$home" hold pick-shot --reason "Is option-1-desktop.png or option-3.png the one?" 2>&1); then
    fail "a reworded question that names a new picture was accepted"
  fi
  assert_contains "$out" "file name: option-3.png." "the refusal does not name only the new picture"
  assert_contains "$out" "--document 'image:Option 1=" "the suggested command drops the pictures the question keeps"
  pass "a picture a question names but does not attach, and a missing document, are refused"
}

# Two pictures with one file name are two pictures, and the command a refusal
# prints must be accepted once the files are where it says.
test_same_named_pictures_get_distinct_names() {
  local home out names
  home=$(page_home document-same-name)
  if out=$(captain "$home" hold pick-page --title "Pick a page" --needs decision \
    --reason "Is after/home.png better than before/home.png?" 2>&1); then fail "same-named pictures were accepted"; fi
  names=$(printf '%s\n' "$out" | grep -oE "$home/data/pick-page/[A-Za-z0-9._-]+[.]png" | sort -u)
  assert_equals 2 "$(printf '%s\n' "$names" | wc -l | tr -d ' ')" "the two pictures were given one name"
  mkdir -p "$home/data/pick-page"
  while IFS= read -r out; do : > "$out"; done <<<"$names"
  out=$(captain "$home" hold pick-page --title "Pick a page" --needs decision \
    --option After --option Before --recommend After \
    --reason "Is after/home.png better than before/home.png?" 2>&1) && fail "same-named pictures were accepted unattached"
  out=$(printf '%s\n' "$out" | sed -n 's/.*then run: bin\/fm-captain-hold.sh //p')
  eval "captain \"\$home\" $out" >/dev/null || fail "the suggested command was refused"
  pass "same-named pictures are told apart in the suggested command"
}

test_news_must_say_it_asks_nothing() {
  local home out
  home=$(page_home news-declares)
  : > "$home/config/fleet-ledger"
  if out=$(printf 'Which one?\n' | quarterdeck "$home" news crash "Pick one" 2>&1); then fail "news was accepted"; fi
  assert_contains "$out" "bin/fm-quarterdeck.sh fyi" "the refusal does not name fyi"
  assert_contains "$out" "bin/fm-captain-hold.sh hold" "the refusal does not name hold"
  [ -z "$(page_item "$home" fm-news:testhome:crash)" ] || fail "refused news was posted"
  if out=$(printf 'Which one?\n' | quarterdeck "$home" news --asks-nothing crash "Pick one" 2>&1); then fail "news --asks-nothing was accepted"; fi
  assert_contains "$out" "bin/fm-quarterdeck.sh fyi" "the refusal for --asks-nothing does not name fyi"
  assert_contains "$out" "bin/fm-captain-hold.sh hold" "the refusal for --asks-nothing does not name hold"
  [ -z "$(page_item "$home" fm-news:testhome:crash)" ] || fail "refused news --asks-nothing was posted"
  printf 'All clear.\n' | quarterdeck "$home" fyi all-clear "All clear" || fail "fyi failed"
  assert_equals "All clear" "$(jq -r '.title' <<<"$(page_item "$home" fm-news:testhome:all-clear)")" "fyi did not post"
  assert_equals "testhome" "$(grep -F '"event":"fyi.posted"' "$home/state/fleet-ledger.jsonl" | jq -r '.author')" "fyi.posted did not record home id as author"
  pass "retired news is refused with or without --asks-nothing while fyi posts and logs its author"
}

# A home with a large backlog holds more records than one command-line
# argument can carry; the records must reach the item builder through a file,
# not as a single argument, or every item fails to build and the home
# publishes nothing.
test_large_backlog_still_publishes() {
  local home item body i
  home=$(page_home big-backlog)
  captain "$home" hold decision-call --title "Decide the big thing" --reason "captain must decide" \
    --needs decision --option yes --option no --recommend yes >/dev/null \
    || fail "hold failed"
  body=$(head -c 4000 /dev/zero | tr '\0' 'x')
  for i in $(seq 1 30); do
    (cd "$home" && tasks-axi add "filler-$i" "filler $i" --kind ship --body "$body") >/dev/null \
      || fail "could not add filler task $i"
  done
  (cd "$home" && tasks-axi add blocked-filler "Blocked by the call" --kind ship --blocked-by decision-call) >/dev/null \
    || fail "could not add the blocked task"
  quarterdeck "$home" sync || fail "sync failed on a backlog larger than one command-line argument"
  item=$(page_item "$home" "fm:testhome:decision-call:1:$STAMP")
  [ -n "$item" ] || fail "no item was published for a large backlog: $(cat "$home/page.json" 2>/dev/null)"
  body=$(jq -r '.body' <<<"$item")
  assert_contains "$body" "captain must decide" "the body lost the question"
  assert_contains "$body" "- blocked-filler (Blocked by the call)" "the context does not name the task this call blocks"
  pass "a backlog larger than one command-line argument still publishes"
}

test_sparse_call_says_no_more_context() {
  local home body
  home=$(page_home sparse)
  captain "$home" hold bare-call --title "Bare call" --reason "captain must decide" --repo sample \
    --needs action --no-follow-ups >/dev/null \
    || fail "hold failed"
  body=$(jq -r '.body' <<<"$(page_item "$home" fm:testhome:bare-call:1:"$STAMP")")
  assert_contains "$body" "No more context recorded." "a sparse call invented context instead of saying so: $body"
  pass "a call with little recorded context says so"
}

test_action_kind_and_capabilities() {
  local home item
  home=$(page_home action-kind)
  captain "$home" hold plug-in --title "Plug in the drive" --reason "captain must plug in the drive" \
    --repo sample --needs action --no-follow-ups >/dev/null || fail "hold failed"
  item=$(page_item "$home" fm:testhome:plug-in:1:"$STAMP")
  [ "$(jq -r '.kind' <<<"$item")" = question ] \
    || fail "an action item was sent although the page command does not offer the kind: $item"
  FAKE_QUARTERDECK_CAPS="action actions" captain "$home" hold plug-in --reason "captain must plug in the drive" \
    >/dev/null || fail "repeat hold failed"
  item=$(page_item "$home" fm:testhome:plug-in:1:"$STAMP")
  [ "$(jq -r '.kind' <<<"$item")" = action ] || fail "the action kind was not used once offered: $item"
  [ "$(jq -c '.actions' <<<"$item")" = '["backlog","someday","recheck"]' ] \
    || fail "a page command without the new answers was not sent the three it offers: $item"
  # That page refuses now, next, and drop outright, so a publish or sync that
  # sent them would fail; both must still succeed and keep the item current.
  jq -c --arg k "fm:testhome:plug-in:1:$STAMP" 'map(select(.key != $k))' "$home/page.json" \
    > "$home/page.json.tmp" && mv "$home/page.json.tmp" "$home/page.json"
  FAKE_QUARTERDECK_CAPS="action actions" captain "$home" hold plug-in --reason "captain must plug in the drive" \
    >/dev/null || fail "a publish to a page without the new answers failed"
  assert_contains "$(jq -r '.body' <<<"$(page_item "$home" fm:testhome:plug-in:1:"$STAMP")")" "plug in the drive" \
    "a page without the new answers never received the refreshed call"
  rm -rf "$home/state/quarterdeck/items"
  FAKE_QUARTERDECK_CAPS="action actions" quarterdeck "$home" sync \
    || fail "a sync to a page without the new answers failed"
  assert_not_contains "$(cat "$home/page.log")" "--action now" "a page without the new answers was sent one"
  FAKE_QUARTERDECK_CAPS="action actions priority-actions" captain "$home" hold plug-in \
    --reason "captain must plug in the drive" >/dev/null || fail "third hold failed"
  item=$(page_item "$home" fm:testhome:plug-in:1:"$STAMP")
  [ "$(jq -c '.actions' <<<"$item")" = '["backlog","someday","recheck","now","next","drop"]' ] \
    || fail "the new standard answers were not offered: $item"
  FAKE_QUARTERDECK_CAPS="action actions priority-actions already-done" captain "$home" hold plug-in \
    --reason "captain must plug in the drive" >/dev/null || fail "fourth hold failed"
  item=$(page_item "$home" fm:testhome:plug-in:1:"$STAMP")
  [ "$(jq -c '.actions' <<<"$item")" = '["backlog","someday","recheck","now","next","drop","already_done"]' ] \
    || fail "Already done was not offered: $item"
  pass "an action call publishes as an action item only when the page command offers it"
}

# Two-byte characters, so a limit counted or cut in characters would not match.
test_a_long_answer_is_recorded_whole_or_refused() {
  local home long at over id key show
  home=$(page_home answer-limit)
  for id in long at-limit phrase over-limit; do
    captain "$home" hold "$id" --title "$id" --reason "Settle $id." --repo sample --needs action --no-follow-ups >/dev/null || fail "hold failed"
  done
  long=$(jq -rn '("\u00e9" * 1996) + "end."')
  at=$(jq -rn '("\u00e9" * 4094) + "end."')
  [ "$(printf '%s' "$at" | wc -c | tr -d ' ')" = 8192 ] || fail "the test answer is not exactly 8192 bytes"
  over="${at}x"
  page_cli "$home" answer "fm:testhome:long:1:$STAMP" "$long"
  page_cli "$home" answer "fm:testhome:at-limit:1:$STAMP" "$at"
  page_cli "$home" answer "fm:testhome:phrase:1:$STAMP" "$at. Captain note: tail"
  page_cli "$home" answer "fm:testhome:over-limit:1:$STAMP" "$over"
  arm_listener "$home"
  FAKE_QUARTERDECK_CAPS='response result-text result-status' run_listener_once "$home" quarterdeck-testhome >/dev/null
  show=$(tasks_in "$home" show long --full)
  assert_contains "$show" "Answer: $long\n" "a 2000-character answer was not recorded unchanged"
  show=$(tasks_in "$home" show at-limit --full)
  assert_contains "$show" "state: done" "an answer of exactly 8192 bytes did not close the call"
  assert_contains "$show" "$at" "an answer of exactly 8192 bytes was not recorded whole"
  assert_not_contains "$(tasks_in "$home" show phrase --full)" "state: done" "an over-long answer quoting the note marker closed the call"
  assert_equals "not applied: the answer exceeds 8192 bytes; it stays held" \
    "$(jq -r '.result' <<<"$(page_item "$home" "fm:testhome:phrase:1:$STAMP")")" \
    "an over-long answer quoting the note marker did not get the standing refusal"
  show=$(tasks_in "$home" show over-limit --full)
  assert_not_contains "$show" "state: done" "an answer of 8193 bytes closed the call"
  assert_not_contains "$show" "Resolution mode:" "an answer of 8193 bytes was recorded"
  key="fm:testhome:over-limit:1:$STAMP"
  assert_equals "not applied: the answer exceeds 8192 bytes; it stays held" \
    "$(jq -r '.result' <<<"$(page_item "$home" "$key")")" "the refusal did not reach the card with its reason"
  assert_equals failed "$(jq -r '.resultStatus' <<<"$(page_item "$home" "$key")")" \
    "an answer that was not applied was not reported as failed"
  assert_equals 'done' "$(jq -r '.resultStatus' <<<"$(page_item "$home" "fm:testhome:long:1:$STAMP")")" \
    "an applied answer was not reported as done"
  pass "a long answer is recorded whole, and one over the limit is refused and reported as failed"
}

test_over_limit_refusal_alone_wakes_open_home() {
  local home over key
  home=$(page_home over-limit-wake)
  captain "$home" hold over-only --title "over-only" --reason "Settle over-only." --repo sample --needs action --no-follow-ups >/dev/null || fail "hold failed"
  over=$(jq -rn '("\u00e9" * 4094) + "end.x"')
  [ "$(printf '%s' "$over" | wc -c | tr -d ' ')" = 8193 ] || fail "the test answer is not 8193 bytes"
  key="fm:testhome:over-only:1:$STAMP"
  page_cli "$home" answer "$key" "$over"
  arm_listener "$home"
  rm -f "$home/state/.wake-queue"
  FAKE_QUARTERDECK_CAPS='response result-text result-status' run_listener_once "$home" quarterdeck-testhome >/dev/null
  assert_contains "$(tasks_in "$home" show over-only --full)" "hold_kind: captain" \
    "an over-limit answer closed the captain hold"
  assert_equals "not applied: the answer exceeds 8192 bytes; it stays held" \
    "$(jq -r '.result' <<<"$(page_item "$home" "$key")")" \
    "the over-limit refusal did not reach the card"
  assert_equals failed "$(jq -r '.resultStatus' <<<"$(page_item "$home" "$key")")" \
    "the over-limit refusal was not reported as failed"
  assert_equals 1 "$(grep -Fc 'check: procevent quarterdeck quarterdeck-testhome' "$home/state/.wake-queue" || true)" \
    "an over-limit refusal alone did not wake the open home: $(cat "$home/state/.wake-queue" 2>/dev/null)"
  pass "an over-limit refusal alone stays held, reports failed, and wakes the open home"
}

test_answer_settles_and_new_question_guard() {
  local home decision out item
  home=$(page_home settle)
  captain "$home" hold one-call --title "One call" --reason "captain must choose" --repo sample \
    --needs decision --option yes --option no --recommend yes >/dev/null \
    || fail "hold failed"
  decision="$home/decision.txt"
  printf 'Captain chose the first path.\n' > "$decision"
  captain "$home" answer one-call --decision-file "$decision" --source "captain chat" --release >/dev/null || fail "answer failed"
  item=$(page_item "$home" fm:testhome:one-call:1:"$STAMP")
  [ "$(jq -r '.status' <<<"$item")" = closed ] || fail "the answer did not resolve the item: $item"
  [ ! -e "$home/state/quarterdeck/items/one-call.1.$STAMP.rec" ] || fail "the settled record was kept"
  if out=$(captain "$home" hold one-call --reason "captain must choose again" --needs decision --option yes --option no --recommend yes 2>&1); then
    fail "a re-hold of an answered call was accepted without --new-question: $out"
  fi
  assert_contains "$out" "Captain chose the first path." "the refusal did not show the recorded answer: $out"
  captain "$home" hold one-call --reason "captain must choose the next step" --needs decision --option yes --option no --recommend yes --new-question >/dev/null \
    || fail "--new-question did not allow a genuinely new question"
  [ -n "$(page_item "$home" fm:testhome:one-call:2:"$STAMP")" ] || fail "the new question did not get a new key"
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
  captain "$home" hold shaped --new-question --reason "captain must pick again" --needs action --no-follow-ups >/dev/null || fail "new hold failed"
  rec=$(page_env "$home" env PATH="$home/fakebin:$PATH" FM_HOME="$home" "$ROOT/bin/fm-fleet-snapshot.sh" --contribution-input \
    | jq -c '.backlog.records[] | select(.id == "shaped") | {hold_needs, hold_options}')
  [ "$rec" = '{"hold_needs":"action","hold_options":[]}' ] || fail "a new hold lifecycle kept the old shape: $rec"
  (cd "$home" && tasks-axi unhold shaped) >/dev/null || fail "could not unhold"
  rm -f "$home/config/quarterdeck"
  captain "$home" hold shaped --reason "captain must pick without flag" >/dev/null || fail "flag-absent new hold failed"
  rec=$(page_env "$home" env PATH="$home/fakebin:$PATH" FM_HOME="$home" "$ROOT/bin/fm-fleet-snapshot.sh" --contribution-input \
    | jq -c '.backlog.records[] | select(.id == "shaped") | {hold_needs, hold_options}')
  [ "$rec" = '{"hold_needs":null,"hold_options":[]}' ] || fail "a flag-absent new hold lifecycle kept the old shape: $rec"
  pass "a repeat hold keeps what it needs and a new lifecycle starts without it"
}

test_sync_resolves_closed_calls_and_snoozes_dated_ones() {
  local home item
  home=$(page_home sync)
  captain "$home" hold gone-call --title "Gone" --reason "captain must decide" --repo sample \
    --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold failed"
  (cd "$home" && tasks-axi "done" gone-call) >/dev/null || fail "could not close the task directly"
  quarterdeck "$home" sync || fail "sync failed"
  quarterdeck "$home" sync || fail "repeat sync failed"
  [ "$(item_status "$home" fm:testhome:gone-call:1:"$STAMP")" = open ] \
    || fail "sync closed a card that no recorded resolution covers"
  assert_equals 1 "$(grep -c 'card-unrecorded gone-call' "$home/state/.wake-queue")" \
    "sync did not report the uncovered card exactly once"
  printf 'Keep it.\n' > "$home/gone-answer.txt"
  captain "$home" answer gone-call --decision-file "$home/gone-answer.txt" --source "captain chat" >/dev/null \
    || fail "could not record the answer on the closed call"
  [ "$(item_status "$home" fm:testhome:gone-call:1:"$STAMP")" = closed ] \
    || fail "a recorded answer did not close the card"
  FAKE_QUARTERDECK_CAPS=snooze captain "$home" hold dated-call --title "Dated" --reason "captain revisits" \
    --repo sample --needs decision --option yes --option no --recommend yes --until 2099-01-01 >/dev/null || fail "dated hold failed"
  item=$(page_item "$home" fm:testhome:dated-call:1:"$STAMP")
  [ "$(jq -r '.snoozedUntil' <<<"$item")" = 2099-01-01 ] || fail "a dated hold was not published snoozed: $item"
  : > "$home/page.log"
  FAKE_QUARTERDECK_CAPS=snooze quarterdeck "$home" sync || fail "second sync failed"
  if grep -q '^add fm:' "$home/page.log"; then
    fail "an unchanged call was published again: $(cat "$home/page.log")"
  fi
  pass "sync keeps and reports a card closed without a resolution, snoozes dated holds, and skips unchanged items"
}

test_park_records_and_replays() {
  local home decision show out
  home=$(page_home park)
  captain "$home" hold maybe-idea --title "Maybe idea" --reason "captain must decide on the idea" --repo sample \
    --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold failed"
  decision="$home/park.txt"
  printf 'Not sure I ever want this.\n' > "$decision"
  out=$(captain "$home" park maybe-idea --decision-file "$decision" --source "captain chat") || fail "park failed: $out"
  assert_contains "$out" "parked: maybe-idea" "park did not report the park"
  show=$(tasks_in "$home" show maybe-idea --full)
  assert_contains "$show" "hold_kind: parked" "the task was not parked: $show"
  assert_contains "$show" "Resolution mode: parked" "park recorded no resolution: $show"
  assert_contains "$(page_env "$home" env PATH="$home/fakebin:$PATH" FM_HOME="$home" \
    "$ROOT/bin/fm-fleet-snapshot.sh" --contribution-input \
    | jq -r '.backlog.records[] | select(.id == "maybe-idea") | .hold_reason')" \
    "not sure I ever want this" "the parked reason is missing"
  [ "$(jq -r '.status' <<<"$(page_item "$home" fm:testhome:maybe-idea:1:"$STAMP")")" = closed ] \
    || fail "park did not retire the page item"
  out=$(captain "$home" park maybe-idea --decision-file "$decision" --source "captain chat") || fail "an exact park replay failed: $out"
  assert_contains "$out" "parked: maybe-idea" "a park replay did not report the park"
  pass "park records the answer, parks the task, retires the item, and replays cleanly"
}

test_cleanup_raises_sibling_notices() {
  local home queue
  home=$(page_home siblings)
  (cd "$home" && tasks-axi add origin-task "Origin work" --kind ship --repo sample) >/dev/null || fail "could not add the origin"
  captain "$home" hold side-call --title "Side call" --reason "captain must decide the side call" --repo sample \
    --origin origin-task --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold failed"
  captain "$home" hold other-call --title "Other call" --reason "captain must decide" --repo sample \
    --needs decision --option yes --option no --recommend yes >/dev/null \
    || fail "hold failed"
  quarterdeck "$home" siblings origin-task || fail "siblings failed"
  queue=$(cat "$home/state/.wake-queue" 2>/dev/null || true)
  assert_contains "$queue" "check: hold-sibling side-call" "no notice for the call this task originated: $queue"
  case "$queue" in *other-call*) fail "an unrelated call was flagged: $queue" ;; esac
  pass "cleanup asks for a re-check of each open call its task originated"
}

# A stand-in tailscale: `ip` always prints an address, as the real one does even
# while stopped, and `status` reports the given backend state, or hangs.
write_tailscale() {  # <home> <Running|Stopped|hang>
  cat > "$1/fakebin/tailscale" <<SH
#!/usr/bin/env bash
case "\$1" in
  ip) echo 100.64.0.9 ;;
  status)
    [ "$2" != hang ] || exec sleep 30
    printf '{"BackendState":"%s","TailscaleIPs":["100.64.0.9","fd7a::9"]}\\n' "$2" ;;
esac
SH
  chmod +x "$1/fakebin/tailscale"
}

test_the_link_is_localhost_and_tailscale_is_only_an_extra() {
  local home local_link remote out started bindir tool
  local_link=http://127.0.0.1:4321/
  remote="remote (while Tailscale is up): http://100.64.0.9:4321/"
  home=$(page_home links $'home-id=testhome\nport=4321')

  write_tailscale "$home" Stopped
  assert_equals "$local_link" "$(quarterdeck "$home" url)" "a stopped Tailscale changed the link"

  write_tailscale "$home" Running
  assert_equals "$local_link"$'\n'"$remote" "$(quarterdeck "$home" url)" \
    "a running Tailscale is not a labelled extra after the localhost link"
  cat > "$home/fakebin/systemctl" <<'SH'
#!/usr/bin/env bash
case "$*" in "--user is-active "*) echo active; exit 0 ;; esac
exit 3
SH
  chmod +x "$home/fakebin/systemctl"
  # The default ledger, as in the case below, so serve finds the active unit.
  out=$(SHARED_LEDGER="$XDG_DATA_HOME/firstmate-quarterdeck" quarterdeck "$home" serve) || fail "serve failed: $out"
  assert_contains "$out" "page: $local_link"$'\n'"$remote" "serve did not list the localhost link, then the remote one: $out"

  write_tailscale "$home" hang
  started=$SECONDS
  assert_equals "$local_link" "$(quarterdeck "$home" url)" "a hanging Tailscale changed the link"
  [ "$((SECONDS - started))" -lt 25 ] || fail "url waited for a hanging Tailscale"

  # Absent: a PATH that holds only the tools the command needs.
  bindir="$home/no-tailscale"
  mkdir -p "$bindir"
  for tool in bash env dirname basename sed grep awk cat tail head tr jq perl date uname mktemp rm mkdir readlink stat; do
    ln -s "$(command -v "$tool")" "$bindir/$tool"
  done
  assert_equals "$local_link" "$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    PATH="$bindir" "$ROOT/bin/fm-quarterdeck.sh" url)" "an absent Tailscale changed the link"

  write_tailscale "$home" Running
  printf 'home-id=testhome\nport=4321\nurl=http://desk.example/\n' > "$home/config/quarterdeck"
  assert_equals "http://desk.example/" "$(quarterdeck "$home" url)" "the url setting no longer wins"
  pass "the link is always localhost, with the remote one listed only while Tailscale is up"
}

test_serve_adopts_an_active_service() {
  local home out
  home=$(page_home serve)
  cat > "$home/fakebin/systemctl" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$home/systemctl.log"
case "\$*" in
  "--user is-active firstmate-quarterdeck-web.service") echo active; exit 0 ;;
  *) echo inactive; exit 3 ;;
esac
SH
  chmod +x "$home/fakebin/systemctl"
  # The default ledger, which here is under the temporary XDG_DATA_HOME.
  out=$(SHARED_LEDGER="$XDG_DATA_HOME/firstmate-quarterdeck" quarterdeck "$home" serve) || fail "serve failed: $out"
  assert_contains "$out" "page: http://127.0.0.1:4999/" "serve did not print the page link: $out"
  if grep -q ' start ' "$home/systemctl.log"; then
    fail "serve started a service although one was active"
  fi
  pass "serve adopts an active page service and prints the link"
}

test_serve_starts_the_page_without_the_callers_settings() {
  local home port name
  command -v python3 >/dev/null 2>&1 || { pass "skip: python3 not found, so no fake page can listen"; return 0; }
  home=$(page_home cleanstart)
  port=$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
  printf 'home-id=testhome\nport=%s\n' "$port" > "$home/config/quarterdeck"
  # A page that records its settings and listens until serve has seen it twice.
  cat > "$home/fakebin/firstmate-quarterdeck-web" <<SH
#!/usr/bin/env bash
env > "$home/page.env"
exec python3 -c 'import socket, sys
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", int(sys.argv[1])))
s.listen(8)
s.settimeout(20)
s.accept()
s.accept()' "\$QUARTERDECK_WEB_PORT"
SH
  chmod +x "$home/fakebin/firstmate-quarterdeck-web"
  FM_ROOT_OVERRIDE="$ROOT" FM_PROJECTS_OVERRIDE="$home/projects" STATE="$home/state" DATA="$home/data" \
    CONFIG="$home/config" FM_ROOT="$ROOT" FM_WAKE_QUEUE="$home/state/.wake-queue" \
    FM_WAKE_QUEUE_LOCK="$home/state/.wake-queue.lock" FM_QUARTERDECK_RUNTIME_DIR="$home" \
    quarterdeck "$home" serve >/dev/null || fail "serve did not start the page"
  for name in FM_HOME FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE \
    FM_ROOT STATE DATA CONFIG FM_WAKE_QUEUE FM_WAKE_QUEUE_LOCK; do
    ! grep -q "^$name=" "$home/page.env" || fail "the page kept the caller's $name"
  done
  grep -qx "QUARTERDECK_HOME=$home/ledger" "$home/page.env" || fail "the page lost its ledger"
  grep -qx "QUARTERDECK_WEB_PORT=$port" "$home/page.env" || fail "the page lost its port"
  pass "a page started from another home's session carries none of that home's settings"
}

test_serve_detaches_the_page_without_setsid() {
  local home port bindir tool path caller pid session='' rc=0
  command -v python3 >/dev/null 2>&1 || { pass "skip: python3 not found, so no fake page can listen"; return 0; }
  command -v perl >/dev/null 2>&1 || { pass "skip: perl not found"; return 0; }
  home=$(page_home nosetsid)
  port=$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
  printf 'home-id=testhome\nport=%s\n' "$port" > "$home/config/quarterdeck"
  # A page that records its pid and listens, and ends by itself if left behind.
  cat > "$home/fakebin/firstmate-quarterdeck-web" <<SH
#!/usr/bin/env bash
echo \$\$ > "$home/page.pid"
exec python3 -c 'import socket, sys, time
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", int(sys.argv[1])))
s.listen(8)
time.sleep(30)' "\$QUARTERDECK_WEB_PORT"
SH
  chmod +x "$home/fakebin/firstmate-quarterdeck-web"
  # A PATH that holds the tools the command needs, and no setsid.
  bindir="$home/no-setsid"
  mkdir -p "$bindir"
  for tool in bash env dirname basename sed grep awk cat tail head tr jq perl python3 nohup sleep find date uname mktemp rm rmdir mkdir readlink stat; do
    path=$(command -v "$tool") || fail "no $tool for the no-setsid PATH"
    ln -s "$path" "$bindir/$tool"
  done
  # Job control gives the caller its own process group, as a tool shell has.
  set -m
  PATH="$bindir" FM_QUARTERDECK_RUNTIME_DIR="$home" quarterdeck "$home" serve >/dev/null 2>"$home/serve.err" &
  caller=$!
  set +m
  wait "$caller" || rc=$?
  kill -TERM -- "-$caller" 2>/dev/null || true
  sleep 0.5
  pid=$(cat "$home/page.pid" 2>/dev/null) || pid=''
  if [ -n "$pid" ]; then
    session=$(python3 -c 'import os, sys; print(os.getsid(int(sys.argv[1])))' "$pid" 2>/dev/null) || session=''
    kill "$pid" 2>/dev/null || true
  fi
  [ "$rc" -eq 0 ] || fail "serve did not start the page: $(cat "$home/serve.err")"
  [ -n "$pid" ] || fail "the page never started"
  [ -n "$session" ] || fail "the page died with its caller's process group"
  [ "$session" = "$pid" ] || fail "the page is not in its own session"
  pass "without setsid a page started by serve outlives its caller's process group"
}

test_a_new_hold_lifecycle_gets_a_new_item() {
  local home first second item
  home=$(page_home lifecycle)
  FAKE_QUARTERDECK_CAPS="resolve-reason" captain "$home" hold again --title "Again" --reason "captain must decide" --repo sample \
    --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold failed"
  first=fm:testhome:again:1:$STAMP
  (cd "$home" && tasks-axi unhold again) >/dev/null || fail "could not unhold"
  FAKE_QUARTERDECK_CAPS="resolve-reason" quarterdeck "$home" sync || fail "sync failed"
  [ "$(item_status "$home" "$first")" = open ] || fail "sync closed an unanswered card after a bare unhold"
  FM_CAPTAIN_HOLD_NOW=2026-02-03T04:05:06Z FAKE_QUARTERDECK_CAPS="resolve-reason" \
    captain "$home" hold again --reason "captain must decide again" \
    --needs decision --option yes --option no --recommend yes >/dev/null \
    || fail "second hold failed"
  second=fm:testhome:again:2:20260203040506
  [ "$(item_status "$home" "$second")" = open ] \
    || fail "a call held again is invisible on the page: $(cat "$home/page.json")"
  item=$(page_item "$home" "$first")
  assert_equals "closed" "$(jq -r '.status' <<<"$item")" "re-holding through fm-captain-hold.sh left the older kept card open: $item"
  assert_equals "firstmate" "$(jq -r '.closedBy' <<<"$item")" "superseded older card did not record the acting supervisor: $item"
  assert_equals "reconciled: Replaced by a new captain question on this task: captain must decide again" \
    "$(jq -r '.closeReason // ""' <<<"$item")" "replaced older card did not record what replaced it: $item"
  assert_contains "$(tasks_in "$home" show again --full)" "Reconciled by: firstmate" \
    "the replaced question has no recorded reconcile"
  [ ! -e "$home/state/quarterdeck/items/again.1.$STAMP.rec" ] \
    || fail "superseded older card left its local item record behind"
  FAKE_QUARTERDECK_CAPS="resolve-reason" quarterdeck "$home" sync || fail "sync after the second hold failed"
  [ "$(item_status "$home" "$second")" = open ] || fail "sync closed the live replacement card"
  printf 'Yes.\n' > "$home/again-answer.txt"
  FAKE_QUARTERDECK_CAPS="resolve-reason" captain "$home" answer again --decision-file "$home/again-answer.txt" --source "captain chat" >/dev/null \
    || fail "answer failed"
  item=$(page_item "$home" "$second")
  assert_equals "closed" "$(jq -r '.status' <<<"$item")" "a recorded answer left the replacement card open: $item"
  assert_equals "captain" "$(jq -r '.closedBy' <<<"$item")" "answer did not attribute close to captain: $item"
  pass "a call held again records a reconcile and closes its older kept card so only the new card is open"
}

test_sync_rebuilds_a_lost_page_and_registers_the_listener() {
  local home list
  home=$(page_home rebuild)
  captain "$home" hold lost --title "Lost" --reason "captain must decide" --repo sample \
    --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold failed"
  rm -f "$home/page.json"
  quarterdeck "$home" sync || fail "sync failed"
  [ "$(item_status "$home" "fm:testhome:lost:1:$STAMP")" = open ] || fail "sync did not republish a lost item"
  list=$(run_procevent "$home" list)
  assert_contains "$list" "quarterdeck-testhome" "sync did not register the answer listener: $list"
  pass "sync republishes an item the page lost and registers the listener"
}

test_start_syncs_although_the_server_cannot_start() {
  local home
  home=$(page_home noserver 'home-id=testhome
port=1
web=no-such-page-server
unit=no-such-page.service')
  captain "$home" hold waiting --title "Waiting" --reason "captain must decide" --repo sample \
    --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold failed"
  rm -f "$home/page.json"
  cat > "$home/fakebin/systemctl" <<'SH'
#!/usr/bin/env bash
exit 3
SH
  chmod +x "$home/fakebin/systemctl"
  printf '#!/usr/bin/env bash\nexit 127\n' > "$home/fakebin/firstmate-quarterdeck-web"
  chmod +x "$home/fakebin/firstmate-quarterdeck-web"
  if FM_QUARTERDECK_RUNTIME_DIR="$home" quarterdeck "$home" start >/dev/null 2>&1; then
    fail "start reported success although the server cannot start"
  fi
  [ "$(item_status "$home" "fm:testhome:waiting:1:$STAMP")" = open ] || fail "a server failure stopped the sync"
  assert_contains "$(run_procevent "$home" list)" "quarterdeck-testhome" "a server failure lost the listener"
  pass "start still syncs and listens when the page server cannot start"
}

test_a_removed_date_clears_the_page_snooze() {
  local home key today
  home=$(page_home unsnooze)
  key=fm:testhome:dated:1:$STAMP
  FAKE_QUARTERDECK_CAPS=snooze captain "$home" hold dated --title "Dated" --reason "captain revisits" \
    --repo sample --needs decision --option yes --option no --recommend yes >/dev/null || fail "hold failed"
  FAKE_QUARTERDECK_CAPS=snooze captain "$home" hold dated --reason "captain revisits" --until 2099-01-01 >/dev/null \
    || fail "dated repeat hold failed"
  : > "$home/page.log"
  arm_listener "$home"
  FAKE_QUARTERDECK_CAPS=snooze run_listener_once "$home" quarterdeck-testhome >/dev/null
  if grep -q "^ack $key" "$home/page.log"; then
    fail "the home's own date was read back as a captain snooze: $(cat "$home/page.log")"
  fi
  FAKE_QUARTERDECK_CAPS=snooze captain "$home" hold dated --reason "captain revisits" >/dev/null \
    || fail "undated repeat hold failed"
  today=$(date -u +%Y-%m-%d)
  [ "$(jq -r '.snoozedUntil' <<<"$(page_item "$home" "$key")")" = "$today" ] \
    || fail "the page stayed snoozed on a live call: $(page_item "$home" "$key")"
  pass "a date set by the home is not read back, and removing it unsnoozes the item"
}

test_explicit_topic_and_title_without_origin() {
  local home
  home=$(page_home explicit-topic)
  export FAKE_QUARTERDECK_CAPS="topic"
  captain "$home" hold daily-p1 --title "Deploy alpha?" --reason "Deploy alpha?" \
    --topic deploy-daily-2026-12-25 --topic-title "Deploys waiting for approval (2026-12-25)" \
    --option "Yes, deploy" --option "Not yet" --recommend "Yes, deploy" >/dev/null || fail "first explicit topic hold failed"
  captain "$home" hold daily-p2 --title "Deploy beta?" --reason "Deploy beta?" \
    --topic deploy-daily-2026-12-25 --topic-title "Deploys waiting for approval (2026-12-25)" \
    --option "Yes, deploy" --option "Not yet" --recommend "Yes, deploy" >/dev/null || fail "second explicit topic hold failed"
  assert_equals "deploy-daily-2026-12-25|Deploys waiting for approval (2026-12-25)" \
    "$(topic_of "$home" "fm:testhome:daily-p1:1:$STAMP")" "first explicit topic"
  assert_equals "deploy-daily-2026-12-25|Deploys waiting for approval (2026-12-25)" \
    "$(topic_of "$home" "fm:testhome:daily-p2:1:$STAMP")" "second explicit topic"
  assert_not_contains "$(jq -r .body <<<"$(page_item "$home" "fm:testhome:daily-p1:1:$STAMP")")" \
    "Captain hold topic" "explicit topic header leaked into card body"
  ! captain "$home" hold bad-combo --title "Bad?" --reason "Bad?" --topic deploy-daily-2026-12-25 --unrelated \
    --option A --option B --recommend A >/dev/null 2>&1 || fail "combining --topic and --unrelated was allowed"
  pass "explicit --topic and --topic-title group questions onto one card without an origin row"
}

test_suite_wrote_nothing_outside_temp_quarterdeck_home() {
  require_no_writes_outside_quarterdeck_home
  pass "the quarterdeck suite wrote nothing outside the temp QUARTERDECK_HOME and never reached a real CLI or server"
}

test_flag_absent_touches_nothing
test_hold_publishes_an_item_with_context
test_documents_reach_the_page_and_stay
test_questions_from_one_origin_share_a_topic
test_unrelated_mark_follows_its_question
test_page_without_topics_still_gets_every_question
test_one_reply_to_a_topic_is_one_wake
test_same_answer_to_two_questions_is_not_one_decision
test_only_a_created_row_is_marked
test_page_without_the_row_mark_still_gets_the_question
test_picture_paths_and_missing_documents_are_refused
test_same_named_pictures_get_distinct_names
test_news_must_say_it_asks_nothing
test_large_backlog_still_publishes
test_sparse_call_says_no_more_context
test_action_kind_and_capabilities
test_a_long_answer_is_recorded_whole_or_refused
test_over_limit_refusal_alone_wakes_open_home
test_answer_settles_and_new_question_guard
test_shape_is_kept_on_repeat_and_dropped_on_new_lifecycle
test_sync_resolves_closed_calls_and_snoozes_dated_ones
test_park_records_and_replays
test_cleanup_raises_sibling_notices
test_the_link_is_localhost_and_tailscale_is_only_an_extra
test_serve_adopts_an_active_service
test_serve_starts_the_page_without_the_callers_settings
test_serve_detaches_the_page_without_setsid
test_a_new_hold_lifecycle_gets_a_new_item
test_sync_rebuilds_a_lost_page_and_registers_the_listener
test_start_syncs_although_the_server_cannot_start
test_a_removed_date_clears_the_page_snooze
test_explicit_topic_and_title_without_origin
test_suite_wrote_nothing_outside_temp_quarterdeck_home
