#!/usr/bin/env bash
# Behavior tests for bin/fm-deploy.sh: what lets merged work deploy by itself,
# what holds it, the switch, and that one commit is handed over only once. The
# Plan, GitHub, no-mistakes' record, the clock and the steer are all fakes.
set -u

# shellcheck source=tests/dispatcher-helpers.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/dispatcher-helpers.sh"
trap fm_test_cleanup EXIT
command -v python3 >/dev/null 2>&1 || { echo "skip: python3 not found"; exit 0; }
command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; exit 0; }

# Stateful fake Quarterdeck CLI backed by $FM_HOME/page.json, also logging each
# `add` line to $FM_HOME/page.log for dispatcher assertions.
cat > "$FAKEBIN/firstmate-quarterdeck" <<'SH'
#!/usr/bin/env bash
set -u
cmd=${1:-}; shift || true
case "$cmd ${1:-}" in
  "add --help")
    printf 'flags:\n  --kind <v>  question, action, or info\n  --label <v>  label\n  --action <v>  (backlog, someday, recheck, now, next, drop, already_done)\n  --raised-at <v>  ts\n  --topic <v>  short id\n  --topic-title <v>  plain title\n  --made-row  created row\n'
    exit 0 ;;
  "resolve --help")
    printf 'flags:\n  --reason <v>  reason\n  --by <v>  who\n  --decision <v>  decision\n'
    exit 0 ;;
  "wait --help") exit 0 ;;
esac
[ ! -e "$FM_HOME/page-down" ] || exit 1
store="$FM_HOME/page.json"
[ -f "$store" ] || printf '[]\n' > "$store"
case "$cmd" in
  add)
    key=$1; shift
    title='' kind='question' session='' topic='' topic_title='' body=''
    options=()
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --title) title=$2; shift 2 ;;
        --kind) kind=$2; shift 2 ;;
        --session) session=$2; shift 2 ;;
        --topic) topic=$2; shift 2 ;;
        --topic-title) topic_title=$2; shift 2 ;;
        --option) options+=("$2"); shift 2 ;;
        --body) [ "$2" = - ] && body=$(cat) || body=$2; shift 2 ;;
        --label|--action|--link|--document|--snoozed-until|--raised-at|--about|--context) shift 2 ;;
        --made-row|--several|--no-several|--json) shift ;;
        *) shift ;;
      esac
    done
    printf 'add %s --title %s\t%s\n' "$key" "$title" "$(tr '\n' ' ' <<< "$body")" >> "$FM_HOME/page.log"
    opts_json=$(jq -cn '$ARGS.positional' --args ${options[@]+"${options[@]}"})
    jq -c --arg k "$key" --arg t "$title" --arg kind "$kind" --arg s "$session" \
      --arg topic "$topic" --arg tt "$topic_title" --arg b "$body" --argjson opts "$opts_json" '
      (. | map(select(.key != $k))) + [{key: $k, title: $t, kind: $kind, session: $s,
        topic: $topic, topicTitle: $tt, options: $opts, body: $b, status: "open", answer: ""}]' \
      "$store" > "$store.tmp" && mv -f "$store.tmp" "$store"
    ;;
  show)
    key=$1
    item=$(jq -c --arg k "$key" '[.[] | select(.key == $k)][0] // empty' "$store")
    [ -n "$item" ] || { printf 'no item with key %s\n' "$key" >&2; exit 1; }
    jq -cn --argjson item "$item" '{item: $item}'
    ;;
  list)
    status=open
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --status) status=$2; shift 2 ;;
        *) shift ;;
      esac
    done
    if [ "$status" = all ]; then
      jq -c '{items: .}' "$store"
    else
      jq -c --arg st "$status" '{items: [.[] | select(.status == $st)]}' "$store"
    fi
    ;;
  resolve)
    key=$1
    jq -c --arg k "$key" 'map(if .key == $k then .status = "closed" else . end)' "$store" > "$store.tmp" && mv -f "$store.tmp" "$store"
    ;;
  ack|result) ;;
esac
exit 0
SH
chmod +x "$FAKEBIN/firstmate-quarterdeck"

# The real scripts, with only the steer replaced: it records each delivery id
# and text, send-down makes it fail with the status it holds (1 when empty), and
# it waits while send-hold exists.
REAL_ROOT=$ROOT
ROOT="$TMP_ROOT/root"
mkdir -p "$ROOT/bin"
ln -s "$REAL_ROOT"/* "$REAL_ROOT/.tasks.toml" "$ROOT/" 2>/dev/null || true
ln -s "$REAL_ROOT"/bin/* "$ROOT/bin/" 2>/dev/null || true
rm -f "$ROOT/bin/fm-send.sh"
cat > "$ROOT/bin/fm-send.sh" <<'SH'
#!/usr/bin/env bash
while [ -e "$FM_HOME/send-hold" ]; do sleep 0.1; done
if [ -e "$FM_HOME/send-down" ]; then code=$(cat "$FM_HOME/send-down"); exit "${code:-1}"; fi
printf '%s %s %s\n' "$1" "$2" "$3" >> "$FM_HOME/sent"
printf '%s\n' "$4" >> "$FM_HOME/sent-text"
SH
cat > "$FAKEBIN/work-axi" <<'SH'
#!/usr/bin/env bash
[ "$1 $2 $4" = "project show --json" ] && cat "$FM_HOME/plan/$3.json" 2>/dev/null
SH
cat > "$FAKEBIN/gh" <<'SH'
#!/usr/bin/env bash
echo "$3" >> "$FM_HOME/gh.log"
[ "$1 $2" = "pr view" ] && cat "$FM_HOME/gh/${3##*/}.json" 2>/dev/null
SH
chmod +x "$ROOT/bin/fm-send.sh" "$FAKEBIN/work-axi" "$FAKEBIN/gh"

NOW=1800000000
export FM_DEPLOY_NOW=$NOW
LIVE=$(printf 'a%.0s' {1..40}) NEW=$(printf 'b%.0s' {1..40}) OLD=$(printf 'c%.0s' {1..40}) HEAD=$(printf 'd%.0s' {1..40})
PR=https://github.com/example/demo/pull

deploy() { bash "$ROOT/bin/fm-deploy.sh" "$@"; }
sends() { cat "$FM_HOME/sent" 2>/dev/null | grep -c . || true; }

# plan <jq filter over the project>; the default is a project that may deploy.
plan() {
  jq -cn '{project: {name: "demo", deploy_how: "command", deploy_command: "./ship-it", deploy_undo: "./ship-it --previous", deploy_ask: "never"}}' \
    | jq -c "${1:-.}" > "$FM_HOME/plan/demo.json"
}
# github <pr number> <merge commit> <jq filter over the pull request>
github() {
  jq -cn --arg h "$HEAD" --arg c "$2" '{state: "MERGED", headRefOid: $h, mergeCommit: {oid: $c}, body: "",
    statusCheckRollup: [{status: "COMPLETED", conclusion: "SUCCESS"}]}' | jq -c "${3:-.}" > "$FM_HOME/gh/$1.json"
}
# signal <jq filter over the signal>: the checker's facts, one merge an hour old
signal() {
  jq -cn --arg l "$LIVE" --arg n "$NEW" --arg pr "$PR/7" --argjson now "$NOW" '{schema: "fm-deploy-ready.v1", project: "demo", at: $now,
    live: $l, commit: $n, arrived: [], merges: [{commit: $n, url: $pr, merged_at: ($now - 3600), files: ["src/app.py"],
      tasks: [{key: "alpha", type: "bug", urgent: false, waits: []}]}]}' | jq -c "${1:-.}"
}
ready_home() {  # <name>: a home whose project has everything a deploy needs
  new_home "$1"
  mkdir -p "$FM_HOME/plan" "$FM_HOME/gh" "$FM_HOME/estate/state" "$FM_HOME/nm"
  export NM_HOME="$FM_HOME/nm"
  printf -- '- mate - Runs demo (home: %s; scope: demo work; projects: demo, other; added 2026-01-01)\n' "$FM_HOME/estate" > "$FM_HOME/data/secondmates.md"
  echo 'demo on' > "$FM_HOME/config/auto-deploy"
  plan
  github 7 "$NEW"
}
answer() { deploy run demo | jq -r '.verdict + ": " + .summary'; }
held() {  # <signal filter> <expected reason> <what>
  signal "$1" | deploy raise || fail "$3: the signal was refused"
  local got; got=$(answer)
  assert_contains "$got" "held: " "$3 did not hold the deploy"
  assert_contains "$got" "$2" "$3 did not say why"
  is "$(sends)" 0 "$3 still deployed"
}

# --- ready, once ----------------------------------------------------------------
ready_home ready
signal | deploy raise || fail "a good signal was refused"
is "$(queued)" 1 "a ready project raises one wake"
assert_contains "$(cat "$S/.wake-queue")" 'deploy-ready:demo' "the wake names the project"
signal | deploy raise
is "$(queued)" 1 "the same signal does not raise again within the hour"
FM_DEPLOY_NOW=$((NOW + 3600)) deploy raise < <(signal)
is "$(queued)" 2 "a project still waiting an hour later raises again"
assert_contains "$(answer)" "started: demo ${NEW:0:12} was handed to mate to deploy (checks: GitHub checks)" "a ready project was not deployed"
is "$(sends)" 1 "one deploy is one steer"
assert_contains "$(cat "$FM_HOME/sent-text")" './ship-it' "the job carries the project's own command"
assert_contains "$(cat "$FM_HOME/sent-text")" "$NEW" "the job names the commit"
is "$(deploy open | jq -r '.project + " " + .commit + " " + .state')" "demo $NEW sent" "the deploy is open until it is seen live"
assert_contains "$(answer)" 'already handed over' "a repeated signal was not recognised"
is "$(sends)" 1 "the same commit was deployed twice"
pass "a ready project is handed to its estate once"

