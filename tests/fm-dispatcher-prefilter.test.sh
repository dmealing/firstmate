#!/usr/bin/env bash
# Behavior tests for dispatcher mechanical false-alarm pre-filters, default
# 60s settle window / burst coalescing, and record-safety invariants (out of
# order, duplicate, crash halfway) for every written record.
set -u

# shellcheck source=tests/dispatcher-helpers.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/dispatcher-helpers.sh"

# --- helpers for fake tmux / no-mistakes / git worktree -----------------------
setup_crew_env() {  # <home-name>
  new_home "$1"
  CREW_BIN="$FM_HOME/crew-bin"
  CREW_WT="$FM_HOME/wt"
  mkdir -p "$CREW_BIN" "$CREW_WT"
  git -C "$CREW_WT" init -q -b fm/alpha
  fm_git_identity fmtest fmtest@example.invalid
  git -C "$CREW_WT" commit -q --allow-empty -m init
  cat > "$CREW_BIN/tmux" <<'SH'
#!/usr/bin/env bash
state=$(cat "$FM_HOME/tmux-state" 2>/dev/null || echo alive)
case "$*" in
  list-sessions*)
    [ "$state" != no-server ] || { echo "no server running on /tmp/tmux-fake" >&2; exit 1; }
    echo "firstmate: 1 windows"
    ;;
  list-windows*)
    if [ "$state" = missing ]; then
      echo "other-window"
    else
      echo "fm-alpha"
      echo "fm-beta"
    fi
    ;;
  *pane_current_command*)
    [ "$state" != missing ] || { echo "can't find window: fm-alpha" >&2; exit 1; }
    if [ "$state" = dead ]; then echo bash; else echo claude; fi
    ;;
  *pane_tty*)
    [ "$state" != missing ] || { echo "can't find window: fm-alpha" >&2; exit 1; }
    ;;
  capture-pane*)
    [ "$state" != missing ] || { echo "can't find window: fm-alpha" >&2; exit 1; }
    cat "$FM_HOME/tmux-capture" 2>/dev/null || true
    ;;
  *)
    [ "$state" != missing ] || { echo "can't find window: fm-alpha" >&2; exit 1; }
    echo '%1'
    ;;
esac
SH
  cat > "$CREW_BIN/no-mistakes" <<'SH'
#!/usr/bin/env bash
mode=$(cat "$FM_HOME/nm-state" 2>/dev/null || echo none)
[ "$mode" != none ] || { echo "error: repo not initialized (run 'no-mistakes init' first)"; exit 1; }
head=$(git -C "$FM_HOME/wt" rev-parse HEAD 2>/dev/null || echo 0000000)
short=${head:0:7}
case "$*" in
  "daemon status")
    echo "● daemon running"
    exit 0
    ;;
  "axi")
    case "$mode" in
      running) printf 'count: 1 of 1 total\nruns[1]{id,branch,status,head,pr}:\n  01RUNA,fm/alpha,running,%s,""\n' "$head" ;;
      parked)  printf 'count: 1 of 1 total\nruns[1]{id,branch,status,head,pr}:\n  01RUNA,fm/alpha,running,%s,""\n' "$head" ;;
      passed)  printf 'count: 1 of 1 total\nruns[1]{id,branch,status,head,pr}:\n  01RUNA,fm/alpha,completed,%s,"https://example.test/pull/1"\n' "$head" ;;
    esac
    exit 0
    ;;
  "axi status"*)
    case "$mode" in
      running)
        printf 'id: 01RUNA\nbranch: fm/alpha\nhead: %s\nstatus: running\nactive_steps[1]{step,last_activity}:\n  review,1s ago\n' "$head"
        ;;
      parked)
        printf 'id: 01RUNA\nbranch: fm/alpha\nhead: %s\nstatus: awaiting_approval\ngate: review\nfindings[1]{id,severity,action,description}:\n  f1,error,ask-user,choose option\n' "$head"
        ;;
      passed)
        printf 'id: 01RUNA\nbranch: fm/alpha\nhead: %s\nstatus: completed\noutcome: passed\npr: https://example.test/pull/1\n' "$head"
        ;;
    esac
    exit 0
    ;;
  "runs "*)
    case "$mode" in
      running) printf '  running    fm/alpha  %s  2026-01-01 00:00\n' "$short" ;;
      parked)  printf '  running    fm/alpha  %s  2026-01-01 00:00\n' "$short" ;;
      passed)  printf '  completed  fm/alpha  %s  2026-01-01 00:00  https://example.test/pull/1\n' "$short" ;;
    esac
    exit 0
    ;;
