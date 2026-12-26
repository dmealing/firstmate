#!/usr/bin/env bash
# tests/fm-pr-check-poll.test.sh - the published poll: its static contract,
# degraded wakes, publication races, and device renumbering.
set -u

# shellcheck source=tests/pr-check-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/pr-check-helpers.sh"

make_poll_fixture() {
  local dir=$1
  cp "$POLL" "$dir/home/state/task-a.check.sh"
  printf '%s\n%s\n%s\n%s\n%s\n' \
    github https://github.com/o/r/pull/1 github.com o/r 1 > "$dir/home/state/task-a.pr-poll"
  chmod 0600 "$dir/home/state/task-a.check.sh" "$dir/home/state/task-a.pr-poll"
}

test_static_poll_contract() {
  local dir state out rc
  dir=$(make_case poll-contract)
  make_poll_fixture "$dir"

  for state in OPEN CLOSED EMPTY MALFORMED; do
    case "$state" in
      EMPTY) value= ;;
      MALFORMED) value='not-a-state' ;;
      *) value=$state ;;
    esac
    out=$(FM_TEST_GH_STATE="$value" run_poll "$dir")
    [ -z "$out" ] || fail "static poll emitted for non-merged state"
  done
  out=$(FM_TEST_GH_STATE=MERGED run_poll "$dir")
  [ "$out" = merged ] || fail "static poll did not emit exactly one merged line"
  out=$(FM_TEST_GH_FAIL=1 run_poll "$dir")
  [ -z "$out" ] || fail "static poll emitted after gh failure"

  mv "$dir/home/state/task-a.pr-poll" "$dir/home/state/task-a.pr-poll.missing"
  out=$(run_poll "$dir")
  [ -z "$out" ] || fail "static poll emitted with missing sidecar"
  mv "$dir/home/state/task-a.pr-poll.missing" "$dir/home/state/task-a.pr-poll"
  printf '%s\n%s\n%s\n%s\n%s\n%s\n' github https://github.com/o/r/pull/1 github.com o/r 1 extra > "$dir/home/state/task-a.pr-poll"
  out=$(FM_TEST_GH_STATE=MERGED run_poll "$dir")
  [ -z "$out" ] || fail "static poll emitted with multiline sidecar"
  printf '%s\n%s\n%s\n%s\n%s\n' github https://github.com/o/r/pull/1x github.com o/r 1x > "$dir/home/state/task-a.pr-poll"
  out=$(FM_TEST_GH_STATE=MERGED run_poll "$dir")
  [ -z "$out" ] || fail "static poll emitted with malformed numeric data"

  make_poll_fixture "$dir"
  set +e
  out=$(FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" FM_CHECK_TIMEOUT=1 FM_TEST_GH_LOG="$dir/gh.log" \
    FM_TEST_GH_SLEEP=3 PATH="$dir/fakebin:$BASE_PATH" \
    bash -c '. "$1"; run_check "$2"' bash "$WATCH" "$dir/home/state/task-a.check.sh")
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "watcher run_check timeout wrapper failed"
  [ -z "$out" ] || fail "timed-out static poll emitted output"

  write_poll_meta "$dir/home/state" task-a https://github.com/o/r/pull/1
  fm_pr_poll_prepare "$dir/home/state" task-a github https://github.com/o/r/pull/1 github.com o/r 1 "$POLL" \
    || fail "could not prepare authenticated watcher poll"
  fm_pr_poll_publish_prepared || fail "could not publish authenticated watcher poll"
  rm -f "$dir/home/state/.last-check"
  set +e
  FM_TEST_GH_STATE=MERGED run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch.out" 2> "$dir/watch.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "watcher did not surface merged poll"
  [ "$(grep -c '^check: .*: merged$' "$dir/watch.out")" -eq 1 ] || fail "watcher did not convert merged output into exactly one wake"
  pass "static poll is silent except for one merged line and remains watcher-bounded"
}

test_degraded_watch_opt_in_absent_preserves_merged_only_behavior() {
  local dir state out url
  url=https://github.com/o/r/pull/1
  dir=$(make_case degraded-opt-in-absent-github)
  state="$dir/home/state"
  rm -f "$dir/home/config/pr-degraded-watch"
  make_poll_fixture "$dir"
  : > "$dir/gh.log"
  out=$(FM_TEST_GH_ROLLUP='[{"__typename":"CheckRun","name":"ci","status":"COMPLETED","conclusion":"FAILURE"}]' run_poll "$dir")
  [ -z "$out" ] || fail "flag-absent GitHub poll emitted a degraded line"
  grep -qF 'pr view https://github.com/o/r/pull/1 --json state' "$dir/gh.log" \
    || fail "flag-absent GitHub poll did not use the merged-only query"
  ! grep -q 'statusCheckRollup' "$dir/gh.log" || fail "flag-absent GitHub poll requested rollup data"

  rm -f "$state/task-a.check.sh" "$state/task-a.pr-poll"
  write_poll_meta "$state" task-a "$url"
  fm_pr_poll_prepare "$state" task-a github "$url" github.com o/r 1 "$POLL" \
    || fail "could not prepare flag-absent GitHub poll"
  fm_pr_poll_publish_prepared || fail "could not publish flag-absent GitHub poll"
  add_stop_custom_check "$dir"
  : > "$dir/gh.log"
  FM_TEST_GH_ROLLUP='[{"__typename":"CheckRun","name":"ci","status":"COMPLETED","conclusion":"FAILURE"}]' \
    run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/github-watch.out" 2> "$dir/github-watch.err" \
    || fail "flag-absent GitHub watcher failed: $(cat "$dir/github-watch.err")"
  ! grep -q 'degraded after ready' "$dir/github-watch.out" || fail "flag-absent GitHub watcher woke on degradation"
  ! grep -q 'statusCheckRollup' "$dir/gh.log" || fail "flag-absent GitHub watcher made an extra rollup read"

  dir=$(make_case degraded-opt-in-absent-gitlab)
  state="$dir/home/state"
  rm -f "$dir/home/config/pr-degraded-watch"
  write_poll_meta "$state" task-a https://gitlab.example/group/subgroup/project/-/merge_requests/7
  fm_pr_poll_prepare "$state" task-a gitlab \
    https://gitlab.example/group/subgroup/project/-/merge_requests/7 \
    gitlab.example group/subgroup/project 7 "$POLL" \
    || fail "could not prepare flag-absent GitLab poll"
  fm_pr_poll_publish_prepared || fail "could not publish flag-absent GitLab poll"
  : > "$dir/glab.log"
  out=$(FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed run_poll "$dir")
  [ -z "$out" ] || fail "flag-absent GitLab poll emitted a degraded line"
  grep -qF 'mr view 7 -R https://gitlab.example/group/subgroup/project' "$dir/glab.log" \
    || fail "flag-absent GitLab poll did not use the merged-only query"
  ! grep -qE '(-F json| api .*merge_trains|api .*pipelines)' "$dir/glab.log" \
    || fail "flag-absent GitLab poll made an extra JSON, pipeline, or train read"
  add_stop_custom_check "$dir"
  : > "$dir/glab.log"
  FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed \
    run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/gitlab-watch.out" 2> "$dir/gitlab-watch.err" \
    || fail "flag-absent GitLab watcher failed: $(cat "$dir/gitlab-watch.err")"
  ! grep -qE 'degraded after ready|ontrain' "$dir/gitlab-watch.out" \
    || fail "flag-absent GitLab watcher processed an opt-in result"
  ! grep -qE '(-F json| api .*merge_trains|api .*pipelines)' "$dir/glab.log" \
    || fail "flag-absent GitLab watcher made an extra JSON, pipeline, or train read"

  dir=$(make_case degraded-opt-in-absent-registration)
  rm -f "$dir/home/config/pr-degraded-watch"
  write_task_meta "$dir" task-a
  FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed \
    run_check_entry "$dir" task-a https://gitlab.example/group/subgroup/project/-/merge_requests/7 \
      > "$dir/register.out" 2> "$dir/register.err" \
    || fail "flag-absent GitLab registration failed: $(cat "$dir/register.err")"
  [ ! -s "$dir/glab.log" ] || fail "flag-absent registration performed a GitLab baseline read"
  [ -e "$dir/home/state/task-a.check.sh" ] || fail "flag-absent registration did not preserve the merged poll"
  pass "degraded wake reads are opt-in; absent flag keeps GitHub and GitLab polls merged-only, silent, and baseline-free"
}

