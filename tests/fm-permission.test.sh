#!/usr/bin/env bash
# shellcheck disable=SC2016 # the commands under test hold literal $S on purpose
# Tests for the permission-prompt hook and its command: the three settings, the
# item on the Waiting on you page, answers from the page and from the command,
# prompts settled in the session, questions, and the record of every answer.
#
# No Claude Code and no model run here: the hook gets the payload and transcript
# Claude Code would give it, the decision engine is a stub, and the page command
# is a fake that keeps one JSON file per item. The live guard is
# tests/fm-permission-prompt-live-e2e.test.sh.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }
command -v node >/dev/null 2>&1 || { echo "skip: node not found"; exit 0; }

TMP_ROOT=$(fm_test_tmproot fm-permission)
FAKEBIN="$TMP_ROOT/fakebin"
mkdir -p "$FAKEBIN"

# The page: add, show, ack, result, resolve, with one file per item. Its --help
# declares the flags the current page command does, or none with FAKE_PAGE_FLAGS=none,
# or all except --several with FAKE_PAGE_NO_SEVERAL=1.
# A resolve fails once while $FAKE_RESOLVE_FAIL exists, and hangs while $FAKE_RESOLVE_HANG does.
# Adding a second card (*:2) sleeps $FAKE_ADD_SECOND_SECONDS seconds when set.
cat >"$FAKEBIN/fake-page" <<'EOF'
#!/usr/bin/env bash
set -eu
if [ "${2:-}" = --help ]; then
  if [ "${FAKE_PAGE_FLAGS:-}" != none ]; then
    case "$1" in
      add)
        echo '  --context <v>  JSON object'
        echo '  --raised-at <v>  timestamp'
        [ "${FAKE_PAGE_NO_SEVERAL:-}" = 1 ] || echo '  --several  allow picking more than one option'
        ;;
      result) echo '  --text <v>  reply'; echo '  --status <v>  done or failed' ;;
      resolve) echo '  --reason <v>  why'; echo '  --by <v>  who' ;;
    esac
  fi
  exit 0
fi
cmd=$1 key=$2
shift 2
file="$FAKE_PAGE/$(printf '%s' "$key" | tr ':' '_').json"
edit() { jq "$@" "$file" >"$file.tmp.$$" && mv "$file.tmp.$$" "$file"; }
case "$cmd" in
  add)
    body=$(cat) options='[]' context=null several=false
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --several) several=true; shift; continue ;;
        --title) title=$2 ;;
        --session) session=$2 ;;
        --context) context=$2 ;;
        --option) options=$(jq -c --arg o "$2" '. + [$o]' <<<"$options") ;;
      esac
      shift 2
    done
    case "$key" in
      *:2) [ -z "${FAKE_ADD_SECOND_SECONDS:-}" ] || sleep "$FAKE_ADD_SECOND_SECONDS" ;;
    esac
    jq -n --arg key "$key" --arg title "$title" --arg session "$session" --arg body "$body" \
      --argjson context "$context" --argjson options "$options" --argjson several "$several" \
      '{item: {key: $key, status: "open", title: $title, session: $session, body: $body, context: $context, options: $options, several: $several}}' \
      >"$file.tmp.$$" && mv "$file.tmp.$$" "$file"
    ;;
  show) cat "$file" ;;
  ack) edit '.item.acknowledged = true' ;;
  result) edit --arg text "$2" --arg status "$4" '.item.result = $text | .item.resultStatus = $status' ;;
  resolve)
    [ ! -e "${FAKE_RESOLVE_HANG:-/nonexistent}" ] || sleep 30
    if [ -e "${FAKE_RESOLVE_FAIL:-/nonexistent}" ]; then rm -f "$FAKE_RESOLVE_FAIL"; exit 1; fi
    reason='' by=''
    while [ "$#" -gt 0 ]; do
      case "$1" in --reason) reason=$2 ;; --by) by=$2 ;; esac
      shift 2
    done
    if [ "${FAKE_PAGE_FLAGS:-}" != none ] && [ "$(jq -r .item.status "$file")" != answered ]; then
      { [ -n "$reason" ] && [ -n "$by" ]; } || exit 2
    fi
    edit --arg reason "$reason" --arg by "$by" '.item.status = "closed" | .item.closeReason = $reason | .item.closedBy = $by'
    ;;
esac
EOF

# The decision engine: records what it was asked, then says $FAKE_DECISION.
cat >"$FAKEBIN/fake-engine" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$2" >"$FAKE_ENGINE_ASKED"
sleep "${FAKE_ENGINE_SECONDS:-0}"
jq -cn --arg result "$FAKE_DECISION" '{type: "result", subtype: "success", is_error: false, result: $result}'
EOF
chmod +x "$FAKEBIN/fake-page" "$FAKEBIN/fake-engine"
export PATH="$FAKEBIN:$PATH"
export FM_SUPERVISION_ENGINE_CLAUDE_BIN="$FAKEBIN/fake-engine"
export FAKE_DECISION='DECISION: refuse - unset'
export FM_PERMISSION_PUBLISH_AFTER=0

COMMAND='rm -rf $S/cache'

