#!/usr/bin/env bash
# tests/dispatcher-helpers.sh - fixture homes for the dispatcher suites: a
# temporary home, a stub decision engine, and a stub Quarterdeck command.
# Source it from a test file; lib.sh comes with it.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }

TMP_ROOT=$(fm_test_tmproot fm-dispatcher)
FAKEBIN=$(fm_fakebin "$TMP_ROOT/fakebin")
export FM_DISPATCHER_SLOT_DIR="$TMP_ROOT/slots"
export FM_DISPATCHER_SETTLE_SECS=0 FM_DISPATCHER_TICK=0.2 FM_DECISION_RETRY_SECS=0 FM_DISPATCHER_PARK_POLL=0.1
export FM_TEST_SEAM=1 FM_TEST_HARNESS=claude

# Quarterdeck: every item it takes is a line of page.log; page-down makes it fail.
cat > "$FAKEBIN/firstmate-quarterdeck" <<'SH'
#!/usr/bin/env bash
[ "${2:-}" != --help ] || { echo 'flags: --kind --label --action --wait'; exit 0; }
[ ! -e "$FM_HOME/page-down" ] || exit 1
[ "${1:-}" != add ] || printf '%s\t%s\n' "$*" "$(cat)" | tr '\n' ' ' >> "$FM_HOME/page.log"
[ "${1:-}" != add ] || echo >> "$FM_HOME/page.log"
exit 0
SH

# The engine. $FM_HOME/stub-mode: decide (default), captain, follow (leaves two
# follow-ups), silent (no DECISION line), fail (exit 1), held (wait for
# $FM_HOME/release first, then do what it names), capped (stop at the bound on model calls until
# resumed), merge (records alpha's landing), or live (the same, with its go-live
# step), or text (ends with the words of $FM_HOME/stub-text). Every line of $FM_HOME/stub-ran is a command the call ran first; one
# that starts with ! was still running at the end. Each call saves its message as engine/<n> and its arguments beside it.
cat > "$FAKEBIN/claude" <<'SH'
#!/usr/bin/env bash
mkdir -p "$FM_HOME/engine"
args=$*
while [ "$#" -gt 0 ]; do [ "$1" != -p ] || msg=$2; shift; done
n=1; while ! mkdir "$FM_HOME/engine/$n.d" 2>/dev/null; do n=$((n + 1)); done
printf '%s\n' "$msg" > "$FM_HOME/engine/$n"
printf '%s %s\n' "$FM_SUPERVISION_ACTOR" "$FM_LEASE_HOLDER_PID" > "$FM_HOME/engine/$n.d/actor"
printf '%s\n' "$args" > "$FM_HOME/engine/$n.d/args"
mode=$(cat "$FM_HOME/stub-mode" 2>/dev/null || echo decide)
while IFS= read -r ran; do
  id="t$RANDOM$RANDOM"
  jq -cn --arg id "$id" --arg c "${ran#!}" '{type: "assistant", message: {content: [{type: "tool_use", id: $id, name: "Bash", input: {command: $c}}]}}'
  case "$ran" in !*) ;; *) jq -cn --arg id "$id" '{type: "user", message: {content: [{type: "tool_result", tool_use_id: $id, content: "ok"}]}}' ;; esac
done < <(cat "$FM_HOME/stub-ran" 2>/dev/null)
if [ "$mode" = held ]; then
  : > "$FM_HOME/engine/$n.d/started"
  i=0; while [ ! -e "$FM_HOME/release" ] && [ "$i" -lt 300 ]; do sleep 0.1; i=$((i + 1)); done
  mode=$(cat "$FM_HOME/release" 2>/dev/null)
