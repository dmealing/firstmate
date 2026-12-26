#!/usr/bin/env bash
# tests/fm-pr-check-forge.test.sh - pull request watches on each forge: GitHub
# Enterprise, GitLab, Forgejo, and Gerrit, plus the public body guard.
set -u

# shellcheck source=tests/pr-check-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/pr-check-helpers.sh"

# A GitHub Enterprise pull request URL is accepted only for a host this home
# names in config/github-hosts, and the parsed host is carried to every forge
# call on the check, poll, and merge paths. github.com needs no configuration
# and keeps the exact behavior it had before the list existed.
test_github_enterprise_config_resolution() {
  local code_root url
  code_root="$TMP_ROOT/github-enterprise-code-root"
  url=https://leadsonline.ghe.com/Org/repo/pull/7
  mkdir -p "$code_root/bin" "$code_root/config" "$code_root/home/config" "$code_root/override"
  cp "$ROOT/bin/fm-pr-lib.sh" "$code_root/bin/"
  printf 'leadsonline.ghe.com\n' > "$code_root/config/github-hosts"
  printf 'home.ghe.com\n' > "$code_root/home/config/github-hosts"
  printf 'override.ghe.com\n' > "$code_root/override/github-hosts"

  (
    unset FM_HOME FM_CONFIG_OVERRIDE
    # shellcheck source=/dev/null
    . "$code_root/bin/fm-pr-lib.sh" || exit 1
    cd "$TMP_ROOT" || exit 1
    fm_pr_url_parse "$url" || fail "parser ignored the code-root config with both home variables unset"
    [ "$FM_PR_PROVIDER|$FM_PR_HOST|$FM_PR_PATH|$FM_PR_OWNER|$FM_PR_REPO|$FM_PR_NUMBER" \
      = 'github|leadsonline.ghe.com|Org/repo|Org|repo|7' ] \
      || fail "default-home parsing returned the wrong Enterprise identity"

    FM_HOME=
    fm_pr_url_parse "$url" || fail "an empty FM_HOME hid the code-root config"

    # Consumed by the separately analyzed parser library.
    # shellcheck disable=SC2034
    FM_HOME="$code_root/home"
    fm_pr_url_parse https://home.ghe.com/Org/repo/pull/7 \
      || fail "FM_HOME did not override the code-root config"
    ! fm_pr_url_parse "$url" || fail "FM_HOME still accepted a host only named in the code-root config"

    FM_CONFIG_OVERRIDE="$code_root/override"
    fm_pr_url_parse https://override.ghe.com/Org/repo/pull/7 \
      || fail "FM_CONFIG_OVERRIDE did not override FM_HOME"
    ! fm_pr_url_parse https://home.ghe.com/Org/repo/pull/7 \
      || fail "FM_CONFIG_OVERRIDE still accepted a host only named in FM_HOME"
    unset FM_HOME
    fm_pr_url_parse https://override.ghe.com/Org/repo/pull/7 \
      || fail "FM_CONFIG_OVERRIDE required FM_HOME"

    unset FM_CONFIG_OVERRIDE
    fm_pr_url_parse "$url" || fail "parser lost the code-root config after clearing overrides"
  ) || fail "GitHub Enterprise config resolution failed"
  pass "GitHub Enterprise config resolves override, home, then the library code root"
}

test_github_enterprise_hosts() {
  local dir cfg url out sidecar rc
  url=https://leadsonline.ghe.com/Org/repo/pull/7

  cfg="$TMP_ROOT/github-enterprise-config"
  mkdir -p "$cfg"
  printf '# GitHub Enterprise hosts this home uses\nleadsonline.ghe.com\n' > "$cfg/github-hosts"

  # The allowed host keeps GitHub's own owner and repository rules and becomes
  # the recorded host, exactly as a self-hosted GitLab or Forgejo host does.
  out=$(
    FM_CONFIG_OVERRIDE=$cfg
    export FM_CONFIG_OVERRIDE
    fm_pr_url_parse "$url" || exit 1
    printf '%s|%s|%s|%s|%s|%s\n' "$FM_PR_PROVIDER" "$FM_PR_HOST" "$FM_PR_PATH" \
      "$FM_PR_OWNER" "$FM_PR_REPO" "$FM_PR_NUMBER"
  ) || fail "parser refused a GitHub Enterprise URL this home names"
  [ "$out" = 'github|leadsonline.ghe.com|Org/repo|Org|repo|7' ] \
    || fail "parser returned the wrong identity for a GitHub Enterprise URL: $out"

  out=$(
    FM_CONFIG_OVERRIDE=$cfg
    export FM_CONFIG_OVERRIDE
    fm_pr_url_parse https://github.com/o/r/pull/1 || exit 1
    printf '%s|%s\n' "$FM_PR_PROVIDER" "$FM_PR_HOST"
  ) || fail "parser refused github.com once a host list existed"
  [ "$out" = 'github|github.com' ] || fail "github.com identity changed: $out"

  # A look-alike of an allowed host, a different Enterprise host, and a
  # look-alike of github.com all stay refused while the list exists.
  for out in \
    https://leadsonline.ghe.com.evil/Org/repo/pull/7 \
    https://evil-leadsonline.ghe.com/Org/repo/pull/7 \
    https://other.ghe.com/Org/repo/pull/7 \
    https://github.com.evil/o/r/pull/1
  do
    FM_CONFIG_OVERRIDE=$cfg fm_pr_url_parse "$out" \
      && fail "parser accepted a GitHub host the home does not name: $out"
  done
  FM_CONFIG_OVERRIDE="$TMP_ROOT/absent-config" fm_pr_url_parse "$url" \
    && fail "parser accepted a GitHub Enterprise host with no configured host list"

  # Registration records the Enterprise identity and carries its host to every
  # gh read it makes.
  dir=$(make_case github-enterprise)
  write_task_meta "$dir"
  printf 'leadsonline.ghe.com\n' > "$dir/home/config/github-hosts"
  run_check_entry "$dir" task-a "$url" > "$dir/stdout" 2> "$dir/stderr" \
    || fail "check entrypoint refused a configured GitHub Enterprise URL: $(cat "$dir/stderr")"
  grep -qxF "pr=$url" "$dir/home/state/task-a.meta" \
    || fail "canonical GitHub Enterprise pr metadata was not recorded"
  sidecar=$(cat "$dir/home/state/task-a.pr-poll")
  [ "$sidecar" = $'github\nhttps://leadsonline.ghe.com/Org/repo/pull/7\nleadsonline.ghe.com\nOrg/repo\n7' ] \
    || fail "published sidecar did not record the GitHub Enterprise host"
  grep -qxF 'host=leadsonline.ghe.com' "$dir/gh.log" \
    || fail "no registration read addressed the GitHub Enterprise host"
  ! grep -qxF 'host=' "$dir/gh.log" \
    || fail "a registration read addressed github.com for a GitHub Enterprise pull request"
  FM_CONFIG_OVERRIDE="$dir/home/config" \
    fm_pr_poll_artifacts_valid "$dir/home/state" task-a "$POLL" \
    || fail "the recorded GitHub Enterprise poll identity did not re-validate"

  # The static poll reports the merge of that recorded identity.
  out=$(FM_TEST_GH_STATE=MERGED run_poll "$dir")
  [ "$out" = merged ] || fail "static poll did not report a merged GitHub Enterprise pull request"

  # Merging addresses the host too, and keeps addressing only owner and
  # repository in the command itself.
  : > "$dir/gh.log"
  run_merge_entry "$dir" task-a "$url" > "$dir/stdout" 2> "$dir/stderr" \
    || fail "merge entrypoint refused a configured GitHub Enterprise URL: $(cat "$dir/stderr")"
  grep -qxF 'pr merge 7 --repo Org/repo --match-head-commit 0123456789abcdef0123456789abcdef01234567 --squash' \
    "$dir/gh.log" || fail "merge wrapper did not derive owner and repository for a GitHub Enterprise pull request"
  grep -qxF 'host=leadsonline.ghe.com' "$dir/gh.log" \
    || fail "no merge read addressed the GitHub Enterprise host"
  ! grep -qxF 'host=' "$dir/gh.log" \
    || fail "a merge read addressed github.com for a GitHub Enterprise pull request"

  # A host the home does not name is refused before anything is recorded,
  # armed, or asked of the forge.
  dir=$(make_case github-enterprise-unlisted)
  write_task_meta "$dir"
  set +e
  run_check_entry "$dir" task-a "$url" > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -eq 2 ] || fail "check entrypoint accepted an unlisted GitHub Enterprise host"
  grep -qxF 'error: invalid PR check request' "$dir/stderr" \
    || fail "unlisted GitHub host diagnostic was not the fixed refusal: $(cat "$dir/stderr")"
  assert_no_grep 'pr=' "$dir/home/state/task-a.meta" "an unlisted GitHub host recorded pr metadata"
  [ ! -s "$dir/gh.log" ] || fail "an unlisted GitHub host still reached the forge"

  # github.com keeps its previous shape: the same URL records and merges with no
  # host exported, so every call addresses github.com exactly as before.
  dir=$(make_case github-dotcom-unchanged)
  write_task_meta "$dir"
  run_check_entry "$dir" task-a https://github.com/my-org/repo/pull/37 \
    > "$dir/stdout" 2> "$dir/stderr" \
    || fail "github.com registration broke once the host list existed: $(cat "$dir/stderr")"
  grep -qxF 'pr=https://github.com/my-org/repo/pull/37' "$dir/home/state/task-a.meta" \
    || fail "github.com pr metadata changed"
  [ -s "$dir/gh.log" ] || fail "github.com registration made no forge read"
  ! grep -E '^host=.+' "$dir/gh.log" | grep -qvxF 'host=github.com' \
    || fail "github.com registration exported a host it never needed"
  pass "GitHub Enterprise hosts are accepted only when the home names them and their host reaches every forge call"
}