# new_case <label> [<setting>]: a home with the page on, and a transcript whose
# last call is COMMAND with no result yet.
new_case() {
  CASE="$TMP_ROOT/$1"
  export FAKE_PAGE="$CASE/page" FAKE_ENGINE_ASKED="$CASE/asked"
  export FAKE_RESOLVE_FAIL="$CASE/resolve-fails" FAKE_RESOLVE_HANG="$CASE/resolve-hangs"
  mkdir -p "$CASE/home/state" "$CASE/home/config" "$FAKE_PAGE"
  export QUARTERDECK_HOME="$CASE/ledger"
  printf 'cli=fake-page\nhome-id=test-home\nlabel=Test home\n' >"$CASE/home"/config/quarterdeck
  [ -z "${2:-}" ] || printf '%s\n' "$2" >"$CASE/home/config/permission-prompts"
  : >"$CASE/transcript.jsonl"
  assistant '{"type":"text","text":"Clearing the build cache I made."}'
  call call_1 Bash "$(jq -cn --arg c "$COMMAND" '{command: $c, description: "Clear the cache"}')"
}
assistant() {  # <content block json>
  jq -c --arg at "$(date -u +%Y-%m-%dT%H:%M:%S.000Z)" \
    '{type: "assistant", timestamp: $at, message: {content: [.]}}' <<<"$1" >>"$CASE/transcript.jsonl"
}
call() {  # <id> <tool> <input json>
  assistant "$(jq -c --arg id "$1" --arg name "$2" '{type: "tool_use", id: $id, name: $name, input: .}' <<<"$3")"
  PAYLOAD=$(jq -c --arg name "$2" --arg transcript "$CASE/transcript.jsonl" --arg cwd "$CASE" \
    '{hook_event_name: "PermissionRequest", session_id: "s", transcript_path: $transcript, cwd: $cwd, tool_name: $name, tool_input: .}' <<<"$3")
}
settle_call() {  # <id>: the session shows this call's result
  jq -cn --arg id "$1" --arg at "$(date -u +%Y-%m-%dT%H:%M:%S.999Z)" \
    '{type: "user", timestamp: $at, message: {content: [{type: "tool_result", tool_use_id: $id, content: "ok"}]}}' >>"$CASE/transcript.jsonl"
}

ask_hook() { FM_HOME="$CASE/home" "$ROOT/bin/fm-permission-hook.sh" --task worker-1 <<<"$PAYLOAD"; }
start_hook() {
  ask_hook >"$CASE/out" 2>"$CASE/err" &
  HOOK=$!
}
command_run() { FM_HOME="$CASE/home" "$ROOT/bin/fm-permission.sh" "$@"; }

