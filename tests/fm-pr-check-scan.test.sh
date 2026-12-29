#!/usr/bin/env bash
# tests/fm-pr-check-scan.test.sh - the scan that records pull requests reported
# in done lines, its refusals, and its time budget.
set -u

# shellcheck source=tests/pr-check-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/pr-check-helpers.sh"

# A PR a task reported on a canonical ready line is recorded by the scan, so its
# merge monitoring never waits on the supervisor running this command by hand.
# A URL without the "PR " prefix is prose, a scout never delivers a PR, and a
# recorded PR the status log never named is left alone.
test_scan_records_a_pr_reported_in_a_done_line() {
  local dir state out
  dir=$(make_case scan-records-reported-pr)
  state="$dir/home/state"
  write_task_meta "$dir" task-a
  printf '%s\n' \
    'working [at=1]: rebasing the PR branch' \
    'done [at=2]: PR https://github.com/o/r/pull/7 checks green' > "$state/task-a.status"
  write_task_meta "$dir" task-prose
  printf '%s\n' 'done [at=2]: opened https://github.com/o/r/pull/8' > "$state/task-prose.status"
  fm_write_meta "$state/task-scout.meta" 'window=firstmate:fm-task-scout' 'endpoint_task_id=task-scout' \
    "worktree=$dir/wt" "project=$dir/project" 'kind=scout'
  printf '%s\n' 'done [at=2]: PR https://github.com/o/r/pull/10 reviewed' > "$state/task-scout.status"
  write_poll_meta "$state" task-held https://github.com/o/r/pull/11
  printf '%s\n' 'done [at=2]: PR https://github.com/o/r/pull/12 checks green' > "$state/task-held.status"
  cp "$state/task-held.meta" "$dir/held.before"

  out=$(run_check_entry "$dir" scan 2> "$dir/stderr") || fail "the scan failed: $(cat "$dir/stderr")"
  [ -z "$out" ] || fail "a scan that recorded everything printed: $out"
  grep -qxF 'pr=https://github.com/o/r/pull/7' "$state/task-a.meta" \
    || fail "the PR named in a done line was not recorded"
  fm_pr_poll_artifacts_valid "$state" task-a "$POLL" || fail "the reported PR's merge poll was not armed"
  ! grep -q '^pr=' "$state/task-prose.meta" || fail "a URL without the PR prefix was recorded"
  [ ! -e "$state/task-prose.check.sh" ] || fail "a URL without the PR prefix armed a poll"
  ! grep -q '^pr=' "$state/task-scout.meta" || fail "a scout's PR mention was recorded"
  [ ! -e "$state/task-scout.check.sh" ] || fail "a scout's PR mention armed a poll"
  cmp -s "$dir/held.before" "$state/task-held.meta" || fail "a task with a recorded PR was recorded again"
  pass "the scan records the PR a done line reports and leaves prose, scouts and recorded PRs alone"
}

# A refused registration is reported once per task and PR, and later scans keep
# retrying silently, so a draft marked ready afterwards is recorded unaided.
test_scan_reports_a_refusal_once_and_retries() {
  local dir state out
  dir=$(make_case scan-refusal-once)
  state="$dir/home/state"
  write_task_meta "$dir"
  printf '%s\n' 'done [at=2]: PR https://github.com/o/r/pull/9 checks green' > "$state/task-a.status"

  out=$(FM_TEST_GH_DRAFT=true run_check_entry "$dir" scan 2> "$dir/stderr") \
    || fail "the scan failed: $(cat "$dir/stderr")"
  [ "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" = 1 ] || fail "a refusal did not print exactly one line: $out"
  case "$out" in
    'task-a reported https://github.com/o/r/pull/9 in a done line, but it was not recorded: '*draft*) ;;
    *) fail "the refusal line did not name the task, the PR and the reason: $out" ;;
  esac
  ! grep -q '^pr=' "$state/task-a.meta" || fail "a refused draft was recorded"

  out=$(FM_TEST_GH_DRAFT=true run_check_entry "$dir" scan 2> "$dir/stderr") \
    || fail "the repeated scan failed: $(cat "$dir/stderr")"
  [ -z "$out" ] || fail "the same refusal was reported twice: $out"

  out=$(FM_TEST_GH_DRAFT=false run_check_entry "$dir" scan 2> "$dir/stderr") \
    || fail "the retry scan failed: $(cat "$dir/stderr")"
  [ -z "$out" ] || fail "a successful retry printed: $out"
  grep -qxF 'pr=https://github.com/o/r/pull/9' "$state/task-a.meta" \
    || fail "the PR was not recorded once it left draft"
  [ ! -e "$state/task-a.pr-register-refused" ] || fail "a recorded PR kept its refusal marker"
  pass "the scan reports a refused registration once and records the PR on a later retry"
}