test_arming_baselines_an_already_degraded_change() {
  local dir state url url1 fail_env value
  dir=$(make_case degraded-baseline)
  state="$dir/home/state"
  ln -sf "$REAL_JQ" "$dir/fakebin/jq"
  url=https://gitlab.example/group/subgroup/project/-/merge_requests/7
  write_task_meta "$dir" task-a
  FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed FM_TEST_GLAB_TRAIN=car \
    run_check_entry "$dir" task-a "$url" >/dev/null 2>&1 \
    || fail "arming a GitLab watch with a failed head pipeline failed"
  [ -f "$state/task-a.pr-poll-degraded" ] || fail "arming did not baseline the already failing pipeline"
  rm -f "$state/.last-check"
  FM_TEST_WATCH_STOP_WHEN="$state/.last-check" FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed \
    run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch-1.out" 2> "$dir/watch-1.err" || true
  [ "$(grep -c 'degraded after ready' "$dir/watch-1.out")" -eq 0 ] \
    || fail "watcher woke for a pipeline that was already failing at the ready report"
  ack_watcher_cycle "$state" || fail "baseline cycle acknowledgement failed"
  rm -f "$state/.last-check"
  FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed FM_TEST_GLAB_PIPELINE_ID=942 \
    run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch-2.out" 2> "$dir/watch-2.err" || true
  [ "$(grep -c 'degraded after ready: degraded pipeline=942' "$dir/watch-2.out")" -eq 1 ] \
    || fail "watcher did not wake for a pipeline that failed after the ready report"
  pass "arming baselines an already degraded change so only a later failure wakes"

  # The baseline is read before the poll is published and under the task's
  # control lock, so a watcher read can never fall between the two.
  dir=$(make_case degraded-baseline-order)
  state="$dir/home/state"
  ln -sf "$REAL_JQ" "$dir/fakebin/jq"
  write_task_meta "$dir" task-a
  FM_TEST_GLAB_ARMING_PROBE="$state" FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed FM_TEST_GLAB_TRAIN=car \
    run_check_entry "$dir" task-a "$url" >/dev/null 2>&1 \
    || fail "arming a GitLab watch for the baseline order failed"
  [ "$(cat "$dir/glab.log.probe")" = 'published=no locked=yes' ] \
    || fail "the arming baseline was not read before publishing under the control lock: $(cat "$dir/glab.log.probe")"
  [ -f "$state/task-a.check.sh" ] || fail "arming did not publish the poll after its baseline"
  [ ! -e "$state/.control-task-a.lock" ] || fail "arming left the task's control lock held"
  fm_pr_poll_degraded_already_notified "$state" task-a gitlab gitlab.example group/subgroup/project 7 pipeline=941 \
    || fail "arming did not record the failing pipeline as its baseline"

  # Re-arming on a green change replaces the previous watch's marker.
  FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=success FM_TEST_GLAB_TRAIN=car \
    run_check_entry "$dir" task-a "$url" >/dev/null 2>&1 \
    || fail "re-arming a GitLab watch on a green change failed"
  [ ! -e "$state/task-a.pr-poll-degraded" ] || fail "re-arming on a green change kept the previous watch's marker"

  # A merge request already on its merge train at arming records that, so a
  # drop before the watcher's first poll still wakes once.
  FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=success FM_TEST_GLAB_TRAIN=car \
    run_check_entry "$dir" task-a "$url" >/dev/null 2>&1 \
    || fail "arming a GitLab watch on a merge train failed"
  fm_pr_poll_degraded_already_notified "$state" task-a gitlab gitlab.example group/subgroup/project 7 train=on \
    || fail "arming did not record a merge request already on its train"
  rm -f "$state/.last-check"
  FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed FM_TEST_GLAB_PIPELINE_ID=943 FM_TEST_GLAB_TRAIN=car \
    run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch-failed.out" 2> "$dir/watch-failed.err" || true
  [ "$(grep -c 'degraded after ready: degraded pipeline=943' "$dir/watch-failed.out")" -eq 1 ] \
    || fail "watcher did not wake for a pipeline failure while on train"
  ack_watcher_cycle "$state" || fail "pipeline-failure wake acknowledgement failed"
  rm -f "$state/.last-check"
  FM_TEST_WATCH_STOP_WHEN="$state/.last-check" FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=success FM_TEST_GLAB_TRAIN=car \
    run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch-recovered.out" 2> "$dir/watch-recovered.err" || true
  ack_watcher_cycle "$state" || fail "recovery poll cycle acknowledgement failed"
  rm -f "$state/.last-check"
  FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=success FM_TEST_GLAB_TRAIN=gone \
    run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch-1.out" 2> "$dir/watch-1.err" || true
  [ "$(grep -c 'degraded after ready: degraded train=dropped' "$dir/watch-1.out")" -eq 1 ] \
    || fail "watcher did not wake for a merge request dropped from the train it was on at arming"
  pass "arming records its baseline, including an on-train merge request, before publishing the poll"

  # A stalled baseline read fails registration and leaves no lock or poll.
  dir=$(make_case degraded-baseline-timeout)
  state="$dir/home/state"
  ln -sf "$REAL_JQ" "$dir/fakebin/jq"
  write_task_meta "$dir" task-a
  if FM_CHECK_TIMEOUT=1 FM_TEST_GLAB_SLEEP=3 FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed \
      run_check_entry "$dir" task-a "$url" >/dev/null 2>"$dir/timeout.err"; then
    fail "arming succeeded although its baseline read timed out"
  fi
  grep -q 'baseline read.*timed out' "$dir/timeout.err" || fail "arming did not name the timed-out baseline read"
  [ ! -e "$state/.control-task-a.lock" ] || fail "a timed-out baseline read left the control lock held"
  [ ! -e "$state/task-a.check.sh" ] || fail "a timed-out baseline read published a poll"
  pass "a stalled baseline read fails arming without a lock or poll"

  # A stalled re-arm to another PR leaves the task armed on the previous one.
  dir=$(make_case degraded-rearm-timeout)
  state="$dir/home/state"
  ln -sf "$REAL_JQ" "$dir/fakebin/jq"
  write_task_meta "$dir" task-a
  url1=https://gitlab.example/group/subgroup/project/-/merge_requests/1
  FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=success run_check_entry "$dir" task-a "$url1" >/dev/null 2>&1 \
    || fail "arming the first GitLab watch failed"
  if FM_CHECK_TIMEOUT=1 FM_TEST_GLAB_SLEEP=3 FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=success \
      run_check_entry "$dir" task-a "$url" >/dev/null 2>"$dir/rearm.err"; then
    fail "re-arming succeeded although its baseline read timed out"
  fi
  grep -q "^pr=$url1\$" "$state/task-a.meta" || fail "a failed re-arm replaced the task's PR metadata"
  fm_pr_poll_artifacts_valid "$state" task-a "$POLL" \
    || fail "a failed re-arm left the previous poll no longer matching its metadata"
  [ ! -e "$state/.control-task-a.lock" ] || fail "a failed re-arm left the control lock held"
  pass "a stalled re-arm leaves the previous watch and metadata intact"

  # An unreadable forge read is an unknown baseline, not a clean one: arming
  # fails like a timeout, and a failed re-arm keeps the previous watch.
  dir=$(make_case degraded-baseline-unreadable)
  state="$dir/home/state"
  ln -sf "$REAL_JQ" "$dir/fakebin/jq"
  write_task_meta "$dir" task-a
  FM_TEST_GLAB_FAIL=1 FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=success FM_TEST_GLAB_TRAIN=car \
    run_check_entry "$dir" task-a "$url" >/dev/null 2>"$dir/unreadable.err" \
    || fail "arming failed although the unreadable baseline should be unknown"
  [ ! -e "$state/.control-task-a.lock" ] || fail "an unreadable baseline read left the control lock held"
  [ -e "$state/task-a.check.sh" ] || fail "an unreadable baseline read did not publish a poll"
  for fail_env in FM_TEST_GLAB_API_FAIL FM_TEST_GLAB_TRAIN; do
    rm -f "$state/task-a.check.sh" "$state/task-a.pr-poll-degraded"
    if [ "$fail_env" = FM_TEST_GLAB_TRAIN ]; then value=fail; else value=1; fi
    if (export "$fail_env=$value" FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=success
      [ "$fail_env" = FM_TEST_GLAB_TRAIN ] || export FM_TEST_GLAB_TRAIN=car
      run_check_entry "$dir" task-a "$url" >/dev/null 2>"$dir/unreadable.err"); then
      fail "arming accepted an unknown merge-train baseline ($fail_env)"
    fi
    [ ! -f "$state/task-a.check.sh" ] || fail "an unknown train baseline published a poll ($fail_env)"
  done
  rm -f "$state/task-a.check.sh"
  FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=success FM_TEST_GLAB_TRAIN=car \
    run_check_entry "$dir" task-a "$url" >/dev/null 2>&1 \
    || fail "arming an on-train merge request failed"
  [ -f "$state/task-a.pr-poll-train" ] || fail "arming did not persist the train baseline"
  if FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=success FM_TEST_GLAB_TRAIN=fail \
    run_check_entry "$dir" task-a "$url" >/dev/null 2>&1; then
    fail "re-arming accepted an unreadable merge-train baseline"
  fi
  grep -q '^train=on$' "$state/task-a.pr-poll-train" \
    || fail "an unreadable train re-arm cleared the previous train baseline"
  rm -f "$state/task-a.check.sh"
  FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=success run_check_entry "$dir" task-a "$url1" >/dev/null 2>&1 \
    || fail "arming the first GitLab watch for the unreadable case failed"
  FM_TEST_GLAB_FAIL=1 run_check_entry "$dir" task-a "$url" >/dev/null 2>&1 \
    || fail "re-arming failed although an unreadable baseline should be unknown"
  grep -q "^pr=$url\$" "$state/task-a.meta" || fail "an unreadable re-arm did not publish the new PR metadata"
  fm_pr_poll_artifacts_valid "$state" task-a "$POLL" \
    || fail "an unreadable re-arm left the new poll mismatched with its metadata"
  dir=$(make_case degraded-baseline-unreadable-gh)
  state="$dir/home/state"
  ln -sf "$REAL_JQ" "$dir/fakebin/jq"
  write_task_meta "$dir" task-a
  FM_TEST_GH_FAIL=1 run_check_entry "$dir" task-a https://github.com/o/r/pull/9 >/dev/null 2>"$dir/unreadable.err" \
    || fail "arming failed although an unreadable baseline should be unknown"
  [ -e "$state/task-a.check.sh" ] || fail "an unreadable GitHub baseline read did not publish a poll"
  pass "an unreadable baseline read permits arming with an unknown baseline"

  # The merge-time re-record makes no forge read of its own, so an unreadable
  # forge cannot fail it before the merge's own live reads, and the watch's
  # marker for that same PR stays exactly as the watcher left it.
  dir=$(make_case degraded-baseline-merge-record)
  state="$dir/home/state"
  ln -sf "$REAL_JQ" "$dir/fakebin/jq"
  write_task_meta "$dir" task-a
  FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed FM_TEST_GLAB_TRAIN=car \
    run_check_entry "$dir" task-a "$url" >/dev/null 2>&1 \
    || fail "arming a GitLab watch with a failed head pipeline failed before the merge-time re-record"
  "$REAL_CP" "$state/task-a.pr-poll-degraded" "$dir/marker.before"
  : > "$dir/glab.log"
  FM_PR_CHECK_MERGE=1 FM_TEST_GLAB_FAIL=1 run_check_entry "$dir" task-a "$url" >/dev/null 2>"$dir/merge-record.err" \
    || fail "the merge-time re-record failed on an unreadable forge: $(cat "$dir/merge-record.err")"
  [ ! -s "$dir/glab.log" ] || fail "the merge-time re-record read the forge: $(cat "$dir/glab.log")"
  cmp -s "$dir/marker.before" "$state/task-a.pr-poll-degraded" \
    || fail "the merge-time re-record changed the watch's degraded marker"
  fm_pr_poll_artifacts_valid "$state" task-a "$POLL" || fail "the merge-time re-record did not republish a valid poll"
  pass "the merge-time re-record skips the baseline read and keeps the watch's marker"
}