esac
exit 1
SH
  chmod +x "$CREW_BIN/tmux" "$CREW_BIN/no-mistakes"
  printf 'kind=ship\nproject=demo\nharness=claude\nwindow=firstmate:fm-alpha\nworktree=%s\n' "$CREW_WT" > "$S/alpha.meta"
  printf 'alive\n' > "$FM_HOME/tmux-state"
  printf 'none\n' > "$FM_HOME/nm-state"
  : > "$FM_HOME/tmux-capture"
}

run_crew_dispatcher() {
  PATH="$CREW_BIN:$PATH" dispatcher once
}

set_claude_busy() {  # <busy|idle>
  if [ "$1" = busy ]; then
    bash "$ROOT/bin/fm-busy-event.sh" arm "$S" alpha --state busy --source claude-hook --event UserPromptSubmit >/dev/null || fail "arm busy failed"
  else
    bash "$ROOT/bin/fm-busy-event.sh" arm "$S" alpha --state idle --source claude-hook --event Stop >/dev/null || fail "arm idle failed"
  fi
}

# ==============================================================================
# 1. Mechanical stale-peek pre-filter
# ==============================================================================

# 1a. Actively busy via pane (converted lifecycle record)
setup_crew_env stale-busy-pane
task alpha 'working [at=1]: implementing changes'
set_claude_busy busy
wake stale firstmate:fm-alpha 'stale: firstmate:fm-alpha'
run_crew_dispatcher || fail "stale-busy-pane pass failed"
is "$(engine_calls) $(queued) $(event_count)" '0 0 0' "busy pane stale-peek starts no model turn"
is "$(journal_count)" 1 "busy pane stale-peek logs one journal decision"
is "$(journal | jq -r '.class + " " + .rule + " " + (.attempts | tostring) + " " + .verdict')" 'script stale-peek 0 routine' "busy pane stale-peek journals class=script attempts=0"
[ ! -e "$FM_HOME/page.log" ] || fail "busy pane stale-peek posted a card"
pass "stale-peek on a provably busy pane settles by script without invoking a model"

# 1b. Actively busy via run-step (validating)
setup_crew_env stale-busy-run
task alpha 'working [at=1]: running validation'
set_claude_busy idle
printf 'running\n' > "$FM_HOME/nm-state"
wake stale firstmate:fm-alpha 'stale: firstmate:fm-alpha (idle 120s, possible wedge, escalation 1)'
run_crew_dispatcher || fail "stale-busy-run pass failed"
is "$(engine_calls) $(queued) $(event_count)" '0 0 0' "validating run stale-peek starts no model turn"
is "$(journal | jq -r '.class + " " + .rule + " " + (.attempts | tostring)')" 'script stale-peek 0' "validating run stale-peek journals script decision"
pass "stale-peek on an actively validating run settles by script without invoking a model"

# 1c. Cleanly exited with terminal done via run-step passed
setup_crew_env stale-done-run
task alpha 'done [at=1]: PR https://example.test/pull/1 checks green'
printf 'dead\n' > "$FM_HOME/tmux-state"
printf 'passed\n' > "$FM_HOME/nm-state"
wake stale firstmate:fm-alpha 'stale: firstmate:fm-alpha'
run_crew_dispatcher || fail "stale-done-run pass failed"
is "$(engine_calls) $(queued) $(event_count)" '0 0 0' "passed-run done stale-peek starts no model turn"
is "$(journal | jq -r '.class + " " + .rule + " " + (.attempts | tostring)')" 'script stale-peek 0' "passed-run done stale-peek journals script decision"
pass "stale-peek on a cleanly finished passed-run task settles by script without invoking a model"