# A refused task whose draft is now ready is recorded within two sweeps even
# when a hanging registration sorts ahead of it and takes the first sweep.
test_scan_retries_refused_task_behind_a_hanging_registration() {
  local dir state
  dir=$(make_case scan-refused-behind-hang)
  state="$dir/home/state"
  write_task_meta "$dir" task-a
  printf '%s\n' 'done [at=2]: PR https://github.com/o/r/pull/9 checks green' > "$state/task-a.status"
  write_task_meta "$dir" task-b
  printf '%s\n' 'done [at=2]: PR https://github.com/o/r/pull/20 checks green' > "$state/task-b.status"
  printf '%s\n' 'https://github.com/o/r/pull/20' > "$state/task-b.pr-register-refused"

  FM_CHECK_TIMEOUT=15 FM_TEST_GH_SLOW_URL=pull/9 run_check_entry "$dir" scan > /dev/null 2> "$dir/stderr" \
    || fail "the first scan failed: $(cat "$dir/stderr")"
  FM_CHECK_TIMEOUT=15 FM_TEST_GH_SLOW_URL=pull/9 run_check_entry "$dir" scan > /dev/null 2> "$dir/stderr" \
    || fail "the second scan failed: $(cat "$dir/stderr")"
  grep -qxF 'pr=https://github.com/o/r/pull/20' "$state/task-b.meta" \
    || fail "a refused task was starved by a hanging registration"
  [ ! -e "$state/task-b.pr-register-refused" ] || fail "a recorded PR kept its refusal marker"
  pass "the scan retries a refused task within two sweeps despite a hanging registration"
}

# A registration that hangs takes the whole budget of one sweep, and the next
# sweep starts with a different task, so a later report is still recorded.
test_scan_rotates_past_a_hanging_registration() {
  local dir state
  dir=$(make_case scan-rotates-past-hang)
  state="$dir/home/state"
  write_task_meta "$dir" task-a
  printf '%s\n' 'done [at=2]: PR https://github.com/o/r/pull/9 checks green' > "$state/task-a.status"
  write_task_meta "$dir" task-b
  printf '%s\n' 'done [at=2]: PR https://github.com/o/r/pull/20 checks green' > "$state/task-b.status"

  FM_CHECK_TIMEOUT=15 FM_TEST_GH_SLOW_URL=pull/9 run_check_entry "$dir" scan > /dev/null 2> "$dir/stderr" \
    || fail "the first scan failed: $(cat "$dir/stderr")"
  FM_CHECK_TIMEOUT=15 FM_TEST_GH_SLOW_URL=pull/9 run_check_entry "$dir" scan > /dev/null 2> "$dir/stderr" \
    || fail "the second scan failed: $(cat "$dir/stderr")"
  grep -qxF 'pr=https://github.com/o/r/pull/20' "$state/task-b.meta" \
    || fail "a hanging registration starved a later report on every sweep"
  pass "the scan starts a later sweep at a different task so a hanging registration cannot starve it"
}

# A scan registration's remote-ref refresh, every remote together, ends inside
# the scan's own budget, so remotes that hang cannot get the registration cut:
# the refusal is printed once and marked instead of retried silently on every
# sweep. Once the refresh's time has passed the sweep starts no other task, so
# that task opens the next sweep and gets its own bounded refresh.
test_scan_bounds_the_remote_refresh_by_its_budget() {
  local dir state sha out
  dir=$(make_case scan-refresh-hang)
  state="$dir/home/state"
  write_task_meta "$dir" task-a
  write_task_meta "$dir" task-b
  add_probe_remotes "$dir"
  sha=$(git -C "$dir/wt" rev-parse HEAD)
  printf '%s\n' 'done [at=2]: PR https://github.com/o/r/pull/9 checks green' > "$state/task-a.status"
  printf '%s\n' 'done [at=2]: PR https://github.com/o/r/pull/20 checks green' > "$state/task-b.status"

  out=$(FM_CHECK_TIMEOUT=16 FM_TEST_GH_HEAD=unavailable FM_TEST_REMOTE_SLEEP=60 FM_TEST_REMOTE_LOG="$dir/remote.log" \
    run_check_entry "$dir" scan 2> "$dir/stderr") || fail "the scan failed: $(cat "$dir/stderr")"
  [ -s "$dir/remote.log" ] || fail "the scan's registration did not refresh the copy's remotes"
  [ "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" = 1 ] || fail "a sweep behind hanging remotes did not report exactly one task: $out"
  case "$out" in
    "task-a reported https://github.com/o/r/pull/9 in a done line, but it was not recorded: named head $sha is unreachable outside the worker copy; could not refresh remote: "*) ;;
    *) fail "the refusal behind hanging remotes was not reported: $out" ;;
  esac
  [ "$(cat "$state/task-a.pr-register-refused")" = https://github.com/o/r/pull/9 ] \
    || fail "the refusal behind hanging remotes was not marked as reported"
  [ ! -e "$state/task-b.pr-register-refused" ] || fail "a task started after the refresh time had passed was refused"

  rm -f "$dir/remote.log"
  out=$(FM_CHECK_TIMEOUT=16 FM_TEST_GH_HEAD=unavailable FM_TEST_REMOTE_SLEEP=60 FM_TEST_REMOTE_LOG="$dir/remote.log" \
    run_check_entry "$dir" scan 2> "$dir/stderr") || fail "the second scan failed: $(cat "$dir/stderr")"
  [ -s "$dir/remote.log" ] || fail "the task that opened the next sweep got no refresh"
  case "$out" in
    "task-b reported https://github.com/o/r/pull/20 in a done line, but it was not recorded: named head $sha is unreachable outside the worker copy; could not refresh remote: "*) ;;
    *) fail "the next sweep did not open with the task the previous one never started: $out" ;;
  esac
  [ "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" = 1 ] || fail "the next sweep reported more than one task: $out"
  pass "a scan bounds its registrations' remote refresh by its budget and hands the next sweep to the task it never started"
}