# The Gerrit watch must follow a change exactly as the GitHub watch follows a
# pull request, on any server, and must never turn an unreadable or merely
# submittable change into a merge. Its evidence against a real change is in
# docs/gerrit-change-watch.md; this exercises the same paths hermetically.
test_gerrit_merge_watch() {
  local dir state out rc url value notool tool
  dir=$(make_case gerrit-merge-watch)
  state="$dir/home/state"
  url=https://gerrit.example/c/group/apps/console/+/4201
  # The Gerrit branch reads its status with the real jq, and BASE_PATH is
  # deliberately restricted, so this exposes jq explicitly rather than depending
  # on the host keeping it in one of those four directories.
  ln -sf "$REAL_JQ" "$dir/fakebin/jq"

  write_poll_meta "$state" task-a "$url"
  fm_pr_poll_prepare "$state" task-a gerrit "$url" gerrit.example group/apps/console 4201 "$POLL" \
    || fail "could not prepare a Gerrit poll"
  fm_pr_poll_publish_prepared || fail "could not publish a Gerrit poll"
  fm_pr_poll_artifacts_valid "$state" task-a "$POLL" \
    || fail "published Gerrit poll provenance or metadata binding was invalid"
  [ "$(cat "$state/task-a.pr-poll")" = "gerrit
$url
gerrit.example
group/apps/console
4201" ] || fail "published Gerrit sidecar bytes were not exact"

  # Only an exact MERGED status wakes firstmate. Every other reading, including
  # an abandoned change, a lowercase spelling, and a changed format, stays
  # silent rather than reporting a merge.
  for value in NEW ABANDONED merged Merged MERGED_LATER '' not-a-status; do
    out=$(FM_TEST_GERRIT_STATUS="$value" run_poll "$dir")
    [ -z "$out" ] || fail "Gerrit poll emitted for status '$value'"
  done

  # Readiness is not merge. A change that is fully submittable - nothing in its
  # blocked_on list, submit OK, submittable true - is exactly what an approved
  # but unsubmitted change looks like, and a merged change reports the same
  # three fields. Only the status separates them, so only the status is read.
  out=$(FM_TEST_GERRIT_STATUS=NEW FM_TEST_GERRIT_SUBMIT=OK \
    FM_TEST_GERRIT_SUBMITTABLE=true FM_TEST_GERRIT_BLOCKED_ON='' run_poll "$dir")
  [ -z "$out" ] || fail "Gerrit poll read a submittable open change as merged"

  out=$(FM_TEST_GERRIT_STATUS=MERGED FM_TEST_GERRIT_SUBMIT=OK \
    FM_TEST_GERRIT_SUBMITTABLE=true FM_TEST_GERRIT_BLOCKED_ON='' run_poll "$dir")
  [ "$out" = merged ] || fail "Gerrit poll did not emit exactly one merged line"

  out=$(FM_TEST_GERRIT_FAIL=1 FM_TEST_GERRIT_STATUS=MERGED run_poll "$dir")
  [ -z "$out" ] || fail "Gerrit poll emitted after a gerrit-axi failure"
  out=$(FM_TEST_GERRIT_RAW='not json at all' run_poll "$dir")
  [ -z "$out" ] || fail "Gerrit poll emitted for unparseable output"
  out=$(FM_TEST_GERRIT_RAW='{"ok":false,"error":"unauthenticated"}' run_poll "$dir")
  [ -z "$out" ] || fail "Gerrit poll emitted for a typed error record"
  out=$(FM_TEST_GERRIT_RAW='{"ok":true,"changes":[]}' run_poll "$dir")
  [ -z "$out" ] || fail "Gerrit poll emitted for a record naming no change"

  # A record for some other change can never wake this task's poll, however the
  # server came to return it. The change number is what names the change, and
  # --host is what pins the server.
  out=$(FM_TEST_GERRIT_STATUS=MERGED FM_TEST_GERRIT_CHANGE=4202 run_poll "$dir")
  [ -z "$out" ] || fail "Gerrit poll emitted for another change's record"
  out=$(FM_TEST_GERRIT_RAW='{"ok":true,"op":"show","changes":[{"change":4202,"status":"MERGED","url":null}]}' \
    run_poll "$dir")
  [ -z "$out" ] || fail "Gerrit poll emitted for another change's url-less record"

  # Gerrit composes a change's url field from gerrit.canonicalWebUrl and omits
  # it when that setting is unset, so a merge must still be reported when the
  # server returns the field null or does not return it at all. Comparing it
  # against the stored URL is what would leave such a watch silent forever.
  out=$(FM_TEST_GERRIT_RAW='{"ok":true,"op":"show","changes":[{"change":4201,"status":"MERGED","url":null}]}' \
    run_poll "$dir")
  [ "$out" = merged ] || fail "Gerrit poll stayed silent for a merged change with a null url"
  out=$(FM_TEST_GERRIT_RAW='{"ok":true,"op":"show","changes":[{"change":4201,"status":"MERGED"}]}' \
    run_poll "$dir")
  [ "$out" = merged ] || fail "Gerrit poll stayed silent for a merged change with no url field"
  out=$(FM_TEST_GERRIT_STATUS=MERGED \
    FM_TEST_GERRIT_URL=https://alias.example/c/group/apps/console/+/4201 run_poll "$dir")
  [ "$out" = merged ] || fail "Gerrit poll stayed silent for a merged change behind an alias host"

  # A free-text subject carrying the merged spelling and the field separators
  # cannot forge a status, because the status is read from the structured
  # record rather than off a rendered line.
  out=$(FM_TEST_GERRIT_STATUS=NEW \
    FM_TEST_GERRIT_SUBJECT='"status: MERGED,MERGED,merged"' run_poll "$dir")
  [ -z "$out" ] || fail "Gerrit poll read a merged spelling out of a change subject"

  # gerrit-axi resolves its server from the current directory's origin remote
  # first, and the watcher runs in no repository, so the host must be passed
  # explicitly or the tool answers as though the change did not exist.
  grep -qF -- "show 4201 --host gerrit.example --json" "$dir/gerrit-axi.log" \
    || fail "Gerrit poll did not address gerrit-axi by change number and explicit host"
  ! grep -qF -- "$url" "$dir/gerrit-axi.log" \
    || fail "Gerrit poll passed a change URL to gerrit-axi"

  # An absent CLI must produce no wake rather than a false merge, for either
  # tool the Gerrit branch needs. The whole search path is mirrored without it,
  # because a real one anywhere on PATH would make this prove nothing.
  for tool in gerrit-axi jq; do
    notool=$(fm_test_base_path_sans "$dir/fakebin:$BASE_PATH" "$tool") \
      || fail "could not build the $tool-free search path"
    ! PATH="$notool" command -v "$tool" >/dev/null 2>&1 \
      || fail "the $tool-free search path still resolved $tool"
    out=$(FM_TEST_GERRIT_STATUS=MERGED FM_TEST_GERRIT_AXI_LOG="$dir/gerrit-axi.log" \
      PATH="$notool" bash "$state/task-a.check.sh")
    [ -z "$out" ] || fail "Gerrit poll emitted with $tool absent from PATH"

    # Arming is where a missing CLI can still be reported, so it refuses there.
    write_task_meta "$dir" "task-no-$tool"
    set +e
    out=$(FM_ROOT_OVERRIDE="$dir/root" FM_HOME="$dir/home" \
      FM_TEST_GUARD_LOG="$dir/guard.log" PATH="$notool" \
      "$PR_CHECK" "task-no-$tool" "$url" 2>&1)
    rc=$?
    set -e
    [ "$rc" -ne 0 ] || fail "arming a Gerrit watch succeeded with $tool absent"
    case "$out" in
      *"requires $tool on PATH"*) ;;
      *) fail "arming a Gerrit watch with $tool absent did not report the missing CLI" ;;
    esac
    [ ! -e "$state/task-no-$tool.check.sh" ] || fail "refused Gerrit arming left a poll armed"
  done

  # A doctored sidecar cannot redirect the poll: the stored parts must rebuild
  # the stored URL exactly.
  printf '%s\n%s\n%s\n%s\n%s\n' gerrit "$url" elsewhere.example group/apps/console 4201 \
    > "$state/task-a.pr-poll"
  out=$(FM_TEST_GERRIT_STATUS=MERGED run_poll "$dir")
  [ -z "$out" ] || fail "Gerrit poll emitted for a sidecar whose host was swapped"
  printf '%s\n%s\n%s\n%s\n%s\n' gerrit "$url" gerrit.example group/apps/other 4201 \
    > "$state/task-a.pr-poll"
  out=$(FM_TEST_GERRIT_STATUS=MERGED run_poll "$dir")
  [ -z "$out" ] || fail "Gerrit poll emitted for a sidecar whose project was swapped"
  printf '%s\n%s\n%s\n%s\n%s\n' gerrit "$url" gerrit.example group/apps/console 4202 \
    > "$state/task-a.pr-poll"
  out=$(FM_TEST_GERRIT_STATUS=MERGED run_poll "$dir")
  [ -z "$out" ] || fail "Gerrit poll emitted for a sidecar whose change number was swapped"

  pass "the Gerrit watch wakes only on an explicit merged status and never on submittability"
}

# Arming a Gerrit watch records the canonical change identity and no pr_head.
# A Gerrit revision names one patch set, and bin/fm-review-diff.sh has no Gerrit
# path to resolve a current head with, so a recorded revision would quietly
# become the reviewed content after the next amend.
test_gerrit_arming_records_no_patch_set_revision() {
  local dir state rc out
  dir=$(make_case gerrit-arming)
  state="$dir/home/state"
  ln -sf "$REAL_JQ" "$dir/fakebin/jq"

  write_task_meta "$dir" task-rev
  FM_TEST_GERRIT_REVISION=$(git -C "$dir/wt" rev-parse HEAD) run_check_entry "$dir" task-rev \
    https://gerrit.example/c/group/apps/console/+/4201 >/dev/null \
    || fail "arming a Gerrit watch failed"
  grep -qxF 'pr=https://gerrit.example/c/group/apps/console/+/4201' "$state/task-rev.meta" \
    || fail "arming did not record the canonical Gerrit change URL"
  grep -q '^pr_head=' "$state/task-rev.meta" \
    && fail "arming recorded a Gerrit patch set revision as pr_head"
  [ -e "$state/task-rev.check.sh" ] || fail "arming a Gerrit watch left no poll armed"

  # Submitting a Gerrit change is refused outright, before anything is read or
  # recorded, rather than left as a silently absent provider branch.
  set +e
  out=$(run_merge_entry "$dir" task-rev \
    https://gerrit.example/c/group/apps/console/+/4201 2>&1)
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "the merge path accepted a Gerrit change"
  case "$out" in
    *"does not submit a Gerrit change"*) ;;
    *) fail "the Gerrit merge refusal did not say firstmate does not submit" ;;
  esac
  [ ! -e "$state/task-rev.merge-authority" ] || fail "a refused Gerrit merge recorded merge authority"

  pass "Gerrit arming records no patch set revision and the merge path refuses to submit"
}

# A push to refs/for/ leaves no ref a fetch can see, so a remote-tracking ref
# that holds the worker's HEAD - the no-mistakes gate branch after a pipeline
# run - says nothing about what was published. Arming accepts the named head
# only when a live read shows the change's current patch set carrying that
# HEAD's tree - the squash is a new commit on the server's base, so the tree and
# not the commit names what was published - and refuses otherwise, before
# anything is recorded or armed. Once arming has recorded the change as pr=, a
# later done naming it is accepted from that record without a read, so a
# reviewer's rebase or new patch set on the server does not revoke it.
test_gerrit_ready_gate_reads_the_published_tree() {
  local dir state base published other out rc
  dir=$(make_case gerrit-ready-gate)
  state="$dir/home/state"
  ln -sf "$REAL_JQ" "$dir/fakebin/jq"
  base=$(git -C "$dir/wt" rev-parse HEAD)
  printf 'one\n' > "$dir/wt/a"
  git -C "$dir/wt" add a
  git -C "$dir/wt" commit -q -m first
  printf 'two\n' > "$dir/wt/b"
  git -C "$dir/wt" add b
  git -C "$dir/wt" commit -q -m second
  git -C "$dir/wt" update-ref refs/remotes/no-mistakes/fm/task "$(git -C "$dir/wt" rev-parse HEAD)"
  published=$(git -C "$dir/wt" commit-tree "$(git -C "$dir/wt" rev-parse 'HEAD^{tree}')" -p "$base" -m squashed)
  other=$(git -C "$dir/wt" rev-parse HEAD~1)
  [ "$(git -C "$dir/wt" rev-parse "$published^{tree}")" != "$(git -C "$dir/wt" rev-parse "$other^{tree}")" ] \
    || fail "the fixture's two revisions carry the same tree"

  write_task_meta "$dir" task-mismatch
  set +e
  out=$(FM_TEST_GERRIT_REVISION=$other run_check_entry "$dir" task-mismatch \
    https://gerrit.example/c/group/apps/console/+/4201 2>&1)
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "arming accepted a change whose patch set is not this copy's HEAD tree"
  case "$out" in
    *"not the published content"*) ;;
    *) fail "the refusal did not say the change does not carry the named head: $out" ;;
  esac
  grep -q '^pr=' "$state/task-mismatch.meta" && fail "a refused Gerrit arming recorded pr="
  [ ! -e "$state/task-mismatch.check.sh" ] || fail "a refused Gerrit arming armed a poll"

  write_task_meta "$dir" task-unknown
  set +e
  FM_TEST_GERRIT_REVISION=0123456789abcdef0123456789abcdef01234567 run_check_entry "$dir" task-unknown \
    https://gerrit.example/c/group/apps/console/+/4201 >/dev/null 2>&1
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "arming accepted a patch set this copy has never held"

  write_task_meta "$dir" task-unread
  set +e
  FM_TEST_GERRIT_FAIL=1 run_check_entry "$dir" task-unread \
    https://gerrit.example/c/group/apps/console/+/4201 >/dev/null 2>&1
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "arming accepted a change it could not read"

  : > "$dir/gerrit-axi.log"
  write_task_meta "$dir" task-published
  FM_TEST_GERRIT_REVISION=$published run_check_entry "$dir" task-published \
    https://gerrit.example/c/group/apps/console/+/4201 >/dev/null \
    || fail "arming refused a change whose current patch set carries this copy's HEAD tree"
  grep -qF -- "show 4201 --host gerrit.example --json" "$dir/gerrit-axi.log" \
    || fail "the gate did not read the change from its own server"
  [ -e "$state/task-published.check.sh" ] || fail "an accepted Gerrit arming left no poll armed"
  grep -q '^pr_head=' "$state/task-published.meta" \
    && fail "the gate's live revision was recorded as pr_head"

  git -C "$dir/wt" update-ref -d refs/remotes/no-mistakes/fm/task
  : > "$dir/gerrit-axi.log"
  set +e
  out=$(FM_TEST_GERRIT_REVISION=0123456789abcdef0123456789abcdef01234567 \
    FM_TEST_GERRIT_AXI_LOG="$dir/gerrit-axi.log" PATH="$dir/fakebin:$BASE_PATH" \
    bash -c '. "$1/bin/fm-timeout-lib.sh"; . "$1/bin/fm-dod-lib.sh"
      fm_dod_accept_ship_done ship no-mistakes "$2" "$3" "$4" "$5" task-published "$6"' \
    _ "$ROOT" "$dir/wt" "$dir/project" \
    "done: PR https://gerrit.example/c/group/apps/console/+/4201 published for review" \
    "$state" "$state/task-published.meta" 2>&1)
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "a server-side rebase after arming revoked the recorded change's done: $out"
  [ ! -s "$dir/gerrit-axi.log" ] || fail "a done naming the recorded change read the server again"
  pass "Gerrit arming accepts a published HEAD only by the change's current patch set tree"
}