signal ".commit = \"$OLD\" | .merges[0].commit = \"$OLD\"" | deploy raise
github 7 "$OLD"
assert_contains "$(answer)" "the deploy of ${NEW:0:12} is not live yet" "a second deploy started beside an open one"
id=$(deploy open | jq -r .id)
signal ".commit = \"$OLD\" | .merges[0].commit = \"$OLD\" | .arrived = [\"$id\"]" | deploy raise
is "$(deploy open)" '' "a deploy seen live is still open"
assert_contains "$(answer)" 'started: ' "the next deploy did not start once the first was live"
is "$(sends)" 2 "two commits are two deploys"
pass "one deploy per project at a time, and the next after it is live"

# --- a restart midway -------------------------------------------------------------
ready_home crash
signal | deploy raise
FM_DEPLOY_CRASH_AFTER=sending deploy run demo >/dev/null 2>&1
is "$(sends) $(deploy open | jq -r .state)" '0 sending' "the crash before the steer left another state"
FM_DEPLOY_CRASH_AFTER=sent deploy run demo >/dev/null 2>&1
is "$(sends) $(deploy open | jq -r .state)" '1 sending' "the crash after the steer left another state"
assert_contains "$(answer)" 'started: ' "the deploy was not finished after a restart"
is "$(cut -d' ' -f3 "$FM_HOME/sent" | sort -u | wc -l | tr -d ' ')" 1 "a restart sent the deploy under a second delivery id"
assert_contains "$(answer)" 'already handed over' "a finished deploy ran again"
is "$(sends)" 2 "a finished deploy was sent again"

ready_home crash-change
signal | deploy raise
FM_DEPLOY_CRASH_AFTER=sent deploy run demo >/dev/null 2>&1
plan '.project.deploy_command = "./other"'
assert_contains "$(answer)" 'settings changed while' "a changed command was sent under the old delivery"
is "$(sends)" 1 "a changed command was sent"

ready_home send-fails
signal | deploy raise
touch "$FM_HOME/send-down"
assert_contains "$(answer)" 'could not be handed to mate' "a failed steer was reported as started"
rm "$FM_HOME/send-down"
signal | deploy raise
is "$(queued)" 2 "a failed steer is not raised again"
assert_contains "$(answer)" 'started: ' "a failed steer was not tried again"
pass "a restart or a failed steer in between neither loses nor doubles a deploy"

# --- a job that was not delivered, or was declined --------------------------------
next_commit() { signal ".commit = \"$OLD\" | .merges[0].commit = \"$OLD\"" | deploy raise; github 7 "$OLD"; }

ready_home undelivered
signal | deploy raise
touch "$FM_HOME/send-down"
assert_contains "$(answer)" 'could not be handed to mate' "a refused send was reported as started"
is "$(deploy open)" '' "a job that was never delivered is still open"
rm "$FM_HOME/send-down"
next_commit
assert_contains "$(answer)" "started: demo ${OLD:0:12}" "a job that was never delivered held the next commit"

ready_home undelivered-change
signal | deploy raise
touch "$FM_HOME/send-down"
answer >/dev/null
rm "$FM_HOME/send-down"
plan '.project.deploy_command = "./other"'
assert_contains "$(answer)" 'started: ' "settings changed after a refused send held the project"
assert_contains "$(cat "$FM_HOME/sent-text")" './other' "the new command was not sent"

ready_home lease-refused
signal | deploy raise
echo 6 > "$FM_HOME/send-down"
assert_contains "$(answer)" 'could not be handed to mate' "a lease-refused send was reported as started"
is "$(deploy open)" '' "a lease-refused job is still open"
rm "$FM_HOME/send-down"
signal | deploy raise
is "$(queued)" 2 "a lease-refused deploy did not queue a retry on the next signal"
assert_contains "$(answer)" "started: demo ${NEW:0:12}" "a lease-refused deploy was not retried on the next signal"
is "$(sends)" 1 "a lease-refused deploy was not handed over once cleared"

ready_home lease-refused-next-commit
signal | deploy raise
echo 6 > "$FM_HOME/send-down"
answer >/dev/null
is "$(deploy open)" '' "a lease-refused job stayed open before the next commit"
rm "$FM_HOME/send-down"
next_commit
assert_contains "$(answer)" "started: demo ${OLD:0:12}" "a lease-refused job held the next commit"

ready_home uncertain
signal | deploy raise
echo 3 > "$FM_HOME/send-down"
answer >/dev/null
is "$(deploy open | jq -r .state)" sending "a possibly delivered job was dropped"
echo 1 > "$FM_HOME/send-down"
answer >/dev/null
is "$(deploy open | jq -r .state)" sending "a later refusal dropped a possibly delivered job"
echo 6 > "$FM_HOME/send-down"
answer >/dev/null
is "$(deploy open | jq -r .state)" sending "a later lease refusal dropped a possibly delivered job"
rm "$FM_HOME/send-down"
next_commit
assert_contains "$(answer)" "the deploy of ${NEW:0:12} is not live yet" "a second deploy started beside a possibly delivered one"
is "$(sends)" 0 "a second job was sent"
pass "only a job that was certainly not delivered is dropped"

ready_home declined
signal | deploy raise
answer >/dev/null
first=$(deploy open | jq -r .id)
assert_contains "$(cat "$FM_HOME/sent-text")" "decline $first" "the job does not say how a decline is closed"
! deploy decline 0000000000000000 2>/dev/null || fail "an unknown deploy id was accepted"
deploy decline "$first" || fail "a declined deploy could not be closed"
is "$(deploy open)" '' "a declined deploy is still open"
is "$(deploy run demo | jq -r '.verdict + " " + (.changed | tostring)')" 'started true' "a declined commit was not decided again"
second=$(deploy open | jq -r .id)
[ "$second" != "$first" ] || fail "the new deploy reused the declined delivery id"
assert_contains "$(answer)" 'already handed over' "the new deploy ran twice"
deploy decline "$second" || fail "the second deploy could not be closed"
touch "$FM_HOME/send-down"
answer >/dev/null
rm "$FM_HOME/send-down"
answer >/dev/null
third=$(deploy open | jq -r .id)
[ "$third" != "$first" ] && [ "$third" != "$second" ] || fail "a refused send brought back a declined delivery id"
deploy decline "$third" || fail "the third deploy could not be closed"
next_commit
assert_contains "$(answer)" "started: demo ${OLD:0:12}" "a declined deploy held the next commit"
last=$(deploy open | jq -r .id)
signal ".commit = \"$OLD\" | .merges[0].commit = \"$OLD\" | .arrived = [\"$last\"]" | deploy raise
! deploy decline "$last" 2>/dev/null || fail "a deploy seen live was declined"
pass "a declined deploy is closed by its id and holds nothing"

# --- no deploy needed -----------------------------------------------------------------
ready_home documents
quiet='.merges[0].files = ["README.md", "CONTRIBUTING.md", "docs/guide/a.png", ".github/workflows/ci.yml"]'
signal "$quiet" | deploy raise
is "$(queued)" 0 "documents and CI files raised a wake"
is "$(deploy run demo | jq -r .verdict) $(sends)" 'nothing 0' "documents and CI files were deployed"
signal '.merges[0].files = ["content/post.md"]' | deploy raise
assert_contains "$(answer)" 'started: ' "a Markdown file outside docs/ was not a real change"
ready_home documents-mixed
signal ".merges += [.merges[0] | .commit = \"$OLD\" | .files = [\"README.md\"]]" | deploy raise
github 7 "$NEW" '.statusCheckRollup = [{state: "FAILURE"}]'
assert_contains "$(answer)" 'held: ' "one real change did not apply the rules to the whole burst"
signal '.merges[0].files = ["CHANGELOG.md"]' | deploy raise
assert_contains "$(answer)" 'a release or version number' "a changelog counted as a document"
pass "a burst of only documents and CI files needs no deploy"

# --- the switch ---------------------------------------------------------------------
for line in none 'demo off' 'other on' 'demo yes' 'demo on please'; do
  ready_home "switch-$(tr -d ' ' <<< "$line")"
  if [ "$line" = none ]; then rm "$FM_HOME/config/auto-deploy"; else echo "$line" > "$FM_HOME/config/auto-deploy"; fi
  signal | deploy raise || fail "'$line' raise failed"
  is "$(queued)" 0 "'$line' queued a wake"
  is "$(sends) $(deploy open)" '0 ' "'$line' deployed"
  recorded=$(jq -r '.verdict + ": " + .summary' "$S/deploy/demo/last.json") || fail "'$line' recorded no decision"
  case "$line" in
    none|*off|other*) assert_contains "$recorded" "off: demo ${NEW:0:12} would be deployed now" "'$line' does not show what would be deployed" ;;
    *) assert_contains "$recorded" 'held: ' "'$line' was accepted"; assert_contains "$recorded" 'is not valid' "'$line' did not say why" ;;
  esac
  deploy status demo | grep -q demo || fail "status shows nothing for '$line'"
  # Repeat pass within the repeat window does not re-check or queue a wake.
  gh_before=$(grep -c . "$FM_HOME/gh.log" 2>/dev/null || true)
  FM_DEPLOY_NOW=$((NOW + 60)) deploy raise < <(signal ".at = $((NOW + 60))") || fail "'$line' repeat raise failed"
  is "$(queued)" 0 "'$line' repeat queued a wake"
  is "$(grep -c . "$FM_HOME/gh.log" 2>/dev/null || true)" "$gh_before" "'$line' repeat re-checked within the repeat window"
  # Calling run directly produces the same verdict and summary.
  got=$(answer)
  is "$got" "$recorded" "'$line' raise and run recorded different decisions"
done
pass "a project deploys only with its switch on, and off records the decision with no wake"