# A task whose pr= was written but whose poll was never published (the
# registration was cut between the two) is retried, so its merge is still watched.
test_scan_publishes_a_missing_poll_for_a_recorded_pr() {
  local dir state
  dir=$(make_case scan-missing-poll)
  state="$dir/home/state"
  write_poll_meta "$state" task-a https://github.com/o/r/pull/7 'kind=ship' 'mode=no-mistakes'
  printf '%s\n' 'done [at=2]: PR https://github.com/o/r/pull/7 checks green' > "$state/task-a.status"

  run_check_entry "$dir" scan > /dev/null 2> "$dir/stderr" || fail "the scan failed: $(cat "$dir/stderr")"
  fm_pr_poll_artifacts_valid "$state" task-a "$POLL" || fail "a recorded PR without a poll was not armed"
  pass "the scan publishes the poll of a task whose pr= has none"
}

# A merge marker for an older PR must not hide a newer recorded PR with no poll.
test_scan_arms_a_replacement_pr_despite_an_old_merge_marker() {
  local dir state
  dir=$(make_case scan-old-marker-new-pr)
  state="$dir/home/state"
  write_poll_meta "$state" task-a https://github.com/o/r/pull/9 'kind=ship' 'mode=no-mistakes'
  printf '%s\n' 'done [at=2]: PR https://github.com/o/r/pull/9 checks green' > "$state/task-a.status"
  fm_pr_poll_merge_mark_notified "$state" task-a github github.com o/r 7 || fail "could not write the merge marker"

  run_check_entry "$dir" scan > /dev/null 2> "$dir/stderr" || fail "the scan failed: $(cat "$dir/stderr")"
  fm_pr_poll_artifacts_valid "$state" task-a "$POLL" \
    || fail "an older PR's merge marker hid the replacement PR's missing poll"
  pass "the scan arms a replacement PR despite an older PR's merge marker"
}

# A PR the supervisor records while a scan registration is in flight is kept.
test_scan_does_not_overwrite_a_pr_recorded_meanwhile() {
  local dir state
  dir=$(make_case scan-keeps-concurrent-pr)
  state="$dir/home/state"
  write_task_meta "$dir" task-a
  printf '%s\n' 'done [at=2]: PR https://github.com/o/r/pull/20 checks green' > "$state/task-a.status"

  FM_CHECK_TIMEOUT=60 FM_TEST_GH_SLOW_URL=pull/20 FM_TEST_GH_SLOW_SECONDS=3 \
    run_check_entry "$dir" scan > /dev/null 2> "$dir/stderr" &
  sleep 1
  write_poll_meta "$state" task-a https://github.com/o/r/pull/21 'kind=ship' 'mode=no-mistakes'
  wait $! || fail "the scan failed: $(cat "$dir/stderr")"
  grep -qxF 'pr=https://github.com/o/r/pull/21' "$state/task-a.meta" \
    || fail "the scan overwrote a PR recorded while it ran"
  pass "the scan keeps a PR the supervisor recorded during its registration"
}

# Only the newest crew-declared line counts, and only in a ready-report shape:
# prose around the URL, a line that says the PR is not ready, and any later
# working, failed, or PR-less done line each leave nothing to register.
test_scan_ignores_non_canonical_done_lines() {
  local dir state id out
  dir=$(make_case scan-non-canonical)
  state="$dir/home/state"
  write_task_meta "$dir" task-prose
  printf '%s\n' 'done [at=2]: compared against PR https://github.com/o/r/pull/1 checks green' > "$state/task-prose.status"
  write_task_meta "$dir" task-red
  printf '%s\n' 'done [at=2]: PR https://github.com/o/r/pull/2 opened, CI still red' > "$state/task-red.status"
  write_task_meta "$dir" task-working
  printf '%s\n' 'done [at=2]: PR https://github.com/o/r/pull/3 checks green' 'working [at=3]: fixing review notes' > "$state/task-working.status"
  write_task_meta "$dir" task-failed
  printf '%s\n' 'done [at=2]: PR https://github.com/o/r/pull/4 checks green' 'failed [at=3]: the branch went away' > "$state/task-failed.status"
  write_task_meta "$dir" task-later-done
  printf '%s\n' 'done [at=2]: PR https://github.com/o/r/pull/5 checks green' 'done [at=3]: cleanup finished' > "$state/task-later-done.status"
  write_task_meta "$dir" task-paused
  printf '%s\n' 'done [at=2]: PR https://github.com/o/r/pull/6 checks green' 'paused [at=3]: waiting on a rebase' > "$state/task-paused.status"
  write_task_meta "$dir" task-note
  printf '%s\n' 'done [at=2]: PR https://github.com/o/r/pull/7 checks green' 'note [at=3]: the PR is not ready' > "$state/task-note.status"

  out=$(run_check_entry "$dir" scan 2> "$dir/stderr") || fail "the scan failed: $(cat "$dir/stderr")"
  [ -z "$out" ] || fail "a scan with nothing to register printed: $out"
  for id in task-prose task-red task-working task-failed task-later-done task-paused task-note; do
    ! grep -q '^pr=' "$state/$id.meta" || fail "$id registered a PR from a non-canonical line"
    [ ! -e "$state/$id.check.sh" ] || fail "$id armed a poll from a non-canonical line"
  done
  pass "the scan registers nothing from a non-canonical or superseded done line"
}