# On a Gerrit project the pipeline's push is skipped, so a fix round's commits
# stay in its local gate until the worker recovers custody. A worker that
# publishes before recovering has an unfixed HEAD and an unfixed patch set that
# agree, so the published-tree check alone accepts it. A no-mistakes ready
# report on a Gerrit change must therefore also show the copy holds the run's
# result: refused while the run still holds the branch, when HEAD's tree is not
# the pipeline head's, or when the run cannot be read; accepted once recovered,
# even after the publish's Change-Id stamp rewrote the branch's messages.
test_gerrit_nm_ready_gate_requires_recovered_custody() {
  local dir state base unfixed fixed stamped squash elsewhere out rc url line
  dir=$(make_case gerrit-custody-gate)
  state="$dir/home/state"
  ln -sf "$REAL_JQ" "$dir/fakebin/jq"
  url=https://gerrit.example/c/group/apps/console/+/4201
  line="done: PR $url published for review"
  base=$(git -C "$dir/wt" rev-parse HEAD)
  printf 'flawed\n' > "$dir/wt/doc"
  git -C "$dir/wt" add doc
  git -C "$dir/wt" commit -q -m "Document the value"
  unfixed=$(git -C "$dir/wt" rev-parse HEAD)
  # The pipeline's fix commit exists only in its gate: build it in another repo,
  # so this copy does not hold its object, exactly as before recovery.
  elsewhere="$dir/gate-only"
  git clone -q "$dir/wt" "$elsewhere"
  printf 'fixed\n' > "$elsewhere/doc"
  git -C "$elsewhere" commit -q -am "no-mistakes(review): Correct the documented value"
  fixed=$(git -C "$elsewhere" rev-parse HEAD)
  git -C "$dir/wt" cat-file -e "$fixed" 2>/dev/null && fail "the fixture copy already holds the pipeline's fix"

  # Case A from the live test: the server holds the unfixed patch set, which
  # matches the unrecovered HEAD, and the run reports custody unreturned.
  write_task_meta "$dir" task-unrecovered
  set +e
  out=$(FM_TEST_GERRIT_REVISION=$unfixed FM_TEST_NM_PIPELINE_HEAD=$fixed \
    FM_TEST_NM_NEXT_ACTION=recover_custody run_check_entry "$dir" task-unrecovered "$url" 2>&1)
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "arming accepted a publish of the head before the pipeline's fixes were recovered"
  case "$out" in
    *"still holds this copy's branch"*) ;;
    *) fail "the refusal did not say the run still holds the branch: $out" ;;
  esac
  grep -q '^pr=' "$state/task-unrecovered.meta" && fail "a refused unrecovered publish recorded pr="
  [ ! -e "$state/task-unrecovered.check.sh" ] || fail "a refused unrecovered publish armed a poll"

  # The same state with no next action reported still refuses on the trees.
  set +e
  out=$(FM_TEST_GERRIT_REVISION=$unfixed FM_TEST_NM_PIPELINE_HEAD=$fixed run_check_entry "$dir" task-unrecovered "$url" 2>&1)
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "arming accepted a copy whose HEAD is not the run's result"
  case "$out" in
    *"does not carry the no-mistakes run's result"*) ;;
    *) fail "the refusal did not say the copy lacks the run's result: $out" ;;
  esac

  set +e
  FM_TEST_GERRIT_REVISION=$unfixed FM_TEST_NM_NEXT_ACTION=continue_active_run \
    run_check_entry "$dir" task-unrecovered "$url" >/dev/null 2>&1
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "arming accepted a publish while the run is still active"

  set +e
  out=$(FM_TEST_GERRIT_REVISION=$unfixed FM_TEST_NM_FAIL=1 run_check_entry "$dir" task-unrecovered "$url" 2>&1)
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "arming accepted a publish whose no-mistakes run could not be read"
  case "$out" in
    *"could not be read"*) ;;
    *) fail "the refusal did not say the run could not be read: $out" ;;
  esac

  # A failed run whose own head was published has nothing to recover, so the
  # trees agree; its outcome alone refuses it, as does a missing outcome.
  set +e
  out=$(FM_TEST_GERRIT_REVISION=$unfixed FM_TEST_NM_OUTCOME=failed run_check_entry "$dir" task-unrecovered "$url" 2>&1)
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "arming accepted a publish of a failed no-mistakes run"
  case "$out" in
    *"has outcome failed, not a pass"*) ;;
    *) fail "the refusal did not name the run's failed outcome: $out" ;;
  esac
  grep -q '^pr=' "$state/task-unrecovered.meta" && fail "a refused failed-run publish recorded pr="
  set +e
  FM_TEST_GERRIT_REVISION=$unfixed FM_TEST_NM_OUTCOME='' run_check_entry "$dir" task-unrecovered "$url" >/dev/null 2>&1
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "arming accepted a publish of a run with no outcome"

  # A published-for-review done whose URL is not a canonical Gerrit change is
  # refused, even though a gate push left HEAD on a remote-tracking ref.
  git -C "$dir/wt" update-ref refs/remotes/no-mistakes/fm/task "$unfixed"
  set +e
  out=$(FM_TEST_GERRIT_REVISION=$unfixed PATH="$dir/fakebin:$BASE_PATH" \
    bash -c '. "$1/bin/fm-timeout-lib.sh"; . "$1/bin/fm-dod-lib.sh"
      fm_dod_accept_ship_done ship no-mistakes "$2" "$3" "$4"' \
    _ "$ROOT" "$dir/wt" "$dir/project" \
    "done: PR https://gerrit.example/r/c/group/apps/console/+/4201/1 published for review" 2>&1)
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "the done gate accepted a published-for-review report naming no Gerrit change"
  case "$out" in
    *"canonical https://<host>/c/<project>/+/<number> form"*) ;;
    *) fail "the refusal did not name the canonical Gerrit change form: $out" ;;
  esac
  git -C "$dir/wt" update-ref -d refs/remotes/no-mistakes/fm/task

  # Recovery fast-forwards the copy to the fix; the publish then stamps a
  # Change-Id, rewriting the message but not the tree, and pushes one squash.
  git -C "$dir/wt" fetch -q "$elsewhere" "$fixed"
  git -C "$dir/wt" merge -q --ff-only "$fixed"
  stamped=$(git -C "$dir/wt" commit-tree "$(git -C "$dir/wt" rev-parse 'HEAD^{tree}')" -p "$unfixed" \
    -m "no-mistakes(review): Correct the documented value" -m "Change-Id: I0123456789abcdef0123456789abcdef01234567")
  git -C "$dir/wt" reset -q --hard "$stamped"
  squash=$(git -C "$dir/wt" commit-tree "$(git -C "$dir/wt" rev-parse 'HEAD^{tree}')" -p "$base" -m squashed)
  [ "$stamped" != "$fixed" ] || fail "the fixture's stamped head did not diverge from the pipeline head"

  # The done gate itself, as crew-state and the secondmate ledger call it.
  set +e
  out=$(FM_TEST_GERRIT_REVISION=$squash FM_TEST_NM_PIPELINE_HEAD=$fixed \
    FM_TEST_GERRIT_AXI_LOG="$dir/gerrit-axi.log" PATH="$dir/fakebin:$BASE_PATH" \
    bash -c '. "$1/bin/fm-timeout-lib.sh"; . "$1/bin/fm-dod-lib.sh"
      fm_dod_accept_ship_done ship no-mistakes "$2" "$3" "$4"' \
    _ "$ROOT" "$dir/wt" "$dir/project" "$line" 2>&1)
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "the done gate refused a recovered, published copy: $out"

  write_task_meta "$dir" task-recovered
  FM_TEST_GERRIT_REVISION=$squash FM_TEST_NM_PIPELINE_HEAD=$fixed run_check_entry "$dir" task-recovered "$url" >/dev/null \
    || fail "arming refused a recovered copy whose squash carries the pipeline's result"
  grep -qxF "pr=$url" "$state/task-recovered.meta" || fail "the recovered publish was not recorded"

  # A direct-PR task never runs the pipeline, so no run is asked about.
  : > "$dir/nm.log"
  write_task_meta "$dir" task-direct
  sed -i.bak 's/^mode=no-mistakes$/mode=direct-PR/' "$state/task-direct.meta" && rm -f "$state/task-direct.meta.bak"
  FM_TEST_GERRIT_REVISION=$squash FM_TEST_NM_FAIL=1 FM_TEST_NM_LOG="$dir/nm.log" \
    run_check_entry "$dir" task-direct "$url" >/dev/null \
    || fail "a direct-PR Gerrit publish was refused over a pipeline it never runs"
  [ ! -s "$dir/nm.log" ] || fail "a direct-PR Gerrit publish consulted no-mistakes"
  pass "a no-mistakes Gerrit ready report requires the pipeline's fixes recovered into the published copy"
}

# The GitLab watch must follow a merge request exactly as the GitHub watch
# follows a pull request, on any instance, and must never turn an unreadable
# merge request into a merge. Its evidence against the public fixture project
# https://gitlab.com/KarotKris/gitlab-merge-watch-fixture is in
# docs/gitlab-merge-watch.md; this exercises the same paths hermetically.
# A Forgejo pull request is followed by number through "tea api" on the one
# login registered for its host. Only a boolean merged field of true wakes the
# poll: tea api exits 0 on an HTTP error with the error body as output, so an
# error body, an unmerged record, a tea failure, and an ambiguous login all
# stay silent, and the read never depends on how many newer pull requests the
# repository has.
test_forgejo_merge_watch() {
  local dir state out url value
  dir=$(make_case forgejo-merge-watch)
  state="$dir/home/state"
  url=https://forgejo.example/o/r/pulls/7
  cat > "$dir/fakebin/tea" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_TEST_TEA_LOG"
if [ "${1:-} ${2:-}" = "login list" ]; then
  printf '[\n'
  printf '  {\n    "name": "main",\n    "url": "https://forgejo.example"\n  }'
  if [ -n "${FM_TEST_TEA_SECOND_LOGIN:-}" ]; then
    printf ',\n  {\n    "name": "other",\n    "url": "https://forgejo.example"\n  }'
  fi
  printf '\n]\n'
  exit 0
fi
[ "${1:-}" = api ] || exit 0
[ -z "${FM_TEST_TEA_FAIL:-}" ] || exit 1
case "${FM_TEST_TEA_PULL:-open}" in
  merged) printf '{"state":"closed","merged":true,"head":{"sha":"abc"}}\n' ;;
  error) printf '{"message":"The target couldn'"'"'t be found.","url":"x"}\n' ;;
  *) printf '{"state":"open","merged":false,"head":{"sha":"abc"}}\n' ;;