# 1d. Cleanly exited with terminal done (pane gone, no run, accepted done status)
setup_crew_env stale-done-exited
task alpha 'done [at=1]: built and committed on branch'
printf 'missing\n' > "$FM_HOME/tmux-state"
printf 'none\n' > "$FM_HOME/nm-state"
wake stale firstmate:fm-alpha 'stale: firstmate:fm-alpha'
run_crew_dispatcher || fail "stale-done-exited pass failed"
is "$(engine_calls) $(queued) $(event_count)" '0 0 0' "cleanly exited done worker stale-peek starts no model turn"
is "$(journal | jq -r '.class + " " + .rule + " " + (.attempts | tostring)')" 'script stale-peek 0' "cleanly exited done stale-peek journals script decision"
pass "stale-peek on a cleanly exited done worker settles by script without invoking a model"

# 1e. Genuine stalls MUST STILL invoke a model
setup_crew_env stale-genuine-idle
task alpha 'working [at=1]: stuck at prompt'
set_claude_busy idle
wake stale firstmate:fm-alpha 'stale: firstmate:fm-alpha'
run_crew_dispatcher || fail "stale-genuine-idle pass failed"
is "$(engine_calls) $(queued)" '1 0' "idle pane with working status-log fallback must invoke a model"

setup_crew_env stale-genuine-dead
task alpha 'working [at=1]: mid-task'
printf 'missing\n' > "$FM_HOME/tmux-state"
wake stale firstmate:fm-alpha 'stale: firstmate:fm-alpha'
run_crew_dispatcher || fail "stale-genuine-dead pass failed"
is "$(engine_calls) $(queued)" '1 0' "dead pane with working status must invoke a model"

setup_crew_env stale-genuine-parked-gate
task alpha 'working [at=1]: validating'
printf 'parked\n' > "$FM_HOME/nm-state"
wake stale firstmate:fm-alpha 'stale: firstmate:fm-alpha'
run_crew_dispatcher || fail "stale-genuine-parked-gate pass failed"
is "$(engine_calls) $(queued)" '1 0' "worker parked at a validation gate must invoke a model"

setup_crew_env stale-genuine-blocked
task alpha 'blocked [at=1] [key=b1]: build failing'
set_claude_busy busy
wake stale firstmate:fm-alpha 'stale: firstmate:fm-alpha'
run_crew_dispatcher || fail "stale-genuine-blocked pass failed"
is "$(engine_calls) $(queued)" '1 0' "open blocked status must invoke a model even if pane reads busy"

setup_crew_env stale-genuine-failed
task alpha 'failed [at=1]: tests crashed'
set_claude_busy busy
wake stale firstmate:fm-alpha 'stale: firstmate:fm-alpha'
run_crew_dispatcher || fail "stale-genuine-failed pass failed"
is "$(engine_calls) $(queued)" '1 0' "failed status must invoke a model"

setup_crew_env stale-genuine-stuck-busy-payload
task alpha 'working [at=1]: still running'
set_claude_busy busy
wake stale firstmate:fm-alpha 'stale: firstmate:fm-alpha (unread firstmate instruction: stuck-busy after 1800s; inspect the worker)'
run_crew_dispatcher || fail "stale-genuine-stuck-busy pass failed"
is "$(engine_calls) $(queued)" '1 0' "unread instruction stuck-busy alert must invoke a model"

setup_crew_env stale-genuine-stream-silent
task alpha 'working [at=1]: still running'
set_claude_busy busy
wake stale firstmate:fm-alpha 'stale: firstmate:fm-alpha (busy (model stream silent), escalation 1)'
run_crew_dispatcher || fail "stale-genuine-stream-silent pass failed"
is "$(engine_calls) $(queued)" '1 0' "model stream silent alert must invoke a model"

setup_crew_env stale-genuine-secondmate
printf 'kind=secondmate\nwindow=firstmate:fm-alpha\n' > "$S/alpha.meta"
task alpha 'done [at=1]: child finished'
wake stale firstmate:fm-alpha 'stale: firstmate:fm-alpha'
run_crew_dispatcher || fail "stale-genuine-secondmate pass failed"
is "$(engine_calls) $(queued)" '1 0' "secondmate stale wake must invoke a model"
pass "genuine stalls (idle/dead pane, parked gate, blocked/failed, stuck-busy/stream-silent alerts, secondmate) still invoke a model"