# A resolved or captain-held line is supervisor bookkeeping rather than
# the crew changing state, so it never withdraws a ready line. Each forge's
# ready shape registers.
test_scan_reads_the_ready_line_past_supervisor_annotations() {
  local dir state
  dir=$(make_case scan-annotations)
  state="$dir/home/state"
  write_task_meta "$dir" task-a
  printf '%s\n' \
    'needs-decision [at=1] [key=k1]: which base?' \
    'done [at=2]: PR https://github.com/o/r/pull/7 checks green' \
    'resolved [at=3] [key=k1]: main' \
    'captain-held [at=5]: review on Monday' > "$state/task-a.status"
  write_task_meta "$dir" task-bare
  printf '%s\n' 'done [at=2]: PR https://github.com/o/r/pull/8' > "$state/task-bare.status"
  write_task_meta "$dir" task-gitlab
  printf '%s\n' 'done [at=2]: PR https://gitlab.example/group/project/-/merge_requests/9 checks green' > "$state/task-gitlab.status"

  run_check_entry "$dir" scan > "$dir/stdout" 2> "$dir/stderr" || fail "the scan failed: $(cat "$dir/stderr")"
  grep -qxF 'pr=https://github.com/o/r/pull/7' "$state/task-a.meta" \
    || fail "a supervisor annotation withdrew the ready line: $(cat "$dir/stdout")"
  grep -qxF 'pr=https://github.com/o/r/pull/8' "$state/task-bare.meta" \
    || fail "a bare PR line was not registered: $(cat "$dir/stdout")"
  grep -qxF 'pr=https://gitlab.example/group/project/-/merge_requests/9' "$state/task-gitlab.meta" \
    || fail "a GitLab ready line was not registered: $(cat "$dir/stdout")"
  pass "the scan reads the ready line past supervisor annotations, on each ready shape"
}

# A worker may declare its review wait right after reporting ready. A paused
# line naming only the ready PR keeps that report, while one naming another PR,
# or a later working line, still withdraws it.
test_scan_reads_the_ready_line_past_a_wait_on_the_same_pr() {
  local dir state id
  dir=$(make_case scan-paused-same-pr)
  state="$dir/home/state"
  write_task_meta "$dir" task-same
  printf '%s\n' \
    'done [at=2]: PR https://github.com/o/r/pull/7 checks green' \
    'paused [at=2]: waiting for review on PR https://github.com/o/r/pull/7 until 2026-12-01T00:00Z' \
    'paused [at=93]: still waiting on https://github.com/o/r/pull/7 until 2026-12-02T00:00Z' > "$state/task-same.status"
  write_task_meta "$dir" task-other
  printf '%s\n' \
    'done [at=2]: PR https://github.com/o/r/pull/8 checks green' \
    'paused [at=3]: waiting for review on https://github.com/o/r/pull/9 until 2026-12-01T00:00Z' > "$state/task-other.status"
  write_task_meta "$dir" task-both
  printf '%s\n' \
    'done [at=2]: PR https://github.com/o/r/pull/10 checks green' \
    'paused [at=3]: https://github.com/o/r/pull/10 waits on https://github.com/o/r/pull/11 until 2026-12-01T00:00Z' > "$state/task-both.status"
  write_task_meta "$dir" task-punct
  printf '%s\n' \
    'done [at=2]: PR https://github.com/o/r/pull/13 checks green' \
    'paused [at=3]: run starting for https://github.com/o/r/pull/13, waiting on drive call' \
    'paused [at=4]: waiting for review (https://github.com/o/r/pull/13#issuecomment-1) on "https://github.com/o/r/pull/13".' > "$state/task-punct.status"
  write_task_meta "$dir" task-other-punct
  printf '%s\n' \
    'done [at=2]: PR https://github.com/o/r/pull/14 checks green' \
    'paused [at=3]: https://github.com/o/r/pull/14 waits on https://github.com/o/r/pull/15, until 2026-12-01T00:00Z' > "$state/task-other-punct.status"
  write_task_meta "$dir" task-working
  printf '%s\n' \
    'done [at=2]: PR https://github.com/o/r/pull/12 checks green' \
    'paused [at=3]: waiting for review on https://github.com/o/r/pull/12 until 2026-12-01T00:00Z' \
    'working [at=4]: fixing review notes on https://github.com/o/r/pull/12' > "$state/task-working.status"

  run_check_entry "$dir" scan > "$dir/stdout" 2> "$dir/stderr" || fail "the scan failed: $(cat "$dir/stderr")"
  grep -qxF 'pr=https://github.com/o/r/pull/7' "$state/task-same.meta" \
    || fail "a wait on the same PR withdrew the ready line: $(cat "$dir/stdout")"
  fm_pr_poll_artifacts_valid "$state" task-same "$POLL" || fail "the PR behind a wait on it armed no merge poll"
  grep -qxF 'pr=https://github.com/o/r/pull/13' "$state/task-punct.meta" \
    || fail "a wait naming the same PR beside punctuation withdrew the ready line: $(cat "$dir/stdout")"
  fm_pr_poll_artifacts_valid "$state" task-punct "$POLL" || fail "the PR behind a punctuated wait on it armed no merge poll"
  for id in task-other task-other-punct task-both task-working; do
    ! grep -q '^pr=' "$state/$id.meta" || fail "$id registered a PR a later line withdrew"
    [ ! -e "$state/$id.check.sh" ] || fail "$id armed a poll a later line withdrew"
  done
  pass "the scan reads the ready line past a wait on the same PR, and only that wait"
}