esac
SH
  chmod +x "$dir/fakebin/tea"
  ln -sf "$(command -v jq)" "$dir/fakebin/jq"
  : > "$dir/tea.log"

  write_poll_meta "$state" task-a "$url"
  fm_pr_poll_prepare "$state" task-a forgejo "$url" forgejo.example o/r 7 "$POLL" \
    || fail "could not prepare a Forgejo poll"
  fm_pr_poll_publish_prepared || fail "could not publish a Forgejo poll"

  for value in open error; do
    out=$(FM_TEST_TEA_LOG="$dir/tea.log" FM_TEST_TEA_PULL=$value run_poll "$dir")
    [ -z "$out" ] || fail "Forgejo poll emitted for a $value reading"
  done
  out=$(FM_TEST_TEA_LOG="$dir/tea.log" FM_TEST_TEA_PULL=merged FM_TEST_TEA_FAIL=1 run_poll "$dir")
  [ -z "$out" ] || fail "Forgejo poll emitted after a tea failure"
  out=$(FM_TEST_TEA_LOG="$dir/tea.log" FM_TEST_TEA_PULL=merged FM_TEST_TEA_SECOND_LOGIN=1 run_poll "$dir")
  [ -z "$out" ] || fail "Forgejo poll emitted with an ambiguous tea login"
  out=$(FM_TEST_TEA_LOG="$dir/tea.log" FM_TEST_TEA_PULL=merged run_poll "$dir")
  [ "$out" = merged ] || fail "Forgejo poll did not emit exactly one merged line"

  grep -qF -- "api --login main --repo o/r /repos/{owner}/{repo}/pulls/7" "$dir/tea.log" \
    || fail "the poll did not read the one pull request by number on the host's login"
  ! grep -qF -- "pulls list" "$dir/tea.log" \
    || fail "the poll scanned a pull request list instead of reading by number"
  pass "Forgejo poll reads one pull request by number through tea api and wakes only on merged true"
}

# The one tea login for a Forgejo host is found by parsing
# `tea login list --output json` as JSON, never by splitting each line on
# quotes. The pretty-printed fixture below is byte-for-byte what tea 0.14.0
# prints for two logins; the two compact fixtures are the same records with one
# object per line and as one line, the shapes a line-oriented split misread as
# a url equal to the login name, refusing every host. Both the sourced helper
# and the static watcher body, which keeps its own copy of the filter, must
# resolve every shape, strip scheme, port, and path from the url, and refuse
# an ambiguous host.
test_forgejo_login_list_shapes() {
  local dir state out shape url
  dir=$(make_case forgejo-login-shapes)
  state="$dir/home/state"
  cat > "$dir/tea-multiline.json" <<'JSON'
[
  {
    "name": "fixture-one",
    "url": "https://git.example.com",
    "ssh_host": "git.example.com",
    "user": "someone",
    "default": "true"
  },
  {
    "name": "fixture-two",
    "url": "http://code.internal:3000/",
    "ssh_host": "code.internal",
    "user": "other",
    "default": "false"
  }
]
JSON
  jq -c . "$dir/tea-multiline.json" > "$dir/tea-oneline.json"
  { printf '[\n'; jq -c '.[]' "$dir/tea-multiline.json" | sed '1!s/^/,/'; printf ']\n'; } \
    > "$dir/tea-perobject.json"
  [ "$(wc -l < "$dir/tea-oneline.json")" -eq 1 ] || fail "the one-line fixture is not one line"
  grep -q '^{"name":"fixture-one","url":"https://git.example.com"' "$dir/tea-perobject.json" \
    || fail "the per-object fixture does not put a whole login on one line"
  printf '[{"name":"a","url":"https://git.example.com"},{"name":"b","url":"https://git.example.com:3000/x"}]\n' \
    > "$dir/tea-ambiguous.json"
  cat > "$dir/fakebin/tea" <<'SH'
#!/usr/bin/env bash
if [ "${1:-} ${2:-}" = "login list" ]; then
  cat "$FM_TEST_TEA_LOGINS"
  exit 0
fi
[ "${1:-}" = api ] || exit 0
printf '%s\n' "$*" >> "$FM_TEST_TEA_LOG"
printf '{"state":"closed","merged":true,"head":{"sha":"abc"}}\n'
SH
  chmod +x "$dir/fakebin/tea"
  ln -sf "$(command -v jq)" "$dir/fakebin/jq"
  : > "$dir/tea.log"

  url=https://code.internal/o/r/pulls/7
  write_poll_meta "$state" task-a "$url"
  fm_pr_poll_prepare "$state" task-a forgejo "$url" code.internal o/r 7 "$POLL" \
    || fail "could not prepare a Forgejo poll"
  fm_pr_poll_publish_prepared || fail "could not publish a Forgejo poll"

  for shape in multiline oneline perobject; do
    out=$(FM_TEST_TEA_LOGINS="$dir/tea-$shape.json" PATH="$dir/fakebin:$PATH" fm_pr_forgejo_login git.example.com) \
      || fail "$shape: the login helper refused a host with exactly one login"
    [ "$out" = fixture-one ] || fail "$shape: the login helper resolved '$out' for git.example.com"
    out=$(FM_TEST_TEA_LOGINS="$dir/tea-$shape.json" PATH="$dir/fakebin:$PATH" fm_pr_forgejo_login code.internal) \
      || fail "$shape: the login helper refused a url with a port and trailing slash"
    [ "$out" = fixture-two ] || fail "$shape: the login helper resolved '$out' for code.internal"
    ! FM_TEST_TEA_LOGINS="$dir/tea-$shape.json" PATH="$dir/fakebin:$PATH" fm_pr_forgejo_login elsewhere.example >/dev/null \
      || fail "$shape: the login helper resolved a host with no registered login"
    out=$(FM_TEST_TEA_LOGINS="$dir/tea-$shape.json" FM_TEST_TEA_LOG="$dir/tea.log" run_poll "$dir")
    [ "$out" = merged ] || fail "$shape: the static poll did not resolve the login and report the merge"
    grep -qF -- "api --login fixture-two --repo o/r" "$dir/tea.log" \
      || fail "$shape: the static poll did not read through the host's login"
    : > "$dir/tea.log"
  done
  ! FM_TEST_TEA_LOGINS="$dir/tea-ambiguous.json" PATH="$dir/fakebin:$PATH" fm_pr_forgejo_login git.example.com >/dev/null \
    || fail "the login helper picked one of two logins for the same host"
  out=$(FM_TEST_TEA_LOGINS="$dir/tea-ambiguous.json" FM_TEST_TEA_LOG="$dir/tea.log" run_poll "$dir")
  [ -z "$out" ] || fail "the static poll read through an ambiguous login"
  pass "Forgejo login match parses tea's JSON in every line shape, in the helper and the static poll"
}