# ==============================================================================
# 2. Mechanical capacity-fill / stuck-work-check pre-filter
# ==============================================================================

# 2a. config/lane-capacity at cap -> defers stuck-work-check without model
setup_crew_env cap-lane-full
printf '2\n' > "$FM_HOME/config/lane-capacity"
printf 'kind=ship\nproject=demo\nharness=claude\nwindow=firstmate:fm-beta\nworktree=%s\n' "$CREW_WT" > "$S/beta.meta"
followup add --id stuck-work-check --at 1 --consider 'Check whether queued work can be dispatched' >/dev/null || fail "add stuck-work-check failed"
before_now=$(date +%s)
FM_DISPATCHER_CAPACITY_DEFER_SECS=600 run_crew_dispatcher || fail "cap-lane-full pass failed"
is "$(engine_calls) $(queued) $(event_count)" '0 0 0' "stuck-work-check at lane cap starts no model turn"
is "$(journal | jq -r '.class + " " + .rule + " " + (.attempts | tostring)')" 'script follow-up-due 0' "capacity deferral journals script decision"
[ -f "$S/dispatch/followups/stuck-work-check.json" ] || fail "deferred follow-up was dropped instead of re-booked"
is "$(jq -r '.queued // "none"' "$S/dispatch/followups/stuck-work-check.json")" none "deferred follow-up cleared queued flag"
new_at=$(jq -r '.at' "$S/dispatch/followups/stuck-work-check.json")
[ "$new_at" -ge $((before_now + 595)) ] || fail "deferred follow-up was not pushed into the future (got $new_at vs $before_now)"
# Next pass does not re-queue it prematurely
FM_DISPATCHER_CAPACITY_DEFER_SECS=600 run_crew_dispatcher || fail "second pass after deferral failed"
is "$(engine_calls) $(queued)" '0 0' "deferred follow-up waits until its new due time"
pass "stuck-work-check follow-up at lane capacity defers by script without invoking a model"

# 2b. config/project-capacity at cap (both fleet-wide and task-scoped)
setup_crew_env cap-project-full
mkdir -p "$FM_HOME/projects/demo"
git -C "$FM_HOME/projects/demo" init -q
printf 'demo 1\n' > "$FM_HOME/config/project-capacity"
printf 'kind=ship\nproject=%s\nharness=claude\nwindow=firstmate:fm-alpha\nworktree=%s\n' "$FM_HOME/projects/demo" "$CREW_WT" > "$S/alpha.meta"
followup add --id capacity-fill-1 --at 1 --consider 'Check if project capacity opened up to dispatch queued work' >/dev/null || fail "add capacity-fill-1 failed"
FM_DISPATCHER_CAPACITY_DEFER_SECS=600 run_crew_dispatcher || fail "cap-project-full pass failed"
is "$(engine_calls) $(queued)" '0 0' "capacity-fill at project cap starts no model turn"
[ -f "$S/dispatch/followups/capacity-fill-1.json" ] || fail "project-cap deferred follow-up missing"
is "$(jq -r '.queued // "none"' "$S/dispatch/followups/capacity-fill-1.json")" none "project-cap follow-up cleared queued flag"
pass "capacity-fill follow-up at project capacity defers by script without invoking a model"

# 2b'. A project with no cap has room, whatever the capped ones hold
mkdir -p "$FM_HOME/projects/uncapped"
git -C "$FM_HOME/projects/uncapped" init -q
followup add --id capacity-fill-2 --at 1 --consider 'Check if project capacity opened up to dispatch queued work' >/dev/null || fail "add capacity-fill-2 failed"
run_crew_dispatcher || fail "cap-project-uncapped pass failed"
is "$(engine_calls) $(queued)" '1 0' "a project with no cap must leave the check to a model"
pass "a full project cap does not defer the check while another project has no cap"