wait_for() {  # <what> <command...>
  local what=$1 i=0
  shift
  until "$@" >/dev/null 2>&1; do
    i=$((i + 1))
    [ "$i" -lt 150 ] || fail "timed out waiting for $what: $(cat "$CASE/err" 2>/dev/null)"
    sleep 0.1
  done
}
on_page() { ls "$FAKE_PAGE"/*.json; }
item() { jq -r ".item$1" "$FAKE_PAGE"/*.json; }
card_file() { printf '%s' "$FAKE_PAGE/$(tr ':' '_' <<<"$1").json"; }
card() { jq -r ".item$2" "$(card_file "$1")"; }
answer_card() {  # <key> <answer>
  local file
  file=$(card_file "$1")
  jq --arg a "$2" '.item.status = "answered" | .item.answer = $a' "$file" >"$file.new" && mv "$file.new" "$file"
}
answer_card_picks() {  # <key> <picks-json> [<answer-text>]
  local file text
  file=$(card_file "$1")
  if [ "$#" -ge 3 ]; then
    text=$3
  else
    text=$(jq -r 'if type == "array" then map(tostring) | join(", ") else "" end' <<<"$2")
  fi
  jq --argjson p "$2" --arg a "$text" '.item.status = "answered" | .item.picks = $p | .item.answer = $a' "$file" >"$file.new" \
    && mv "$file.new" "$file"
}
card_keys() { jq -r '.pageKeys[]' "$CASE"/home/state/permission-prompts/open/*/request.json; }
page_cli() { sed -n 's/^cli=//p' "$CASE/home/config/quarterdeck" 2>/dev/null | tail -n 1; }
wait_cards() {  # <count>: the form's cards are up on the page and their keys recorded
  local want=$1 cli keys_text k shown recorded ready i=0
  cli=$(page_cli)
  while :; do
    keys_text=$(jq -r '.pageKeys[]?' "$CASE"/home/state/permission-prompts/open/*/request.json 2>/dev/null || true)
    recorded=0 ready=0
    if [ -n "$keys_text" ]; then
      while IFS= read -r k; do
        [ -n "$k" ] || continue
        recorded=$((recorded + 1))
      done <<<"$keys_text"
    fi
    if [ -n "$cli" ] && [ "$recorded" -ge "$want" ]; then
      while IFS= read -r k; do
        [ -n "$k" ] || continue
        shown=$("$cli" show "$k" --json 2>/dev/null) || break
        jq -se --arg k "$k" 'length == 1 and .[0].item.key == $k' <<<"$shown" >/dev/null 2>&1 || break
        ready=$((ready + 1))
      done <<<"$keys_text"
    fi
    [ "$recorded" -ge "$want" ] && [ "$ready" -eq "$recorded" ] && return 0
    i=$((i + 1))
    [ "$i" -lt 150 ] || {
      if [ "$recorded" -lt "$want" ]; then
        fail "timed out waiting for $want cards ($recorded keys recorded): $(cat "$CASE/err" 2>/dev/null)"
      fi
      fail "timed out waiting for $want cards ($ready of $recorded on page): $(cat "$CASE/err" 2>/dev/null)"
    }
    sleep 0.1
  done
}
answer_on_page() {
  local file
  file=$(on_page)
  jq --arg a "$1" '.item.status = "answered" | .item.answer = $a' "$file" >"$file.new" && mv "$file.new" "$file"
}
waiting() { [ "$(command_run list | jq '.prompts | length')" = "$1" ]; }
decision() { jq -r ".hookSpecificOutput.decision.$1" "$CASE/out"; }
logged() { command_run log | jq -r ".entries[0] | \"\(.answer) \(.by)\""; }
reason() { command_run log | jq -r '.entries[0].reason'; }

test_approve_everything() {
  new_case approve approve
  ask_hook >"$CASE/out"
  [ "$(decision behavior)" = allow ] || fail "approve did not allow: $(cat "$CASE/out")"
  [ "$(logged)" = 'allowed setting' ] || fail "approve was recorded as: $(logged)"
  [ "$(command_run log | jq -r '.entries[0] | .session + "|" + .text + "|" + .purpose')" = "worker-1|$COMMAND|Clear the cache" ] \
    || fail "the record lacks the prompt: $(command_run log)"
  assert_absent "$FAKE_ENGINE_ASKED" "approve still asked for a decision"
  if on_page >/dev/null 2>&1; then fail "approve put an item on the page"; fi
  pass "approve everything allows at once and records the command"
}

test_firstmate_decides() {
  new_case decide-allow
  FAKE_DECISION=$'It made this folder.\n\nDECISION: allow - its own cache folder' ask_hook >"$CASE/out"
  [ "$(decision behavior)" = allow ] || fail "an allow decision did not allow: $(cat "$CASE/out")"
  [ "$(logged) $(reason)" = 'allowed firstmate its own cache folder' ] || fail "recorded: $(logged) $(reason)"
  [ "$(jq -r '.action + "|" + .said_just_before' "$FAKE_ENGINE_ASKED")" = "$COMMAND|Clearing the build cache I made." ] \
    || fail "the decision was not given the command and why it was asked: $(cat "$FAKE_ENGINE_ASKED")"

  new_case decide-refuse decide
  FAKE_DECISION='DECISION: refuse - guard S as "${S:?}"' ask_hook >"$CASE/out"
  [ "$(decision behavior)" = deny ] || fail "a refuse decision did not refuse"
  assert_contains "$(decision message)" 'guard S as "${S:?}"' "the session was not given the reason"
  [ "$(logged)" = 'refused firstmate' ] || fail "recorded: $(logged)"
  if on_page >/dev/null 2>&1; then fail "a firstmate decision put an item on the page"; fi
  pass "firstmate decides by default, allows once or refuses with its reason, and never waits on the page"
}

test_no_usable_decision_refuses() {
  local label
  new_case decide-late
  FAKE_ENGINE_SECONDS=20 FM_PERMISSION_DECISION_TIMEOUT=1 FAKE_DECISION='DECISION: allow - late' ask_hook >"$CASE/out"
  [ "$(decision behavior)" = deny ] || fail "a late decision did not refuse: $(cat "$CASE/out")"
  assert_contains "$(decision message)" 'no decision was reached in time' "a late decision gave no reason"
  label=0
  for FAKE_DECISION in 'Sure.' $'DECISION: allow - fine\nAnd one more thing.' 'DECISION: allow' ''; do
    label=$((label + 1))
    new_case "decide-odd-$label"
    export FAKE_DECISION
    ask_hook >"$CASE/out"
    [ "$(decision behavior)" = deny ] || fail "an unreadable decision was not refused: $FAKE_DECISION"
  done
  new_case damaged-setting 'approve everything'
  FAKE_DECISION='DECISION: refuse - no' ask_hook >"$CASE/out"
  [ "$(decision behavior)" = deny ] || fail "a damaged setting did not fall back to a decision"
  pass "a late or unreadable decision refuses, and a damaged setting never approves"
}

test_page_answers() {
  new_case page-approve ask
  start_hook
  wait_for 'the item' on_page
  assert_contains "$(item .title)" "$COMMAND" "the item does not name the command"
  [ "$(item '.options | join(",")')" = Approve,Deny ] || fail "the item's options: $(item .options)"
  [ "$(item .context.askedBy)" = worker-1 ] || fail "the item does not name the session"
  answer_on_page Approve
  wait "$HOOK"
  [ "$(decision behavior)" = allow ] || fail "Approve on the page did not allow: $(cat "$CASE/out")"
  [ "$(item .status) $(item .resultStatus)" = 'closed done' ] || fail "the item was not closed: $(item '')"
  [ "$(logged)" = 'allowed captain' ] || fail "recorded: $(logged)"

  new_case page-other ask
  start_hook
  wait_for 'the item' on_page
  answer_on_page 'Approve it but use trash instead'
  wait "$HOOK"
  [ "$(decision behavior)" = deny ] || fail "free text was taken as approval"
  assert_contains "$(decision message)" 'Approve it but use trash instead' "the session was not given the captain's words"
  pass "Approve on the page allows once, and any other words refuse and are passed on"
}

test_command_answers() {
  local id out status
  new_case command ask
  start_hook
  wait_for 'the prompt' waiting 1
  id=$(command_run list | jq -r '.prompts[0].id')
  out=$(command_run deny "$id" 'keep the cache') || fail "deny failed: $out"
  wait "$HOOK"
  [ "$(decision behavior)" = deny ] || fail "deny did not refuse"
  assert_contains "$(decision message)" 'keep the cache' "the reason did not reach the session"
  waiting 0 || fail "an answered prompt is still listed"
  out=$(command_run approve "$id") && status=0 || status=$?
  expect_code 1 "$status" "approving a prompt that is gone"
  assert_contains "$out" 'nothing was sent' "a late approval did not say that nothing was sent"
  expect_code 2 "$(command_run approve ../../etc >/dev/null 2>&1; echo $?)" "an id that is a path"
  pass "approve and deny answer the waiting prompt, and a prompt that is gone takes nothing"
}

test_settled_in_the_session() {
  local holder
  new_case elsewhere ask
  start_hook
  wait_for 'the item' on_page
  settle_call call_1
  wait "$HOOK"
  [ ! -s "$CASE/out" ] || fail "a prompt settled in the session still got a decision: $(cat "$CASE/out")"
  [ "$(item .status) $(logged)" = 'closed answered session' ] || fail "not closed: $(item .status) $(logged)"

  # Answered on the page in the same moment: the call already has its result.
  new_case both ask
  start_hook
  wait_for 'the item' on_page
  holder=$(cut -f1 "$CASE"/home/state/permission-prompts/open/*/hook)
  kill -STOP "$holder"
  settle_call call_1
  answer_on_page Approve
  kill -CONT "$holder"
  wait "$HOOK"
  [ ! -s "$CASE/out" ] || fail "an answer reached a prompt that was gone: $(cat "$CASE/out")"
  [ "$(item .status) $(item .resultStatus)" = 'closed failed' ] || fail "the late answer was not reported: $(item '')"
  assert_contains "$(item .result)" 'nothing was sent' "the page was not told that nothing was sent"

  new_case signalled ask
  start_hook
  wait_for 'the item' on_page
  # The hook runs in a subshell of this test; signal the holder it recorded.
  kill -TERM "$(cut -f1 "$CASE"/home/state/permission-prompts/open/*/hook)"
  wait "$HOOK"
  [ "$(item .status)" = closed ] || fail "a signalled hook left its item open"
  waiting 0 || fail "a signalled hook left its prompt listed"
  pass "a prompt settled in the session closes its item and sends nothing"
}