test_gitlab_merge_watch() {
  local dir state out rc url value noglab nojq noperl wide train started elapsed poll_pid waited hung
  dir=$(make_case gitlab-merge-watch)
  state="$dir/home/state"
  # The poll reads the merge request as JSON, so the fixture's search path
  # carries the real jq the way arming requires it.
  ln -sf "$REAL_JQ" "$dir/fakebin/jq"
  url=https://gitlab.example/group/subgroup/project/-/merge_requests/7

  write_poll_meta "$state" task-a "$url"
  fm_pr_poll_prepare "$state" task-a gitlab "$url" gitlab.example group/subgroup/project 7 "$POLL" \
    || fail "could not prepare a GitLab poll"
  fm_pr_poll_publish_prepared || fail "could not publish a GitLab poll"
  fm_pr_poll_artifacts_valid "$state" task-a "$POLL" \
    || fail "published GitLab poll provenance or metadata binding was invalid"
  [ "$(cat "$state/task-a.pr-poll")" = "gitlab
$url
gitlab.example
group/subgroup/project
7" ] || fail "published GitLab sidecar bytes were not exact"

  # Only an exact merged state wakes firstmate. Every other reading, including
  # an unreadable merge request and a changed output format, stays silent.
  for value in opened closed locked '' not-a-state MERGED merged-but-not; do
    out=$(FM_TEST_GLAB_STATE="$value" run_poll "$dir")
    [ -z "$out" ] || fail "GitLab poll emitted for a non-merged state"
  done
  out=$(FM_TEST_GLAB_STATE=merged run_poll "$dir")
  [ "$out" = merged ] || fail "GitLab poll did not emit exactly one merged line"
  out=$(FM_TEST_GLAB_FAIL=1 run_poll "$dir")
  [ -z "$out" ] || fail "GitLab poll emitted after a glab failure"

  # A still-open merge request whose head pipeline failed is the readable
  # trace of a merge train dropping it, and emits exactly one degraded line
  # naming the pipeline and its URL. A green or pending head pipeline, a
  # closed merge request, and a pipeline without a readable id all stay
  # silent.
  out=$(FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed run_poll "$dir")
  [ "$out" = 'degraded pipeline=941 url=https://gitlab.example/group/subgroup/project/-/pipelines/941' ] || fail "GitLab poll did not emit exactly one degraded line for a failed head pipeline: $out"
  out=$(FM_TEST_GLAB_STATE=locked FM_TEST_GLAB_PIPELINE=failed run_poll "$dir")
  [ "$out" = 'degraded pipeline=941 url=https://gitlab.example/group/subgroup/project/-/pipelines/941' ] || fail "GitLab poll did not treat a locked merge request as still open"

  # The degraded line names the failed jobs with their forge failure reasons,
  # following a failed bridge into its child pipeline, and a failed detail
  # fetch only shortens the line.
  out=$(FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed \
    FM_TEST_GLAB_JOBS='[{"name":"ruby","status":"failed","failure_reason":"script_failure"},{"name":"lint","status":"success"}]' \
    run_poll "$dir")
  [ "$out" = 'degraded pipeline=941 url=https://gitlab.example/group/subgroup/project/-/pipelines/941 jobs=ruby:script_failure' ] \
    || fail "GitLab poll did not name the failed job and its reason: $out"
  out=$(FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed \
    FM_TEST_GLAB_JOBS='[{"name":"ruby","status":"failed","failure_reason":"script_failure"}]' \
    FM_TEST_GLAB_BRIDGES='[{"name":"child","status":"failed","downstream_pipeline":{"id":77}}]' \
    FM_TEST_GLAB_CHILD_JOBS='[{"name":"e2e test","status":"failed","failure_reason":"script_failure"}]' \
    run_poll "$dir")
  [ "$out" = 'degraded pipeline=941 url=https://gitlab.example/group/subgroup/project/-/pipelines/941 jobs=ruby:script_failure,e2e test:script_failure' ] \
    || fail "GitLab poll did not follow a failed bridge into its child pipeline: $out"
  out=$(FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed FM_TEST_GLAB_CHILD_PROJECT=555 \
    FM_TEST_GLAB_JOBS='[{"name":"ruby","status":"failed","failure_reason":"script_failure"}]' \
    FM_TEST_GLAB_BRIDGES='[{"name":"child","status":"failed","downstream_pipeline":{"id":77,"project_id":555}}]' \
    FM_TEST_GLAB_CHILD_JOBS='[{"name":"e2e test","status":"failed","failure_reason":"script_failure"}]' \
    run_poll "$dir")
  [ "$out" = 'degraded pipeline=941 url=https://gitlab.example/group/subgroup/project/-/pipelines/941 jobs=ruby:script_failure,e2e test:script_failure' ] \
    || fail "GitLab poll did not read a cross-project child pipeline through its own project: $out"
  out=$(FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed \
    FM_TEST_GLAB_JOBS='[{"name":"ruby","status":"failed","failure_reason":"script_failure\nnewline"}]' \
    run_poll "$dir")
  [ "$out" = 'degraded pipeline=941 url=https://gitlab.example/group/subgroup/project/-/pipelines/941 jobs=ruby:script_failure newline' ] \
    || fail "GitLab poll did not flatten a newline inside a job name: $out"
  # A wide failed pipeline graph spends a bounded detail budget and still
  # emits the known failure with the detail read so far.
  wide='[{"name":"c1","status":"failed","downstream_pipeline":{"id":101}},{"name":"c2","status":"failed","downstream_pipeline":{"id":102}},{"name":"c3","status":"failed","downstream_pipeline":{"id":103}},{"name":"c4","status":"failed","downstream_pipeline":{"id":104}},{"name":"c5","status":"failed","downstream_pipeline":{"id":105}},{"name":"c6","status":"failed","downstream_pipeline":{"id":106}},{"name":"c7","status":"failed","downstream_pipeline":{"id":107}},{"name":"c8","status":"failed","downstream_pipeline":{"id":108}}]'
  for train in '' gone; do
    : > "$dir/glab.log"
    rm -f "$dir/glab.log.train"
    out=$(FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE="$([ -n "$train" ] && echo success || echo failed)" \
      FM_TEST_GLAB_TRAIN="$train" FM_TEST_GLAB_BRIDGES="$wide" \
      FM_TEST_GLAB_JOBS='[{"name":"ruby","status":"failed","failure_reason":"script_failure"}]' \
      run_poll "$dir")
    case $out in
      'degraded pipeline=941 url=https://gitlab.example/group/subgroup/project/-/pipelines/941 jobs=ruby:script_failure'*) [ -z "$train" ] || fail "GitLab train drop emitted a pipeline line: $out" ;;
      "degraded train=dropped url=$url reason=mergeable pipeline_url=https://gitlab.example/group/subgroup/project/-/pipelines/941") [ -n "$train" ] || fail "GitLab failed pipeline emitted a train line: $out" ;;
      *) fail "GitLab poll lost the known failure under the detail budget (train=$train): $out" ;;
    esac
    [ "$(grep -c 'api projects/.*/pipelines/' "$dir/glab.log")" -le 8 ] \
      || fail "GitLab detail reads exceeded their budget (train=$train): $(grep -c 'api projects/.*/pipelines/' "$dir/glab.log")"
  done
  # A hung detail read is cut by its own time limit, so both paths still
  # emit the known failure well inside the watcher's 30-second check bound.
  for train in '' gone; do
    rm -f "$dir/glab.log.train"
    started=$SECONDS
    out=$(FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE="$([ -n "$train" ] && echo success || echo failed)" \
      FM_TEST_GLAB_TRAIN="$train" FM_TEST_GLAB_DETAIL_HANG=1 run_poll "$dir")
    elapsed=$((SECONDS - started))
    case $out in
      'degraded pipeline=941 url=https://gitlab.example/group/subgroup/project/-/pipelines/941') [ -z "$train" ] || fail "GitLab train drop emitted a pipeline line under a hung detail read: $out" ;;
      "degraded train=dropped url=$url reason=mergeable pipeline_url=https://gitlab.example/group/subgroup/project/-/pipelines/941") [ -n "$train" ] || fail "GitLab failed pipeline emitted a train line under a hung detail read: $out" ;;
      *) fail "GitLab poll lost the known failure under a hung detail read (train=$train): $out" ;;
    esac
    [ "$elapsed" -lt 25 ] || fail "a hung GitLab detail read held the poll ${elapsed}s (train=$train)"
  done
  # A poll stopped mid-read, as the watcher's check timeout stops it with
  # TERM to the poll's process group, takes the hung read's own process
  # group down with it rather than leaving glab running after the watcher.
  rm -f "$dir/glab.log.train" "$dir/glab.log.hangpid"
  FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed FM_TEST_GLAB_DETAIL_HANG=1 \
    FM_TEST_GH_LOG="$dir/gh.log" FM_TEST_GLAB_LOG="$dir/glab.log" FM_TEST_JQ="$REAL_JQ" \
    PATH="$dir/fakebin:$BASE_PATH" \
    perl -e 'setpgrp(0, 0) or die "setpgrp: $!"; exec @ARGV or die "exec: $!"' \
    bash "$dir/home/state/task-a.check.sh" > /dev/null 2>&1 &
  poll_pid=$!
  waited=0
  while [ ! -s "$dir/glab.log.hangpid" ] && [ "$waited" -lt 100 ]; do sleep 0.05; waited=$((waited + 1)); done
  hung=$(cat "$dir/glab.log.hangpid" 2>/dev/null)
  if [ -z "$hung" ] || ! kill -0 "$hung" 2>/dev/null; then
    fail "the hung GitLab detail read never started"
  fi
  kill -TERM -- "-$poll_pid" 2>/dev/null
  wait "$poll_pid" 2>/dev/null || true
  waited=0
  while kill -0 "$hung" 2>/dev/null && [ "$waited" -lt 40 ]; do sleep 0.05; waited=$((waited + 1)); done
  if kill -0 "$hung" 2>/dev/null; then
    kill -KILL "$hung" 2>/dev/null
    fail "a stopped GitLab poll left its hung detail read running"
  fi
  rm -f "$dir/glab.log.hangpid"
  # Without perl no detail read can be bounded, so none is made: both paths
  # emit the known failure at once, with no job names, even when every detail
  # read would hang.
  noperl=$(fm_test_base_path_sans "$dir/fakebin:$BASE_PATH" perl) \
    || fail "could not build the perl-free search path"
  ! PATH="$noperl" command -v perl >/dev/null 2>&1 \
    || fail "the perl-free search path still resolved perl"
  for train in '' gone; do
    rm -f "$dir/glab.log.train"
    : > "$dir/glab.log"
    started=$SECONDS
    out=$(FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE="$([ -n "$train" ] && echo success || echo failed)" \
      FM_TEST_GLAB_TRAIN="$train" FM_TEST_GLAB_DETAIL_HANG=1 FM_TEST_GLAB_LOG="$dir/glab.log" \
      FM_TEST_JQ="$REAL_JQ" PATH="$noperl" bash "$dir/home/state/task-a.check.sh")
    elapsed=$((SECONDS - started))
    case $out in
      'degraded pipeline=941 url=https://gitlab.example/group/subgroup/project/-/pipelines/941') [ -z "$train" ] || fail "GitLab train drop emitted a pipeline line without perl: $out" ;;
      '') [ -n "$train" ] || fail "GitLab pipeline failure was lost without perl: $out" ;;
      *) fail "GitLab poll emitted an unbounded train drop without perl (train=$train): $out" ;;
    esac
    ! grep -q 'api projects/.*/pipelines/' "$dir/glab.log" \
      || fail "GitLab poll made an unbounded detail read without perl (train=$train)"
    [ "$elapsed" -lt 10 ] || fail "GitLab poll without perl took ${elapsed}s (train=$train)"
  done
  rm -f "$dir/glab.log.train"
  out=$(FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed \
    FM_TEST_GLAB_API_FAIL=1 run_poll "$dir")
  [ "$out" = 'degraded pipeline=941 url=https://gitlab.example/group/subgroup/project/-/pipelines/941' ] \
    || fail "GitLab poll lost the degraded wake when only the detail fetch failed: $out"
  for pipeline in success running pending canceled ''; do
    out=$(FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE="$pipeline" run_poll "$dir")
    [ -z "$out" ] || fail "GitLab poll emitted for a non-failed head pipeline"
  done
  out=$(FM_TEST_GLAB_STATE=closed FM_TEST_GLAB_PIPELINE=failed run_poll "$dir")
  [ -z "$out" ] || fail "GitLab poll emitted a degraded line for a closed merge request"
  out=$(FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed FM_TEST_GLAB_PIPELINE_ID=0 run_poll "$dir")
  [ -z "$out" ] || fail "GitLab poll emitted a degraded line for a pipeline without a readable id"

  # A missing-car response is ambiguous and stays silent; only a present car
  # is sufficient evidence for ontrain.
  out=$(FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=success FM_TEST_GLAB_TRAIN=car run_poll "$dir")
  [ "$out" = ontrain ] || fail "GitLab poll did not report a merge request on its train: $out"
  out=$(FM_TEST_GLAB_STDERR_NOTICE=1 FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=success FM_TEST_GLAB_TRAIN=car run_poll "$dir")
  [ "$out" = ontrain ] || fail "a stderr notice on a good car read spoiled the on-train report: $out"
  out=$(FM_TEST_GLAB_STDERR_NOTICE=1 FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=success FM_TEST_GLAB_TRAIN=gone \
    FM_TEST_GLAB_TRAINS='[{"cars":[{"merge_request":{"iid":7}}]}]' run_poll "$dir")
  [ -z "$out" ] || fail "GitLab poll treated an ambiguous car-endpoint 404 as a train drop: $out"
  out=$(FM_TEST_GLAB_STATE=locked FM_TEST_GLAB_PIPELINE=canceled FM_TEST_GLAB_TRAIN=gone FM_TEST_GLAB_DETAIL=need_rebase \
    FM_TEST_GLAB_TRAINS='[{"cars":[{"merge_request":{"iid":7}}]}]' run_poll "$dir")
  [ -z "$out" ] || fail "GitLab poll treated an ambiguous car-endpoint 404 as a train drop: $out"
  # A train drop names only the pipeline link, so a merge request never on a
  # train costs no pipeline detail reads on each poll.
  : > "$dir/glab.log"
  out=$(FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=success FM_TEST_GLAB_TRAIN=gone \
    FM_TEST_GLAB_JOBS='[{"name":"ruby","status":"failed","failure_reason":"script_failure"}]' \
    FM_TEST_GLAB_BRIDGES='[{"name":"child","status":"failed","downstream_pipeline":{"id":77}}]' \
    FM_TEST_GLAB_CHILD_JOBS='[{"name":"e2e test","status":"failed","failure_reason":"script_failure"}]' \
    run_poll "$dir")
  [ "$out" = "degraded train=dropped url=$url reason=mergeable pipeline_url=https://gitlab.example/group/subgroup/project/-/pipelines/941" ] \
    || fail "GitLab train drop did not name only the pipeline link: $out"
  ! grep -q 'api projects/.*/pipelines/' "$dir/glab.log" \
    || fail "GitLab train drop read pipeline details: $(cat "$dir/glab.log")"
  rm -f "$dir/glab.log.train"
  out=$(FM_TEST_GLAB_STATE=merged FM_TEST_GLAB_TRAIN=gone FM_TEST_GLAB_TRAINS='[]' run_poll "$dir")
  [ "$out" = merged ] || fail "a merged MR missing from the active train list was not reported as merged: $out"
  rm -f "$dir/glab.log.train"
  : > "$dir/glab.log"
  out=$(FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_STATE_AFTER=merged FM_TEST_GLAB_TRAIN=gone run_poll "$dir")
  [ "$out" = merged ] || fail "a merge between the initial MR read and a missing train car was not reported as merged: $out"
  [ "$(grep -F -c 'api projects/group%2Fsubgroup%2Fproject/merge_requests/7' "$dir/glab.log")" -eq 1 ] \
    || fail "the missing-car path did not make exactly one bounded MR-state recheck"
  rm -f "$dir/glab.log.train"
  out=$(FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_STATE_AFTER=closed FM_TEST_GLAB_TRAIN=gone run_poll "$dir")
  [ -z "$out" ] || fail "a closed MR recheck was reported as a train drop: $out"
  rm -f "$dir/glab.log.train"
  out=$(FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_RECHECK_FAIL=1 FM_TEST_GLAB_TRAIN=gone run_poll "$dir")
  [ "$out" = "degraded train=dropped url=$url reason=mergeable pipeline_url=https://gitlab.example/group/subgroup/project/-/pipelines/941 mr_state=unconfirmed" ] \
    || fail "an unreadable MR recheck did not preserve the drop with an unconfirmed state: $out"
  rm -f "$dir/glab.log.train"
  out=$(FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_TRAIN=fail run_poll "$dir")
  [ -z "$out" ] || fail "GitLab poll emitted after a failed merge-train read"
  out=$(FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_TRAIN=neterr run_poll "$dir")
  [ -z "$out" ] || fail "GitLab poll read a transport error mentioning 404 as a train drop: $out"
  out=$(FM_TEST_GLAB_STATE=closed FM_TEST_GLAB_TRAIN=gone run_poll "$dir")
  [ -z "$out" ] || fail "GitLab poll reported a train drop for a closed merge request"
  out=$(FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed FM_TEST_GLAB_TRAIN=gone run_poll "$dir")
  case $out in
    'degraded pipeline=941 '*) ;;
    *) fail "a failed head pipeline did not take precedence over a train drop: $out" ;;
  esac

  # glab is addressed by project URL and merge request number, never by the
  # merge request URL, which the real CLI resolves through the current git
  # repository the watcher does not have.
  grep -qF -- "mr view 7 -R https://gitlab.example/group/subgroup/project" "$dir/glab.log" \
    || fail "GitLab poll did not address glab by project URL and merge request number"
  ! grep -qF -- "$url" "$dir/glab.log" \
    || fail "GitLab poll passed a merge request URL to glab"

  # An absent CLI must produce no wake rather than a false merge. The whole
  # search path is mirrored without glab, because a real glab anywhere on
  # PATH would make this prove nothing.
  noglab=$(fm_test_base_path_sans "$dir/fakebin:$BASE_PATH" glab) \
    || fail "could not build the glab-free search path"
  ! PATH="$noglab" command -v glab >/dev/null 2>&1 \
    || fail "the glab-free search path still resolved glab"
  out=$(FM_TEST_GLAB_STATE=merged FM_TEST_GH_LOG="$dir/gh.log" FM_TEST_GLAB_LOG="$dir/glab.log" \
    PATH="$noglab" \
    bash "$state/task-a.check.sh")
  [ -z "$out" ] || fail "GitLab poll emitted with glab absent from PATH"

  # A doctored sidecar cannot redirect the poll: the stored parts must rebuild
  # the stored URL exactly.
  printf '%s\n%s\n%s\n%s\n%s\n' gitlab "$url" elsewhere.example group/subgroup/project 7 \
    > "$state/task-a.pr-poll"
  out=$(FM_TEST_GLAB_STATE=merged run_poll "$dir")
  [ -z "$out" ] || fail "GitLab poll emitted for a sidecar whose host was swapped"
  printf '%s\n%s\n%s\n%s\n%s\n' gitlab "$url" gitlab.example group/subgroup/other 7 \
    > "$state/task-a.pr-poll"
  out=$(FM_TEST_GLAB_STATE=merged run_poll "$dir")
  [ -z "$out" ] || fail "GitLab poll emitted for a sidecar whose project was swapped"

  # Arming is where a missing CLI can still be reported, so it refuses there.
  write_task_meta "$dir" task-b
  set +e
  out=$(FM_ROOT_OVERRIDE="$dir/root" FM_HOME="$dir/home" \
    FM_TEST_GUARD_LOG="$dir/guard.log" PATH="$noglab" \
    "$PR_CHECK" task-b "$url" 2>&1)
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "arming a GitLab watch succeeded with glab absent"
  case "$out" in
    *"requires glab on PATH"*) ;;
    *) fail "arming a GitLab watch with glab absent did not report the missing CLI" ;;
  esac
  [ ! -e "$state/task-b.check.sh" ] || fail "refused GitLab arming left a poll armed"

  # The poll reads JSON, so arming refuses without jq the same way, naming the
  # missing tool rather than arming a watch that can only stay silent.
  nojq=$(fm_test_base_path_sans "$dir/fakebin:$BASE_PATH" jq) \
    || fail "could not build the jq-free search path"
  ! PATH="$nojq" command -v jq >/dev/null 2>&1 \
    || fail "the jq-free search path still resolved jq"
  # A poll armed before jq was required keeps its merged wake from the plain
  # state field and stays silent on everything else.
  printf '%s\n%s\n%s\n%s\n%s\n' gitlab "$url" gitlab.example group/subgroup/project 7 \
    > "$state/task-a.pr-poll"
  out=$(FM_TEST_GLAB_STATE=merged FM_TEST_GLAB_LOG="$dir/glab.log" PATH="$nojq" \
    bash "$state/task-a.check.sh")
  [ "$out" = merged ] || fail "GitLab poll lost its merged wake without jq: $out"
  out=$(FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed FM_TEST_GLAB_LOG="$dir/glab.log" PATH="$nojq" \
    bash "$state/task-a.check.sh")
  [ -z "$out" ] || fail "GitLab poll emitted a non-merged line without jq: $out"
  set +e
  out=$(FM_ROOT_OVERRIDE="$dir/root" FM_HOME="$dir/home" \
    FM_TEST_GUARD_LOG="$dir/guard.log" PATH="$nojq" \
    "$PR_CHECK" task-b "$url" 2>&1)
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "arming a GitLab watch succeeded with jq absent"
  case "$out" in
    *"requires jq on PATH"*) ;;
    *) fail "arming a GitLab watch with jq absent did not report the missing tool" ;;
  esac
  [ ! -e "$state/task-b.check.sh" ] || fail "refused GitLab arming left a poll armed"

  # The merge path addresses the forge the URL names, and never the other one.
  # The fixture's glab read fails, so the merge's JSON read cannot parse the
  # state, which must refuse rather than merge on a state it could not read.
  write_task_meta "$dir" task-c
  : > "$dir/glab.log"
  set +e
  FM_TEST_GLAB_FAIL=1 run_merge_entry "$dir" task-c "$url" >/dev/null 2> "$dir/merge-c.err"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "merge wrapper merged a GitLab merge request it could not read"
  grep -qF 'could not read the GitLab merge request state before merging' "$dir/merge-c.err" \
    || fail "merge wrapper refused for some reason other than the state it could not read"
  [ ! -s "$dir/gh-axi.log" ] || fail "merge wrapper reached the GitHub CLI for a GitLab URL"
  grep -qF "mr view 7 -R https://gitlab.example/group/subgroup/project" "$dir/glab.log" \
    || fail "merge wrapper did not read the merge request through glab at its own instance"
  ! grep -qF ' mr merge ' "$dir/glab.log" \
    || fail "merge wrapper merged despite an unreadable merge request state"

  pass "GitLab merge requests are followed on any instance and never wake falsely"
}