test_degraded_watch_flag_refreshes_each_sweep() {
  local dir state url pid i
  dir=$(make_case degraded-watch-flag-refresh)
  state="$dir/home/state"
  url=https://github.com/o/r/pull/1
  write_task_meta "$dir" task-a
  FM_TEST_GH_STATE=OPEN run_check_entry "$dir" task-a "$url" >/dev/null 2>/dev/null \
    || fail "could not seed the opt-in PR watch"
  rm -f "$dir/home/config/pr-degraded-watch" "$state/.last-check"
  FM_TEST_WATCH_BOUND=30 \
    FM_TEST_GH_ROLLUP='[{"__typename":"CheckRun","name":"ci","status":"COMPLETED","conclusion":"FAILURE"}]' \
    run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch.out" 2> "$dir/watch.err" &
  pid=$!
  i=0
  while [ "$i" -lt 1000 ] && [ ! -e "$state/.last-check" ]; do sleep 0.01; i=$((i + 1)); done
  [ -e "$state/.last-check" ] || fail "watcher did not finish its first disabled sweep: $(cat "$dir/watch.err") $(cat "$dir/watch.out") $(cat "$dir/gh.log")"
  : > "$dir/home/config/pr-degraded-watch"
  wait "$pid" || fail "watcher failed after the opt-in flag was enabled: $(cat "$dir/watch.err") $(cat "$dir/watch.out")"
  [ "$(grep -c 'degraded after ready' "$dir/watch.out")" -eq 1 ] \
    || fail "watcher did not refresh opt-in before its next sweep: $(cat "$dir/watch.out")"
  ! grep -q 'check: task-a.check.sh:' "$dir/watch.out" \
    || fail "disabled degraded result fell through to a generic wake: $(cat "$dir/watch.out")"
  pass "watcher refreshes the degraded-watch flag each sweep and drops disabled poll results"
}

test_degraded_watch_flag_in_an_overridden_home() {
  local dir home state code url failing new_head
  dir=$(make_case degraded-overridden-home)
  home="$dir/home"
  state="$home/state"
  code="$dir/code"
  url=https://github.com/o/r/pull/1
  failing='[{"__typename":"CheckRun","name":"ci","status":"COMPLETED","conclusion":"FAILURE"}]'
  new_head=fedcba9876543210fedcba9876543210fedcba98
  # The opt-in flag exists only in a home reached through FM_ROOT_OVERRIDE
  # with FM_HOME unset; the code checkout the scripts run from has none.
  mkdir -p "$code/config" "$home/bin"
  cp -R "$ROOT/bin" "$code/bin"
  cp "$dir/root/bin/fm-guard.sh" "$home/bin/fm-guard.sh"
  write_task_meta "$dir" task-a
  env -u FM_HOME -u FM_CONFIG_OVERRIDE FM_ROOT_OVERRIDE="$home" \
    FM_TEST_GUARD_LOG="$dir/guard.log" FM_TEST_GH_LOG="$dir/gh.log" \
    FM_TEST_GH_AXI_LOG="$dir/gh-axi.log" FM_TEST_GLAB_LOG="$dir/glab.log" \
    FM_TEST_GERRIT_AXI_LOG="$dir/gerrit-axi.log" FM_TEST_JQ="$REAL_JQ" \
    FM_TEST_GH_ROLLUP="$failing" PATH="$dir/fakebin:$BASE_PATH" \
    "$code/bin/fm-pr-check.sh" task-a "$url" > "$dir/register.out" 2> "$dir/register.err" \
    || fail "registration in an overridden home failed: $(cat "$dir/register.err")"
  [ -f "$state/task-a.pr-poll-degraded" ] \
    || fail "the registration baseline read ignored the overridden home's flag: $(cat "$dir/gh.log")"
  rm -f "$state/.last-check"
  FM_TEST_WATCH_HOME_VIA_ROOT=1 FM_TEST_WATCH_SCRIPT="$code/bin/fm-watch.sh" \
    FM_TEST_WATCH_STOP_WHEN="$state/.last-check" FM_TEST_GH_ROLLUP="$failing" \
    run_watcher_bounded "$home" "$dir/fakebin" > "$dir/watch-1.out" 2> "$dir/watch-1.err" || true
  [ "$(grep -c 'degraded after ready' "$dir/watch-1.out")" -eq 0 ] \
    || fail "watcher in an overridden home woke for a head already failing at registration: $(cat "$dir/watch-1.out")"
  ack_watcher_cycle "$state" || fail "overridden-home baseline cycle acknowledgement failed"
  rm -f "$state/.last-check"
  FM_TEST_WATCH_HOME_VIA_ROOT=1 FM_TEST_WATCH_SCRIPT="$code/bin/fm-watch.sh" \
    FM_TEST_GH_HEAD="$new_head" FM_TEST_GH_ROLLUP="$failing" \
    run_watcher_bounded "$home" "$dir/fakebin" > "$dir/watch-2.out" 2> "$dir/watch-2.err" || true
  [ "$(grep -c "degraded after ready: degraded head=$new_head" "$dir/watch-2.out")" -eq 1 ] \
    || fail "watcher's validated poll ignored the overridden home's flag: $(cat "$dir/watch-2.out") $(cat "$dir/watch-2.err")"
  pass "a degraded-watch flag only in a home reached through FM_ROOT_OVERRIDE arms the baseline and wakes"
}