# 2b''. config/lane-capacity auto: full defers, room or a dead lane does not
setup_crew_env cap-auto-full
printf 'auto\nmin-avail-gb 999999\n' > "$FM_HOME/config/lane-capacity"
followup add --id stuck-work-check --at 1 --consider 'Check whether queued work can be dispatched' >/dev/null || fail "add failed"
run_crew_dispatcher || fail "cap-auto-full pass failed"
is "$(engine_calls) $(queued)" '0 0' "an auto cap that admits no lane starts no model turn"
printf 'dead\n' > "$FM_HOME/tmux-state"
followup add --id stuck-work-again --at 1 --consider 'Check whether queued work can be dispatched' >/dev/null || fail "add failed"
run_crew_dispatcher || fail "cap-auto-dead pass failed"
is "$(engine_calls) $(queued)" '1 0' "a dead lane under an auto cap must reach a model"
pass "an auto lane cap defers the check only while live workers hold every lane"

# 2c. Below capacity -> invokes model
setup_crew_env cap-lane-under
printf '2\n' > "$FM_HOME/config/lane-capacity"
followup add --id stuck-work-check --at 1 --consider 'Check whether queued work can be dispatched' >/dev/null || fail "add failed"
run_crew_dispatcher || fail "cap-lane-under pass failed"
is "$(engine_calls) $(queued)" '1 0' "stuck-work-check below lane cap must invoke a model"
pass "stuck-work-check below declared capacity still invokes a model"

# 2d. Dead/parked lane occupying a slot -> NOT suppressed (needs cleanup)
setup_crew_env cap-lane-dead-slot
printf '2\n' > "$FM_HOME/config/lane-capacity"
printf 'kind=ship\nproject=demo\nharness=claude\nwindow=firstmate:fm-beta\nworktree=%s\n' "$CREW_WT" > "$S/beta.meta"
printf 'dead\n' > "$FM_HOME/tmux-state"
followup add --id stuck-work-check --at 1 --consider 'Check whether queued work can be dispatched' >/dev/null || fail "add failed"
run_crew_dispatcher || fail "cap-lane-dead-slot pass failed"
is "$(engine_calls) $(queued)" '1 0' "dead lanes must not count as active capacity; model must wake"
pass "dead lanes occupying lane-capacity slots do not suppress stuck-work-check"

# 2e. Malformed capacity config -> fail-closed (invokes model)
setup_crew_env cap-lane-invalid
printf 'not-a-number\n' > "$FM_HOME/config/lane-capacity"
followup add --id stuck-work-check --at 1 --consider 'Check whether queued work can be dispatched' >/dev/null || fail "add failed"
run_crew_dispatcher || fail "cap-lane-invalid pass failed"
is "$(engine_calls) $(queued)" '1 0' "malformed capacity config must fail closed to a model"
pass "malformed capacity configuration fails closed to a model"

# 2f. Non-capacity follow-ups at full capacity MUST STILL invoke a model
setup_crew_env cap-non-capacity
printf '1\n' > "$FM_HOME/config/lane-capacity"
followup add --id cap-promise --at 1 --consider 'Tell the captain if capacity is still full' >/dev/null || fail "add promise failed"
run_crew_dispatcher || fail "cap-promise pass failed"
is "$(engine_calls)" 1 "captain promise follow-up must invoke a model even at cap"

followup add --id cap-other --at 1 --consider 'Check the rebuild artifact' >/dev/null || fail "add other failed"
run_crew_dispatcher || fail "cap-other pass failed"
is "$(engine_calls)" 2 "non-capacity timed check must invoke a model even at cap"

followup add --id cap-state --when alpha 'done' --consider 'capacity-fill after alpha done' >/dev/null || fail "add state failed"
say_status alpha 'done [at=1]: finished'
run_crew_dispatcher || fail "cap-state pass failed"
is "$(engine_calls)" 3 "state-transition follow-up must invoke a model even at cap"
pass "state transitions, captain promises, and non-capacity follow-ups always invoke a model"

# ==============================================================================
# 3. Redundant done-review suppression
# ==============================================================================
new_home done-dedup
say_status alpha 'done [at=1]: built it'
dispatcher once || fail "first done-review failed"
is "$(engine_calls) $(queued) $(journal_count)" '1 0 1' "first done-review runs one model decision"
[ -s "$S/dispatch/done-reviewed/alpha.json" ] || fail "done-reviewed record was not written after real model decision"
recorded_bytes=$(jq -r '.status_bytes' "$S/dispatch/done-reviewed/alpha.json")
is "$recorded_bytes" "$(wc -c < "$S/alpha.status" | tr -d ' ')" "done-reviewed records exact status byte size"