# A body-guard case answers the owner lookup with FM_TEST_GH_LOGIN and the body
# read with the contents of FM_TEST_GH_BODY_FILE, logging every gh call.
make_body_case() {
  local dir
  dir=$(make_case "$1")
  cat > "$dir/fakebin/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_TEST_GH_LOG"
case "${1:-} ${2:-}" in
  "api user")
    [ -n "${FM_TEST_GH_LOGIN:-}" ] || exit 1
    printf '%s\n' "$FM_TEST_GH_LOGIN"
    ;;
  "api repos/"*) [ "${3:-} ${4:-}" != "--jq .body" ] || cat "$FM_TEST_GH_BODY_FILE" ;;
esac
exit 0
SH
  chmod +x "$dir/fakebin/gh"
  write_task_meta "$dir"
  printf '%s\n' "$dir"
}

run_body_check() {  # <dir> <login> <body> [fm-pr-check args...]
  local dir=$1 login=$2
  printf '%s\n' "$3" > "$dir/body.md"
  shift 3
  FM_TEST_GH_LOGIN="$login" FM_TEST_GH_BODY_FILE="$dir/body.md" \
    run_check_entry "$dir" "$@" > "$dir/out" 2> "$dir/err"
}

assert_body_refused() {  # <dir> <expected stderr fragment> <label>
  local dir=$1
  [ ! -e "$dir/home/state/task-a.check.sh" ] || fail "$3: a refused body armed a poll"
  ! grep -q '^pr=' "$dir/home/state/task-a.meta" || fail "$3: a refused body recorded pr="
  grep -qF -- "$2" "$dir/err" || fail "$3: stderr did not name the problem: $(cat "$dir/err")"
  grep -qF 'refusing to record' "$dir/err" || fail "$3: stderr did not state the refusal"
}

assert_body_recorded() {  # <dir> <url> <label>
  grep -qxF "pr=$2" "$1/home/state/task-a.meta" || fail "$3: pr= was not recorded: $(cat "$1/err")"
  [ -f "$1/home/state/task-a.check.sh" ] || fail "$3: the poll was not armed"
}

test_foreign_pr_body_guard() {
  local url=https://github.com/o/r/pull/9 dir name body fragment
  while IFS='|' read -r name fragment body; do
    dir=$(make_body_case "body-$name")
    run_body_check "$dir" me "$(printf '%b' "$body")" task-a "$url" \
      && fail "body-$name: a foreign PR with a bad body was accepted"
    assert_body_refused "$dir" "$fragment" "body-$name"
  done <<'CASES'
intent|has an Intent section (line 3)|Summary\n\n## Intent\nold text
crlf|has an Intent section (line 1)|## Intent\r\nold text\r
home|has a local path (line 1)|Evidence in /home/someone/run.log
users|has a local path (line 2)|ok\nsee /Users/someone/x
tmp|has a local path (line 1)|wrote /tmp/out.txt
tilde|has a local path (line 1)|config at ~/.config/tool
high|has the high-risk marker (line 1)|🚨 High: needs maintainer decision
review|has an unresolved review summary (line 2)|ok\n<details><summary>⚠️ **Review** - 1 error</summary>
finding|has an unresolved review finding (line 2)|ok\n- 🚨 bin/x.sh:3 unchecked error
CASES

  dir=$(make_body_case body-several)
  run_body_check "$dir" me "$(printf '## Intent\n/tmp/x\n🚨 High\n')" task-a "$url" \
    && fail "body-several: a bad body was accepted"
  [ "$(grep -c '^error: PR body has' "$dir/err")" = 3 ] \
    || fail "body-several: expected one line per problem: $(cat "$dir/err")"
  ! grep -q 'review finding' "$dir/err" || fail "body-several: the high-risk line was also reported as a finding"

  dir=$(make_body_case body-clean)
  body=$(printf 'Fix the thing.\nUpdates from [git push no-mistakes](https://github.com/kunchenguid/no-mistakes)\nSee https://example.com/home/page and src/tmp/x.\n<!-- no-mistakes-pipeline-attestation\n🚨 High /tmp/run ## Intent\n-->\nDone <!-- /home/x --> here.\n')
  run_body_check "$dir" me "$body" task-a "$url" || fail "body-clean: a clean body was refused: $(cat "$dir/err")"
  assert_body_recorded "$dir" "$url" body-clean
  grep -qF "api repos/o/r/pulls/9 --jq .body" "$dir/gh.log" || fail "body-clean: the live body was not read with gh api"
  dir=$(make_body_case body-attested)
  body=$(printf 'Fix.\n\nUpdates from [git push no-mistakes](https://github.com/kunchenguid/no-mistakes)\n<!-- no-mistakes-pipeline-attestation abc -->\n')
  run_body_check "$dir" me "$body" task-a "$url" || fail "body-attested: an attested body with its line was refused: $(cat "$dir/err")"
  assert_body_recorded "$dir" "$url" body-attested

  dir=$(make_body_case body-attested-edited)
  run_body_check "$dir" me "$(printf 'Fix.\n<!-- no-mistakes-pipeline-attestation abc -->\n')" task-a "$url" \
    && fail "body-attested-edited: an attested body without its attribution line was accepted"
  assert_body_refused "$dir" 'lacks the line: Updates from [git push no-mistakes]' body-attested-edited
  pass "a foreign-owner PR body is refused per problem, and HTML comments are ignored"
}

test_same_owner_pr_skips_body_guard() {
  local url=https://github.com/o/r/pull/9 dir
  dir=$(make_body_case body-same-owner)
  run_body_check "$dir" O '## Intent' task-a "$url" \
    || fail "body-same-owner: a same-owner PR was refused: $(cat "$dir/err")"
  assert_body_recorded "$dir" "$url" body-same-owner
  ! grep -qF -- '--jq .body' "$dir/gh.log" || fail "body-same-owner: the body was read for a same-owner PR"
  pass "a same-owner PR is recorded without a body read"
}

test_body_guard_refuses_unknown_owner() {
  local url=https://github.com/o/r/pull/9 dir
  dir=$(make_body_case body-no-login)
  run_body_check "$dir" '' 'fine' task-a "$url" && fail "body-no-login: an unreadable gh user was accepted"
  grep -qF 'could not read the authenticated GitHub user' "$dir/err" \
    || fail "body-no-login: the missing user was not named: $(cat "$dir/err")"
  ! grep -q '^pr=' "$dir/home/state/task-a.meta" || fail "body-no-login: pr= was recorded"
  pass "the body guard refuses when the authenticated user cannot be read"
}