test_github_degraded_poll() {
  local dir out
  dir=$(make_case github-degraded-poll)
  make_poll_fixture "$dir"

  # A failing check after the ready report emits exactly one degraded line
  # naming the head; the same line for every failing conclusion shape.
  for shape in \
    'CheckRun|FAILURE' \
    'CheckRun|TIMED_OUT' \
    'CheckRun|STARTUP_FAILURE' \
    'StatusContext|FAILURE' \
    'StatusContext|ERROR'; do
    typename=${shape%%|*}
    verdict=${shape#*|}
    if [ "$typename" = CheckRun ]; then
      rollup="[{\"__typename\":\"CheckRun\",\"name\":\"ci\",\"status\":\"COMPLETED\",\"conclusion\":\"$verdict\"}]"
    else
      rollup="[{\"__typename\":\"StatusContext\",\"context\":\"ci\",\"state\":\"$verdict\"}]"
    fi
    out=$(FM_TEST_GH_ROLLUP="$rollup" run_poll "$dir")
    [ "$out" = "degraded head=0123456789abcdef0123456789abcdef01234567 jobs=ci:$verdict" ] \
      || fail "GitHub poll did not emit exactly one degraded line for rollup $rollup: $out"
  done
  out=$(FM_TEST_GH_ROLLUP='[{"__typename":"CheckRun","name":"lint","status":"COMPLETED","conclusion":"SUCCESS"},{"__typename":"CheckRun","name":"ci","status":"COMPLETED","conclusion":"FAILURE"}]' run_poll "$dir")
  [ "$out" = 'degraded head=0123456789abcdef0123456789abcdef01234567 jobs=ci:FAILURE' ] \
    || fail "GitHub poll did not skip a green check beside a failing one: $out"
  out=$(FM_TEST_GH_ROLLUP='[{"__typename":"CheckRun","name":"ci","status":"COMPLETED","conclusion":"FAILURE","detailsUrl":"https://ci.example/run/1"},{"__typename":"CheckRun","name":"lint","status":"COMPLETED","conclusion":"TIMED_OUT"}]' run_poll "$dir")
  [ "$out" = 'degraded head=0123456789abcdef0123456789abcdef01234567 jobs=ci:FAILURE,lint:TIMED_OUT url=https://ci.example/run/1' ] \
    || fail "GitHub poll did not name every failing check and the first check's URL: $out"

  # A merged, pending, skipped, or green rollup, a non-open pull request, an
  # unreadable head, and a gh failure all stay silent.
  for rollup in \
    '[{"__typename":"CheckRun","name":"ci","status":"COMPLETED","conclusion":"SUCCESS"}]' \
    '[{"__typename":"CheckRun","name":"ci","status":"IN_PROGRESS","conclusion":null}]' \
    '[{"__typename":"CheckRun","name":"ci","status":"COMPLETED","conclusion":"SKIPPED"}]' \
    '[]'; do
    out=$(FM_TEST_GH_ROLLUP="$rollup" run_poll "$dir")
    [ -z "$out" ] || fail "GitHub poll emitted for a non-failing rollup $rollup"
  done
  out=$(FM_TEST_GH_POLL_STATE=MERGED FM_TEST_GH_ROLLUP='[{"__typename":"CheckRun","name":"ci","status":"COMPLETED","conclusion":"FAILURE"}]' run_poll "$dir")
  [ "$out" = merged ] || fail "GitHub poll did not keep the merged wake unchanged"
  out=$(FM_TEST_GH_POLL_STATE=CLOSED FM_TEST_GH_ROLLUP='[{"__typename":"CheckRun","name":"ci","status":"COMPLETED","conclusion":"FAILURE"}]' run_poll "$dir")
  [ -z "$out" ] || fail "GitHub poll emitted a degraded line for a closed pull request"
  out=$(FM_TEST_GH_HEAD=not-a-head FM_TEST_GH_ROLLUP='[{"__typename":"CheckRun","name":"ci","status":"COMPLETED","conclusion":"FAILURE"}]' run_poll "$dir")
  [ -z "$out" ] || fail "GitHub poll emitted a degraded line for an unreadable head"
  out=$(FM_TEST_GH_FAIL=1 run_poll "$dir")
  [ -z "$out" ] || fail "GitHub poll emitted after a gh failure"
  pass "GitHub poll emits one degraded line per failing rollup and stays silent otherwise"
}

test_degraded_poll_wakes_once_per_transition() {
  local dir state out rc url
  dir=$(make_case degraded-dedupe)
  state="$dir/home/state"
  ln -sf "$REAL_JQ" "$dir/fakebin/jq"
  url=https://gitlab.example/group/subgroup/project/-/merge_requests/7

  # The identity the poll emits is the only thing the dedupe marker may hold.
  fm_pr_poll_degraded_identity_valid 'head=0123456789abcdef0123456789abcdef01234567' \
    || fail "the identity validator rejected a GitHub head"
  fm_pr_poll_degraded_identity_valid 'pipeline=941' \
    || fail "the identity validator rejected a GitLab pipeline"
  for identity in 'head=0123456789abcdef0123456789abcdef0123456' 'head=0123456789ABCDEF0123456789abcdef01234567' \
    'head=' 'pipeline=0' 'pipeline=00941' 'pipeline=941x' 'pipeline=' 'merged' 'degraded' \
    'head=0123456789abcdef0123456789abcdef01234567
injected'; do
    fm_pr_poll_degraded_identity_valid "$identity" 2>/dev/null \
      && fail "the identity validator accepted $identity"
  done

  write_poll_meta "$state" task-a "$url"
  fm_pr_poll_prepare "$state" task-a gitlab "$url" gitlab.example group/subgroup/project 7 "$POLL" \
    || fail "could not prepare the degraded dedupe poll"
  fm_pr_poll_publish_prepared || fail "could not publish the degraded dedupe poll"

  rm -f "$state/.last-check"
  FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed \
    run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch-1.out" 2> "$dir/watch-1.err"
  rc=$?
  [ "$rc" -eq 0 ] || fail "bounded watcher did not complete through the degraded poll"
  [ "$(grep -c 'degraded after ready: degraded pipeline=941' "$dir/watch-1.out")" -eq 1 ] \
    || fail "watcher did not convert the degraded poll into exactly one wake"
  [ -f "$state/task-a.pr-poll-degraded" ] || fail "degraded dedupe marker missing after the wake"
  ack_watcher_cycle "$state" || fail "degraded wake acknowledgement failed"

  # The same degraded head/pipeline on a later poll stays silent.
  rm -f "$state/.last-check"
  set +e
  rc=0
  FM_TEST_WATCH_STOP_WHEN="$state/.last-check" FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed \
    run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch-2.out" 2> "$dir/watch-2.err" || rc=$?
  set -e
  [ "$rc" -eq 124 ] || fail "watcher ended before its bound on a step meant to stay silent (watch-2): rc=$rc"
  [ "$(grep -c 'degraded after ready' "$dir/watch-2.out")" -eq 0 ] \
    || fail "watcher woke again for the same degraded transition"
  ack_watcher_cycle "$state" || fail "duplicate cycle acknowledgement failed"

  # A new failing pipeline is a new transition and wakes again.
  rm -f "$state/.last-check"
  FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed FM_TEST_GLAB_PIPELINE_ID=942 \
    run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch-3.out" 2> "$dir/watch-3.err"
  rc=$?
  [ "$rc" -eq 0 ] || fail "bounded watcher did not complete through a changed degraded poll"
  [ "$(grep -c 'degraded after ready: degraded pipeline=942' "$dir/watch-3.out")" -eq 1 ] \
    || fail "watcher did not wake again for a changed degraded pipeline"
  ack_watcher_cycle "$state" || fail "changed degraded wake acknowledgement failed"

  # A merge-train drop wakes only after the car was seen on the train, once
  # per drop, and a re-queue arms the next drop.
  rm -f "$state/task-a.pr-poll-degraded"
  rm -f "$state/.last-check"
  set +e
  rc=0
  FM_TEST_WATCH_STOP_WHEN="$state/.last-check" FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_TRAIN=gone \
    run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch-4.out" 2> "$dir/watch-4.err" || rc=$?
  set -e
  [ "$rc" -eq 124 ] || fail "watcher ended before its bound on a step meant to stay silent (watch-4): rc=$rc"
  [ "$(grep -c 'degraded after ready' "$dir/watch-4.out")" -eq 0 ] \
    || fail "watcher woke for a drop it never saw on the train"
  grep -F 'reported a train drop it never saw on the train' "$state/.watch-triage.log" >/dev/null \
    || fail "the unseen-drop step never polled the drop"
  ack_watcher_cycle "$state" || fail "unseen drop cycle acknowledgement failed"
  rm -f "$state/.last-check"
  set +e
  rc=0
  FM_TEST_WATCH_STOP_WHEN="$state/.last-check" FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_TRAIN=car \
    run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch-5.out" 2> "$dir/watch-5.err" || rc=$?
  set -e
  [ "$rc" -eq 124 ] || fail "watcher ended before its bound on a step meant to stay silent (watch-5): rc=$rc"
  [ "$(grep -c 'degraded after ready' "$dir/watch-5.out")" -eq 0 ] \
    || fail "watcher woke for a merge request that is on its train"
  ack_watcher_cycle "$state" || fail "on-train cycle acknowledgement failed"
  rm -f "$state/.last-check"
  FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_TRAIN=gone FM_TEST_GLAB_DETAIL=need_rebase \
    run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch-6.out" 2> "$dir/watch-6.err"
  [ "$(grep -c 'degraded after ready: degraded train=dropped url=.* reason=need_rebase' "$dir/watch-6.out")" -eq 1 ] \
    || fail "watcher did not wake once for a train drop"
  ack_watcher_cycle "$state" || fail "drop cycle acknowledgement failed"
  rm -f "$state/.last-check"
  set +e
  rc=0
  FM_TEST_WATCH_STOP_WHEN="$state/.last-check" FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_TRAIN=gone \
    run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch-7.out" 2> "$dir/watch-7.err" || rc=$?
  set -e
  [ "$rc" -eq 124 ] || fail "watcher ended before its bound on a step meant to stay silent (watch-7): rc=$rc"
  [ "$(grep -c 'degraded after ready' "$dir/watch-7.out")" -eq 0 ] \
    || fail "watcher woke again for the same train drop"
  ack_watcher_cycle "$state" || fail "repeat drop cycle acknowledgement failed"
  rm -f "$state/.last-check"
  set +e
  rc=0
  FM_TEST_WATCH_STOP_WHEN="$state/.last-check" FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_TRAIN=car \
    run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch-8.out" 2> "$dir/watch-8.err" || rc=$?
  set -e
  [ "$rc" -eq 124 ] || fail "watcher ended before its bound on a step meant to stay silent (watch-8): rc=$rc"
  ack_watcher_cycle "$state" || fail "re-queue cycle acknowledgement failed"
  rm -f "$state/.last-check"
  FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_TRAIN=gone \
    run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch-9.out" 2> "$dir/watch-9.err"
  [ "$(grep -c 'degraded after ready: degraded train=dropped' "$dir/watch-9.out")" -eq 1 ] \
    || fail "watcher did not wake for a second drop after a re-queue"
  pass "a degraded ready PR wakes once per head/pipeline transition and stays silent on a repeat"
}

test_degraded_wake_survives_an_unsaved_marker() {
  local dir state rc url
  dir=$(make_case degraded-unsaved-marker)
  state="$dir/home/state"
  ln -sf "$REAL_JQ" "$dir/fakebin/jq"
  url=https://gitlab.example/group/subgroup/project/-/merge_requests/7
  write_poll_meta "$state" task-a "$url"
  fm_pr_poll_prepare "$state" task-a gitlab "$url" gitlab.example group/subgroup/project 7 "$POLL" \
    || fail "could not prepare the unsaved-marker poll"
  fm_pr_poll_publish_prepared || fail "could not publish the unsaved-marker poll"
  # A directory where the marker belongs makes the marker save fail after
  # the poll reported a new degraded transition.
  mkdir "$state/task-a.pr-poll-degraded"
  rm -f "$state/.last-check"
  set +e
  rc=0
  FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed \
    run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch-1.out" 2> "$dir/watch-1.err" || rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "watcher reported success although the degraded marker could not be saved"
  [ "$(grep -c 'degraded after ready: degraded pipeline=941' "$state/.wake-queue" 2>/dev/null || true)" = 1 ] \
    || fail "a degraded transition whose marker could not be saved was not queued as a wake"
  pass "a degraded wake is queued before its dedupe marker, so a failed marker save never silences it"
}

test_rearm_failure_after_partial_publish_restores_watch_identities() {
  local dir state url1 url2 artifact before rc
  dir=$(make_case rearm-partial-publish-rollback)
  state="$dir/home/state"
  url1=https://gitlab.example/group/subgroup/project/-/merge_requests/1
  url2=https://gitlab.example/group/subgroup/project/-/merge_requests/2
  ln -sf "$REAL_JQ" "$dir/fakebin/jq"
  write_task_meta "$dir" task-a
  FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed FM_TEST_GLAB_TRAIN=car \
    run_check_entry "$dir" task-a "$url1" >/dev/null 2> "$dir/initial.err" \
    || fail "could not publish initial watched MR: $(cat "$dir/initial.err")"
  fm_pr_poll_artifacts_valid "$state" task-a "$POLL" || fail "initial watch was invalid"
  for artifact in task-a.meta task-a.pr-poll-degraded task-a.pr-poll-train task-a.check.sh task-a.pr-poll task-a.pr-poll-registration; do
    [ -e "$state/$artifact" ] || fail "initial watch omitted $artifact"
    printf '%s %s\n' "$artifact" "$(fm_pr_file_identity "$state/$artifact")" >> "$dir/identities.before"
  done
  cat > "$dir/fakebin/mv" <<'SH'
#!/usr/bin/env bash
if [ "${!#}" = "$FM_TEST_FAIL_REG_DEST" ] && [ ! -e "$FM_TEST_FAIL_REG_ONCE" ]; then
  : > "$FM_TEST_FAIL_REG_ONCE"
  exit 1
fi
exec "$FM_TEST_REAL_MV" "$@"
SH
  chmod +x "$dir/fakebin/mv"
  set +e
  FM_TEST_FAIL_REG_DEST="$state/task-a.pr-poll-registration" \
    FM_TEST_FAIL_REG_ONCE="$dir/fail-once" FM_TEST_REAL_MV="$REAL_MV" \
    FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=success FM_TEST_GLAB_TRAIN=car \
    run_check_entry "$dir" task-a "$url2" > "$dir/rearm.out" 2> "$dir/rearm.err"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "re-arm succeeded despite the forced registration publication failure"
  [ -e "$dir/fail-once" ] || fail "publication failure was not forced after a file had been published"
  fm_pr_poll_artifacts_valid "$state" task-a "$POLL" \
    || fail "the previous watch failed artifact validation after partial publication: $(cat "$dir/rearm.err")"
  for artifact in task-a.meta task-a.pr-poll-degraded task-a.pr-poll-train task-a.check.sh task-a.pr-poll task-a.pr-poll-registration; do
    before=$(awk -v a="$artifact" '$1 == a { print $2 }' "$dir/identities.before")
    [ "$(fm_pr_file_identity "$state/$artifact")" = "$before" ] \
      || fail "rollback changed the registered identity for $artifact"
    [ "$(fm_pr_file_link_count "$state/$artifact")" = 1 ] \
      || fail "rollback left a non-single-link artifact: $artifact"
  done
  pass "partial poll publication failure restores the prior watch and registered file identities"
}

test_term_during_pr_baseline_move_restores_registration() {
  local dir state url1 url2 artifact before pid i rc
  dir=$(make_case term-during-pr-baseline-move)
  state="$dir/home/state"
  url1=https://gitlab.example/group/subgroup/project/-/merge_requests/1
  url2=https://gitlab.example/group/subgroup/project/-/merge_requests/2
  ln -sf "$REAL_JQ" "$dir/fakebin/jq"
  write_task_meta "$dir" task-a
  FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed FM_TEST_GLAB_TRAIN=car \
    run_check_entry "$dir" task-a "$url1" >/dev/null 2>/dev/null \
    || fail "could not seed the original PR registration"
  for artifact in task-a.meta task-a.pr-poll-degraded task-a.pr-poll-train task-a.check.sh task-a.pr-poll task-a.pr-poll-registration; do
    before=$(fm_pr_file_identity "$state/$artifact")
    printf '%s %s\n' "$artifact" "$before" >> "$dir/identities.before"
  done
  cat > "$dir/fakebin/mv" <<'SH'
#!/usr/bin/env bash
case "${!#}" in
  */.fm-pr-baseline.*/task-a.meta)
    "$FM_TEST_REAL_MV" "$@" || exit 1
    : > "$FM_TEST_BASELINE_MOVE_STARTED"
    while [ ! -e "$FM_TEST_BASELINE_MOVE_RELEASE" ]; do sleep 0.01; done
    exit 0
    ;;
esac
exec "$FM_TEST_REAL_MV" "$@"
SH
  chmod +x "$dir/fakebin/mv"
  FM_ROOT_OVERRIDE="$dir/root" FM_HOME="$dir/home" FM_CONFIG_OVERRIDE="$dir/home/config" \
    FM_TEST_GUARD_LOG="$dir/guard.log" FM_TEST_GH_LOG="$dir/gh.log" \
    FM_TEST_GH_AXI_LOG="$dir/gh-axi.log" FM_TEST_GLAB_LOG="$dir/glab.log" \
    FM_TEST_GERRIT_AXI_LOG="$dir/gerrit-axi.log" FM_TEST_JQ="$REAL_JQ" \
    FM_TEST_BASELINE_MOVE_STARTED="$dir/move-started" \
    FM_TEST_BASELINE_MOVE_RELEASE="$dir/move-release" FM_TEST_REAL_MV="$REAL_MV" \
    FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=success \
    PATH="$dir/fakebin:$BASE_PATH" "$PR_CHECK" task-a "$url2" \
      > "$dir/rearm.out" 2> "$dir/rearm.err" &
  pid=$!
  i=0
  while [ "$i" -lt 300 ] && [ ! -e "$dir/move-started" ]; do sleep 0.01; i=$((i + 1)); done
  [ -e "$dir/move-started" ] || fail "re-arm did not enter baseline preservation"
  kill -TERM "$pid" || fail "could not interrupt re-arm during baseline preservation"
  : > "$dir/move-release"
  set +e
  wait "$pid"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "TERM-interrupted re-arm unexpectedly succeeded"
  fm_pr_poll_artifacts_valid "$state" task-a "$POLL" \
    || fail "TERM cleanup did not restore a valid prior registration: $(cat "$dir/rearm.err")"
  for artifact in task-a.meta task-a.pr-poll-degraded task-a.pr-poll-train task-a.check.sh task-a.pr-poll task-a.pr-poll-registration; do
    before=$(awk -v a="$artifact" '$1 == a { print $2 }' "$dir/identities.before")
    [ "$(fm_pr_file_identity "$state/$artifact")" = "$before" ] \
      || fail "TERM cleanup changed the old registered identity for $artifact"
  done
  pass "TERM during PR registration restores the old poll and its registered identities"
}