test_an_identical_earlier_call_is_not_this_one() {
  new_case repeat ask
  settle_call call_1
  sleep 1.1
  call call_2 Bash "$(jq -cn --arg c "$COMMAND" '{command: $c, description: "Clear the cache"}')"
  start_hook
  wait_for 'the item' on_page
  sleep 1.5
  waiting 1 || fail "the earlier identical call's result closed this prompt"
  answer_on_page Approve
  wait "$HOOK"
  [ "$(decision behavior)" = allow ] || fail "the repeated prompt was not answered"
  pass "an earlier identical call does not stand in for the one waiting"
}

test_a_large_edit_is_shown_and_followed() {
  local text
  new_case large ask
  head -c 200000 /dev/zero | tr '\0' x >"$CASE/big"
  call call_w Write "$(jq -cn --rawfile big "$CASE/big" '{file_path: "/work/.claude/settings.json", content: $big}')"
  start_hook
  wait_for 'the item' on_page
  text=$(command_run list | jq -r '.prompts[0].text')
  assert_contains "$text" '/work/.claude/settings.json' "the prompt does not name the file"
  assert_contains "$text" 'cut here:' "a long prompt was cut without saying so"
  settle_call call_w
  wait "$HOOK"
  [ "$(item .status)" = closed ] || fail "a large edit settled in the session stayed on the page"
  pass "a large file edit names its file, says it was cut, and is still followed to its end"
}

test_setting_change_applies_to_a_waiting_prompt() {
  new_case switch ask
  start_hook
  wait_for 'the item' on_page
  printf 'approve\n' >"$CASE/home/config/permission-prompts"
  wait "$HOOK"
  [ "$(decision behavior) $(item .status)" = 'allow closed' ] || fail "the change did not reach the waiting prompt"
  [ "$(item .closedBy)" = setting ] || fail "setting switch did not attribute close to setting: $(item '')"
  assert_contains "$(item '.closeReason // ""')" 'the setting approves everything' \
    "setting switch closed with wrong reason: $(item '')"

  # Switching ask -> decide closes an already-published card with firstmate's decision.
  new_case switch-decide-allow ask
  FAKE_DECISION='DECISION: allow - safe cache cleanup'
  start_hook
  wait_for 'the item' on_page
  printf 'decide\n' >"$CASE/home/config/permission-prompts"
  wait "$HOOK"
  [ "$(decision behavior) $(item .status) $(item .closedBy)" = 'allow closed firstmate' ] \
    || fail "decide allow switch did not close as firstmate: $(item '')"
  assert_contains "$(item '.closeReason // ""')" 'Allowed by firstmate: safe cache cleanup' \
    "decide allow switch closed with wrong reason: $(item '')"

  new_case switch-decide-refuse ask
  FAKE_DECISION='DECISION: refuse - too risky'
  start_hook
  wait_for 'the item' on_page
  printf 'decide\n' >"$CASE/home/config/permission-prompts"
  wait "$HOOK"
  [ "$(decision behavior) $(item .status) $(item .closedBy)" = 'deny closed firstmate' ] \
    || fail "decide refuse switch did not close as firstmate: $(item '')"
  assert_contains "$(item '.closeReason // ""')" 'Refused by firstmate: too risky' \
    "decide refuse switch closed with wrong reason: $(item '')"
  pass "changing the setting settles a prompt that is already waiting"
}

test_questions_wait_for_the_captain() {
  local one two k1 k2
  local -a keys=()
  one='{"questions":[{"question":"Which color?","options":[{"label":"Blue"},{"label":"Green"}],"multiSelect":false}]}'
  two='{"questions":[{"question":"Which color?\nPick one.","options":[{"label":"Blue"},{"label":"Green"}]},{"question":"Which size?","options":[{"label":"Big\nand tall"}]}]}'
  new_case question approve
  call call_q AskUserQuestion "$one"
  start_hook
  wait_for 'the question' on_page
  [ "$(item '.options | join(",")')" = Blue,Green ] || fail "the question's options: $(item .options)"
  answer_on_page Green
  wait "$HOOK"
  [ "$(decision behavior) $(jq -r '.hookSpecificOutput.decision.updatedInput.answers["Which color?"]' "$CASE/out")" = 'allow Green' ] \
    || fail "the answer did not reach the session: $(cat "$CASE/out")"

  new_case questions approve
  call call_q AskUserQuestion "$two"
  FAKE_ADD_SECOND_SECONDS=0.5 start_hook
  wait_cards 2
  [ "$(command_run list | jq -r '.prompts[0].answerable')" = true ] || fail "a two-question form was not offered to the page"
  [ "$(on_page | wc -l)" = 2 ] || fail "the form did not get one card per question: $(on_page)"
  keys=()
  while IFS= read -r k; do keys+=("$k"); done < <(card_keys)
  k1=${keys[0]} k2=${keys[1]}
  [ "$(card "$k1" '.options | join(",")')" = Blue,Green ] || fail "the first card's options: $(card "$k1" .options)"
  [ "$(card "$k2" '.options | join(",")')" = $'Big\nand tall' ] || fail "the second card's options: $(card "$k2" .options)"
  assert_contains "$(card "$k2" .title)" '2 of 2' "the cards do not say which question each is"
  if command_run answer "$(command_run list | jq -r '.prompts[0].id')" Blue >/dev/null; then fail "two questions took one answer"; fi
  answer_card "$k1" Green
  sleep 1.5
  [ ! -s "$CASE/out" ] || fail "the form was answered with a question still open: $(cat "$CASE/out")"
  answer_card "$k2" Big
  wait "$HOOK"
  [ "$(decision behavior)" = allow ] || fail "the form's answers did not reach the session: $(cat "$CASE/out")"
  [ "$(jq -c '.hookSpecificOutput.decision.updatedInput.answers' "$CASE/out")" = '{"Which color?\nPick one.":"Green","Which size?":"Big"}' ] \
    || fail "the structured answers: $(cat "$CASE/out")"
  [ "$(card "$k1" .status)$(card "$k2" .status)" = 'closedclosed' ] \
    || fail "the cards stayed open: $(card "$k1" .status) $(card "$k2" .status)"
  pass "questions go to the page whatever the setting, one card per question, and the form is answered once"
}