# 3a. Redundant done-review wake with zero new bytes -> settled by script
wake signal alpha.status 'signal: alpha.status'
dispatcher once || fail "redundant done-review pass failed"
is "$(engine_calls) $(queued) $(journal_count)" '1 0 2' "redundant done-review starts no second model turn and journals script decision"
is "$(journal | tail -n 1 | jq -r '.class + " " + .rule + " " + (.attempts | tostring) + " " + .verdict')" 'script done-review 0 routine' "redundant done-review journals class=script attempts=0"

# 3b. Appending a new status line -> invokes model and updates recorded offset
say_status alpha 'done [at=2]: PR https://example.test/pull/9 checks green'
dispatcher once || fail "done-review with new bytes failed"
is "$(engine_calls) $(queued)" '2 0' "new status bytes invoke a fresh model decision"
is "$(jq -r '.status_bytes' "$S/dispatch/done-reviewed/alpha.json")" "$(wc -c < "$S/alpha.status" | tr -d ' ')" "done-reviewed updates to new status byte size"

# 3c. Expired dedup window -> invokes model again
jq -c '.at = (.at - 20000)' "$S/dispatch/done-reviewed/alpha.json" > "$S/dr.tmp" && mv -f "$S/dr.tmp" "$S/dispatch/done-reviewed/alpha.json"
wake signal alpha.status 'signal: alpha.status'
dispatcher once || fail "expired done-review pass failed"
is "$(engine_calls) $(queued)" '3 0' "done-review past dedup window invokes a model"

# 3d. Disabled dedup (FM_DISPATCHER_DONE_DEDUP_SECS=0) -> invokes model
wake signal alpha.status 'signal: alpha.status'
FM_DISPATCHER_DONE_DEDUP_SECS=0 dispatcher once || fail "disabled done-review dedup pass failed"
is "$(engine_calls) $(queued)" '4 0' "FM_DISPATCHER_DONE_DEDUP_SECS=0 disables suppression"

# 3e. Replaced status file with identical byte size (new inode/ident) -> invokes model
cp "$S/alpha.status" "$S/alpha.status.new"
mv -f "$S/alpha.status.new" "$S/alpha.status"
wake signal alpha.status 'signal: alpha.status'
dispatcher once || fail "replaced status file pass failed"
is "$(engine_calls) $(queued)" '5 0' "replaced status file of identical size invokes a model"