test_concurrent_watcher_sees_only_complete_publication() {
  local n dir direct_pid direct_rc watch_pid rc i id
  # Arming also registers the contributions observer, and the watcher runs one
  # cycle's checks in name order. This task sorts first, so the watcher reaches
  # the poll under test, and stops on it, before that unrelated observer.
  id=a-task
  n=1
  while [ "$n" -le 3 ]; do
    dir=$(make_case "concurrent-$n")
    write_task_meta "$dir" "$id"
    cat > "$dir/fakebin/cp" <<SH
#!/usr/bin/env bash
'$REAL_CP' "\$@" || exit 1
sleep 0.3
SH
    chmod +x "$dir/fakebin/cp"

    FM_TEST_GH_HEAD=0123456789abcdef0123456789abcdef01234567 \
      run_check_entry "$dir" "$id" https://github.com/o/r/pull/1 > "$dir/direct.out" 2> "$dir/direct.err" &
    direct_pid=$!
    i=0
    while [ "$i" -lt 100 ] && ! find "$dir/home/state" -name '.fm-pr-poll-check.*' -print | grep . >/dev/null; do
      sleep 0.01
      i=$((i + 1))
    done
    [ "$i" -lt 100 ] || fail "atomic publication did not reach staged check"

    # The watcher runs while publication is still in flight, and its hang
    # guard is not charged for the time it spends waiting on that publication.
    : > "$dir/direct-in-flight"
    FM_TEST_WATCH_BOUND_PAUSE="$dir/direct-in-flight" FM_TEST_GH_STATE=MERGED \
      run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch.out" 2> "$dir/watch.err" &
    watch_pid=$!
    direct_rc=0
    wait "$direct_pid" || direct_rc=$?
    rm -f "$dir/direct-in-flight"
    rc=0
    wait "$watch_pid" || rc=$?
    [ "$direct_rc" -eq 0 ] || fail "concurrent direct arming failed"
    [ "$rc" -eq 0 ] || fail "concurrent watcher did not complete (rc=$rc): $(cat "$dir/watch.err")"
    grep -q '^check: .*: merged$' "$dir/watch.out" || fail "concurrent watcher never saw complete poll"
    [ ! -s "$dir/watch.err" ] || fail "concurrent watcher observed a partial artifact error"
    if [ -e "$dir/home/state/$id.check.sh" ]; then
      cmp -s "$POLL" "$dir/home/state/$id.check.sh" || fail "concurrent publication check bytes changed"
      [ "$(file_mode "$dir/home/state/$id.check.sh")" = 600 ] || fail "concurrent check mode was not private"
      [ "$(file_mode "$dir/home/state/$id.pr-poll")" = 600 ] || fail "concurrent sidecar mode was not private"
      [ "$(file_mode "$dir/home/state/$id.pr-poll-registration")" = 600 ] \
        || fail "concurrent registration mode was not private"
      fm_pr_poll_artifacts_valid "$dir/home/state" "$id" "$POLL" \
        || fail "concurrent publication did not leave canonical provenance"
    else
      assert_poll_absent "$dir/home/state" "$id"
    fi
    n=$((n + 1))
  done
  pass "concurrent watchers observe only complete private poll publications"
}