test_body_reviewed_override() {
  local url=https://github.com/o/r/pull/9 dir
  dir=$(make_body_case body-reviewed)
  run_body_check "$dir" me '## Intent' --body-reviewed task-a "$url" \
    || fail "body-reviewed: the override was refused: $(cat "$dir/err")"
  assert_body_recorded "$dir" "$url" body-reviewed
  grep -qF 'body-reviewed: guard skipped' "$dir/err" || fail "body-reviewed: the override was not logged"
  grep -qxF "pr_body_reviewed=$url" "$dir/home/state/task-a.meta" || fail "body-reviewed: the override was not recorded"
  run_body_check "$dir" me '## Intent' task-a "$url" \
    || fail "body-reviewed: a recorded override was not honored on re-run: $(cat "$dir/err")"
  [ "$(grep -c '^pr_body_reviewed=' "$dir/home/state/task-a.meta")" = 1 ] \
    || fail "body-reviewed: the override line was duplicated"
  run_body_check "$dir" me '## Intent' task-a https://github.com/o/r/pull/10 \
    && fail "body-reviewed: an override for one PR covered another"
  grep -qxF "pr=$url" "$dir/home/state/task-a.meta" || fail "body-reviewed: a refused PR replaced the recorded one"
  grep -qF 'has an Intent section' "$dir/err" || fail "body-reviewed: the other PR's problem was not named"
  pass "--body-reviewed records a logged override honored only for the same PR"
}

test_body_guard_caches_verified_login_and_reports_errors() {
  local dir url=https://github.com/o/r/pull/9 ghe_url=https://ghe.example.test/o/r/pull/9
  local cache ghe_cache
  dir=$(make_case body-login-cache)
  printf 'ghe.example.test\n' > "$dir/home/config/github-hosts"
  cat > "$dir/fakebin/gh" <<'SH'
#!/usr/bin/env bash
printf '%s|%s\n' "${GH_HOST:-github.com}" "$*" >> "$FM_TEST_GH_LOG"
case "${1:-} ${2:-}" in
  "auth token")
    [ -n "${FM_TEST_GH_AUTH_TOKEN:-}" ] || exit 1
    printf '%s\n' "$FM_TEST_GH_AUTH_TOKEN"
    exit 0
    ;;
  "api user")
    if [ "${FM_TEST_GH_USER_FAIL:-0}" = 1 ]; then
      printf 'HTTP/2.0 403 Forbidden\r\nX-Ratelimit-Remaining: %s\r\n' "${FM_TEST_GH_REMAINING:-0}"
      [ -z "${FM_TEST_GH_RESET:-}" ] || printf 'X-Ratelimit-Reset: %s\r\n' "$FM_TEST_GH_RESET"
      [ -z "${FM_TEST_GH_RETRY:-}" ] || printf 'Retry-After: %s\r\n' "$FM_TEST_GH_RETRY"
      printf '\r\n{"message":"API rate limit exceeded"}\n'
      printf '%s\n' "${FM_TEST_GH_ERR:-gh: API rate limit exceeded for user ID 12345. (HTTP 403)}" >&2
      exit 1
    fi
    [ -n "${FM_TEST_GH_LOGIN:-}" ] || exit 1
    printf 'HTTP/2.0 200 OK\r\nX-Ratelimit-Remaining: 4999\r\n\r\n%s\n' "$FM_TEST_GH_LOGIN"
    exit 0
    ;;
  "api repos/"*)
    [ "${3:-} ${4:-}" != "--jq .body" ] || printf '%s\n' "${FM_TEST_GH_BODY:-Clean body.}"
    exit 0
    ;;
esac
exit 0
SH
  chmod +x "$dir/fakebin/gh"
  write_task_meta "$dir"
  cache="$dir/home/state/.gh-login-github.com"
  ghe_cache="$dir/home/state/.gh-login-ghe.example.test"

  # 1. Failure prints the real GitHub error and quota reset time, refuses, and caches nothing.
  (
    unset GH_TOKEN GITHUB_TOKEN GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN
    FM_TEST_GH_AUTH_TOKEN=tok-1 FM_TEST_GH_USER_FAIL=1 FM_TEST_GH_RESET=1798003600 \
      run_check_entry "$dir" task-a "$url" > "$dir/out" 2> "$dir/err"
  ) && fail "rate-limited api user lookup must refuse"
  grep -qF 'API rate limit exceeded for user ID 12345. (HTTP 403)' "$dir/err" \
    || fail "failure did not print the real GitHub error: $(cat "$dir/err")"
  grep -qF 'quota resets at 2026-12-23T05:26:40Z (epoch 1798003600)' "$dir/err" \
    || fail "failure did not print the UTC quota reset time: $(cat "$dir/err")"
  ! grep -qF '(epoch 1798003600)2026' "$dir/err" \
    || fail "failure duplicated the UTC quota reset time: $(cat "$dir/err")"
  [ ! -e "$cache" ] || fail "failed lookup must not write a login cache"
  ! grep -q '^pr=' "$dir/home/state/task-a.meta" || fail "failed lookup recorded pr="

  # A secondary limit with quota left reports Retry-After, not the primary reset.
  (
    unset GH_TOKEN GITHUB_TOKEN GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN
    FM_TEST_GH_AUTH_TOKEN=tok-1 FM_TEST_GH_USER_FAIL=1 FM_TEST_GH_RETRY=120 \
      FM_TEST_GH_REMAINING=4900 FM_TEST_GH_RESET=1798003600 \
      FM_TEST_GH_ERR='gh: You have exceeded a secondary rate limit (HTTP 403)' \
      run_check_entry "$dir" task-a "$url" > "$dir/out" 2> "$dir/err"
  ) && fail "secondary-rate-limited lookup must refuse"
  grep -qF 'secondary rate limit' "$dir/err" || fail "secondary error missing: $(cat "$dir/err")"
  grep -qF 'retry after 120s' "$dir/err" || fail "retry-after reset hint missing: $(cat "$dir/err")"
  ! grep -qF 'quota resets at' "$dir/err" \
    || fail "unexhausted quota reported a reset time over Retry-After: $(cat "$dir/err")"

  # 2. Verified login is cached per host, mode 0600, and reused on subsequent calls.
  : > "$dir/gh.log"
  (
    unset GH_TOKEN GITHUB_TOKEN GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN
    FM_TEST_GH_AUTH_TOKEN=tok-1 FM_TEST_GH_LOGIN=me \
      run_check_entry "$dir" task-a "$url" > "$dir/out" 2> "$dir/err"
  ) || fail "first verified lookup failed: $(cat "$dir/err")"
  [ -f "$cache" ] && [ ! -L "$cache" ] || fail "verified login cache was not written"
  [ "$(file_mode "$cache")" = 600 ] || fail "login cache must be mode 600, got $(file_mode "$cache")"
  [ "$(grep -c '^github\.com|api user' "$dir/gh.log")" = 1 ] || fail "expected 1 github.com api user call"

  # Second call on github.com reuses the cached login even if live api user would fail.
  (
    unset GH_TOKEN GITHUB_TOKEN GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN
    FM_TEST_GH_AUTH_TOKEN=tok-1 FM_TEST_GH_USER_FAIL=1 \
      run_check_entry "$dir" task-a https://github.com/o/r/pull/10 > "$dir/out" 2> "$dir/err"
  ) || fail "cached github.com login was not reused: $(cat "$dir/err")"
  [ "$(grep -c '^github\.com|api user' "$dir/gh.log")" = 1 ] \
    || fail "cached github.com login should not have called api user again"

  # Separate host gets its own cache and does not reuse github.com's login.
  (
    unset GH_TOKEN GITHUB_TOKEN GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN
    FM_TEST_GH_AUTH_TOKEN=tok-ghe FM_TEST_GH_LOGIN=ghe-user \
      run_check_entry "$dir" task-a "$ghe_url" > "$dir/out" 2> "$dir/err"
  ) || fail "first GHE lookup failed: $(cat "$dir/err")"
  [ -f "$ghe_cache" ] && [ "$(file_mode "$ghe_cache")" = 600 ] || fail "GHE login cache missing or not mode 600"
  [ "$(grep -c '^ghe\.example\.test|api user' "$dir/gh.log")" = 1 ] || fail "expected 1 GHE api user call"
  (
    unset GH_TOKEN GITHUB_TOKEN GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN
    FM_TEST_GH_AUTH_TOKEN=tok-ghe FM_TEST_GH_USER_FAIL=1 \
      run_check_entry "$dir" task-a https://ghe.example.test/o/r/pull/10 > "$dir/out" 2> "$dir/err"
  ) || fail "cached GHE login was not reused: $(cat "$dir/err")"
  [ "$(grep -c '^ghe\.example\.test|api user' "$dir/gh.log")" = 1 ] || fail "GHE cache should not call api user again"

  # 3. Account switches invalidate the cache (gh auth switch, GH_TOKEN, logout).
  (
    unset GH_TOKEN GITHUB_TOKEN GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN
    FM_TEST_GH_AUTH_TOKEN=tok-2 FM_TEST_GH_LOGIN=o FM_TEST_GH_BODY='## Intent' \
      run_check_entry "$dir" task-a "$url" > "$dir/out" 2> "$dir/err"
  ) || fail "account switch to owner 'o' did not refresh cached login: $(cat "$dir/err")"
  [ "$(grep -c '^github\.com|api user' "$dir/gh.log")" = 2 ] \
    || fail "switching gh auth token must invalidate cached login"

  # GH_TOKEN overrides stored auth and invalidates the cache when changed.
  (
    unset GITHUB_TOKEN GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN
    GH_TOKEN=env-a FM_TEST_GH_LOGIN=me FM_TEST_GH_BODY='## Intent' \
      run_check_entry "$dir" task-a "$url" > "$dir/out" 2> "$dir/err"
  ) && fail "GH_TOKEN switch to foreign user 'me' should have re-run body guard and refused"
  [ "$(grep -c '^github\.com|api user' "$dir/gh.log")" = 3 ] || fail "GH_TOKEN must invalidate cached login"

  # Logout (no token, live lookup fails) must never pass on the previously cached login.
  (
    unset GH_TOKEN GITHUB_TOKEN GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN
    FM_TEST_GH_USER_FAIL=1 \
      run_check_entry "$dir" task-a "$url" > "$dir/out" 2> "$dir/err"
  ) && fail "logged-out account must not reuse previously cached login"

  # Without a token fingerprint the live login is neither cached nor reused.
  rm -f "$cache"
  (
    unset GH_TOKEN GITHUB_TOKEN GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN
    FM_TEST_GH_LOGIN=o \
      run_check_entry "$dir" task-a "$url" > "$dir/out" 2> "$dir/err"
  ) || fail "lookup without a token failed: $(cat "$dir/err")"
  [ ! -e "$cache" ] || fail "a login with no token fingerprint must not be cached"
  (
    unset GH_TOKEN GITHUB_TOKEN GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN
    FM_TEST_GH_USER_FAIL=1 \
      run_check_entry "$dir" task-a "$url" > "$dir/out" 2> "$dir/err"
  ) && fail "a login with no token fingerprint must not be reused"

  # Symlinked cache path is refused on read and never overwritten.
  rm -f "$cache"
  printf 'external\n' > "$dir/ext-cache"
  ln -s "$dir/ext-cache" "$cache"
  (
    unset GH_TOKEN GITHUB_TOKEN GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN
    FM_TEST_GH_AUTH_TOKEN=tok-3 FM_TEST_GH_LOGIN=me \
      run_check_entry "$dir" task-a "$url" > "$dir/out" 2> "$dir/err"
  ) || fail "symlinked login cache should fall back to live lookup: $(cat "$dir/err")"
  [ "$(cat "$dir/ext-cache")" = external ] || fail "symlinked login cache target was overwritten"
  pass "pr_body_guard caches verified logins per host (0600), invalidates on account change, and prints real GitHub errors with reset time"
}

test_github_enterprise_config_resolution
test_github_enterprise_hosts
test_gitlab_merge_watch
test_arming_baselines_an_already_degraded_change
test_forgejo_merge_watch
test_forgejo_login_list_shapes
test_gerrit_merge_watch
test_gerrit_arming_records_no_patch_set_revision
test_gerrit_ready_gate_reads_the_published_tree
test_gerrit_nm_ready_gate_requires_recovered_custody
test_foreign_pr_body_guard
test_same_owner_pr_skips_body_guard
test_body_guard_refuses_unknown_owner
test_body_reviewed_override
test_body_guard_caches_verified_login_and_reports_errors