# 3f. Two unusable attempts (give-up) do NOT write done-reviewed
new_home done-dedup-gaveup
echo silent > "$FM_HOME/stub-mode"
say_status alpha 'done [at=1]: built it'
for _ in 1 2 3; do dispatcher once 2>/dev/null; rm -f "$S"/dispatch/events/*/not-before; done
is "$(engine_calls) $(queued)" '2 0' "give-up took two tries and settled"
[ ! -e "$S/dispatch/done-reviewed/alpha.json" ] || fail "give-up fallback must not write done-reviewed"
echo decide > "$FM_HOME/stub-mode"
wake signal alpha.status 'signal: alpha.status'
dispatcher once || fail "post-giveup done-review failed"
is "$(engine_calls) $(queued)" '3 0' "done-review after a give-up still invokes a model"
pass "redundant done-review suppresses zero-new-byte repeats and runs a model on new bytes, expiry, replacement, or prior give-up"

# ==============================================================================
# 4. Default FM_DISPATCHER_SETTLE_SECS=60 and same-task burst coalescing
# ==============================================================================
new_home settle-default-60
now_ep=$(date +%s)
task alpha 'working [at=1]: step 1'
printf '%s\t1\tsignal\talpha.status\tsignal: alpha.status\n' "$((now_ep - 30))" > "$S/.wake-queue"
# Unset FM_DISPATCHER_SETTLE_SECS so the script's built-in default (60s) applies.
( unset FM_DISPATCHER_SETTLE_SECS; dispatcher once ) || fail "pass at 30s age with default settle failed"
is "$(engine_calls) $(queued)" '0 1' "30s-old row waits inside default 60s settle window"
task alpha 'done [at=2]: built it'
printf '%s\t2\tsignal\talpha.status\tsignal: alpha.status\n' "$((now_ep - 10))" >> "$S/.wake-queue"
( unset FM_DISPATCHER_SETTLE_SECS; dispatcher once ) || fail "second pass inside 60s settle failed"
is "$(engine_calls) $(queued)" '0 2' "second row for same task stays queued inside 60s window"
# Advance first row past 60s -> both rows coalesce into one event and one model call.
printf '%s\t1\tsignal\talpha.status\tsignal: alpha.status\n%s\t2\tsignal\talpha.status\tsignal: alpha.status\n' \
  "$((now_ep - 61))" "$((now_ep - 10))" > "$S/.wake-queue"
( unset FM_DISPATCHER_SETTLE_SECS; dispatcher once ) || fail "pass past 60s default settle failed"
is "$(engine_calls) $(queued)" '1 0' "past 60s default settle, burst coalesces into one decision"
is "$(journal | jq -r '.wakes | length')" 2 "one coalesced decision answered both burst rows"
pass "default FM_DISPATCHER_SETTLE_SECS=60 holds bursts for 60s and coalesces same-task rows into one decision"

# ==============================================================================
# 5. Record safety matrix: out-of-order, twice, cut off halfway
# ==============================================================================

# 5a. Record: outcome.json + fleet-ledger.jsonl (crash halfway & repeat on prefilter)
for step in outcome follow-ups journal cursor ack; do
  setup_crew_env "prefilter-crash-$step"
  task alpha 'working [at=1]: busy'
  set_claude_busy busy
  wake stale firstmate:fm-alpha 'stale: firstmate:fm-alpha'
  FM_DECISION_CRASH_AFTER=$step run_crew_dispatcher 2>/dev/null
  is "$(engine_calls)" 0 "prefilter crash after $step: zero model calls"
  rm -f "$S"/dispatch/events/*/not-before
  run_crew_dispatcher || fail "recovery after prefilter crash at $step failed"
  is "$(engine_calls) $(queued) $(journal_count) $(event_count)" '0 0 1 0' "prefilter crash after $step: recovered with 0 models and 1 journal line"
done
pass "pre-filtered stale-peek recovers cleanly from a crash at every settle step"

# 5b. Record: state/dispatch/followups/<id>.json (fm-followup.sh defer)
#   - twice (idempotent), out-of-order (queue-due before ack / missing / unqueued), cut off halfway
setup_crew_env defer-safety
printf '1\n' > "$FM_HOME/config/lane-capacity"
followup add --id stuck-work-check --at 1 --consider 'Check whether queued work can be dispatched' >/dev/null || fail "add failed"
FM_DISPATCHER_CAPACITY_DEFER_SECS=600 FM_DECISION_CRASH_AFTER=follow-ups run_crew_dispatcher 2>/dev/null
is "$(engine_calls) $(queued)" '0 1' "crash after defer: zero model calls, row still queued"
first_at=$(jq -r '.at' "$S/dispatch/followups/stuck-work-check.json")
# Out-of-order: queue-due runs BEFORE ack while deferred follow-up is unqueued and in the future
followup queue-due || fail "queue-due before ack failed"
[ -f "$S/dispatch/followups/stuck-work-check.json" ] || fail "queue-due before ack deleted deferred follow-up"
is "$(jq -r '.queued // "none"' "$S/dispatch/followups/stuck-work-check.json")" none "queue-due before ack did not re-queue deferred follow-up"
# Same step twice: running defer again on an already-unqueued follow-up is a no-op
FM_DISPATCHER_CAPACITY_DEFER_SECS=900 followup defer 900 stuck-work-check || fail "repeat defer failed"
is "$(jq -r '.at' "$S/dispatch/followups/stuck-work-check.json")" "$first_at" "repeat defer changed .at on an already-deferred follow-up"
# Out-of-order: defer on a missing follow-up exits 0 cleanly
followup defer 600 nonexistent-followup || fail "defer on missing follow-up failed"
# Resume after crash: finishes journal + ack with zero model calls and preserves first_at
rm -f "$S"/dispatch/events/*/not-before
FM_DISPATCHER_CAPACITY_DEFER_SECS=600 run_crew_dispatcher || fail "recovery after defer crash failed"
is "$(engine_calls) $(queued) $(journal_count) $(event_count)" '0 0 1 0' "defer crash recovery finished cleanly"
is "$(jq -r '.at' "$S/dispatch/followups/stuck-work-check.json")" "$first_at" "defer crash recovery did not re-shift .at"
pass "follow-up defer record is safe under twice, out-of-order queue-due/missing, and crash halfway"

# 5c. Record: state/dispatch/done-reviewed/<task>.json
#   - twice, out-of-order (older offset after newer), cut off halfway, corrupt fail-closed
new_home done-reviewed-safety
say_status alpha 'done [at=1]: built it'
FM_DECISION_CRASH_AFTER=cursor dispatcher once 2>/dev/null
is "$(engine_calls) $(queued) $(journal_count)" '1 1 1' "crash after cursor before done-reviewed: 1 model, 1 journal, still queued"
[ ! -e "$S/dispatch/done-reviewed/alpha.json" ] || fail "done-reviewed existed before its step ran"
rm -f "$S"/dispatch/events/*/not-before
dispatcher once || fail "recovery after crash before done-reviewed failed"
is "$(engine_calls) $(queued) $(journal_count) $(event_count)" '1 0 1 0' "recovery wrote done-reviewed and acked with no second model call"
[ -s "$S/dispatch/done-reviewed/alpha.json" ] || fail "done-reviewed missing after crash recovery"