fi
case "$mode" in
  capped)
    case "$args" in *--resume*) ;; *) echo '{"type":"result","subtype":"error_max_turns","is_error":true,"num_turns":13}'; exit 1 ;; esac
    text='DECISION {"verdict":"captain","summary":"stopped half way","captain":"The import is half done.","asks":"nothing","started":["asked for a rebuild"],"follow_ups":[]}' ;;
  fail) echo "usage limit reached" >&2; exit 1 ;;
  text) text=$(cat "$FM_HOME/stub-text") ;;
  silent) text='I looked at it.' ;;
  captain) text='DECISION {"verdict":"captain","summary":"the fix is ready","captain":"The fix is ready for review: https://example.test/pull/1","asks":"nothing","started":[],"follow_ups":[]}' ;;
  follow) text='DECISION {"verdict":"routine","summary":"waiting for the rebuild","captain":"","started":["asked for a rebuild"],"follow_ups":[{"task":"beta","state":"done","consider":"merge alpha after beta"},{"at":"2001-01-01T00:00Z","task":"alpha","consider":"check the rebuild"}]}' ;;
  merge|live)
    printf '{"ts":%s,"event":"task.merged","task":"alpha","via":"local"}\n' "$(date +%s)" >> "$FM_HOME/state/fleet-ledger.jsonl"
    text='DECISION {"verdict":"routine","summary":"merged","captain":"","started":["merged it"],"follow_ups":[]'
    [ "$mode" = merge ] || text="$text"',"go_live":"installed, restarted and checked"'
    text="$text}" ;;
  *) text='DECISION {"verdict":"routine","summary":"nothing to do yet","captain":"","started":[],"follow_ups":[]}' ;;
esac
jq -cn --arg t "$text" '{type: "result", is_error: false, num_turns: 1, total_cost_usd: 0, result: $t}'
SH
chmod +x "$FAKEBIN/firstmate-quarterdeck" "$FAKEBIN/claude"
export PATH="$FAKEBIN:$PATH" FM_SUPERVISION_ENGINE_CLAUDE_BIN="$FAKEBIN/claude"

new_home() {  # <name>: sets and exports FM_HOME for one opted-in home
  FM_HOME="$TMP_ROOT/$1"
  export FM_HOME
  export FM_STATE_OVERRIDE="$FM_HOME/state" FM_CONFIG_OVERRIDE="$FM_HOME/config" FM_DATA_OVERRIDE="$FM_HOME/data"
  S="$FM_HOME/state"
  export QUARTERDECK_HOME="$FM_HOME/ledger"
  mkdir -p "$S" "$FM_HOME/config" "$FM_HOME/data"
  cp "$ROOT/.tasks.toml" "$FM_HOME/.tasks.toml"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$FM_HOME/data/backlog.md"
  touch "$FM_HOME/config/dispatcher" "$FM_HOME/config/fleet-ledger"
  # Named first: a real Quarterdeck on this machine must never be found.
  printf 'cli=firstmate-quarterdeck\nhome-id=fixture\n' > "$FM_HOME/config/quarterdeck"
}

task() {  # <task> [<status line>...]: record a ship task and its lines
  local id=$1
  shift
  [ -f "$S/$id.meta" ] || printf 'kind=ship\nproject=demo\n' > "$S/$id.meta"
  [ "$#" -eq 0 ] || printf '%s\n' "$@" >> "$S/$id.status"
}

wake() {  # <kind> <key> <payload>
  FM_STATE_OVERRIDE="$S" bash -c '. "$1/bin/fm-wake-lib.sh"; fm_wake_append "$2" "$3" "$4"' _ "$ROOT" "$1" "$2" "$3" \
    || fail "could not queue a wake"
}

say_status() {  # <task> <status line>: one line and the wake it raises
  task "$1" "$2"
  wake signal "$1.status" "signal: $1.status"
}

dispatcher() { bash "$ROOT/bin/fm-dispatcher.sh" "$@"; }
# In the background as itself, so $service is the dispatcher's own pid.
# shellcheck disable=SC2034 # Read by the tests that source this file.
start_service() { bash "$ROOT/bin/fm-dispatcher.sh" run 2>/dev/null & service=$!; }
decision() { bash "$ROOT/bin/fm-decision.sh" "$@"; }
followup() { bash "$ROOT/bin/fm-followup.sh" "$@"; }
engine_calls() { find "$FM_HOME/engine" -name '*.d' 2>/dev/null | wc -l | tr -d ' '; }
queued() { cat "$S/.wake-queue" 2>/dev/null | grep -c . || true; }
journal() { grep -F '"event":"decision.made"' "$S/fleet-ledger.jsonl" 2>/dev/null; }
journal_count() { journal | wc -l | tr -d ' '; }
event_count() { find "$S/dispatch/events" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l | tr -d ' '; }
is() { [ "$1" = "$2" ] || fail "$3: expected '$2', got '$1'"; }

wait_until() {  # <what> <command...>
  local what=$1 i=0
  shift
  until "$@"; do
    i=$((i + 1))
    [ "$i" -lt 200 ] || fail "timed out waiting for $what"
    sleep 0.1
  done
}