install_final_publication_fault() {
  local dir=$1
  cat > "$dir/fakebin/mv" <<'SH'
#!/usr/bin/env bash
last=${!#}
"${FM_TEST_REAL_MV:?}" "$@" || exit $?
[ "$last" = "${FM_TEST_FINAL_PATH:?}" ] || exit 0
case "${FM_TEST_FINAL_ACTION:?}" in
  type)
    rm -f -- "$last"
    ln -s "${FM_TEST_FAULT_LINK_TARGET:?}" "$last"
    ;;
  mode) "${FM_TEST_REAL_CHMOD:?}" 0644 "$last" ;;
  content) printf 'faulted final bytes\n' > "$last" ;;
  device) : > "${FM_TEST_FAULT_GATE:?}" ;;
  *) exit 2 ;;
esac
SH
  cat > "$dir/fakebin/stat" <<'SH'
#!/usr/bin/env bash
last=${!#}
if [ "$last" = "${FM_TEST_FINAL_PATH:-}" ] && [ -e "${FM_TEST_FAULT_GATE:-/nonexistent}" ]; then
  case " $* " in
    *" %d "*) printf '%s\n' 999999; exit 0 ;;
  esac
fi
exec "${FM_TEST_REAL_STAT:?}" "$@"
SH
  chmod +x "$dir/fakebin/mv" "$dir/fakebin/stat"
}

assert_no_final_poll() {
  local state=$1
  [ ! -e "$state/task-a.check.sh" ] && [ ! -L "$state/task-a.check.sh" ] \
    || fail "failed publication left a runnable check name"
  [ ! -e "$state/task-a.pr-poll" ] && [ ! -L "$state/task-a.pr-poll" ] \
    || fail "failed publication left a sidecar name"
  [ ! -e "$state/task-a.pr-poll-registration" ] && [ ! -L "$state/task-a.pr-poll-registration" ] \
    || fail "failed publication left a registration name"
}

test_postrename_poll_validation_revokes_and_retries() {
  local artifact action dir state destination link_target gate
  for artifact in data registration check; do
    for action in type mode device content; do
      # The device fault is injected by a fake stat on PATH; on Darwin the
      # device helper now calls /usr/bin/stat directly, so the fake can never
      # fire there. Skip the device action on Darwin.
      if [ "$action" = device ] && [ "$(uname)" = Darwin ]; then
        continue
      fi
      dir=$(make_case "poll-final-$artifact-$action")
      state="$dir/home/state"
      write_poll_meta "$state" task-a https://github.com/o/r/pull/1
      fm_pr_poll_prepare "$state" task-a github https://github.com/o/r/pull/1 github.com o/r 1 "$POLL" \
        || fail "could not prepare prior poll"
      fm_pr_poll_publish_prepared || fail "could not publish prior poll"
      write_poll_meta "$state" task-a https://github.com/o/r/pull/2
      fm_pr_poll_prepare "$state" task-a github https://github.com/o/r/pull/2 github.com o/r 2 "$POLL" \
        || fail "could not stage replacement poll"
      case "$artifact" in
        data) destination="$state/task-a.pr-poll" ;;
        registration) destination="$state/task-a.pr-poll-registration" ;;
        check) destination="$state/task-a.check.sh" ;;
      esac
      link_target="$dir/external-sentinel"
      gate="$dir/device-fault"
      printf 'external sentinel\n' > "$link_target"
      chmod 0644 "$link_target"
      install_final_publication_fault "$dir"
      if FM_TEST_FINAL_PATH="$destination" FM_TEST_FINAL_ACTION="$action" \
        FM_TEST_FAULT_LINK_TARGET="$link_target" FM_TEST_FAULT_GATE="$gate" \
        FM_TEST_REAL_MV="$REAL_MV" FM_TEST_REAL_STAT="$REAL_STAT" FM_TEST_REAL_CHMOD="$REAL_CHMOD" \
        PATH="$dir/fakebin:$BASE_PATH" fm_pr_poll_publish_prepared; then
        fail "post-rename $artifact $action fault was reported as success"
      fi
      fm_pr_poll_cleanup
      assert_no_final_poll "$state"
      [ "$(cat "$link_target")" = 'external sentinel' ] || fail "poll type fault changed an external target"
      [ "$(file_mode "$link_target")" = 644 ] || fail "poll type fault changed an external target mode"

      fm_pr_poll_prepare "$state" task-a github https://github.com/o/r/pull/2 github.com o/r 2 "$POLL" \
        || fail "could not prepare poll retry"
      PATH="$BASE_PATH" fm_pr_poll_publish_prepared || fail "poll retry did not recover after final validation fault"
      fm_pr_poll_artifacts_valid "$state" task-a "$POLL" || fail "poll retry did not publish a valid pair"
    done
  done
  pass "post-rename poll validation faults revoke both names and allow a clean retry"
}