# Out-of-order: older event with smaller byte offset must not regress larger recorded offset
cur_ident=$(jq -r '.status_ident' "$S/dispatch/done-reviewed/alpha.json")
cur_bytes=$(jq -r '.status_bytes' "$S/dispatch/done-reviewed/alpha.json")
printf 'alpha\t5\t%s\n' "$cur_ident" > "$FM_HOME/older.cursor"
FM_STATE_OVERRIDE="$S" bash -c '
  . "$1/bin/fm-wake-lib.sh"
  . "$1/bin/fm-classify-lib.sh"
  . "$1/bin/fm-dispatcher-lib.sh"
  . "$1/bin/fm-decision-lib.sh"
  . "$1/bin/fm-dispatch-prefilter-lib.sh"
  fm_dispatch_record_done_review "$2" alpha e-old "$3"
' _ "$ROOT" "$S" "$FM_HOME/older.cursor" || fail "out-of-order record call failed"
is "$(jq -r '.status_bytes' "$S/dispatch/done-reviewed/alpha.json")" "$cur_bytes" "out-of-order smaller offset must not regress done-reviewed"

# Same step twice: repeating with same offset succeeds idempotently
printf 'alpha\t%s\t%s\n' "$cur_bytes" "$cur_ident" > "$FM_HOME/same.cursor"
FM_STATE_OVERRIDE="$S" bash -c '
  . "$1/bin/fm-wake-lib.sh"
  . "$1/bin/fm-classify-lib.sh"
  . "$1/bin/fm-dispatcher-lib.sh"
  . "$1/bin/fm-decision-lib.sh"
  . "$1/bin/fm-dispatch-prefilter-lib.sh"
  fm_dispatch_record_done_review "$2" alpha e-same "$3"
  fm_dispatch_record_done_review "$2" alpha e-same "$3"
' _ "$ROOT" "$S" "$FM_HOME/same.cursor" || fail "duplicate record call failed"
is "$(jq -r '.status_bytes' "$S/dispatch/done-reviewed/alpha.json")" "$cur_bytes" "duplicate write preserves status_bytes"

# Cut off / corrupt record on disk fails closed to model and repairs itself
printf '{"broken\n' > "$S/dispatch/done-reviewed/alpha.json"
wake signal alpha.status 'signal: alpha.status'
dispatcher once || fail "pass over corrupt done-reviewed failed"
is "$(engine_calls) $(queued)" '2 0' "corrupt done-reviewed record fails closed to a model"
is "$(jq -r '.status_bytes' "$S/dispatch/done-reviewed/alpha.json")" "$cur_bytes" "model run repairs corrupt done-reviewed record"
pass "done-reviewed record is safe under out-of-order offsets, duplicate writes, crash halfway, and corrupt files"