# Switch off with and without a dispatcher starts no model turn; switch on still
# reaches a model in a home without a dispatcher when held or failed.
ready_home switch-off-no-dispatcher
rm -f "$FM_HOME/config/dispatcher"
echo 'demo off' > "$FM_HOME/config/auto-deploy"
signal | deploy raise || fail "off-switch raise without dispatcher failed"
is "$(queued) $(sends)" '0 0' "off switch without dispatcher queued a wake or deployed"
assert_contains "$(deploy status demo)" "off  demo ${NEW:0:12} would be deployed now" "off switch without dispatcher did not record status"

ready_home switch-off-with-dispatcher
echo 'demo off' > "$FM_HOME/config/auto-deploy"
signal | deploy raise || fail "off-switch raise with dispatcher failed"
dispatcher once || fail "dispatcher pass after off-switch raise failed"
is "$(queued) $(engine_calls) $(event_count) $(sends)" '0 0 0 0' "off switch with dispatcher started a wake or model turn"

ready_home switch-off-stale
echo 'demo off' > "$FM_HOME/config/auto-deploy"
signal ".at = $((NOW - 1801))" | deploy raise || fail "stale off-switch raise failed"
is "$(queued)" 0 "stale off-switch signal queued a wake"
assert_contains "$(jq -r .summary "$S/deploy/demo/last.json")" 'too old' "stale off-switch signal was not recorded"
FM_DEPLOY_NOW=$((NOW + 60)) deploy raise < <(signal ".at = $((NOW + 60))") || fail "fresh off-switch raise after stale failed"
is "$(queued)" 0 "fresh off-switch signal queued a wake"
assert_contains "$(jq -r '.verdict + ": " + .summary' "$S/deploy/demo/last.json")" "off: demo ${NEW:0:12} would be deployed now" "fresh off-switch signal did not replace stale decision immediately"

ready_home switch-on-no-dispatcher-held
rm -f "$FM_HOME/config/dispatcher"
plan '.project.deploy_ask = "risky"'
signal | deploy raise || fail "on-switch held raise failed"
is "$(queued)" 1 "on-switch held deploy did not queue a wake"
! bash "$ROOT/bin/fm-wake-drain.sh" --close-if-drain-only >/dev/null 2>&1 || fail "held deploy wake was closed without a model turn"
assert_contains "$(bash "$ROOT/bin/fm-wake-drain.sh" 2>/dev/null)" 'deploy-ready:demo' "held deploy wake did not reach the supervisor queue"

ready_home switch-on-no-dispatcher-failed
rm -f "$FM_HOME/config/dispatcher"
touch "$FM_HOME/send-down"
signal | deploy raise || fail "on-switch raise before failed deploy failed"
assert_contains "$(answer)" 'could not be handed to mate' "failed deploy was not reported as held"
FM_DEPLOY_NOW=$((NOW + 60)) deploy raise < <(signal ".at = $((NOW + 60))") || fail "on-switch re-raise after failed deploy failed"
is "$(queued)" 2 "failed deploy did not queue another wake"
! bash "$ROOT/bin/fm-wake-drain.sh" --close-if-drain-only >/dev/null 2>&1 || fail "failed deploy wake was closed without a model turn"
pass "off switch starts no model turn with or without a dispatcher; on switch still reaches a model when held or failed"

# Turning the switch on later raises on the next pass without waiting for repeat.
for before in none 'demo off' 'demo yes'; do
  ready_home "switch-turn-on-$(tr -d ' ' <<< "$before")"
  if [ "$before" = none ]; then rm "$FM_HOME/config/auto-deploy"; else echo "$before" > "$FM_HOME/config/auto-deploy"; fi
  signal | deploy raise || fail "initial off raise ($before) failed"
  is "$(queued)" 0 "initial off raise ($before) queued a wake"
  echo 'demo on' > "$FM_HOME/config/auto-deploy"
  FM_DEPLOY_NOW=$((NOW + 60)) deploy raise < <(signal ".at = $((NOW + 60))") || fail "raise after turning on ($before) failed"
  is "$(queued)" 1 "turning switch on from '$before' did not raise before the repeat window"
  assert_contains "$(cat "$S/.wake-queue")" 'deploy-ready:demo' "wake after turning on from '$before' did not name the project"
  FM_DEPLOY_NOW=$((NOW + 120)) deploy raise < <(signal ".at = $((NOW + 120))") || fail "repeat on raise ($before) failed"
  is "$(queued)" 1 "unchanged merges raised a second time after turning on from '$before'"
done

# Turning the switch on for a held project still journals once through the dispatcher.
ready_home switch-turn-on-held-journal
echo 'demo off' > "$FM_HOME/config/auto-deploy"
plan '.project.deploy_ask = "risky"'
signal | deploy raise || fail "held off raise failed"
is "$(queued) $(journal_count)" '0 0' "held off raise queued or journaled"
echo 'demo on' > "$FM_HOME/config/auto-deploy"
FM_DEPLOY_NOW=$((NOW + 60)) deploy raise < <(signal ".at = $((NOW + 60))") || fail "held on raise failed"
dispatcher once || fail "dispatcher pass after turning on held project failed"
is "$(queued) $(journal_count) $(engine_calls)" '0 1 0' "held project turned on later was not journaled once"
pass "a switch turned on later raises on the next pass without waiting for the repeat time"

# If recording the off-switch decision fails, queue the wake rather than staying silent.
ready_home switch-off-record-fails
rm -f "$FM_HOME/config/dispatcher"
echo 'demo off' > "$FM_HOME/config/auto-deploy"
mkdir -p "$S/deploy/demo/last.json"
signal | deploy raise 2>/dev/null || fail "raise failed instead of falling back to wake when last.json could not be written"
is "$(queued) $(sends)" '1 0' "failed off-switch recording did not queue the fallback wake"
assert_contains "$(cat "$S/.wake-queue")" 'deploy-ready:demo' "fallback wake did not name the project"
! bash "$ROOT/bin/fm-wake-drain.sh" --close-if-drain-only >/dev/null 2>&1 || fail "fallback wake was closed without reaching a model"
pass "an off-switch decision that cannot be recorded queues the wake instead of staying silent"

# --- not ready ----------------------------------------------------------------------
ready_home waits
signal ".merges[0].merged_at = $((NOW - 1799))" | deploy raise
is "$(queued)" 0 "a merge under 30 minutes old raised a wake"
held ".merges[0].merged_at = $((NOW - 1799))" 'not 30 minutes old' "a fresh merge"
signal ".merges[0].merged_at = $((NOW - 1800))" | deploy raise
is "$(queued)" 1 "a merge 30 minutes old raised no wake"
held '.merges[0].tasks[0].waits = ["beta"]' 'alpha waits for beta to be live first' "a task that waits for another"
held ".at = $((NOW - 1801))" 'too old' "an old signal"
signal '.merges = []' | deploy raise
is "$(deploy run demo | jq -r .verdict)" nothing "nothing merged is not a deploy"
held ".merges[0].merged_at = $((NOW - 60)) | .merges += [.merges[0] | .commit = \"$OLD\" | .merged_at = $((NOW - 7200))]" 'not 30 minutes old' "the newest of two merges"
signal ".merges[0].merged_at = $((NOW - 60)) | .merges[0].tasks[0].urgent = true" | deploy raise
assert_contains "$(answer)" 'started: ' "an urgent fix waited 30 minutes"
pass "a merge settles for 30 minutes, and an urgent fix does not wait"

ready_home settings
settings_hold() { plan "$1"; held . "$2" "a project with $1"; }
settings_hold 'del(.project.deploy_how)' 'how it deploys is not written down'
for how in merge release hand none; do settings_hold ".project.deploy_how = \"$how\"" 'does not deploy by command'; done
settings_hold '.project.deploy_command = null' 'no deploy command'
settings_hold '{error: "no such project"}' 'settings of demo could not be read'
settings_hold '.project.name = "other"' 'settings of demo could not be read'
echo 'not json' > "$FM_HOME/plan/demo.json"; held . 'settings of demo could not be read' "an unreadable answer"
rm "$FM_HOME/plan/demo.json"; held . 'settings of demo could not be read' "a Plan that does not answer"
[ ! -e "$FM_HOME/gh.log" ] || fail "GitHub was asked about a project held already"
settings_hold '.project.deploy_undo = null' 'no undo is written down'
settings_hold '.project.deploy_undo = "Cannot be undone: the data moves"' 'cannot be undone'
settings_hold '.project.deploy_ask = null' 'whether to ask is not written down'
settings_hold '.project.deploy_ask = "risky"' 'it asks first (risky)'
settings_hold '.project.deploy_ask = "always"' 'is paused or always asks'
settings_hold '. + {deploy_ask_applies: {ask: "always", reason: "no undo"}}' 'is paused or always asks'
pass "a setting that is unset, unreadable or not a standing yes holds the project"

ready_home paused
echo '{"schema":"fm-estate-hold.v1","mode":"finish","actor":"me","set_at":"2026-01-01T00:00:00Z","set_at_epoch":1767225600,"reason":null,"stopped_workers":[],"stopped_validations":[]}' > "$FM_HOME/estate/state/estate-hold.json"
held . 'is on hold' "an estate on hold"
echo broken > "$FM_HOME/estate/state/estate-hold.json"
held . 'hold record of the estate that owns demo could not be read' "an unreadable estate hold"
rm "$FM_HOME/estate/state/estate-hold.json"
echo 'demo on paused-with=other' > "$FM_HOME/config/auto-deploy"
held . 'whether other is paused could not be read' "an unreadable leading project"
jq -c '.project.name = "other" | .project.deploy_ask = "always"' "$FM_HOME/plan/demo.json" > "$FM_HOME/plan/other.json"
held . 'other is paused or always asks' "a paused leading project"
cp "$FM_HOME/data/secondmates.md" "$FM_HOME/registry"
sed 's/demo, other/other/' "$FM_HOME/registry" > "$FM_HOME/data/secondmates.md"
held . 'no single estate on this machine owns demo' "a project no estate owns"
{ cat "$FM_HOME/registry"; sed 's/^- mate/- mate2/' "$FM_HOME/registry"; } > "$FM_HOME/data/secondmates.md"
held . 'no single estate on this machine owns demo' "a project two estates own"
cp "$FM_HOME/registry" "$FM_HOME/data/secondmates.md"
jq -c '.project.deploy_ask = "never"' "$FM_HOME/plan/other.json" > "$FM_HOME/plan/other.new" && mv "$FM_HOME/plan/other.new" "$FM_HOME/plan/other.json"
signal | deploy raise
assert_contains "$(answer)" 'started: ' "a leading project that is not paused held the deploy"
pass "a paused project, estate or leading project holds the deploy"