# A volume remount can renumber the state filesystem's st_dev while every inode
# and byte stays put, as APFS does across a reboot. This rewrites a published
# registration's recorded device the way that leaves it, changing no other
# byte. <which> is both, data, or check.
shift_registration_device() {  # <state> <id> [both|data|check]
  local state=$1 id=$2 which=${3:-both} registration device shifted tmp
  registration="$state/$id.pr-poll-registration"
  device=$(fm_pr_file_device "$state") || fail "could not read the state device"
  shifted=$((device + 1))
  tmp=$(mktemp "$state/.test-shifted-registration.XXXXXX") || fail "could not stage a shifted registration"
  awk -v live="$device" -v shifted="$shifted" -v which="$which" '
    (NR == 10 && which != "check") || (NR == 11 && which != "data") { sub("^" live ":", shifted ":") }
    { print }
  ' "$registration" > "$tmp" || fail "could not shift the registration device"
  chmod 0600 "$tmp"
  mv -f -- "$tmp" "$registration"
  case "$which" in
    both|data) [ "$(sed -n 10p "$registration")" = "$shifted:$(fm_pr_file_inode "$state/$id.pr-poll")" ] \
      || fail "shifted fixture did not move only the recorded sidecar device" ;;
  esac
  case "$which" in
    both|check) [ "$(sed -n 11p "$registration")" = "$shifted:$(fm_pr_file_inode "$state/$id.check.sh")" ] \
      || fail "shifted fixture did not move only the recorded check device" ;;
  esac
}

test_registered_poll_survives_template_update_and_relaunch() {
  local scenario dir state historical_poll registration_hash rc
  for scenario in template-update relaunch combined; do
    dir=$(make_case "registered-poll-$scenario")
    state="$dir/home/state"
    historical_poll="$dir/historical-fm-pr-poll.sh"
    if [ "$scenario" = relaunch ]; then
      cp "$POLL" "$historical_poll"
    else
      # An older generation may contain different code. It must never execute:
      # the watcher dispatches the current repository poll with validated data.
      # The stub's whole body is reachable, so a mistaken execution of the
      # registered copy writes the marker, reports a non-merged result, and
      # reaches no forge instead of passing on the current poll's behaviour.
      cat > "$historical_poll" <<SH
#!/usr/bin/env bash
printf 'historical poll executed\\n' > '$dir/sidecar-executed'
printf 'historical-generation\\n'
SH
    fi
    write_poll_meta "$state" task-a https://github.com/o/r/pull/1
    seed_canonical_poll "$dir" task-a https://github.com/o/r/pull/1 "$historical_poll"
    if [ "$scenario" != template-update ]; then
      printf 'control_relaunch_tx=114614.20261024T230110Z.26328\n' >> "$state/task-a.meta"
    fi
    if [ "$scenario" != relaunch ]; then
      ! cmp -s "$POLL" "$state/task-a.check.sh" || fail "$scenario did not change the template"
    fi
    fm_pr_poll_snapshot_capture "$state" task-a "$POLL" \
      || fail "$scenario rejected an intact registered generation"
    fm_pr_poll_snapshot_matches "$state" task-a "$POLL" \
      || fail "$scenario lost its registered snapshot"
    # A cycle that sees no merge must leave the authenticated generation armed
    # instead of revoking it for diverging from the updated template.
    add_stop_custom_check "$dir"
    rc=0
    FM_TEST_GH_LOG="$dir/gh.log" FM_TEST_GH_STATE=OPEN \
      run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch-open.out" 2> "$dir/watch-open.err" || rc=$?
    [ "$rc" -eq 0 ] || fail "$scenario open watcher failed: $(cat "$dir/watch-open.err")"
    ! grep -F 'rejected unauthenticated state checks' "$dir/watch-open.out" >/dev/null \
      || fail "$scenario revoked an intact generation before its merge: $(cat "$dir/watch-open.out")"
    case "$(cat "$dir/watch-open.out")" in
      check:*z-stop.check.sh:*stop-cycle) ;;
      *) fail "$scenario open cycle did not reach the control check: $(cat "$dir/watch-open.out")" ;;
    esac
    fm_pr_poll_snapshot_matches "$state" task-a "$POLL" \
      || fail "$scenario disarmed an intact generation before its merge"
    ack_watcher_cycle "$state" || fail "$scenario could not acknowledge the open cycle"
    rm -f "$state/z-stop.check.sh" "$state/z-stop.check-trust" "$state/.last-check" "$dir/gh.log"
    rc=0
    FM_TEST_GH_LOG="$dir/gh.log" FM_TEST_GH_STATE=MERGED \
      run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch.out" 2> "$dir/watch.err" || rc=$?
    [ "$rc" -eq 0 ] || fail "$scenario watcher failed: $(cat "$dir/watch.err")"
    grep -F 'task-a.check.sh: merged' "$dir/watch.out" >/dev/null \
      || fail "$scenario did not detect the merge: $(cat "$dir/watch.out")"
    [ ! -e "$dir/sidecar-executed" ] || fail "$scenario executed state-file code"
    grep -F 'pr view https://github.com/o/r/pull/1 --json state' "$dir/gh.log" >/dev/null \
      || fail "$scenario did not run the repository poll"
    awk -F'\t' -v prefix="check: merge landed: task-a https://github.com/o/r/pull/1" \
      'index($5, prefix) == 1 { found=1 } END { exit !found }' "$state/.wake-queue" \
      || fail "$scenario lost the merge notification: $(merged_ledger_row "$state" task-a)"
    assert_poll_absent "$state" task-a
    # Re-arm the same old generation to test tampering on its original inode.
    seed_canonical_poll "$dir" task-a https://github.com/o/r/pull/1 "$historical_poll"
    registration_hash=$(fm_pr_sha256 "$state/task-a.pr-poll-registration")
    printf '# forged after registration\n' >> "$state/task-a.check.sh"
    ! fm_pr_poll_snapshot_capture "$state" task-a "$POLL" \
      || fail "$scenario accepted a forged check"
    [ "$(fm_pr_sha256 "$state/task-a.pr-poll-registration")" = "$registration_hash" ] \
      || fail "$scenario rewrote trust for a forged check"
  done
  for scenario in unknown-field duplicate-pr; do
    dir=$(make_case "registered-poll-$scenario")
    state="$dir/home/state"
    write_poll_meta "$state" task-a https://github.com/o/r/pull/1
    seed_canonical_poll "$dir" task-a https://github.com/o/r/pull/1
    printf 'control_relaunch_tx=114614.20261024T230110Z.26328\n' >> "$state/task-a.meta"
    case "$scenario" in
      unknown-field) printf 'injected=value\n' >> "$state/task-a.meta" ;;
      duplicate-pr) printf 'pr=https://github.com/o/r/pull/2\n' >> "$state/task-a.meta" ;;
    esac
    ! fm_pr_poll_snapshot_capture "$state" task-a "$POLL" \
      || fail "$scenario accepted forged metadata after the relaunch marker"
  done
  pass "registered generations survive template updates and relaunch metadata without executing sidecar code or trusting forged bytes"
}

test_device_renumbered_poll_stays_armed() {
  local dir state out rc original
  dir=$(make_case device-renumber-merged)
  state="$dir/home/state"
  write_poll_meta "$state" task-a https://github.com/o/r/pull/1
  seed_canonical_poll "$dir" task-a https://github.com/o/r/pull/1
  shift_registration_device "$state" task-a
  # Assert the divergence so the case cannot pass vacuously: only the recorded
  # device differs, and that alone refuses the strict validation.
  cmp -s "$POLL" "$state/task-a.check.sh" || fail "renumber fixture changed the check bytes"
  [ "$(sed -n 8p "$state/task-a.pr-poll-registration")" = "$(fm_pr_sha256 "$state/task-a.pr-poll")" ] \
    || fail "renumber fixture changed the sidecar hash"
  ! fm_pr_poll_artifacts_valid "$state" task-a "$POLL" \
    || fail "renumber fixture still authenticated before any watcher cycle"
  set +e
  FM_TEST_GH_STATE=MERGED run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch.out" 2> "$dir/watch.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "renumbered poll watcher failed: $(cat "$dir/watch.err")"
  out=$(cat "$dir/watch.out")
  case "$out" in
    *'rejected unauthenticated state checks'*) fail "watcher refused a poll whose only change was a renumbered volume: $out" ;;
  esac
  [ "$(grep -c '^check: .*task-a\.check\.sh: merged$' "$dir/watch.out")" -eq 1 ] \
    || fail "renumbered poll did not surface its merge exactly once: $out"

  dir=$(make_case device-renumber-rerecord)
  state="$dir/home/state"
  write_poll_meta "$state" task-a https://github.com/o/r/pull/1
  seed_canonical_poll "$dir" task-a https://github.com/o/r/pull/1
  original="$dir/registration.original"
  cp "$state/task-a.pr-poll-registration" "$original"
  shift_registration_device "$state" task-a
  add_stop_custom_check "$dir"
  cat > "$dir/fakebin/mv" <<'SH'