# A lane that closes one PR and opens a replacement moves its watch: the log
# named the old PR and the newest ready line names another.
test_scan_replaces_a_recorded_pr_named_by_an_older_line() {
  local dir state out
  dir=$(make_case scan-replacement)
  state="$dir/home/state"
  write_task_meta "$dir"
  printf '%s\n' 'done [at=2]: PR https://github.com/o/r/pull/7 checks green' > "$state/task-a.status"
  run_check_entry "$dir" scan > /dev/null 2> "$dir/stderr" || fail "the first scan failed: $(cat "$dir/stderr")"
  grep -qxF 'pr=https://github.com/o/r/pull/7' "$state/task-a.meta" || fail "the first PR was not recorded"
  printf '%s\n' 'working [at=3]: PR 7 closed, reopening' 'done [at=4]: PR https://github.com/o/r/pull/8 checks green' >> "$state/task-a.status"

  out=$(run_check_entry "$dir" scan 2> "$dir/stderr") || fail "the replacement scan failed: $(cat "$dir/stderr")"
  [ -z "$out" ] || fail "a replacement printed: $out"
  grep -qxF 'pr=https://github.com/o/r/pull/8' "$state/task-a.meta" || fail "the replacement PR did not take over pr="
  [ "$(grep -c '^pr=' "$state/task-a.meta")" = 1 ] || fail "the replacement left two pr= lines"
  fm_pr_poll_artifacts_valid "$state" task-a "$POLL" || fail "the replacement left an invalid poll"
  [ "$FM_PR_DATA_URL" = 'https://github.com/o/r/pull/8' ] || fail "the poll still watches $FM_PR_DATA_URL"
  pass "a replacement PR on a newer ready line takes over pr= and the merge poll"
}

# Only the log proves a line newer than the recorded PR. A pr= the log never
# named is the supervisor's own choice, and a URL that merely starts with the
# recorded one does not name it.
test_scan_failed_replacement_restores_previous_watch() {
  local dir state before
  dir=$(make_case scan-failed-replacement)
  state="$dir/home/state"
  rm -f "$dir/home/config/pr-degraded-watch"
  write_task_meta "$dir"
  printf '%s\n' 'done [at=2]: PR https://github.com/o/r/pull/7 checks green' > "$state/task-a.status"
  run_check_entry "$dir" scan > /dev/null 2> "$dir/stderr" || fail "the first scan failed: $(cat "$dir/stderr")"
  grep -qxF 'pr=https://github.com/o/r/pull/7' "$state/task-a.meta" || fail "the first PR was not recorded"
  before=$(poll_artifact_snapshot "$state" task-a)
  printf '%s\n' 'working [at=3]: PR 7 closed, reopening' 'done [at=4]: PR https://github.com/o/r/pull/8 checks green' >> "$state/task-a.status"
  cat > "$dir/fakebin/mv" <<'SH'
#!/usr/bin/env bash
if [ "${!#}" = "$FM_TEST_FAIL_REG_DEST" ] && [ ! -e "$FM_TEST_FAIL_REG_ONCE" ]; then
  : > "$FM_TEST_FAIL_REG_ONCE"
  exit 1
fi
exec "$FM_TEST_REAL_MV" "$@"
SH
  chmod +x "$dir/fakebin/mv"
  FM_TEST_FAIL_REG_DEST="$state/task-a.pr-poll-registration" \
    FM_TEST_FAIL_REG_ONCE="$dir/fail-once" FM_TEST_REAL_MV="$REAL_MV" \
    run_check_entry "$dir" scan > "$dir/scan.out" 2> "$dir/scan.err"
  [ -e "$dir/fail-once" ] || fail "the publication failure was not forced"
  grep -qxF 'pr=https://github.com/o/r/pull/7' "$state/task-a.meta" || fail "failed replacement lost prior pr=: $(grep '^pr=' "$state/task-a.meta")"
  [ "$(poll_artifact_snapshot "$state" task-a)" = "$before" ] || fail "failed replacement changed prior poll"
  pass "a failed scan replacement restores the previous watch without degraded watching"
}

test_scan_keeps_a_recorded_pr_the_log_never_named() {
  local dir state
  dir=$(make_case scan-keeps-unnamed-pr)
  state="$dir/home/state"
  write_poll_meta "$state" task-a https://github.com/o/r/pull/9 'kind=ship' 'mode=no-mistakes'
  printf '%s\n' \
    'done [at=2]: PR https://github.com/o/r/pull/90 checks green' \
    'done [at=3]: PR https://github.com/o/r/pull/9-checks checks green' \
    'done [at=4]: PR https://github.com/o/r/pull/91 checks green' > "$state/task-a.status"
  cp "$state/task-a.meta" "$dir/meta.before"

  run_check_entry "$dir" scan > /dev/null 2> "$dir/stderr" || fail "the scan failed: $(cat "$dir/stderr")"
  cmp -s "$dir/meta.before" "$state/task-a.meta" || fail "the scan overwrote a pr= the log never named"
  pass "the scan keeps a recorded PR the status log never named"
}

# A merged PR ended the lane's delivery, so a later line does not re-open it.
test_scan_does_not_replace_a_merged_pr() {
  local dir state
  dir=$(make_case scan-merged-not-replaced)
  state="$dir/home/state"
  write_poll_meta "$state" task-a https://github.com/o/r/pull/7 'kind=ship' 'mode=no-mistakes'
  printf '%s\n' \
    'done [at=2]: PR https://github.com/o/r/pull/7 checks green' \
    'done [at=3]: PR https://github.com/o/r/pull/8 checks green' > "$state/task-a.status"
  fm_pr_poll_merge_mark_notified "$state" task-a github github.com o/r 7 || fail "could not write the merge marker"

  run_check_entry "$dir" scan > /dev/null 2> "$dir/stderr" || fail "the scan failed: $(cat "$dir/stderr")"
  grep -qxF 'pr=https://github.com/o/r/pull/7' "$state/task-a.meta" || fail "the scan replaced a merged PR"
  pass "the scan does not replace a PR whose merge was already reported"
}