test_several_pick_questions() {
  # Claude Code's AskUserQuestion schema requires answers[question] to be a
  # string. Empirically verified against Claude Code 2.1.358: interactive
  # multiSelect formats each pick verbatim unless it contains `,` or `"`, in
  # which case it is JSON-quoted, joined with ", "; passing that exact format
  # from a PermissionRequest hook makes Claude match the picks as exact options.
  local form comma_form quotes_form id key
  form='{"questions":[{"question":"Which colors?","options":[{"label":"Blue"},{"label":"Green"},{"label":"Red"}],"multiSelect":true}]}'
  comma_form='{"questions":[{"question":"Which flavors?","options":[{"label":"Alpha, beta"},{"label":"Gamma"},{"label":"Delta"}],"multiSelect":true}]}'
  quotes_form='{"questions":[{"question":"Which labels?","options":[{"label":"Say \"hi\", now"},{"label":"Delta"}],"multiSelect":true}]}'

  new_case multi-two approve
  call call_q AskUserQuestion "$form"
  start_hook
  wait_for 'the several-pick card' on_page
  [ "$(command_run list | jq -r '.prompts[0].answerable')" = true ] || fail "a several-pick question was not answerable"
  [ "$(item .several)" = true ] || fail "a several-pick question was not published with --several: $(item '')"
  [ "$(item '.options | join(",")')" = Blue,Green,Red ] || fail "the several-pick options: $(item .options)"
  id=$(command_run list | jq -r '.prompts[0].id')
  if command_run answer "$id" Blue >/dev/null; then fail "a several-pick question took a single-text command answer"; fi
  key=$(card_keys)
  answer_card_picks "$key" '["Blue","Red"]'
  wait "$HOOK"
  [ "$(decision behavior)" = allow ] || fail "two picks did not allow: $(cat "$CASE/out")"
  [ "$(jq -c '.hookSpecificOutput.decision.updatedInput.answers' "$CASE/out")" = '{"Which colors?":"Blue, Red"}' ] \
    || fail "two picks answers: $(cat "$CASE/out")"
  [ "$(item .status) $(item .resultStatus)" = 'closed done' ] || fail "the card was not closed: $(item '')"

  # A label containing a comma: Quarterdeck stores structured .item.picks and a
  # flat display .item.answer ("Alpha, beta, Delta"). The hook must read picks
  # directly (never splitting .item.answer on commas) and quote the comma label.
  new_case multi-comma approve
  call call_q AskUserQuestion "$comma_form"
  start_hook
  wait_for 'the comma-label card' on_page
  key=$(card_keys)
  answer_card_picks "$key" '["Alpha, beta","Delta"]' 'Alpha, beta, Delta'
  wait "$HOOK"
  [ "$(decision behavior)" = allow ] || fail "comma-label picks did not allow: $(cat "$CASE/out")"
  [ "$(jq -r '.hookSpecificOutput.decision.updatedInput.answers["Which flavors?"]' "$CASE/out")" = '"Alpha, beta", Delta' ] \
    || fail "comma-label picks format: $(cat "$CASE/out")"

  # A single pick whose label contains a comma is still JSON-quoted, matching
  # Claude Code's interactive multiSelect output.
  new_case multi-single-comma approve
  call call_q AskUserQuestion "$comma_form"
  start_hook
  wait_for 'the single comma-label card' on_page
  key=$(card_keys)
  answer_card_picks "$key" '["Alpha, beta"]' 'Alpha, beta'
  wait "$HOOK"
  [ "$(jq -r '.hookSpecificOutput.decision.updatedInput.answers["Which flavors?"]' "$CASE/out")" = '"Alpha, beta"' ] \
    || fail "single comma-label pick format: $(cat "$CASE/out")"

  # A label containing both quotes and a comma is JSON-quoted with escapes.
  new_case multi-quotes approve
  call call_q AskUserQuestion "$quotes_form"
  start_hook
  wait_for 'the quoted-label card' on_page
  key=$(card_keys)
  answer_card_picks "$key" '["Say \"hi\", now","Delta"]'
  wait "$HOOK"
  [ "$(jq -r '.hookSpecificOutput.decision.updatedInput.answers["Which labels?"]' "$CASE/out")" = '"Say \"hi\", now", Delta' ] \
    || fail "quoted-label picks format: $(cat "$CASE/out")"
  pass "several-pick questions publish with --several and return structured picks including comma labels"
}

test_mixed_one_pick_and_several_pick_form() {
  local mixed k1 k2
  local -a keys=()
  mixed='{"questions":[{"question":"Which color?","options":[{"label":"Blue"},{"label":"Green"}],"multiSelect":false},{"question":"Which flavors?","options":[{"label":"Alpha, beta"},{"label":"Gamma"},{"label":"Delta"}],"multiSelect":true}]}'
  new_case mixed-answerable approve
  call call_q AskUserQuestion "$mixed"
  start_hook
  wait_cards 2
  [ "$(command_run list | jq -r '.prompts[0].answerable')" = true ] || fail "a mixed form was not answerable"
  [ "$(on_page | wc -l)" = 2 ] || fail "a mixed form did not get two cards: $(on_page)"
  keys=()
  while IFS= read -r k; do keys+=("$k"); done < <(card_keys)
  k1=${keys[0]} k2=${keys[1]}
  [ "$(card "$k1" .several)" = false ] || fail "the one-pick card in a mixed form got --several: $(card "$k1" '')"
  [ "$(card "$k2" .several)" = true ] || fail "the several-pick card in a mixed form lacked --several: $(card "$k2" '')"
  [ "$(card "$k1" '.options | join(",")')" = Blue,Green ] || fail "mixed card 1 options: $(card "$k1" .options)"
  [ "$(card "$k2" '.options | join("|")')" = 'Alpha, beta|Gamma|Delta' ] || fail "mixed card 2 options: $(card "$k2" .options)"
  answer_card "$k1" Green
  sleep 1.5
  [ ! -s "$CASE/out" ] || fail "a mixed form answered before the several-pick card had picks: $(cat "$CASE/out")"
  answer_card_picks "$k2" '["Alpha, beta","Delta"]' 'Alpha, beta, Delta'
  wait "$HOOK"
  [ "$(decision behavior)" = allow ] || fail "a mixed form did not allow: $(cat "$CASE/out")"
  [ "$(jq -r '.hookSpecificOutput.decision.updatedInput.answers["Which color?"]' "$CASE/out")" = Green ] \
    || fail "mixed form one-pick answer: $(cat "$CASE/out")"
  [ "$(jq -r '.hookSpecificOutput.decision.updatedInput.answers["Which flavors?"]' "$CASE/out")" = '"Alpha, beta", Delta' ] \
    || fail "mixed form several-pick answer: $(cat "$CASE/out")"
  [ "$(card "$k1" .status)$(card "$k2" .status)" = 'closedclosed' ] \
    || fail "mixed form cards stayed open: $(card "$k1" .status) $(card "$k2" .status)"
  pass "a form mixing one-pick and several-pick questions is answered in full from the page"
}