#!/usr/bin/env bash
case " $* " in
  *"task-a.pr-poll-registration "*)
    [ -d "$FM_TEST_CONTROL_LOCK" ] || exit 91
    [ -d "$FM_TEST_POLL_PUBLISH_LOCK" ] || exit 92
    : > "$FM_TEST_REGISTRATION_RENAMED"
    ;;
esac
exec "$FM_TEST_REAL_MV" "$@"
SH
  chmod +x "$dir/fakebin/mv"
  set +e
  FM_TEST_CONTROL_LOCK="$state/.control-task-a.lock" \
    FM_TEST_POLL_PUBLISH_LOCK="$state/.pr-poll-publish-task-a.lock" FM_TEST_REAL_MV="$REAL_MV" \
    FM_TEST_REGISTRATION_RENAMED="$dir/registration-renamed" \
    FM_TEST_GH_LOG="$dir/gh.log" FM_TEST_GH_STATE=OPEN \
    run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch.out" 2> "$dir/watch.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "re-record watcher failed: $(cat "$dir/watch.err")"
  [ -e "$dir/registration-renamed" ] || fail "re-record never replaced the registration under its locks"
  cmp -s "$original" "$state/task-a.pr-poll-registration" \
    || fail "re-recorded registration differs from the one published on the live device"
  [ "$(file_mode "$state/task-a.pr-poll-registration")" = 600 ] || fail "re-recorded registration is not private"
  fm_pr_poll_artifacts_valid "$state" task-a "$POLL" || fail "re-recorded poll is not strictly authenticated"
  grep -F 'pr view https://github.com/o/r/pull/1 --json state' "$dir/gh.log" >/dev/null \
    || fail "re-recorded poll did not run its validated check in the same cycle"
  grep -F 're-recorded PR poll identity for task-a' "$state/.watch-triage.log" >/dev/null \
    || fail "re-record left no triage evidence"
  ! ls "$state"/.fm-pr-poll-registration.* >/dev/null 2>&1 || fail "re-record left a staged registration behind"
  pass "a poll armed before a volume renumber is re-recorded under the control lock and keeps detecting merges"
}

test_device_rerecord_refuses_tampered_artifacts() {
  local mutation dir state out rc registration_sha shifted_device replacement exercised=
  for mutation in swapped-check altered-check swapped-sidecar altered-sidecar altered-template-hash \
    wrong-mode hardlinked-check split-device foreign-device; do
    # A regular file cannot sit on another device than its own directory without
    # a file mount, which Darwin does not offer, and Darwin's device helper reads
    # /usr/bin/stat directly, so no PATH fake can stand in there.
    if [ "$mutation" = foreign-device ] && [ "$(uname)" = Darwin ]; then
      exercised="$exercised (foreign-device not exercisable on Darwin)"
      continue
    fi
    exercised="$exercised $mutation"
    dir=$(make_case "device-rerecord-refuses-$mutation")
    state="$dir/home/state"
    write_poll_meta "$state" task-a https://github.com/o/r/pull/1
    seed_canonical_poll "$dir" task-a https://github.com/o/r/pull/1
    if [ "$mutation" = split-device ]; then
      shift_registration_device "$state" task-a data
    else
      shift_registration_device "$state" task-a
    fi
    shifted_device=$(( $(fm_pr_file_device "$state") + 1 ))
    case "$mutation" in
      swapped-check)
        cp "$POLL" "$state/.swap"
        chmod 0600 "$state/.swap"
        mv -f -- "$state/.swap" "$state/task-a.check.sh"
        ;;
      altered-check) printf '# tampered\n' >> "$state/task-a.check.sh" ;;
      swapped-sidecar)
        cp "$state/task-a.pr-poll" "$state/.swap"
        chmod 0600 "$state/.swap"
        mv -f -- "$state/.swap" "$state/task-a.pr-poll"
        ;;
      altered-sidecar)
        printf '%s\n%s\n%s\n%s\n%s\n' github https://github.com/o/r/pull/2 github.com o/r 2 \
          > "$state/task-a.pr-poll"
        ;;
      altered-template-hash)
        replacement=$(printf 'another template\n' | shasum -a 256 | awk '{print $1}')
        awk -v hash="$replacement" 'NR == 9 { $0 = hash } { print }' \
          "$state/task-a.pr-poll-registration" > "$state/.swap"
        chmod 0600 "$state/.swap"
        mv -f -- "$state/.swap" "$state/task-a.pr-poll-registration"
        ;;
      wrong-mode) chmod 0640 "$state/task-a.check.sh" ;;
      hardlinked-check) ln "$state/task-a.check.sh" "$dir/check.alias" ;;
      split-device) ;;
      foreign-device)
        cat > "$dir/fakebin/stat" <<'SH'
#!/usr/bin/env bash
last=${!#}
if [ "$last" = "$FM_TEST_FOREIGN_PATH" ]; then
  case " $* " in
    *" %d "*) printf '%s\n' "$FM_TEST_FOREIGN_DEVICE"; exit 0 ;;
  esac
fi
exec "$FM_TEST_REAL_STAT" "$@"
SH
        chmod +x "$dir/fakebin/stat"
        ;;
    esac
    ! fm_pr_poll_artifacts_valid "$state" task-a "$POLL" \
      || fail "$mutation fixture was authenticated before any watcher cycle"
    registration_sha=$(fm_pr_sha256 "$state/task-a.pr-poll-registration")
    set +e
    FM_TEST_FOREIGN_PATH="$state/task-a.check.sh" FM_TEST_FOREIGN_DEVICE="$shifted_device" \
      FM_TEST_REAL_STAT="$REAL_STAT" FM_TEST_GH_LOG="$dir/gh.log" FM_TEST_GH_STATE=MERGED \
      run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch.out" 2> "$dir/watch.err"
    rc=$?
    set -e
    [ "$rc" -eq 0 ] || fail "$mutation watcher failed: $(cat "$dir/watch.err")"
    out=$(cat "$dir/watch.out")
    case "$out" in
      "check: rejected unauthenticated state checks:"*"task-a.check.sh"*) ;;
      *) fail "$mutation on a renumbered registration was not refused: $out" ;;
    esac
    [ "$(fm_pr_sha256 "$state/task-a.pr-poll-registration")" = "$registration_sha" ] \
      || fail "$mutation let the watcher re-record the registration"
    ! grep -F -- '--json state' "$dir/gh.log" >/dev/null 2>&1 \
      || fail "$mutation ran the refused poll"
    ! ls "$state"/.fm-pr-poll-registration.* >/dev/null 2>&1 \
      || fail "$mutation left a staged registration behind"
  done

  dir=$(make_case device-rerecord-pending-retirement)
  state="$dir/home/state"
  write_poll_meta "$state" task-a https://github.com/o/r/pull/1
  seed_canonical_poll "$dir" task-a https://github.com/o/r/pull/1
  shift_registration_device "$state" task-a
  fm_pr_poll_registration_device_shifted "$state" task-a "$POLL" \
    || fail "pending-retirement fixture was not a device shift before its receipt"
  : > "$state/task-a.pr-poll-retirement"
  chmod 0600 "$state/task-a.pr-poll-retirement"
  ! fm_pr_poll_registration_device_shifted "$state" task-a "$POLL" \
    || fail "a pending retirement receipt did not keep its artifacts from being re-recorded"
  ! fm_pr_poll_registration_rerecord_device "$state" task-a "$POLL" \
    || fail "a pending retirement receipt was re-recorded around"
  pass "a renumbered registration is never re-recorded around a tampered artifact:$exercised, or a pending retirement"
}