# A merge record holds the task's merge-notification lock while it writes the
# merge notice, and the scan holds that same lock from its recheck through the
# pr= write, so a replacement can never interleave with the record of the PR it
# replaces. Holding the wake-queue lock stalls the real merge record mid-write
# with that lock held; the scan must wait for it and then leave the merged PR.
test_scan_does_not_replace_a_pr_whose_merge_is_being_recorded() {
  local dir state holder_pid merge_pid scan_pid
  dir=$(make_case scan-merge-race)
  state="$dir/home/state"
  write_task_meta "$dir"
  printf '%s\n' 'done [at=2]: PR https://github.com/o/r/pull/7 checks green' > "$state/task-a.status"
  run_check_entry "$dir" scan >/dev/null 2>"$dir/stderr" || fail "the first scan failed: $(cat "$dir/stderr")"
  grep -qxF 'pr=https://github.com/o/r/pull/7' "$state/task-a.meta" || fail "the first scan did not record pull/7"
  printf '%s\n' 'done [at=3]: PR https://github.com/o/r/pull/8 checks green' >> "$state/task-a.status"
  (
    export STATE=$state
    # shellcheck source=/dev/null
    . "$ROOT/bin/fm-wake-lib.sh"
    fm_lock_acquire_wait "$state/.wake-queue.lock" || exit 1
    : > "$dir/queue-held"
    # Bounded, so a failed assertion cannot strand this holder.
    for _ in $(seq 600); do [ ! -e "$dir/queue-release" ] || break; sleep 0.1; done
    fm_lock_release "$state/.wake-queue.lock"
  ) &
  holder_pid=$!
  until [ -e "$dir/queue-held" ]; do
    kill -0 "$holder_pid" 2>/dev/null || fail "could not hold the wake-queue lock"
    sleep 0.1
  done
  (
    # shellcheck source=/dev/null
    . "$ROOT/bin/fm-merge-outcome-lib.sh"
    FM_HOME="$dir/home" FM_CONFIG_OVERRIDE="$dir/home/config" \
      fm_merge_outcome_report "$dir/home" "$state" task-a https://github.com/o/r/pull/7 self
  ) >/dev/null 2>"$dir/merge.stderr" &
  merge_pid=$!
  until [ -d "$state/task-a.pr-poll-merge-notified.lock" ]; do
    kill -0 "$merge_pid" 2>/dev/null || fail "the merge record exited before taking its locks: $(cat "$dir/merge.stderr")"
    sleep 0.1
  done
  FM_CHECK_TIMEOUT=60 run_check_entry "$dir" scan >/dev/null 2>"$dir/stderr" &
  scan_pid=$!
  sleep 2
  kill -0 "$scan_pid" 2>/dev/null || fail "the scan did not wait for the merge record holding its lock: $(cat "$dir/stderr")"
  grep -qxF 'pr=https://github.com/o/r/pull/7' "$state/task-a.meta" || fail "the scan replaced pr= while the merge record held its lock"
  : > "$dir/queue-release"
  wait "$holder_pid" || fail "could not release the wake-queue lock"
  wait "$merge_pid" || fail "the merge record failed: $(cat "$dir/merge.stderr")"
  wait "$scan_pid" || fail "the scan failed: $(cat "$dir/stderr")"
  fm_pr_poll_merge_already_notified "$state" task-a github github.com o/r 7 || fail "the merge notice was not recorded"
  grep -qxF 'pr=https://github.com/o/r/pull/7' "$state/task-a.meta" || fail "the merged PR was replaced after its merge record"
  pass "a merge record holding its lock blocks the scan from replacing that PR"
}

test_scan_keeps_the_watch_when_replacement_status_changes_during_reads() {
  local dir state before scan_pid
  dir=$(make_case scan-status-race)
  state="$dir/home/state"
  write_task_meta "$dir"
  printf '%s\n' 'done [at=2]: PR https://github.com/o/r/pull/7 checks green' > "$state/task-a.status"
  run_check_entry "$dir" scan >/dev/null 2>"$dir/stderr" || fail "the first scan failed: $(cat "$dir/stderr")"
  printf '%s\n' 'done [at=3]: PR https://github.com/o/r/pull/8 checks green' >> "$state/task-a.status"
  before=$(poll_artifact_snapshot "$state" task-a)

  FM_CHECK_TIMEOUT=60 FM_TEST_GH_SLOW_URL=pull/8 FM_TEST_GH_SLOW_SECONDS=3 \
    run_check_entry "$dir" scan >/dev/null 2>"$dir/stderr" &
  scan_pid=$!
  for _ in $(seq 100); do
    grep -q 'pull/8' "$dir/gh.log" 2>/dev/null && break
    kill -0 "$scan_pid" 2>/dev/null || fail "the scan exited before reading pull/8: $(cat "$dir/stderr")"
    sleep 0.1
  done
  grep -q 'pull/8' "$dir/gh.log" || fail "the scan never started reading pull/8"
  printf '%s\n' 'working: replacement withdrawn' >> "$state/task-a.status"
  wait "$scan_pid" || fail "the scan failed: $(cat "$dir/stderr")"

  grep -qxF 'pr=https://github.com/o/r/pull/7' "$state/task-a.meta" || fail "a withdrawn replacement changed pr="
  [ "$(poll_artifact_snapshot "$state" task-a)" = "$before" ] || fail "a withdrawn replacement changed the pull/7 poll"
  pass "a scan keeps the recorded PR when its ready status is withdrawn during forge reads"
}