# --- always ask -----------------------------------------------------------------------
ready_home risks
# Every path in its own merge of one burst, so one decision answers for all.
# shellcheck disable=SC2016 # jq variables, not shell ones.
burst='.merges += ($files | map({commit: $c, url: ($pr + "/" + .), merged_at: 0, files: ["src/app.py", .], tasks: []}))'
risks='package.json|a release or version number
pyproject.toml|a release or version number
VERSION|a release or version number
CHANGELOG.md|a release or version number
.changeset/new.md|a release or version number
src/db/migrations.py|a data change
db/migrations/1/up.sql|a data change
db/schema.prisma|a data change
scripts/seed.ts|a data change
scripts/seed-users.py|a data change
db/migrate/20240101_drop_users.rb|a data change
scripts/migrate-users.py|a data change
src/migrate.ts|a data change
db_migrations/0001.py|a data change
prod.env|a live setting or key
production.env|a live setting or key
app/prod-secrets.txt|a live setting or key
scripts/repair-totals.py|a hand-run repair
tools/backfill_names.sh|a hand-run repair
.env.example|a live setting or key
config/live.yaml|a live setting or key
config/a/b.json|a live setting or key
secrets/api.txt|a live setting or key
Dockerfile|live infrastructure
docker-compose.yml|live infrastructure
deploy/caddy/site.conf|live infrastructure
scripts/deploy.sh|live infrastructure
infra/main.tf|live infrastructure
units/app.service|live infrastructure'
signal | jq -c --arg c "$OLD" --arg pr "$PR" --argjson files "$(cut -d'|' -f1 <<< "$risks" | jq -Rnc '[inputs]')" "$burst" | deploy raise
got=$(answer)
while IFS='|' read -r file risk; do
  assert_contains "$got" "$PR/$file may change $risk" "a change of $file did not hold the deploy"
done <<< "$risks"
is "$(sends)" 0 "a risky burst was deployed"
held '.merges[0].files = null' 'files changed by' "unreadable files"
held '.merges[0].url = null' 'is not a known pull request' "a commit outside any pull request"
held '.merges[0].merged_at = null' 'the merge time of' "an unknown merge time"
held '.merges = null' 'commits since the live one could not be read' "an unreadable history"
held '.merges[0].tasks[0].type = "operation"' 'alpha is an operation' "an operation"
held '.merges[0].tasks[0].type = null' 'alpha is an operation or has no type' "a task without a type"
held ".merges += [.merges[0] | .commit = \"$OLD\" | .files = [\"db/migrations/2.sql\"]]" 'may change a data change' "a risky older merge"
signal '.merges[0].files += ["docs/deploy/notes.md", "tests/test_migrations.py"]' | deploy raise
assert_contains "$(answer)" 'started: ' "documents and tests held the deploy"
pass "everything on the always-ask list, and every unreadable change, holds the deploy"

# --- the checks ---------------------------------------------------------------------------
nm_run() {  # <head> <run status> <test: status exit findings> <lint: same> [<skip reason>]
  python3 - "$NM_HOME/state.sqlite" "$PR/7" "$@" <<'PY'
import json, sqlite3, sys
path, url, head, status, test, lint, *skip = sys.argv[1:]
db = sqlite3.connect(path)
db.execute("CREATE TABLE IF NOT EXISTS runs(id TEXT, status TEXT, head_sha TEXT, last_pushed_sha TEXT, pr_url TEXT, created_at INTEGER)")
db.execute("CREATE TABLE IF NOT EXISTS step_results(run_id TEXT, step_name TEXT, status TEXT, exit_code INTEGER, findings_json TEXT, skip_reason TEXT, approval_reason TEXT, override_reason TEXT)")
n = db.execute("SELECT count(*) FROM runs").fetchone()[0] + 1
db.execute("INSERT INTO runs VALUES(?,?,?,?,?,?)", ("run%d" % n, status, head, head, url, n))
for name, spec in (("test", test), ("lint", lint)):
    if spec == "missing": continue
    state, code, findings = spec.split()
    body = {"clean": '{"findings":[]}', "null": None, "found": '{"findings":[{"id":"x"}]}', "bad": "{"}[findings]
    db.execute("INSERT INTO step_results VALUES(?,?,?,?,?,?,NULL,NULL)", ("run%d" % n, name, state, int(code), body, skip[0] if skip else None))
db.commit()
PY
}
ok='completed 0 clean'
passed_text='"<summary>✅ **Test** - passed</summary>\n<summary>✅ **Lint** - passed</summary>"'

ready_home github-checks
for checks in '[{status:"COMPLETED",conclusion:"FAILURE"}]' '[{status:"COMPLETED",conclusion:"SUCCESS"},{status:"IN_PROGRESS",conclusion:null}]' \
  '[{state:"PENDING"}]' '[{state:"ERROR"}]' '[{status:"COMPLETED",conclusion:"SKIPPED"}]' '[{status:"COMPLETED",conclusion:"CANCELLED"}]'; do
  github 7 "$NEW" ".statusCheckRollup = $checks | .body = $passed_text"
  [ -e "$NM_HOME/state.sqlite" ] || nm_run "$HEAD" completed "$ok" "$ok"
  held . 'a GitHub check failed, is still running, or none succeeded' "GitHub saying $checks"
done
github 7 "$NEW" '.state = "OPEN"'; held . 'does not show it merged' "a pull request not merged"
github 7 "$OLD"; held . 'does not show it merged as that commit' "another merge commit"
rm "$FM_HOME/gh/7.json"; held . 'its checks could not be read' "GitHub not answering"
github 7 "$NEW"; github 6 "$OLD" '.statusCheckRollup = [{state: "FAILURE"}]'
held ".merges += [.merges[0] | .commit = \"$OLD\" | .url = \"$PR/6\"]" "$PR/6 is not proven" "one unproven merge of two"
held '.merges[0].url = "https://git.example.test/a/b/pulls/7"' 'cannot be read from this forge' "another forge"
github 7 "$NEW" '.statusCheckRollup += [{status: "COMPLETED", conclusion: "SKIPPED"}, {state: "SUCCESS"}]'
signal | deploy raise
assert_contains "$(answer)" '(checks: GitHub checks)' "passing GitHub checks were not proof"
pass "when GitHub reports checks, only GitHub counts, and one unproven merge holds the burst"

ready_home gate-record
github 7 "$NEW" ".statusCheckRollup = [] | .body = $passed_text"
record_holds() {  # <expected reason> <nm_run args...>
  local want=$1; shift
  rm -f "$NM_HOME/state.sqlite"; nm_run "$@"
  held . "$want" "a record of $*"
}
record_holds 'test is skipped' "$HEAD" completed 'skipped 0 clean' "$ok"
record_holds 'lint is skipped' "$HEAD" completed "$ok" 'skipped 0 clean'
record_holds 'lint did not pass cleanly' "$HEAD" completed "$ok" 'completed 1 clean'
record_holds 'test did not pass cleanly' "$HEAD" completed 'completed 0 found' "$ok"
record_holds 'test did not pass cleanly' "$HEAD" completed "$ok" "$ok" 'no tests configured'
record_holds 'no result for lint' "$HEAD" completed "$ok" missing
record_holds 'its run is failed' "$HEAD" failed "$ok" "$ok"
record_holds 'checked only an earlier head' "$OLD" completed "$ok" "$ok"
record_holds 'could not be read' "$HEAD" completed 'completed 0 bad' "$ok"
echo 'not a database' > "$NM_HOME/state.sqlite"
held . 'record could not be read' "an unreadable record"
rm -f "$NM_HOME/state.sqlite"; nm_run "$HEAD" completed "$ok" "$ok"; nm_run "$HEAD" cancelled "$ok" "$ok"
held . 'its run is cancelled' "a later cancelled run"
github 7 "$NEW" '.statusCheckRollup = [] | .body = "<summary>⚠️ **Test** - warned</summary>"'
nm_run "$HEAD" completed "$ok" 'completed 0 null'
signal | deploy raise
assert_contains "$(answer)" '(checks: no-mistakes record)' "a clean record did not win over the text"
assert_contains "$(jq -r '.checks[0].evidence' "$S/deploy/demo/last.json")" 'no-mistakes run run3' "the run used as evidence is not recorded"
pass "without GitHub checks, no-mistakes' record decides and wins over the text"

ready_home no-database
github 7 "$NEW" ".statusCheckRollup = [] | .body = $passed_text"
held . 'record could not be read' "a missing database"

ready_home text
python3 -c 'import sqlite3, sys; sqlite3.connect(sys.argv[1]).execute("CREATE TABLE runs(id TEXT, status TEXT, head_sha TEXT, last_pushed_sha TEXT, pr_url TEXT, created_at INTEGER)")' "$NM_HOME/state.sqlite"
text_holds() { github 7 "$NEW" ".statusCheckRollup = [] | .body = $1"; held . "its text does not say $2 passed" "the text $1"; }
text_holds '""' Test
text_holds '"<summary>⏭️ **Test** - skipped</summary>\n<summary>✅ **Lint** - passed</summary>"' Test
text_holds '"<summary>✅ **Test** - passed</summary>\n<summary>⚠️ **Lint** - 1 warning</summary>"' Lint
text_holds '"I say <summary>✅ **Test** - passed</summary>"' Test
github 7 "$NEW" ".statusCheckRollup = [] | .body = $passed_text"
signal | deploy raise
assert_contains "$(answer)" '(checks: pull request text)' "the text was not used when there is no record"
pass "the pull request text counts only when no-mistakes has no record"