start_poll_publish_holder() {  # <dir> <state> <id>
  local dir=$1 state=$2 id=$3 i
  PR_POLL_HOLDER_ACQUIRED="$dir/poll-publish-holder-acquired"
  PR_POLL_HOLDER_RELEASE="$dir/poll-publish-holder-release"
  PR_POLL_HOLDER_LOCK="$state/.pr-poll-publish-$id.lock"
  cat > "$dir/poll-publish-holder.sh" <<'SH'
#!/usr/bin/env bash
set -eu
. "$FM_TEST_ROOT/bin/fm-wake-lib.sh"
trap 'fm_lock_release "$FM_TEST_LOCK" || true' EXIT
fm_lock_acquire_wait "$FM_TEST_LOCK"
: > "$FM_TEST_ACQUIRED"
while [ ! -e "$FM_TEST_RELEASE" ]; do sleep 0.01; done
SH
  chmod +x "$dir/poll-publish-holder.sh"
  FM_TEST_ROOT="$ROOT" FM_TEST_LOCK="$PR_POLL_HOLDER_LOCK" \
    FM_TEST_ACQUIRED="$PR_POLL_HOLDER_ACQUIRED" FM_TEST_RELEASE="$PR_POLL_HOLDER_RELEASE" \
    "$dir/poll-publish-holder.sh" &
  PR_POLL_HOLDER_PID=$!
  for i in $(seq 1 100); do
    [ -e "$PR_POLL_HOLDER_ACQUIRED" ] && return 0
    sleep 0.02
  done
  kill "$PR_POLL_HOLDER_PID" 2>/dev/null || true
  wait "$PR_POLL_HOLDER_PID" 2>/dev/null || true
  fail "poll publication holder did not acquire its lock"
}

release_poll_publish_holder() {
  : > "$PR_POLL_HOLDER_RELEASE"
  wait "$PR_POLL_HOLDER_PID" || fail "poll publication holder did not release its lock"
}

test_device_rerecord_serializes_direct_rearm() {
  local dir state url_a url_b i rearm_pid
  url_a=https://github.com/o/r/pull/1
  url_b=https://github.com/o/r/pull/2
  dir=$(make_case device-rerecord-serialized-direct-rearm)
  state="$dir/home/state"
  write_poll_meta "$state" task-a "$url_a"
  seed_canonical_poll "$dir" task-a "$url_a"
  cp "$state/task-a.pr-poll" "$dir/published.pr-poll"
  cp "$state/task-a.pr-poll-registration" "$dir/published.registration"
  cp "$state/task-a.check.sh" "$dir/published.check.sh"
  start_poll_publish_holder "$dir" "$state" task-a
  FM_ROOT_OVERRIDE="$dir/root" FM_HOME="$dir/home" FM_TEST_GUARD_LOG="$dir/guard.log" FM_TEST_JQ="$REAL_JQ" \
    PATH="$dir/fakebin:$BASE_PATH" "$PR_CHECK" task-a "$url_b" > "$dir/rearm.out" 2> "$dir/rearm.err" &
  rearm_pid=$!
  for i in $(seq 1 100); do
    if fm_pr_metadata_identity_parse "$state/task-a.meta" && [ "$FM_PR_META_URL" = "$url_b" ]; then
      break
    fi
    sleep 0.02
  done
  [ "$FM_PR_META_URL" = "$url_b" ] || fail "direct re-arm did not rewrite metadata before publication"
  sleep 1
  process_is_live_non_zombie "$rearm_pid" || fail "direct re-arm did not wait for poll publication"
  cmp -s "$dir/published.pr-poll" "$state/task-a.pr-poll" \
    || fail "blocked direct re-arm replaced the published sidecar"
  cmp -s "$dir/published.registration" "$state/task-a.pr-poll-registration" \
    || fail "blocked direct re-arm replaced the published registration"
  cmp -s "$dir/published.check.sh" "$state/task-a.check.sh" \
    || fail "blocked direct re-arm replaced the published check"
  release_poll_publish_holder
  wait "$rearm_pid" || fail "direct re-arm failed after poll publication release: $(cat "$dir/rearm.err")"
  fm_pr_poll_artifacts_valid "$state" task-a "$POLL" || fail "released direct re-arm did not publish a strict poll"
  [ "$(sed -n 4p "$state/task-a.pr-poll-registration")" = "$url_b" ] \
    || fail "released direct re-arm registration does not name its PR"
  pass "direct re-arm publication waits without replacing an armed poll"
}

test_device_rerecord_serializes_rerecord() {
  local dir state original rc watcher_pid
  dir=$(make_case device-rerecord-serialized-rerecord)
  state="$dir/home/state"
  write_poll_meta "$state" task-a https://github.com/o/r/pull/1
  seed_canonical_poll "$dir" task-a https://github.com/o/r/pull/1
  cp "$state/task-a.pr-poll-registration" "$dir/registration.original"
  shift_registration_device "$state" task-a
  original=$(fm_pr_sha256 "$state/task-a.pr-poll-registration")
  add_stop_custom_check "$dir"
  cat > "$dir/fakebin/mv" <<'SH'
#!/usr/bin/env bash
case " $* " in
  *"task-a.pr-poll-registration "*)
    [ -d "$FM_TEST_CONTROL_LOCK" ] || exit 91
    [ -d "$FM_TEST_POLL_PUBLISH_LOCK" ] || exit 92
    : > "$FM_TEST_REGISTRATION_RENAMED"
    ;;
esac
exec "$FM_TEST_REAL_MV" "$@"
SH
  chmod +x "$dir/fakebin/mv"
  start_poll_publish_holder "$dir" "$state" task-a
  FM_TEST_CONTROL_LOCK="$state/.control-task-a.lock" \
    FM_TEST_POLL_PUBLISH_LOCK="$state/.pr-poll-publish-task-a.lock" \
    FM_TEST_REGISTRATION_RENAMED="$dir/registration-renamed" FM_TEST_REAL_MV="$REAL_MV" \
    FM_TEST_GH_LOG="$dir/gh.log" FM_TEST_GH_STATE=OPEN \
    run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch.out" 2> "$dir/watch.err" &
  watcher_pid=$!
  # The watcher reaches the re-record when it takes the task's control lock, so
  # wait for that for as long as the watcher itself is alive.
  while [ ! -d "$state/.control-task-a.lock" ]; do
    process_is_live_non_zombie "$watcher_pid" || fail "watcher did not reach its device re-record"
    sleep 0.02
  done
  sleep 1
  process_is_live_non_zombie "$watcher_pid" || fail "watcher did not wait for poll publication"
  [ "$(fm_pr_sha256 "$state/task-a.pr-poll-registration")" = "$original" ] \
    || fail "blocked watcher rewrote a device-shifted registration"
  [ ! -e "$dir/registration-renamed" ] || fail "blocked watcher renamed the registration"
  release_poll_publish_holder
  rc=0
  wait "$watcher_pid" || rc=$?
  [ "$rc" -eq 0 ] || fail "released watcher re-record failed: $(cat "$dir/watch.err")"
  [ -e "$dir/registration-renamed" ] || fail "released watcher did not replace the registration"
  cmp -s "$dir/registration.original" "$state/task-a.pr-poll-registration" \
    || fail "released watcher did not restore the live-device registration"
  fm_pr_poll_artifacts_valid "$state" task-a "$POLL" || fail "released watcher did not strictly authenticate the poll"
  pass "device re-record publication waits without rewriting its registration"
}

test_static_poll_contract
test_degraded_watch_opt_in_absent_preserves_merged_only_behavior
test_degraded_watch_flag_refreshes_each_sweep
test_degraded_watch_flag_in_an_overridden_home
test_github_degraded_poll
test_degraded_poll_wakes_once_per_transition
test_degraded_wake_survives_an_unsaved_marker
test_rearm_failure_after_partial_publish_restores_watch_identities
test_term_during_pr_baseline_move_restores_registration
test_concurrent_watcher_sees_only_complete_publication
test_registered_poll_survives_template_update_and_relaunch
test_device_renumbered_poll_stays_armed
test_device_rerecord_refuses_tampered_artifacts
test_device_rerecord_serializes_direct_rearm
test_device_rerecord_serializes_rerecord
test_postrename_poll_validation_revokes_and_retries