# A refused replacement keeps the current watch and reports the refusal, and a
# PR the supervisor records during the replacement outranks it.
test_scan_replacement_keeps_the_watch_it_cannot_take_over() {
  local dir state out
  dir=$(make_case scan-replacement-refused)
  state="$dir/home/state"
  write_task_meta "$dir"
  printf '%s\n' 'done [at=2]: PR https://github.com/o/r/pull/7 checks green' > "$state/task-a.status"
  run_check_entry "$dir" scan > /dev/null 2> "$dir/stderr" || fail "the first scan failed: $(cat "$dir/stderr")"
  printf '%s\n' 'done [at=3]: PR https://github.com/o/r/pull/8 checks green' >> "$state/task-a.status"
  out=$(FM_TEST_GH_DRAFT=true run_check_entry "$dir" scan 2> "$dir/stderr") || fail "the scan failed: $(cat "$dir/stderr")"
  case "$out" in
    *'pull/8 in a done line, but it was not recorded: '*draft*) ;;
    *) fail "the refused replacement was not reported: $out" ;;
  esac
  grep -qxF 'pr=https://github.com/o/r/pull/7' "$state/task-a.meta" || fail "a refused replacement changed pr="
  fm_pr_poll_artifacts_valid "$state" task-a "$POLL" || fail "a refused replacement broke the current poll"

  FM_CHECK_TIMEOUT=60 FM_TEST_GH_SLOW_URL=pull/8 FM_TEST_GH_SLOW_SECONDS=3 \
    run_check_entry "$dir" scan > /dev/null 2> "$dir/stderr" &
  sleep 1
  write_poll_meta "$state" task-a https://github.com/o/r/pull/21 'kind=ship' 'mode=no-mistakes'
  wait $! || fail "the scan failed: $(cat "$dir/stderr")"
  grep -qxF 'pr=https://github.com/o/r/pull/21' "$state/task-a.meta" \
    || fail "a replacement overwrote a PR recorded while it ran"
  pass "a replacement keeps the current watch when refused and yields to a PR recorded meanwhile"
}

# A registration that never finishes publishes that the merge watch could not be
# armed, once per task and PR, while later sweeps keep retrying; a refusal after
# it still reports, and success clears both records.
test_scan_reports_a_timed_out_registration_once_and_retries() {
  local dir state out
  dir=$(make_case scan-timeout-notice)
  state="$dir/home/state"
  write_task_meta "$dir"
  printf '%s\n' 'done [at=2]: PR https://github.com/o/r/pull/9 checks green' > "$state/task-a.status"

  out=$(FM_CHECK_TIMEOUT=7 FM_TEST_GH_SLOW_URL=pull/9 run_check_entry "$dir" scan 2> "$dir/stderr") \
    || fail "the scan failed: $(cat "$dir/stderr")"
  case "$out" in
    'task-a reported https://github.com/o/r/pull/9 in a done line, but its PR merge watch could not be armed: registration timed out after '[0-9]*'s, and later sweeps keep retrying') ;;
    *) fail "a timed-out registration did not publish its notice: $out" ;;
  esac
  ! grep -q '^pr=' "$state/task-a.meta" || fail "a timed-out registration recorded the PR"

  out=$(FM_CHECK_TIMEOUT=7 FM_TEST_GH_SLOW_URL=pull/9 run_check_entry "$dir" scan 2> "$dir/stderr") \
    || fail "the repeated scan failed: $(cat "$dir/stderr")"
  [ -z "$out" ] || fail "the same timeout was reported twice: $out"

  out=$(FM_TEST_GH_DRAFT=true run_check_entry "$dir" scan 2> "$dir/stderr") \
    || fail "the refusal scan failed: $(cat "$dir/stderr")"
  case "$out" in
    *'it was not recorded: '*draft*) ;;
    *) fail "an earlier timeout hid a later refusal: $out" ;;
  esac

  out=$(run_check_entry "$dir" scan 2> "$dir/stderr") || fail "the retry scan failed: $(cat "$dir/stderr")"
  [ -z "$out" ] || fail "a successful retry printed: $out"
  fm_pr_poll_artifacts_valid "$state" task-a "$POLL" || fail "the retry did not arm the poll"
  [ ! -e "$state/task-a.pr-register-timed-out" ] || fail "a recorded PR kept its timeout marker"
  [ ! -e "$state/task-a.pr-register-refused" ] || fail "a recorded PR kept its refusal marker"
  pass "a timed-out registration publishes one notice, retries, and clears on success"
}