test_older_quarterdeck_keeps_several_pick_text_only() {
  local form mixed id
  form='{"questions":[{"question":"Which color?","options":[{"label":"Blue"},{"label":"Green"}],"multiSelect":true}]}'
  mixed='{"questions":[{"question":"Which color?","options":[{"label":"Blue"}]},{"question":"Pick toppings?","options":[{"label":"X"}],"multiSelect":true}]}'
  new_case multiselect-old approve
  call call_q AskUserQuestion "$form"
  FAKE_PAGE_NO_SEVERAL=1 start_hook
  wait_for 'the form' on_page
  [ "$(command_run list | jq -r '.prompts[0].answerable')" = false ] || fail "older Quarterdeck offered a several-pick form as answerable"
  [ "$(item .several)" = false ] || fail "older Quarterdeck received --several: $(item '')"
  [ "$(item '.options | length')" = 0 ] || fail "older Quarterdeck card offered options: $(item .options)"
  assert_contains "$(item .body)" 'Answer this one in the session itself.' "older Quarterdeck did not say to answer in the session"
  id=$(command_run list | jq -r '.prompts[0].id')
  if command_run answer "$id" Blue >/dev/null; then fail "a several-pick form took a one-text answer"; fi
  settle_call call_q
  wait "$HOOK"
  [ "$(item .status)" = closed ] || fail "the several-pick form answered in the session stayed on the page"

  new_case mixed-old approve
  call call_q AskUserQuestion "$mixed"
  FAKE_PAGE_NO_SEVERAL=1 start_hook
  wait_for 'the mixed form' on_page
  [ "$(command_run list | jq -r '.prompts[0].answerable')" = false ] || fail "older Quarterdeck offered a mixed form as answerable"
  [ "$(on_page | wc -l)" = 1 ] || fail "older Quarterdeck gave a mixed form more than one text card"
  [ "$(item .several)" = false ] || fail "older Quarterdeck mixed card received --several"
  [ "$(item '.options | length')" = 0 ] || fail "older Quarterdeck mixed card offered options"
  settle_call call_q
  wait "$HOOK"
  [ "$(item .status)" = closed ] || fail "the mixed form answered in the session stayed on the page"
  pass "an older Quarterdeck lacking --several keeps today's text-only card for the whole form"
}

test_malformed_several_pick_answers_are_ignored() {
  local form key file
  form='{"questions":[{"question":"Which colors?","options":[{"label":"Blue"},{"label":"Green"},{"label":"Red"}],"multiSelect":true}]}'

  # Every malformed shape is ignored while waiting, and a valid re-answer still works.
  new_case multi-malformed approve
  call call_q AskUserQuestion "$form"
  start_hook
  wait_for 'the card' on_page
  key=$(card_keys)
  file=$(card_file "$key")
  cp "$file" "$CASE/card.open.json"

  # 1. Unknown option pick
  answer_card_picks "$key" '["Blue","Purple"]'
  sleep 1.3
  [ ! -s "$CASE/out" ] || fail "an unknown pick produced an answer: $(cat "$CASE/out")"

  # 2. Empty pick list
  answer_card_picks "$key" '[]' ''
  sleep 1.3
  [ ! -s "$CASE/out" ] || fail "an empty pick list produced an answer: $(cat "$CASE/out")"

  # 3. Text-only answer with no picks array
  cp "$CASE/card.open.json" "$file"
  answer_card "$key" 'Blue, Red'
  sleep 1.3
  [ ! -s "$CASE/out" ] || fail "a text-only answer without picks was accepted for multiSelect: $(cat "$CASE/out")"

  # 4. Non-array picks, non-string pick, and duplicate picks
  for bad in '"Blue"' '["Blue",42]' '["Blue","Blue"]'; do
    cp "$CASE/card.open.json" "$file"
    answer_card_picks "$key" "$bad" 'Blue'
    sleep 1.3
    [ ! -s "$CASE/out" ] || fail "malformed picks ($bad) produced an answer: $(cat "$CASE/out")"
  done

  # 5. Malformed non-JSON record
  printf 'not json\n' >"$file"
  sleep 1.3
  [ ! -s "$CASE/out" ] || fail "a malformed non-JSON record produced an answer: $(cat "$CASE/out")"

  # Replacing with valid picks still succeeds.
  cp "$CASE/card.open.json" "$file"
  answer_card_picks "$key" '["Blue","Red"]'
  wait "$HOOK"
  [ "$(decision behavior)" = allow ] || fail "valid picks after malformed ones did not allow: $(cat "$CASE/out")"
  [ "$(jq -r '.hookSpecificOutput.decision.updatedInput.answers["Which colors?"]' "$CASE/out")" = 'Blue, Red' ] \
    || fail "valid picks answer after recovery: $(cat "$CASE/out")"

  # Safe fallback: when a bad pick is never replaced and the session settles on
  # screen, nothing is sent to Claude and the card closes cleanly.
  new_case multi-bad-fallback approve
  call call_q AskUserQuestion "$form"
  start_hook
  wait_for 'the fallback card' on_page
  key=$(card_keys)
  answer_card_picks "$key" '["Purple"]'
  sleep 1.3
  [ ! -s "$CASE/out" ] || fail "a bad pick produced an answer before fallback: $(cat "$CASE/out")"
  settle_call call_q
  wait "$HOOK"
  [ ! -s "$CASE/out" ] || fail "a bad pick produced a decision on session settle: $(cat "$CASE/out")"
  [ "$(item .status) $(logged)" = 'closed answered session' ] || fail "fallback close: $(item .status) $(logged)"
  pass "unknown, empty, text-only, duplicate, and malformed pick records are never turned into answers"
}