# --- through the dispatcher ------------------------------------------------------------------
ready_home dispatched
signal | deploy raise
dispatcher once || fail "a pass with a ready project failed"
is "$(engine_calls) $(queued) $(event_count) $(sends)" '0 0 0 1' "a ready project is a script's work, not a conversation's"
is "$(journal | jq -r '.verdict + " " + .rule + " " + (.started | length | tostring)')" 'routine deploy-ready 1' "the journal does not hold the deploy"
FM_DEPLOY_NOW=$((NOW + 3600)) deploy raise < <(signal ".at = $((NOW + 3600))")
dispatcher once || fail "a pass with a repeated signal failed"
FM_DEPLOY_NOW=$((NOW + 7200)) deploy raise < <(signal ".at = $((NOW + 7200))")
dispatcher once || fail "a pass with a signal repeated again failed"
is "$(sends) $(journal_count) $(queued)" '1 2 0' "a repeated signal deployed again, or was journaled more than once"
[ ! -e "$FM_HOME/page.log" ] || fail "a deploy decision told the captain"

ready_home dispatched-crash
signal | deploy raise
FM_DECISION_CRASH_AFTER=outcome dispatcher once >/dev/null 2>&1
is "$(sends) $(journal_count) $(queued)" '1 0 1' "the crash was not between the deploy and the journal"
event=$(jq -r .event "$S/deploy/demo/last.json")
is "$(deploy run demo --event "$event" | jq -r .verdict)" started "an event asked again gives another answer"
rm -f "$S"/dispatch/events/*/not-before
dispatcher once || fail "the pass after a crash failed"
is "$(sends) $(journal_count) $(queued) $(event_count)" '1 1 0 0' "a crash between the deploy and the journal lost or doubled something"
pass "the dispatcher runs the deploy script, once, and journals each new answer"

ready_home dispatched-slow
signal | deploy raise
say_status alpha 'done: finished'
touch "$FM_HOME/send-hold"
dispatcher once &
pass_pid=$!
wait_until "a conversation beside a slow deploy" test -d "$FM_HOME/engine/1.d"
is "$(sends)" 0 "the deploy was not still running"
rm "$FM_HOME/send-hold"
wait "$pass_pid" || fail "a pass with a slow deploy failed"
is "$(sends)" 1 "the slow deploy did not finish"

ready_home dispatched-outage
signal | deploy raise
mkdir -p "$S/dispatch"
printf '...' > "$S/dispatch/engine-failures"
dispatcher once || fail "a pass during an engine outage failed"
is "$(sends)" 1 "an engine outage held a script's work"
pass "a deploy decision runs beside the conversations and needs no engine"

# --- failure path -------------------------------------------------------------------
open_cards() {
  jq -r '[.[] | select(.status == "open")] | length' "$FM_HOME/page.json" 2>/dev/null || echo 0
}
open_card_bodies() {
  jq -r '.[] | select(.status == "open") | .title + "\n" + .body' "$FM_HOME/page.json" 2>/dev/null
}

# Command deploy fails with written undo and no data change -> undo runs once,
# project stops until fixed, other project keeps deploying, repeated signals give one item.
ready_home fail-undo-once
signal | deploy raise
assert_contains "$(answer)" 'started: ' "initial deploy did not start"
did=$(deploy open | jq -r .id)
fail_out=$(deploy fail "$did" --reason 'health check returned 500') || fail "deploy fail exited nonzero"
assert_contains "$(jq -r .verdict <<< "$fail_out")" 'failed' "fail did not report failed verdict"
is "$(jq -r .undo_state <<< "$fail_out")" 'sent' "undo was not handed to the estate"
is "$(sends)" 2 "deploy + single undo should be 2 sends"
assert_contains "$(cat "$FM_HOME/sent-text")" './ship-it --previous' "undo job did not use project setting command"
is "$(deploy open)" '' "a failed deploy should not remain open"
! deploy decline "$did" 2>/dev/null || fail "a failed deploy could be declined"
is "$(open_cards)" 1 "failure did not raise exactly one open item"
assert_contains "$(open_card_bodies)" 'health check returned 500' "failure item did not say what failed"
assert_contains "$(open_card_bodies)" 'Undo was handed to mate once' "failure item did not say it was undone"
assert_contains "$(open_card_bodies)" 'Fix forward or leave it?' "failure item did not offer fix or leave choice"

# Repeated fail and repeated signals for new commits keep one item and never run undo twice.
deploy fail "$did" --reason 'health check returned 500' >/dev/null || fail "repeated fail errored"
next_commit
assert_contains "$(answer)" 'unfixed deploy failure' "failed project was not held on new commit"
FM_DEPLOY_NOW=$((NOW + 3600)) deploy raise < <(signal ".at = $((NOW + 3600)) | .commit = \"$OLD\" | .merges[0].commit = \"$OLD\"")
assert_contains "$(answer)" 'unfixed deploy failure' "repeated signal did not stay held"
is "$(sends)" 2 "repeated failure signals ran undo or another deploy"
is "$(open_cards)" 1 "repeated failure signals raised a second item"

# Another project keeps deploying while demo is stopped.
echo 'other on' >> "$FM_HOME/config/auto-deploy"
jq -c '.project.name = "other" | .project.deploy_command = "./ship-other" | .project.deploy_undo = "./undo-other"' \
  "$FM_HOME/plan/demo.json" > "$FM_HOME/plan/other.json"
github 8 "$OLD"
signal ".project = \"other\" | .commit = \"$OLD\" | .merges[0].commit = \"$OLD\" | .merges[0].url = \"$PR/8\"" | deploy raise
assert_contains "$(deploy run other | jq -r '.verdict + ": " + .summary')" "started: other ${OLD:0:12}" "other project was blocked by demo failure"
is "$(sends)" 3 "other project did not deploy"

# undo-result ok refreshes the single open item without retrying undo.
uid=$(jq -r .undo_id "$S/deploy/demo/failure.json")
is "$(deploy undo-result "$uid" ok | jq -r .undo_state)" 'succeeded' "undo-result ok was not recorded"
is "$(open_cards)" 1 "undo-result ok left more than one open item"
assert_contains "$(open_card_bodies)" 'Undo succeeded' "refreshed item did not report undo success"
is "$(sends)" 3 "undo-result sent another job"

# Marking demo fixed lets a new commit deploy again.
deploy fixed demo >/dev/null || fail "deploy fixed demo failed"
[ ! -e "$S/deploy/demo/failure.json" ] || fail "failure.json remained after fixed"
next_commit
assert_contains "$(answer)" "started: demo ${OLD:0:12}" "fixed project did not deploy new commit"
is "$(sends)" 4 "fixed project did not hand over new deploy"
pass "failed deploy with written undo and no data change undoes once, stops project until fixed, and lets other projects run"

# Live checker reporting failure in signal.failed triggers the failure path through dispatcher.
ready_home fail-live-checker
signal | deploy raise
dispatcher once || fail "initial dispatch failed"
did=$(deploy open | jq -r .id)
is "$(sends)" 1 "initial deploy did not send"
signal ".at = $((NOW + 60)) | .failed = [{\"id\": \"$did\", \"reason\": \"live version stayed old\"}]" | deploy raise
is "$(queued)" 1 "live checker failure signal did not queue wake"
dispatcher once || fail "failure dispatch failed"
is "$(sends)" 2 "live checker failure did not run undo once"
is "$(open_cards)" 1 "live checker failure did not raise one item"
assert_contains "$(open_card_bodies)" 'live version stayed old' "item did not carry live checker reason"
pass "live checker failure signal runs the failure path once"

# Crash right after recording undo-tried never runs undo a second time on restart.
ready_home fail-crash-undo
signal | deploy raise
answer >/dev/null
did=$(deploy open | jq -r .id)
FM_DEPLOY_CRASH_AFTER=undo-sending deploy fail "$did" --reason 'check failed' >/dev/null 2>&1
is "$(sends)" 1 "crash before undo send still sent undo"
[ -f "$S/deploy/demo/failure.json" ] || fail "failure.json was not written before undo send"
is "$(jq -r .undo_state "$S/deploy/demo/failure.json")" 'sending' "undo_state was not recorded before send"
deploy fail "$did" --reason 'check failed' >/dev/null || fail "recovery fail errored"
is "$(sends)" 1 "restart after undo-sending ran undo a second time"
is "$(open_cards)" 1 "recovery did not finish raising the one item"
pass "recording undo before running it prevents double undo across a crash"

# A refused undo delivered nothing, so it waits for the next signal; an uncertain
# one is never resent. A failed undo-result is reported and never retried.
for code in 1 6; do
  ready_home "fail-undo-refused-$code"
  signal | deploy raise
  answer >/dev/null
  did=$(deploy open | jq -r .id)
  echo "$code" > "$FM_HOME/send-down"
  fail_out=$(deploy fail "$did" --reason 'check failed') || fail "fail with a refused undo errored ($code)"
  is "$(jq -r .undo_state <<< "$fail_out")" 'pending' "a refused undo ($code) was counted as tried"
  assert_contains "$(open_card_bodies)" 'Undo is waiting' "item did not say the undo is waiting ($code)"
  ! deploy fixed demo 2>"$FM_HOME/fixed.err" || fail "fixed accepted a waiting undo ($code)"
  assert_contains "$(cat "$FM_HOME/fixed.err")" 'undo-result' "the refusal did not name undo-result ($code)"
  signal | deploy raise
  is "$(sends)" 1 "a still refused undo counted as sent ($code)"
  rm "$FM_HOME/send-down"
  signal | deploy raise
  signal | deploy raise
  is "$(sends) $(jq -r .undo_state "$S/deploy/demo/failure.json")" '2 sent' "a waiting undo was not handed over exactly once ($code)"
  is "$(open_cards)" 1 "a waiting undo raised a second item ($code)"
  assert_contains "$(open_card_bodies)" 'Undo was handed to mate once' "item was not refreshed after the retry ($code)"
done

ready_home fail-undo-uncertain
signal | deploy raise
answer >/dev/null
did=$(deploy open | jq -r .id)
echo 3 > "$FM_HOME/send-down"
deploy fail "$did" --reason 'check failed' >/dev/null || fail "fail with an uncertain undo errored"
rm "$FM_HOME/send-down"
signal | deploy raise
deploy fail "$did" --reason 'check failed' >/dev/null
is "$(sends)" 1 "an uncertain undo was resent"
assert_contains "$(open_card_bodies)" 'outcome of the undo is not known' "item did not say the outcome is not known"
! deploy fixed demo 2>/dev/null || fail "fixed accepted an undo with no recorded result"
uid=$(jq -r .undo_id "$S/deploy/demo/failure.json")
is "$(deploy undo-result "$uid" ok | jq -r .undo_state)" 'succeeded' "the true outcome could not be recorded"
deploy fixed demo >/dev/null || fail "fixed was refused after the result was recorded"

ready_home fail-undo-result-failed
signal | deploy raise
answer >/dev/null
did=$(deploy open | jq -r .id)
deploy fail "$did" --reason 'check failed' >/dev/null
is "$(sends)" 2 "initial undo did not send"
uid=$(jq -r .undo_id "$S/deploy/demo/failure.json")
is "$(deploy undo-result "$uid" failed --reason 'rollback script exited 2' | jq -r .undo_state)" 'failed' "undo-result failed not recorded"
is "$(sends)" 2 "failed undo-result retried undo"
is "$(open_cards)" 1 "failed undo-result opened a second item"
assert_contains "$(open_card_bodies)" 'rollback script exited 2' "item did not report why undo failed"
pass "a failed undo is reported and never retried"

# Data change, unknown data change, or missing/cannot-be-undone undo runs no undo and says so.
ready_home fail-data-changed
signal | deploy raise
answer >/dev/null
did=$(deploy open | jq -r .id)
fail_out=$(deploy fail "$did" --reason 'migration failed' --data-changed) || fail "fail --data-changed errored"
is "$(jq -r .undo_state <<< "$fail_out")" 'none' "undo ran despite data change"
is "$(sends)" 1 "undo send happened despite data change"
is "$(open_cards)" 1 "data-change failure did not raise one item"
assert_contains "$(open_card_bodies)" 'data changed in this release, so nothing was undone' "item did not say data changed"

ready_home fail-data-unknown
signal | deploy raise
answer >/dev/null
did=$(deploy open | jq -r .id)
fail_out=$(deploy fail "$did" --reason 'check failed' --data-change-unknown) || fail "fail --data-change-unknown errored"
is "$(jq -r .undo_state <<< "$fail_out")" 'none' "undo ran when data change unknown"
is "$(sends)" 1 "undo send happened when data change unknown"
assert_contains "$(open_card_bodies)" 'whether data changed is not known, so nothing was undone' "item did not say data change unknown"

ready_home fail-no-undo
signal | deploy raise
answer >/dev/null
did=$(deploy open | jq -r .id)
plan '.project.deploy_undo = null'
fail_out=$(deploy fail "$did" --reason 'check failed') || fail "fail with no undo errored"
is "$(jq -r .undo_state <<< "$fail_out")" 'none' "undo ran with no undo written"
is "$(sends)" 1 "undo send happened with no undo written"
assert_contains "$(open_card_bodies)" 'no undo is written for demo, so nothing was undone' "item did not say no undo written"
pass "data change, unknown data change, or missing undo runs no undo and tells the item why"

# on_merge project: not live 30 minutes after merge is a failure; under 30 min is not.
ready_home fail-on-merge
plan '.project.deploy_how = "on_merge" | .project.deploy_command = null | .project.deploy_undo = "./undo-merge"'
signal ".merges[0].merged_at = $((NOW - 600)) | .merges[0].tasks[0].urgent = true" | deploy raise
assert_contains "$(answer)" 'not 30 minutes past its oldest merge' "on_merge failed before 30 minutes"
is "$(sends) $(open_cards)" '0 0' "on_merge acted before 30 minutes"
FM_DEPLOY_NOW=$((NOW + 1200)) deploy raise < <(signal ".at = $((NOW + 1200)) | .merges[0].merged_at = $((NOW - 600)) | .merges[0].tasks[0].urgent = true")
got=$(FM_DEPLOY_NOW=$((NOW + 1200)) answer)
assert_contains "$got" 'failed: ' "on_merge did not fail 30 minutes after merge"
is "$(sends)" 1 "on_merge failure did not hand undo once"
assert_contains "$(cat "$FM_HOME/sent-text")" './undo-merge' "on_merge undo did not use project setting"
is "$(open_cards)" 1 "on_merge failure did not raise one item"
assert_contains "$(open_card_bodies)" 'not live 30 minutes after merge' "on_merge item did not state 30-minute timeout"
# Repeated signal does not undo again or raise a second item.
FM_DEPLOY_NOW=$((NOW + 2400)) deploy raise < <(signal ".at = $((NOW + 2400)) | .merges[0].merged_at = $((NOW - 600))")
assert_contains "$(FM_DEPLOY_NOW=$((NOW + 2400)) answer)" 'unfixed deploy failure' "on_merge did not stay stopped"
is "$(sends) $(open_cards)" '1 1' "repeated on_merge failure ran undo twice or raised second item"

ready_home fail-on-merge-data-change
plan '.project.deploy_how = "on_merge" | .project.deploy_command = null | .project.deploy_undo = "./undo-merge"'
signal '.merges[0].files = ["db/migrations/1.sql"]' | deploy raise
assert_contains "$(answer)" 'failed: ' "on_merge data-change did not fail after 30 min"
is "$(sends)" 0 "on_merge with data change still ran undo"
is "$(open_cards)" 1 "on_merge data-change did not raise one item"
assert_contains "$(open_card_bodies)" 'data changed in this release, so nothing was undone' "on_merge data-change item did not say data changed"
pass "on_merge project fails 30 minutes after merge and obeys undo and data-change rules"

# --- daily card, immediate urgent/risky asks, and answers that hold -----------------
# Simulate Quarterdeck's "Reply to all of this" on a topic card: one answer text
# applied to every open item of <topic>, delivered through fm-captain-hold.sh answers.
reply_all_topic() {  # <topic> <answer-text>
  local topic=$1 text=$2
  jq -r --arg t "$topic" --arg a "$text" \
    '.[] | select(.status == "open" and .topic == $t) | (.key | split(":")[2]) + "\t" + $a' \
    "$FM_HOME/page.json" \
    | bash "$ROOT/bin/fm-captain-hold.sh" answers --any-origin --source 'quarterdeck:topic-reply-all' >/dev/null
}
answer_card() {  # <task-id> <answer-text>
  printf '%s\t%s\n' "$1" "$2" \
    | bash "$ROOT/bin/fm-captain-hold.sh" answers --any-origin --source 'quarterdeck:answer' >/dev/null
}

# Ordinary releases from multiple projects share one daily topic card (at most
# one per day), one question per project, and one answer approves all of them.
ready_home daily-card
printf -- '- mate - Runs projects (home: %s; scope: demo work; projects: demo, other, third; added 2026-01-01)\n' "$FM_HOME/estate" > "$FM_HOME/data/secondmates.md"
printf 'demo on\nother on\nthird on\n' > "$FM_HOME/config/auto-deploy"
plan '.project.deploy_ask = "always"'
jq -c '.project.name = "other" | .project.deploy_command = "./ship-other" | .project.deploy_undo = "./undo-other" | .project.deploy_ask = "risky_only"' \
  "$FM_HOME/plan/demo.json" > "$FM_HOME/plan/other.json"
jq -c '.project.name = "third" | .project.deploy_command = "./ship-third" | .project.deploy_undo = "./undo-third" | .project.deploy_ask = "always"' \
  "$FM_HOME/plan/demo.json" > "$FM_HOME/plan/third.json"
github 8 "$OLD"
signal | deploy raise
signal ".project = \"other\" | .commit = \"$OLD\" | .merges[0].commit = \"$OLD\" | .merges[0].url = \"$PR/8\"" | deploy raise
assert_contains "$(answer)" 'held: ' "ordinary ask-first project deployed without yes"
assert_contains "$(deploy run other | jq -r '.verdict + ": " + .summary')" 'held: ' "second ordinary project deployed without yes"
is "$(open_cards)" 0 "ordinary releases raised standalone cards before daily-card"
[ -f "$S/deploy/demo/pending-ask.json" ] && [ -f "$S/deploy/other/pending-ask.json" ] || fail "ordinary releases did not queue for the daily card"

card_out=$(deploy daily-card) || fail "daily-card failed"
is "$(jq -r '.sent' <<< "$card_out")" 'true' "daily-card did not send"
is "$(jq -r '.count' <<< "$card_out")" '2' "daily-card did not include both waiting projects"
today_topic=$(jq -r '.topic' <<< "$card_out")
is "$(jq -r '[.[] | select(.status == "open") | .topic] | unique | length' "$FM_HOME/page.json")" 1 "daily card did not group both projects onto one topic"
is "$(jq -r --arg t "$today_topic" '[.[] | select(.status == "open" and .topic == $t)] | length' "$FM_HOME/page.json")" 2 "daily card did not have one question per project"

# A third ordinary project arriving the same day waits until tomorrow; no second card today.
THIRD_SHA=$(printf 'e%.0s' {1..40})
github 9 "$THIRD_SHA"
signal ".project = \"third\" | .commit = \"$THIRD_SHA\" | .merges[0].commit = \"$THIRD_SHA\" | .merges[0].url = \"$PR/9\"" | deploy raise
deploy run third >/dev/null
card_again=$(deploy daily-card) || fail "second daily-card same day errored"
is "$(jq -r '.sent' <<< "$card_again")" 'false' "a second daily card went out the same day"
is "$(open_cards)" 2 "third project was added to a second card on the same day"

# One answer ("Yes, deploy") on the daily topic card approves both demo and other.
reply_all_topic "$today_topic" "Yes, deploy" || fail "reply_all_topic failed"
is "$(open_cards)" 0 "answering daily card did not close its questions"
# Refused handover (exit 6) after approval still does not re-ask about that commit.
echo 6 > "$FM_HOME/send-down"
assert_contains "$(answer)" 'could not be handed to mate' "exit 6 handover was not reported"
rm "$FM_HOME/send-down"
is "$(open_cards)" 0 "refused handover after approval re-asked about the same commit"
assert_contains "$(answer)" "started: demo ${NEW:0:12}" "approved demo did not deploy"
assert_contains "$(deploy run other | jq -r '.verdict + ": " + .summary')" "started: other ${OLD:0:12}" "approved other did not deploy"
is "$(sends)" 2 "one daily-card approval did not deploy both projects"
is "$(open_cards)" 0 "approved releases were asked about again"

# After demo's release is live, a DIFFERENT commit is NOT covered by the earlier yes.
did=$(deploy open | jq -r 'select(.project == "demo") | .id')
signal ".commit = \"$OLD\" | .merges[0].commit = \"$OLD\" | .merges[0].url = \"$PR/8\" | .arrived = [\"$did\"]" | deploy raise
assert_contains "$(answer)" 'held: ' "earlier yes covered a different commit"
[ -f "$S/deploy/demo/pending-ask.json" ] || fail "different commit was not queued for a new approval"

# Tomorrow's daily card picks up waiting projects (third and demo's new commit).
next_day=$(FM_DEPLOY_NOW=$((NOW + 86400)) deploy daily-card) || fail "next day daily-card failed"
is "$(jq -r '.sent' <<< "$next_day")" 'true' "next day daily-card did not send"
is "$(jq -r '.count' <<< "$next_day")" '2' "next day daily-card did not include both waiting projects"
pass "ordinary releases go on at most one daily topic card per day, one answer approves all, and a yes holds only for that release"

# "Not yet" holds the commit without re-asking until a new commit merges.
ready_home daily-not-yet
plan '.project.deploy_ask = "always"'
signal | deploy raise
answer >/dev/null
deploy daily-card >/dev/null
ask_task="deploy-ask-demo-${NEW:0:12}"
answer_card "$ask_task" "Not yet" || fail "answering Not yet failed"
assert_contains "$(answer)" 'declined (Not yet)' "Not yet did not hold the release"
is "$(open_cards)" 0 "Not yet re-asked about the same commit"
[ ! -e "$S/deploy/demo/pending-ask.json" ] || fail "Not yet re-queued the same commit"
pass "answering Not yet holds that commit without re-asking"

# Urgent release asks at once without waiting for the daily card (even after today's daily card went out).
ready_home ask-urgent-now
plan '.project.deploy_ask = "always"'
mkdir -p "$S/deploy"
date -u -d "@$NOW" +%Y-%m-%d > "$S/deploy/daily-card-last"
signal ".merges[0].merged_at = $((NOW - 60)) | .merges[0].tasks[0].urgent = true" | deploy raise
assert_contains "$(answer)" 'held: ' "urgent ask-first project deployed without yes"
is "$(open_cards)" 1 "urgent release did not ask at once"
is "$(jq -r '.[] | select(.status == "open") | .topic' "$FM_HOME/page.json")" '' "urgent release was put on a daily topic instead of asking at once"
answer_card "deploy-ask-demo-${NEW:0:12}" "Yes, deploy" || fail "answering urgent card failed"
assert_contains "$(answer)" "started: demo ${NEW:0:12}" "approved urgent release did not deploy"
is "$(sends)" 1 "approved urgent release did not hand over"

# Risky release (live data change) on a standing-yes project asks at once, deploys
# after yes, and if that release fails it runs NO undo because data changed.
ready_home ask-risky-now
signal '.merges[0].files = ["src/app.py", "db/migrations/1.sql"]' | deploy raise
assert_contains "$(answer)" 'may change a data change' "risky data change did not hold for yes"
is "$(open_cards)" 1 "risky release did not ask at once"
is "$(jq -r '.[] | select(.status == "open") | .topic' "$FM_HOME/page.json")" '' "risky release was put on a daily topic instead of asking at once"
# Repeating the signal while open does not open a second card.
answer >/dev/null
is "$(open_cards)" 1 "repeated risky signal opened a second card"
answer_card "deploy-ask-demo-${NEW:0:12}" "Yes, deploy" || fail "answering risky card failed"
# Next raise immediately detects that the ask closed (no 1-hour repeat wait).
FM_DEPLOY_NOW=$((NOW + 60)) deploy raise < <(signal ".at = $((NOW + 60)) | .merges[0].files = [\"src/app.py\", \"db/migrations/1.sql\"]")
is "$(queued)" 2 "raise after approval waited for the repeat window"
assert_contains "$(FM_DEPLOY_NOW=$((NOW + 60)) answer)" "started: demo ${NEW:0:12}" "approved risky release did not deploy"
is "$(sends)" 1 "approved risky release did not hand over"
did=$(deploy open | jq -r .id)
fail_out=$(deploy fail "$did" --reason 'migration constraint error') || fail "failing approved risky deploy errored"
is "$(jq -r .undo_state <<< "$fail_out")" 'none' "failed data-change deploy still tried to undo"
is "$(sends)" 1 "failed data-change deploy sent an undo"
assert_contains "$(open_card_bodies)" 'data changed in this release, so nothing was undone' "failure item did not explain data change"
pass "urgent and risky releases ask at once, deploy after yes, and obey failure undo rules"

# Dispatcher publishes the daily card automatically at/after FM_DEPLOY_DAILY_HOUR, not before.
ready_home dispatcher-daily-card
plan '.project.deploy_ask = "always"'
# NOW=1800000000 is 08:00 UTC (< default daily hour 13).
signal | deploy raise
dispatcher once || fail "morning dispatcher pass failed"
is "$(open_cards)" 0 "dispatcher published daily card before FM_DEPLOY_DAILY_HOUR"
[ -f "$S/deploy/demo/pending-ask.json" ] || fail "dispatcher did not queue pending ask"
# At 13:00 UTC (+18000s), dispatcher publishes the daily card once.
FM_DEPLOY_NOW=$((NOW + 18000)) dispatcher once || fail "daily-hour dispatcher pass failed"
is "$(open_cards)" 1 "dispatcher did not publish daily card at FM_DEPLOY_DAILY_HOUR"
pass "dispatcher publishes the daily card once per day at the configured hour"

# --- one failure for each release ----------------------------------------------
item_open() { bash "$ROOT/bin/fm-captain-hold.sh" open "$(jq -r .hold_task "$S/deploy/demo/failure.json")"; }
fail_release() {  # deploy the default signal and fail it; sets did and task
  signal | deploy raise
  answer >/dev/null
  did=$(deploy open | jq -r .id)
  deploy fail "$did" --reason "${1:-check failed}" >/dev/null || fail "fail errored"
  task=$(jq -r .hold_task "$S/deploy/demo/failure.json")
}
record_result() { deploy undo-result "$(jq -r .undo_id "$S/deploy/demo/failure.json")" ok >/dev/null; }

ready_home once-command
fail_release
record_result
item_open || fail "the failure item is not open"
deploy fixed demo >/dev/null || fail "fixed failed"
! bash "$ROOT/bin/fm-captain-hold.sh" open "$task" || fail "fixed left the captain item open"
! bash "$ROOT/bin/fm-captain-hold.sh" answered-with "$task" --any || fail "fixed closed the item as the captain's answer"
! deploy fail "$did" 2>/dev/null || fail "a fixed release was failed again"
signal ".failed = [\"$did\"]" | deploy raise
answer >/dev/null
[ ! -e "$S/deploy/demo/failure.json" ] || fail "the checker failed a fixed release again"
is "$(sends)" 2 "a fixed release was undone again"
pass "fixed closes the item as the supervisor and the same release is never failed again"

ready_home once-on-merge
plan '.project.deploy_how = "on_merge" | .project.deploy_command = null | .project.deploy_undo = "./undo-merge"'
signal | deploy raise
assert_contains "$(answer)" 'failed: ' "on_merge did not fail"
record_result
deploy fixed demo >/dev/null || fail "fixed failed"
signal | deploy raise
assert_contains "$(answer)" 'already failed as a release' "a fixed on_merge release was not recognised"
is "$(sends) $([ ! -e "$S/deploy/demo/failure.json" ] && echo clear)" '1 clear' "a fixed on_merge release was failed again"
signal ".commit = \"$OLD\" | .merges += [.merges[0] | .commit = \"$OLD\" | .merged_at = $((NOW - 2000))]" | deploy raise
assert_contains "$(answer)" 'failed: ' "a later merge was not a new release"
is "$(sends)" 2 "a later release was not undone once"
pass "an on_merge release fails once, and a later merge is a new release"

ready_home on-merge-keeps-merging
plan '.project.deploy_how = "on_merge" | .project.deploy_command = null | .project.deploy_undo = "./undo-merge"'
two=".commit = \"$OLD\" | .merges += [.merges[0] | .commit = \"$OLD\" | .merged_at = $((NOW - 60))]"
signal "$two | .merges[0].files = [\"db/migrations/1.sql\"]" | deploy raise
is "$(queued)" 1 "an overdue merge under a fresh one raised no wake"
assert_contains "$(answer)" 'failed: ' "a fresh merge restarted the 30 minutes"
is "$(sends)" 0 "an older data change did not stop the undo"

ready_home on-merge-docs-then-code
plan '.project.deploy_how = "on_merge" | .project.deploy_command = null | .project.deploy_undo = "./undo-merge"'
signal ".commit = \"$OLD\" | .merges[0].merged_at = $((NOW - 7200)) | .merges[0].files = [\"README.md\"] | .merges += [.merges[0] | .commit = \"$OLD\" | .merged_at = $((NOW - 60)) | .files = [\"src/app.py\"]]" | deploy raise
is "$(queued)" 0 "an old docs-only merge before a fresh code merge raised a failure wake"
assert_contains "$(answer)" 'not 30 minutes past its oldest merge' "an old docs-only merge started the failure clock"
is "$(sends) $(open_cards)" '0 0' "an old docs-only merge before a fresh code merge ran undo or raised an item"
[ ! -e "$S/deploy/demo/failure.json" ] || fail "an old docs-only merge before a fresh code merge stopped the project"

ready_home on-merge-code-then-code
plan '.project.deploy_how = "on_merge" | .project.deploy_command = null | .project.deploy_undo = "./undo-merge"'
signal ".commit = \"$OLD\" | .merges[0].merged_at = $((NOW - 2400)) | .merges[0].files = [\"src/old.py\"] | .merges += [.merges[0] | .commit = \"$OLD\" | .merged_at = $((NOW - 60)) | .files = [\"src/new.py\"]]" | deploy raise
is "$(queued)" 1 "an overdue code merge followed by a fresh code merge raised no wake"
assert_contains "$(answer)" 'failed: ' "a newer code merge restarted the clock on an overdue code merge"
is "$(sends) $(open_cards)" '1 1' "an overdue code merge under a fresh code merge did not undo once and raise one item"
pass "on_merge measures from the oldest non-document merge that is not live"

# --- a release seen live can still be failed -----------------------------------
ready_home live-fails
signal | deploy raise
answer >/dev/null
did=$(deploy open | jq -r .id)
signal ".arrived = [\"$did\"]" | deploy raise
deploy fail "$did" --reason 'health check failed' >/dev/null || fail "a live release could not be failed"
is "$(sends) $(open_cards)" '2 1' "a failed live release did not take the failure path"
signal ".arrived = [\"$did\"]" | deploy raise
is "$(jq -r .state "$S/deploy/demo/jobs/$NEW.json")" failed "a failed release was marked live again"

ready_home arrived-and-failed
signal | deploy raise
answer >/dev/null
did=$(deploy open | jq -r .id)
signal ".arrived = [\"$did\"] | .failed = [\"$did\"]" | deploy raise
assert_contains "$(answer)" 'failed: ' "arrived hid the failure"
is "$(sends) $(open_cards)" '2 1' "arrived and failed did not take the failure path"

ready_home live-superseded
signal | deploy raise
answer >/dev/null
did=$(deploy open | jq -r .id)
signal ".arrived = [\"$did\"]" | deploy raise
github 7 "$OLD"
export FM_DEPLOY_NOW=$((NOW + 60))
signal ".at = $((NOW + 60)) | .commit = \"$OLD\" | .merges[0].commit = \"$OLD\"" | deploy raise
assert_contains "$(answer)" 'started: ' "the newer release did not start"
! deploy fail "$did" 2>/dev/null || fail "a superseded live release was failed"
export FM_DEPLOY_NOW=$NOW
pass "a live release can be failed until a newer one has started"

# --- the failure item is not lost ----------------------------------------------
ready_home masked
fail_release 'see error.png'
is "$(open_cards)" 1 "a picture name in the reason lost the item"
assert_contains "$(open_card_bodies)" '(local file)' "the reason was not masked"
jq -c '.item_raised = false' "$S/deploy/demo/failure.json" > "$FM_HOME/f" && cp "$FM_HOME/f" "$S/deploy/demo/failure.json"
jq -c '.hold_task = "not a task id"' "$FM_HOME/f" > "$S/deploy/demo/failure.json"
assert_contains "$(deploy run demo 2>&1 >/dev/null)" 'could not raise the captain item' "a refused item was silent"
pass "the failure item is masked, and a refused one is reported"

ready_home item-retried
signal | deploy raise
answer >/dev/null
did=$(deploy open | jq -r .id)
mkdir -p "$FM_HOME/broken"
printf '#!/bin/sh\nexit 1\n' > "$FM_HOME/broken/tasks-axi"
chmod +x "$FM_HOME/broken/tasks-axi"
PATH="$FM_HOME/broken:$PATH" deploy fail "$did" --data-changed >/dev/null 2>&1 || fail "fail errored"
is "$(open_cards)" 0 "the broken backlog still raised an item"
signal '.merges = []' | deploy raise
is "$(open_cards)" 1 "a signal with nothing to deploy did not retry the item"
pass "an item that could not be raised is raised at the next signal"

ready_home crash-job
signal | deploy raise
answer >/dev/null
did=$(deploy open | jq -r .id)
deploy fail "$did" >/dev/null
jq -c '.state = "sent"' "$S/deploy/demo/jobs/$NEW.json" > "$FM_HOME/j" && cp "$FM_HOME/j" "$S/deploy/demo/jobs/$NEW.json"
deploy fail "$did" >/dev/null
is "$(jq -r .state "$S/deploy/demo/jobs/$NEW.json")" failed "a job left open by a crash was not finished"
pass "a crash before the job was marked failed is repaired"

ready_home says-data
signal | deploy raise
answer >/dev/null
assert_contains "$(cat "$FM_HOME/sent-text")" '--data-changed' "the job does not ask about changed data"
assert_contains "$(cat "$FM_HOME/sent-text")" '--data-change-unknown' "the job does not ask about data that might have changed"
pass "the deploy job asks the estate to say whether data changed"

# --- other answers, and questions for older commits ----------------------------
ready_home other-answer
plan '.project.deploy_ask = "always"'
signal | deploy raise
answer >/dev/null
deploy daily-card >/dev/null
answer_card "deploy-ask-demo-${NEW:0:12}" 'Yes, but after 6pm' || fail "answering failed"
got=$(deploy run demo)
assert_contains "$got" "another answer than \\\"Yes, deploy\\\" was given on task deploy-ask-demo-${NEW:0:12}" "another answer was not reported"
is "$(jq -r .changed <<< "$got")" true "another answer was not reported as news"
is "$(deploy run demo | jq -r .changed)" false "another answer was reported twice"
is "$(sends) $(open_cards)" '0 0' "another answer deployed or asked again"
FM_DEPLOY_NOW=$((NOW + 86400)) deploy daily-card >/dev/null || fail "another answer failed the next daily card"
pass "any other answer holds the release and is reported once"

for how in parked closed; do
  ready_home "ask-$how"
  plan '.project.deploy_ask = "always"'
  signal | deploy raise
  answer >/dev/null
  deploy daily-card >/dev/null
  task="deploy-ask-demo-${NEW:0:12}"
  echo 'Not sure I ever want this' > "$FM_HOME/words"
  if [ "$how" = parked ]; then
    bash "$ROOT/bin/fm-captain-hold.sh" park "$task" --decision-file "$FM_HOME/words" --source test >/dev/null || fail "park failed"
    expected='another answer than'
  else
    bash "$ROOT/bin/fm-captain-hold.sh" reconcile close "$task" --evidence-file "$FM_HOME/words" --by firstmate >/dev/null || fail "reconcile close failed"
    expected="closed without the captain's answer"
  fi
  assert_contains "$(answer)" "$expected" "a $how question was not reported"
  is "$(sends) $(open_cards)" '0 0' "a $how question deployed or asked again"
  [ ! -e "$S/deploy/demo/pending-ask.json" ] || fail "a $how question was queued again"
  FM_DEPLOY_NOW=$((NOW + 86400)) deploy daily-card >/dev/null || fail "a $how question failed the next daily card"
done
pass "a parked or closed question holds the release and is reported"

ready_home superseded-ask
plan '.project.deploy_ask = "always"'
signal | deploy raise
answer >/dev/null
signal ".commit = \"$OLD\" | .merges[0].commit = \"$OLD\" | .merges[0].files = [\"README.md\"]" | deploy raise
[ ! -e "$S/deploy/demo/pending-ask.json" ] || fail "a superseded question stayed queued"
signal | deploy raise
answer >/dev/null
deploy daily-card >/dev/null
is "$(open_cards)" 1 "no question was open"
signal ".commit = \"$OLD\" | .merges[0].commit = \"$OLD\" | .merges[0].url = null" | deploy raise
! bash "$ROOT/bin/fm-captain-hold.sh" open "deploy-ask-demo-${NEW:0:12}" || fail "a superseded question stayed open"
pass "a newer commit withdraws the older question, even when it cannot deploy"

# --- a bad caller ------------------------------------------------------------------------------
ready_home bad
for s in '' '{}' "$(signal '.project = "../x"')" "$(signal '.commit = "main"')" "$(signal '.merges[0].files = "x"')"; do
  ! deploy raise <<< "$s" 2>/dev/null || fail "a bad signal was accepted: $s"
done
! deploy run ../x 2>/dev/null || fail "a bad project name was accepted"
is "$(queued) $(find "$S/deploy" -name signal.json 2>/dev/null | wc -l | tr -d ' ')" '0 0' "a bad signal left something behind"
assert_contains "$(answer)" 'signal could not be read' "a project without a signal is not held"
pass "a signal or name that is not valid changes nothing"