# The once-only marker means the notice was durably queued: a queue that cannot
# take the wake leaves the notice owed, so a later sweep still delivers it, once.
test_scan_keeps_a_notice_owed_until_its_wake_is_queued() {
  local dir state out reason
  for reason in timeout refusal; do
    dir=$(make_case "scan-notice-owed-$reason")
    state="$dir/home/state"
    write_task_meta "$dir"
    printf '%s\n' 'done [at=2]: PR https://github.com/o/r/pull/9 checks green' > "$state/task-a.status"
    mkdir "$state/.wake-queue"
    if [ "$reason" = timeout ]; then
      out=$(FM_CHECK_TIMEOUT=7 FM_TEST_GH_SLOW_URL=pull/9 run_check_entry "$dir" scan 2> "$dir/stderr") \
        || fail "the $reason scan failed: $(cat "$dir/stderr")"
    else
      out=$(FM_TEST_GH_DRAFT=true run_check_entry "$dir" scan 2> "$dir/stderr") \
        || fail "the $reason scan failed: $(cat "$dir/stderr")"
    fi
    [ -z "$out" ] || fail "a $reason notice that was not queued was still reported: $out"
    [ ! -e "$state/task-a.pr-register-timed-out" ] && [ ! -e "$state/task-a.pr-register-refused" ] \
      || fail "a $reason notice was marked sent before its wake was queued"

    rmdir "$state/.wake-queue"
    if [ "$reason" = timeout ]; then
      out=$(FM_CHECK_TIMEOUT=7 FM_TEST_GH_SLOW_URL=pull/9 run_check_entry "$dir" scan 2> "$dir/stderr") \
        || fail "the $reason retry failed: $(cat "$dir/stderr")"
    else
      out=$(FM_TEST_GH_DRAFT=true run_check_entry "$dir" scan 2> "$dir/stderr") \
        || fail "the $reason retry failed: $(cat "$dir/stderr")"
    fi
    [ -n "$out" ] || fail "a later sweep did not report the owed $reason notice"
    [ "$(grep -c 'check: pr-register: task-a reported' "$state/.wake-queue")" = 1 ] \
      || fail "the owed $reason notice was not queued once: $(cat "$state/.wake-queue")"
  done
  pass "a timeout or refusal notice stays owed until its wake is durably queued, then is queued once"
}

# The bound can land after the registration installed its cleanup trap, where
# the worker must still report the bound rather than an ordinary failure.
test_scan_reports_a_timeout_during_poll_preparation() {
  local dir state out
  dir=$(make_case scan-timeout-after-trap)
  state="$dir/home/state"
  write_task_meta "$dir"
  printf '%s\n' 'done [at=2]: PR https://github.com/o/r/pull/9 checks green' > "$state/task-a.status"
  cat > "$dir/fakebin/cp" <<'SH'
#!/usr/bin/env bash
sleep 30
SH
  chmod +x "$dir/fakebin/cp"

  out=$(FM_CHECK_TIMEOUT=7 run_check_entry "$dir" scan 2> "$dir/stderr") \
    || fail "the scan failed: $(cat "$dir/stderr")"
  case "$out" in
    *'its PR merge watch could not be armed: registration timed out after '*) ;;
    *) fail "a timeout during poll preparation was not reported as one: $out" ;;
  esac
  [ ! -e "$state/task-a.check.sh" ] || fail "a timed-out preparation published a poll"
  ! find "$state" -name '.fm-pr-poll-*' -print | grep . > /dev/null \
    || fail "a timed-out preparation left temporary files"
  pass "a timeout that lands after the cleanup trap is still reported as a timeout"
}

# A scan cut by the watcher's own check bound never reached its own queueing, so
# the watcher queues that cut durably, once, and nothing the scan queued twice.
test_watcher_queues_a_scan_cut_at_the_check_bound() {
  local dir state rc real_sed
  real_sed=$(type -P sed)
  dir=$(make_case watcher-scan-cut)
  state="$dir/home/state"
  : > "$dir/home/config/pr-register-scan"
  write_task_meta "$dir"
  printf '%s\n' 'done [at=2]: PR https://github.com/o/r/pull/9 checks green' > "$state/task-a.status"
  add_stop_custom_check "$dir"
  cat > "$dir/fakebin/sed" <<SH
#!/usr/bin/env bash
case "\$*" in *'s/^kind=//p'*) sleep 30 ;; esac
exec "$real_sed" "\$@"
SH
  chmod +x "$dir/fakebin/sed"
  set +e
  FM_TEST_CHECK_TIMEOUT=2 run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch.out" 2> "$dir/watch.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "the cut-scan watcher failed: $(cat "$dir/watch.err")"
  [ "$(grep -c 'check: pr-register: timed out after 2s' "$state/.wake-queue")" = 1 ] ||
    fail "a scan cut at the check bound was not queued once: $(cat "$state/.wake-queue" 2>/dev/null)"
  pass "the watcher durably queues a scan cut at its check bound, once"
}

test_scan_records_a_pr_reported_in_a_done_line
test_scan_reports_a_refusal_once_and_retries
test_scan_retries_refused_task_behind_a_hanging_registration
test_scan_rotates_past_a_hanging_registration
test_scan_bounds_the_remote_refresh_by_its_budget
test_scan_publishes_a_missing_poll_for_a_recorded_pr
test_scan_does_not_overwrite_a_pr_recorded_meanwhile
test_scan_arms_a_replacement_pr_despite_an_old_merge_marker
test_scan_ignores_non_canonical_done_lines
test_scan_reads_the_ready_line_past_supervisor_annotations
test_scan_reads_the_ready_line_past_a_wait_on_the_same_pr
test_scan_replaces_a_recorded_pr_named_by_an_older_line
test_scan_failed_replacement_restores_previous_watch
test_scan_keeps_a_recorded_pr_the_log_never_named
test_scan_does_not_replace_a_merged_pr
test_scan_does_not_replace_a_pr_whose_merge_is_being_recorded
test_scan_keeps_the_watch_when_replacement_status_changes_during_reads
test_scan_replacement_keeps_the_watch_it_cannot_take_over
test_scan_reports_a_timed_out_registration_once_and_retries
test_scan_keeps_a_notice_owed_until_its_wake_is_queued
test_scan_reports_a_timeout_during_poll_preparation
test_watcher_queues_a_scan_cut_at_the_check_bound