test_real_quarterdeck_several_picks() {
  local qd mixed k1 k2 show1 show2
  local -a keys=()
  qd=$(command -v firstmate-quarterdeck 2>/dev/null || true)
  if [ -z "$qd" ] || ! "$qd" add --help 2>/dev/null | grep -q -- '--several'; then
    pass "real firstmate-quarterdeck --several not installed (skipped live CLI integration)"
    return 0
  fi
  mixed='{"questions":[{"question":"Which color?","options":[{"label":"Blue"},{"label":"Green"}],"multiSelect":false},{"question":"Which flavors?","options":[{"label":"Alpha, beta"},{"label":"Gamma"},{"label":"Delta"}],"multiSelect":true}]}'
  new_case real-qd-mixed approve
  printf 'cli=firstmate-quarterdeck\nhome-id=test-home\nlabel=Test home\n' >"$CASE/home/config/quarterdeck"
  call call_q AskUserQuestion "$mixed"
  start_hook
  wait_cards 2
  keys=()
  while IFS= read -r k; do keys+=("$k"); done < <(card_keys)
  k1=${keys[0]} k2=${keys[1]}
  show1=$(QUARTERDECK_HOME="$CASE/ledger" "$qd" show "$k1" --json) || fail "show card 1 failed"
  show2=$(QUARTERDECK_HOME="$CASE/ledger" "$qd" show "$k2" --json) || fail "show card 2 failed"
  [ "$(jq -r '.item.several // false' <<<"$show1")" = false ] || fail "real Quarterdeck card 1 set several: $show1"
  [ "$(jq -r '.item.several // false' <<<"$show2")" = true ] || fail "real Quarterdeck card 2 lacked several: $show2"
  [ "$(jq -r '.item.options | join("|")' <<<"$show2")" = 'Alpha, beta|Gamma|Delta' ] \
    || fail "real Quarterdeck card 2 options: $show2"
  QUARTERDECK_HOME="$CASE/ledger" "$qd" answer "$k1" Green >/dev/null || fail "answer card 1 failed"
  QUARTERDECK_HOME="$CASE/ledger" "$qd" answer "$k2" --pick 'Alpha, beta' --pick 'Delta' >/dev/null \
    || fail "answer card 2 failed"
  wait "$HOOK"
  [ "$(decision behavior)" = allow ] || fail "real Quarterdeck mixed form did not allow: $(cat "$CASE/out")"
  [ "$(jq -r '.hookSpecificOutput.decision.updatedInput.answers["Which color?"]' "$CASE/out")" = Green ] \
    || fail "real Quarterdeck card 1 answer: $(cat "$CASE/out")"
  [ "$(jq -r '.hookSpecificOutput.decision.updatedInput.answers["Which flavors?"]' "$CASE/out")" = '"Alpha, beta", Delta' ] \
    || fail "real Quarterdeck card 2 answer: $(cat "$CASE/out")"
  show1=$(QUARTERDECK_HOME="$CASE/ledger" "$qd" show "$k1" --json)
  show2=$(QUARTERDECK_HOME="$CASE/ledger" "$qd" show "$k2" --json)
  [ "$(jq -r '.item.status' <<<"$show1")$(jq -r '.item.status' <<<"$show2")" = 'closedclosed' ] \
    || fail "real Quarterdeck cards stayed open: $show1 / $show2"
  [ "$(jq -r '.item.resultStatus' <<<"$show1")$(jq -r '.item.resultStatus' <<<"$show2")" = 'donedone' ] \
    || fail "real Quarterdeck cards lacked done result: $show1 / $show2"
  pass "real firstmate-quarterdeck in an isolated QUARTERDECK_HOME round-trips a mixed form with comma labels"
}

test_a_form_answered_in_the_session_closes_its_cards() {
  local two k1 k2
  local -a keys=()
  two='{"questions":[{"question":"Which color?","options":[{"label":"Blue"}]},{"question":"Which size?","options":[{"label":"Big"}]}]}'
  new_case form-elsewhere approve
  call call_q AskUserQuestion "$two"
  start_hook
  wait_cards 2
  keys=()
  while IFS= read -r k; do keys+=("$k"); done < <(card_keys)
  k1=${keys[0]} k2=${keys[1]}
  answer_card "$k1" Blue
  settle_call call_q
  wait "$HOOK"
  [ ! -s "$CASE/out" ] || fail "a form settled in the session still got a decision: $(cat "$CASE/out")"
  [ "$(card "$k1" .status)$(card "$k2" .status)" = 'closedclosed' ] \
    || fail "the cards stayed open: $(card "$k1" .status) $(card "$k2" .status)"
  [ "$(card "$k1" .acknowledged) $(card "$k1" .resultStatus)" = 'true failed' ] \
    || fail "the answered card was not told: $(card "$k1" '')"
  assert_contains "$(card "$k1" .result)" 'nothing was sent' "the answered card was not told that nothing was sent"
  [ "$(card "$k2" .acknowledged) $(card "$k2" .result)" = 'null null' ] \
    || fail "the unanswered card was given a result: $(card "$k2" '')"
  [ "$(logged)" = 'answered session' ] || fail "recorded: $(logged)"
  pass "a form answered in the session sends nothing, closes its cards, and tells the answered one"
}

test_sweep_and_waiting_period() {
  local holder
  new_case swept ask
  FM_PERMISSION_PUBLISH_AFTER=60 start_hook
  wait_for 'the prompt' waiting 1
  sleep 1.5
  if on_page >/dev/null 2>&1; then fail "the item was published before the waiting period"; fi
  kill -KILL "$(cut -f1 "$CASE"/home/state/permission-prompts/open/*/hook)"
  wait "$HOOK" 2>/dev/null

  start_hook
  wait_for 'the item' on_page
  holder=$(cut -f1 "$CASE"/home/state/permission-prompts/open/*/hook)
  [ "$(command_run sweep | jq .closed)" = 0 ] || fail "sweep closed a live prompt"
  kill -KILL "$holder"
  wait "$HOOK" 2>/dev/null
  waiting 0 || fail "a prompt with no session is still listed"
  [ "$(command_run sweep | jq .closed)" = 1 ] || fail "sweep did not close the dead prompt"
  [ "$(item .status) $(logged)" = 'closed ended session' ] || fail "sweep left: $(item .status) $(logged)"
  [ "$(item .closedBy): $(item .closeReason)" = 'session: That prompt is no longer showing, so nothing was sent.' ] \
    || fail "sweep did not say who closed the unanswered item and why: $(item '')"
  pass "an item appears only after the waiting period, and sweep closes one whose session is gone"
}

test_a_page_that_fails_or_hangs() {
  new_case page-flags ask
  FAKE_PAGE_FLAGS=none start_hook
  wait_for 'the item' on_page
  [ "$(item .context)" = null ] || fail "a flag the page does not declare was passed: $(item .context)"
  FAKE_PAGE_FLAGS=none answer_on_page Approve
  wait "$HOOK"
  [ "$(decision behavior) $(item .status) $(item .result)" = 'allow closed null' ] || fail "a page with no flags: $(item '')"

  new_case page-resolve-fails ask
  start_hook
  wait_for 'the item' on_page
  : >"$FAKE_RESOLVE_FAIL"
  answer_on_page Approve
  wait "$HOOK"
  [ "$(decision behavior)" = allow ] || fail "a page that failed to close held back the decision: $(cat "$CASE/out")"
  [ "$(item .status)" != closed ] || fail "the failed resolve was not left open"
  waiting 0 || fail "a settled prompt is still listed as waiting"
  if command_run approve "$(basename "$CASE"/home/state/permission-prompts/open/*)" >/dev/null; then fail "a settled prompt took an answer"; fi
  [ "$(command_run sweep | jq .closed)" = 1 ] || fail "sweep did not retry the close"
  [ "$(item .status) $(command_run log | jq '.entries | length')" = 'closed 1' ] || fail "after the retry: $(item .status), $(command_run log)"
  [ "$(command_run sweep | jq .closed)" = 0 ] || fail "a closed item was closed twice"

  new_case page-hangs ask
  FM_PERMISSION_CLI_TIMEOUT=1 start_hook
  wait_for 'the item' on_page
  : >"$FAKE_RESOLVE_HANG"
  answer_on_page Approve
  wait "$HOOK"
  [ "$(decision behavior)" = allow ] || fail "a hung page held back the decision: $(cat "$CASE/out")"
  pass "a page without the flags, that fails to close, or that hangs, neither loses nor delays the decision"
}

test_a_home_without_the_id_never_reaches_the_page() {
  local owner id
  new_case id-owner
  owner=$CASE/home
  new_case id-refused ask
  export QUARTERDECK_HOME="$TMP_ROOT/id-owner/ledger"
  bash -c '. "$1/bin/fm-wake-lib.sh"; . "$1/bin/fm-quarterdeck-lib.sh"; fm_quarterdeck_claim "$2" test-home' _ "$ROOT" "$owner" \
    || fail "the owner could not claim its id"
  start_hook
  wait_for 'the prompt' waiting 1
  wait_for 'the refusal' grep -q 'belongs to another home' "$CASE/err"
  sleep 2.2
  if on_page >/dev/null 2>&1; then fail "a prompt went on the page under another home's id"; fi
  [ "$(grep -c 'belongs to another home' "$CASE/err")" = 1 ] || fail "the refusal was repeated: $(cat "$CASE/err")"
  id=$(command_run list | jq -r '.prompts[0].id')
  command_run approve "$id" >/dev/null || fail "approve failed in a refused home"
  wait "$HOOK"
  [ "$(decision behavior)" = allow ] || fail "a refused home's prompt could not be answered"
  pass "a home whose id another home owns keeps its prompts off the page and still answerable"
}

test_no_page_and_no_home() {
  local id
  new_case no-page ask
  rm "$CASE/home"/config/quarterdeck
  start_hook
  wait_for 'the prompt' waiting 1
  sleep 1.2
  if on_page >/dev/null 2>&1; then fail "an item was published with the page off"; fi
  id=$(command_run list | jq -r '.prompts[0].id')
  command_run approve "$id" >/dev/null || fail "approve failed with the page off"
  wait "$HOOK"
  [ "$(decision behavior)" = allow ] || fail "the command did not answer with the page off"

  new_case no-home
  rmdir "$CASE/home/state"
  [ -z "$(ask_hook)" ] || fail "a checkout that is not a home answered a prompt"
  mkdir "$CASE/home/state"
  PAYLOAD=$(jq -c '. + {cursor_version: "1"}' <<<"$PAYLOAD")
  [ -z "$(ask_hook)" ] || fail "another host's payload was answered"
  PAYLOAD='not json'
  [ -z "$(ask_hook)" ] || fail "an unreadable payload was answered"
  pass "the command answers with the page off, and a payload that is not ours is left alone"
}

test_fleet_view() {
  new_case fleet approve
  ask_hook >/dev/null
  mkdir -p "$CASE/mate"
  cp -r "$CASE/home/state" "$CASE/mate/state"
  printf 'kind=secondmate\nhome=%s\n' "$CASE/mate" >"$CASE/home/state/mate-1.meta"
  [ "$(command_run log | jq '.entries | length') $(command_run log --fleet | jq '.entries | length')" = '1 2' ] \
    || fail "--fleet did not add the second mate's home"
  [ "$(command_run log --fleet --limit 1 | jq '.entries | length')" = 1 ] || fail "--limit was ignored"
  pass "the fleet view adds the local second mates' homes"
}

test_approve_everything
test_firstmate_decides
test_no_usable_decision_refuses
test_page_answers
test_command_answers
test_settled_in_the_session
test_an_identical_earlier_call_is_not_this_one
test_a_large_edit_is_shown_and_followed
test_setting_change_applies_to_a_waiting_prompt
test_questions_wait_for_the_captain
test_several_pick_questions
test_mixed_one_pick_and_several_pick_form
test_older_quarterdeck_keeps_several_pick_text_only
test_malformed_several_pick_answers_are_ignored
test_real_quarterdeck_several_picks
test_a_form_answered_in_the_session_closes_its_cards
test_sweep_and_waiting_period
test_a_page_that_fails_or_hangs
test_a_home_without_the_id_never_reaches_the_page
test_no_page_and_no_home
test_fleet_view
