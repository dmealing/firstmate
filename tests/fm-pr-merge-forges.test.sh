#!/usr/bin/env bash
# Tests for bin/fm-pr-merge.sh: GitLab and Forgejo merge flows, mergeable retries, --allow-no-pipeline, and non-GitHub stale-base guards.
set -u

# shellcheck source=tests/pr-merge-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/pr-merge-helpers.sh"

test_gitlab_url_resolves_and_merges() {
  local case_dir rc merge_line
  case_dir=$(make_gitlab_case gitlab-merges)

  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "gitlab-merges: a well-formed merge request URL should merge, not error"
  assert_grep "pr=$MR_URL" "$case_dir/state/task-x1.meta" \
    "gitlab-merges: pr= was not recorded before merging"
  assert_grep "GITLAB_HOST=$MR_HOST mr view 7 -R $MR_PROJECT_URL -F json" "$case_dir/glab.log" \
    "gitlab-merges: the pre-merge state was not read from the project URL"
  merge_line=$(glab_merge_line "$case_dir/glab.log")
  [ "$merge_line" = "GITLAB_HOST=$MR_HOST mr merge 7 -R $MR_PROJECT_URL --sha $MR_HEAD --yes" ] \
    || fail "gitlab-merges: unexpected merge invocation: '$merge_line'"
  assert_grep "successful pipeline at head $MR_HEAD" "$case_dir/stderr" \
    "gitlab-merges: the verified head was not reported"
  [ ! -s "$case_dir/gh-axi.log" ] || fail "gitlab-merges: a merge request reached the GitHub CLI"
  pass "fm-pr-merge merges a GitLab merge request through glab instead of refusing it"
}

test_gitlab_host_comes_from_the_url() {
  local case_dir rc host path project_url url
  host=gl.self-hosted.example
  path=deep/nested/group/project
  project_url="https://$host/$path"
  url="$project_url/-/merge_requests/31"
  case_dir=$(make_gitlab_case gitlab-host-from-url)

  set +e
  run_pr_merge "$case_dir" task-x1 "$url" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "gitlab-host-from-url: a self-hosted merge request should merge"
  assert_grep "GITLAB_HOST=$host mr view 31 -R $project_url -F json" "$case_dir/glab.log" \
    "gitlab-host-from-url: the read did not use the host from the URL"
  assert_grep "GITLAB_HOST=$host mr merge 31 -R $project_url" "$case_dir/glab.log" \
    "gitlab-host-from-url: the merge did not use the host from the URL"
  assert_no_grep 'gitlab.com' "$case_dir/glab.log" \
    "gitlab-host-from-url: a host was assumed instead of taken from the URL"
  assert_no_grep '<unset>' "$case_dir/glab.log" \
    "gitlab-host-from-url: glab was left to resolve the instance from its own default"
  pass "fm-pr-merge takes the GitLab instance from the URL rather than assuming one"
}

test_gitlab_imposes_no_merge_method() {
  local case_dir rc merge_line flag
  case_dir=$(make_gitlab_case gitlab-no-method)

  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "gitlab-no-method: merge should succeed"
  merge_line=$(glab_merge_line "$case_dir/glab.log")
  for flag in --squash --rebase --merge --method; do
    case "$merge_line" in
      *"$flag"*) fail "gitlab-no-method: '$flag' was imposed on GitLab: '$merge_line'" ;;
    esac
  done
  pass "fm-pr-merge imposes no merge method on GitLab, leaving the project's own one"
}

test_gitlab_extra_args_forwarded() {
  local case_dir rc merge_line
  case_dir=$(make_gitlab_case gitlab-extra-args)

  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" -- --remove-source-branch \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "gitlab-extra-args: source-branch deletion must be refused without --attended-override"
  assert_grep 'pass --attended-override only for an explicit captain instruction' "$case_dir/stderr" \
    "gitlab-extra-args: refusal did not name --attended-override"
  [ ! -s "$case_dir/glab.log" ] || fail "gitlab-extra-args: glab ran despite the denylist"

  case_dir=$(make_gitlab_case gitlab-extra-args-attended)
  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" --attended-override -- --remove-source-branch \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 0 "$rc" "gitlab-extra-args-attended: attended override should merge"
  merge_line=$(glab_merge_line "$case_dir/glab.log")
  [ "$merge_line" = "GITLAB_HOST=$MR_HOST mr merge 7 -R $MR_PROJECT_URL --sha $MR_HEAD --yes --remove-source-branch" ] \
    || fail "gitlab-extra-args-attended: extra glab flags were not forwarded: '$merge_line'"
  pass "fm-pr-merge refuses GitLab source-branch deletion unless --attended-override is passed"
}

test_gitlab_merge_failure_propagates() {
  local case_dir rc
  case_dir=$(make_gitlab_case gitlab-merge-fails)
  : > "$case_dir/glab-merge-fails"

  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "gitlab-merge-fails: a failing glab merge should not report success"
  assert_grep "pr=$MR_URL" "$case_dir/state/task-x1.meta" \
    "gitlab-merge-fails: pr= should already be recorded even though the merge failed"
  pass "fm-pr-merge propagates a real glab merge failure without silently succeeding"
}

# Each pre-merge condition, driven one at a time, so no condition can be
# carried by another. The refusal names that condition, no merge is attempted,
# and pr= is still recorded and the poll still armed exactly as the GitHub path
# leaves them when live verification or the gh merge fails.
test_gitlab_each_condition_refuses_independently() {
  local case_dir rc name expected spec
  set -- \
    "state|state=closed|state is \"closed\", not open" \
    "detail|detail=need_rebase|detailed_merge_status is \"need_rebase\", not mergeable" \
    "conflicts|conflicts=true|has_conflicts is \"true\", not false" \
    "discussions|discussions=false|blocking_discussions_resolved is \"false\", not true" \
    "pipeline-status|pipeline_status=failed|the head pipeline status is \"failed\", not success" \
    "pipeline-sha|pipeline_sha=$MR_STALE_HEAD|the head pipeline ran at \"$MR_STALE_HEAD\", not at the current head $MR_HEAD" \
    "no-pipeline|pipeline=null|the head pipeline status is \"none\", not success"
  for spec in "$@"; do
    name=${spec%%|*}
    expected=${spec##*|}
    spec=${spec#*|}
    case_dir=$(make_gitlab_case "gitlab-refuse-$name" "${spec%%|*}")

    set +e
    run_pr_merge "$case_dir" task-x1 "$MR_URL" \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e

    expect_code 1 "$rc" "gitlab-refuse-$name: fm-pr-merge should refuse"
    assert_grep "error: refusing to merge $MR_URL" "$case_dir/stderr" \
      "gitlab-refuse-$name: refusal did not name the merge request"
    assert_grep "$expected" "$case_dir/stderr" \
      "gitlab-refuse-$name: refusal did not name the failing condition"
    [ -z "$(glab_merge_line "$case_dir/glab.log")" ] \
      || fail "gitlab-refuse-$name: a merge was attempted despite the refusal"
    assert_grep "pr=$MR_URL" "$case_dir/state/task-x1.meta" \
      "gitlab-refuse-$name: a refusal should still leave the recorded PR reference"
    assert_present "$case_dir/state/task-x1.check.sh" \
      "gitlab-refuse-$name: a refusal should still leave the merge poll armed"
  done
  pass "fm-pr-merge refuses on each GitLab pre-merge condition independently"
}

test_gitlab_reports_every_failing_condition() {
  local case_dir rc expected
  case_dir=$(make_gitlab_case gitlab-refuse-all \
    state=closed detail=conflict conflicts=true discussions=false \
    pipeline_status=failed "pipeline_sha=$MR_STALE_HEAD")

  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "gitlab-refuse-all: fm-pr-merge should refuse"
  for expected in \
    'state is "closed", not open' \
    'detailed_merge_status is "conflict", not mergeable' \
    'has_conflicts is "true", not false' \
    'blocking_discussions_resolved is "false", not true' \
    'the head pipeline status is "failed", not success' \
    "the head pipeline ran at \"$MR_STALE_HEAD\", not at the current head $MR_HEAD"
  do
    assert_grep "$expected" "$case_dir/stderr" \
      "gitlab-refuse-all: '$expected' was not reported"
  done
  pass "fm-pr-merge reports every failing GitLab condition, not only the first"
}

test_gitlab_stale_recorded_head_is_reported() {
  local case_dir rc merge_line
  case_dir=$(make_gitlab_case gitlab-stale-head)
  # The recorded head is what a rebase leaves behind. It is read before
  # fm-pr-check.sh rewrites the metadata, which drops a head it cannot resolve
  # for a GitLab task, so reading it afterwards would find nothing at all.
  printf 'pr_head=%s\n' "$MR_STALE_HEAD" >> "$case_dir/state/task-x1.meta"

  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "gitlab-stale-head: the live head satisfies every condition, so it should merge"
  assert_grep "recorded head $MR_STALE_HEAD disagrees with the live head $MR_HEAD" \
    "$case_dir/stderr" "gitlab-stale-head: the stale recorded head was trusted silently"
  merge_line=$(glab_merge_line "$case_dir/glab.log")
  case "$merge_line" in
    *"--sha $MR_HEAD"*) : ;;
    *) fail "gitlab-stale-head: the merge was not bound to the live head: '$merge_line'" ;;
  esac
  assert_no_grep "pr_head=$MR_STALE_HEAD" "$case_dir/state/task-x1.meta" \
    "gitlab-stale-head: the recording step no longer drops an unresolvable GitLab head"
  pass "fm-pr-merge reports a stale recorded head and verifies the live one"
}

test_gitlab_unreadable_state_refuses() {
  local case_dir rc name
  for name in view-fails not-an-object split-value; do
    case_dir=$(make_gitlab_case "gitlab-unreadable-$name")
    case "$name" in
      view-fails) : > "$case_dir/glab-view-fails" ;;
      not-an-object) printf '[]\n' > "$case_dir/mr.json" ;;
      # A value carrying a newline splits into a line no field name matches, so
      # it must refuse rather than be truncated into a value a check accepts.
      split-value) write_mr_json "$case_dir/mr.json" 'state=opened\nnot-a-field' ;;
    esac

    set +e
    run_pr_merge "$case_dir" task-x1 "$MR_URL" \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e

    expect_code 1 "$rc" "gitlab-unreadable-$name: fm-pr-merge should refuse"
    assert_grep 'could not read the GitLab merge request state before merging' \
      "$case_dir/stderr" "gitlab-unreadable-$name: refusal did not name the unreadable state"
    [ -z "$(glab_merge_line "$case_dir/glab.log")" ] \
      || fail "gitlab-unreadable-$name: a merge was attempted on an unreadable state"
  done
  pass "fm-pr-merge refuses an unreadable GitLab merge request state rather than merging blind"
}

test_gitlab_invalid_head_refuses() {
  local case_dir rc
  case_dir=$(make_gitlab_case gitlab-invalid-head head=not-a-sha)

  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "gitlab-invalid-head: fm-pr-merge should refuse"
  assert_grep 'could not read the GitLab merge request head commit before merging' \
    "$case_dir/stderr" "gitlab-invalid-head: refusal did not name the unreadable head"
  [ -z "$(glab_merge_line "$case_dir/glab.log")" ] \
    || fail "gitlab-invalid-head: a merge was bound to a head that is not a commit"
  pass "fm-pr-merge refuses a GitLab head commit it cannot validate"
}

test_gitlab_missing_tool_refuses_before_recording() {
  local case_dir rc tool other
  for tool in glab jq; do
    if [ "$tool" = glab ]; then other=jq; else other=glab; fi
    case_dir=$(make_gitlab_case "gitlab-no-$tool")
    mirror_path_without "$case_dir/no$tool" "$tool" "$case_dir/fakebin"
    # One tool absent, the other still answered by this case's own mock, so the
    # refusal names exactly one tool on a host that ships neither.
    PATH="$case_dir/no$tool" command -v "$other" >/dev/null 2>&1 \
      || fail "gitlab-no-$tool: the $tool-free search path lost the $other mock as well"

    set +e
    FM_HOME="${FM_TEST_HOME:-$case_dir/home}" \
    FM_ROOT_OVERRIDE="$ROOT" \
    FM_STATE_OVERRIDE="$case_dir/state" \
    FM_TEST_GH_AXI_LOG="$case_dir/gh-axi.log" \
    FM_TEST_GLAB_LOG="$case_dir/glab.log" \
    FM_TEST_GLAB_JSON="$case_dir/mr.json" \
    PATH="$case_dir/no$tool" \
      "$PR_MERGE" task-x1 "$MR_URL" > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e

    expect_code 1 "$rc" "gitlab-no-$tool: fm-pr-merge should refuse"
    assert_grep "error: merging a GitLab merge request requires $tool on PATH" \
      "$case_dir/stderr" "gitlab-no-$tool: refusal did not name the missing tool"
    assert_no_grep "pr=$MR_URL" "$case_dir/state/task-x1.meta" \
      "gitlab-no-$tool: a PR reference was recorded despite the missing tool"
    assert_absent "$case_dir/state/task-x1.check.sh" \
      "gitlab-no-$tool: a merge poll was armed despite the missing tool"
  done
  pass "fm-pr-merge refuses before recording anything when glab or jq is absent"
}

# Forgejo/Gitea resolve owner and repository without regard to case, so a digest
# that spells them differently names this PR and its flags must still pause.
test_forgejo_digest_owner_case_still_pauses() {
  local case_dir rc
  case_dir=$(make_forgejo_case forgejo-digest-owner-case)
  printf 'yolo=on\n' >> "$case_dir/state/task-x1.meta"
  write_change_digest "$case_dir" "https://$FJ_HOST/Fixture/Fixture-Repo/pulls/9" \
    '[{"rule":"Mechanics without a prompt change","reason":"engine fix"}]'
  set +e
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "forgejo-digest-owner-case: the flagged digest must pause a yolo merge"
  assert_grep 'error: merge paused for the captain' "$case_dir/stderr" \
    "forgejo-digest-owner-case: the refusal does not say why"
  [ -z "$(tea_merge_line "$case_dir/tea.log")" ] || fail "forgejo-digest-owner-case: the merge request was sent"
  pass "fm-pr-merge pauses on a flagged Forgejo digest that differs only in owner and repo case"
}

test_forgejo_url_resolves_and_merges() {
  local case_dir rc merge_line
  case_dir=$(make_forgejo_case forgejo-merges)

  set +e
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "forgejo-merges: a well-formed pull request URL should merge, not error"
  assert_grep "pr=$FJ_URL" "$case_dir/state/task-x1.meta" \
    "forgejo-merges: pr= was not recorded before merging"
  assert_grep "--login $FJ_LOGIN --repo $FJ_OWNER/$FJ_REPO /repos/{owner}/{repo}/pulls/9" "$case_dir/tea.log" \
    "forgejo-merges: the pre-merge state was not read through the resolved login and repo slug"
  merge_line=$(tea_merge_line "$case_dir/tea.log")
  case "$merge_line" in
    *"--login $FJ_LOGIN --repo $FJ_OWNER/$FJ_REPO -X POST /repos/{owner}/{repo}/pulls/9/merge -f Do=merge -f head_commit_id=$FJ_HEAD"*) : ;;
    *) fail "forgejo-merges: unexpected merge invocation: '$merge_line'" ;;
  esac
  assert_grep "successful combined status at head $FJ_HEAD" "$case_dir/stderr" \
    "forgejo-merges: the verified head was not reported"
  [ ! -s "$case_dir/gh-axi.log" ] || fail "forgejo-merges: a pull request reached the GitHub CLI"
  pass "fm-pr-merge merges a Forgejo pull request through tea api instead of refusing it"
}

test_forgejo_login_resolves_from_the_host() {
  local case_dir rc host url
  host=git.self-hosted.example
  url="https://$host/$FJ_OWNER/$FJ_REPO/pulls/12"
  case_dir=$(make_forgejo_case forgejo-login-from-host)
  write_tea_logins_json "$case_dir/tea-logins.json" \
    other "https://unrelated.example" "$FJ_LOGIN" "https://$host:3000"

  set +e
  run_pr_merge "$case_dir" task-x1 "$url" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "forgejo-login-from-host: the matching login (port stripped) should be resolved and merge"
  assert_grep "--login $FJ_LOGIN --repo $FJ_OWNER/$FJ_REPO /repos/{owner}/{repo}/pulls/12" "$case_dir/tea.log" \
    "forgejo-login-from-host: the login was not resolved from the URL's host"
  assert_no_grep 'other' "$case_dir/tea.log" \
    "forgejo-login-from-host: an unrelated login name leaked into a tea invocation"
  pass "fm-pr-merge resolves the tea login by matching the PR's host against every registered login"
}

test_forgejo_refuses_when_login_is_ambiguous() {
  local case_dir rc name
  for name in none two; do
    case_dir=$(make_forgejo_case "forgejo-login-$name")
    case "$name" in
      none) write_tea_logins_json "$case_dir/tea-logins.json" unrelated "https://elsewhere.example" ;;
      two) write_tea_logins_json "$case_dir/tea-logins.json" a "https://$FJ_HOST" b "https://$FJ_HOST" ;;
    esac

    set +e
    run_pr_merge "$case_dir" task-x1 "$FJ_URL" \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e

    expect_code 1 "$rc" "forgejo-login-$name: fm-pr-merge should refuse"
    assert_grep "requires exactly one 'tea login' registered for that host" "$case_dir/stderr" \
      "forgejo-login-$name: refusal did not name the login requirement"
    assert_no_grep "pr=$FJ_URL" "$case_dir/state/task-x1.meta" \
      "forgejo-login-$name: a PR reference was recorded despite the ambiguous login"
    [ -z "$(tea_merge_line "$case_dir/tea.log")" ] \
      || fail "forgejo-login-$name: a merge was attempted with an unresolved login"
  done
  pass "fm-pr-merge refuses when zero or more than one tea login matches the pull request's host"
}

test_forgejo_each_condition_refuses_independently() {
  local case_dir rc name expected spec
  set -- \
    "state|state=closed|state is \"closed\", not open" \
    "mergeable|mergeable=false|mergeable is \"false\", not true" \
    "draft|draft=true|the pull request is a draft"
  for spec in "$@"; do
    name=${spec%%|*}
    expected=${spec##*|}
    spec=${spec#*|}
    case_dir=$(make_forgejo_case "forgejo-refuse-$name" "${spec%%|*}")

    set +e
    FM_PR_FORGEJO_MERGEABLE_RETRY_DELAY=0 \
      run_pr_merge "$case_dir" task-x1 "$FJ_URL" \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e

    expect_code 1 "$rc" "forgejo-refuse-$name: fm-pr-merge should refuse"
    assert_grep "error: refusing to merge $FJ_URL" "$case_dir/stderr" \
      "forgejo-refuse-$name: refusal did not name the pull request"
    assert_grep "$expected" "$case_dir/stderr" \
      "forgejo-refuse-$name: refusal did not name the failing condition"
    [ -z "$(tea_merge_line "$case_dir/tea.log")" ] \
      || fail "forgejo-refuse-$name: a merge was attempted despite the refusal"
    assert_grep "pr=$FJ_URL" "$case_dir/state/task-x1.meta" \
      "forgejo-refuse-$name: a refusal should still leave the recorded PR reference"
    assert_present "$case_dir/state/task-x1.check.sh" \
      "forgejo-refuse-$name: a refusal should still leave the merge poll armed"
  done
  pass "fm-pr-merge refuses on each Forgejo pre-merge condition independently"
}

test_forgejo_unconfigured_ci_refuses_as_none() {
  local case_dir rc
  case_dir=$(make_forgejo_case forgejo-ci-none)
  write_forgejo_status_json "$case_dir/tea-status.json" total_count=0

  set +e
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "forgejo-ci-none: an open, mergeable PR with no configured CI should still refuse"
  assert_grep 'the combined commit status is "none", not success' "$case_dir/stderr" \
    "forgejo-ci-none: an absent combined status was not reported as none"
  [ -z "$(tea_merge_line "$case_dir/tea.log")" ] \
    || fail "forgejo-ci-none: a merge was attempted with no configured CI"
  pass "fm-pr-merge treats an unconfigured Forgejo combined status as none, refusing rather than skipping the check"
}

# The combined status endpoint computes its state from one page of contexts,
# so a failing context on a later page must still refuse the merge, and a
# head whose every page is green must still merge.
test_forgejo_combined_status_reads_every_page() {
  local case_dir rc
  case_dir=$(make_forgejo_case forgejo-status-page2-red)
  write_forgejo_status_json "$case_dir/tea-status-page2.json" state=failure

  set +e
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "forgejo-status-page2-red: a failing context on page 2 should refuse"
  assert_grep 'the combined commit status is "failure", not success' "$case_dir/stderr" \
    "forgejo-status-page2-red: the later page's failure was not reported"
  [ -z "$(tea_merge_line "$case_dir/tea.log")" ] \
    || fail "forgejo-status-page2-red: a merge was attempted past a failing later page"

  case_dir=$(make_forgejo_case forgejo-status-page2-green)
  write_forgejo_status_json "$case_dir/tea-status-page2.json"

  set +e
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "forgejo-status-page2-green: every green page should merge"
  assert_grep 'page=2' "$case_dir/tea.log" \
    "forgejo-status-page2-green: the second status page was never read"
  pass "fm-pr-merge reads every Forgejo combined-status page before merging"
}

test_forgejo_stale_recorded_head_is_reported() {
  local case_dir rc merge_line
  case_dir=$(make_forgejo_case forgejo-stale-head)
  # The recorded head is what a rebase leaves behind. It is read before
  # fm-pr-check.sh rewrites the metadata, which drops a head it cannot resolve
  # for a Forgejo task, so reading it afterwards would find nothing at all.
  printf 'pr_head=%s\n' "$FJ_STALE_HEAD" >> "$case_dir/state/task-x1.meta"

  set +e
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "forgejo-stale-head: the live head satisfies every condition, so it should merge"
  assert_grep "recorded head $FJ_STALE_HEAD disagrees with the live head $FJ_HEAD" \
    "$case_dir/stderr" "forgejo-stale-head: the stale recorded head was trusted silently"
  merge_line=$(tea_merge_line "$case_dir/tea.log")
  case "$merge_line" in
    *"head_commit_id=$FJ_HEAD"*) : ;;
    *) fail "forgejo-stale-head: the merge was not bound to the live head: '$merge_line'" ;;
  esac
  assert_no_grep "pr_head=$FJ_STALE_HEAD" "$case_dir/state/task-x1.meta" \
    "forgejo-stale-head: the recording step no longer drops an unresolvable Forgejo head"
  pass "fm-pr-merge reports a stale recorded head and binds the merge to the live one instead"
}

test_forgejo_invalid_head_refuses() {
  local case_dir rc
  case_dir=$(make_forgejo_case forgejo-invalid-head head=not-a-sha)

  set +e
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "forgejo-invalid-head: fm-pr-merge should refuse"
  assert_grep 'could not read the Forgejo pull request head commit before merging' \
    "$case_dir/stderr" "forgejo-invalid-head: refusal did not name the unreadable head"
  [ -z "$(tea_merge_line "$case_dir/tea.log")" ] \
    || fail "forgejo-invalid-head: a merge was bound to a head that is not a commit"
  pass "fm-pr-merge refuses a Forgejo head commit it cannot validate"
}

test_forgejo_missing_tool_refuses_before_recording() {
  local case_dir rc tool other
  for tool in tea jq; do
    if [ "$tool" = tea ]; then other=jq; else other=tea; fi
    case_dir=$(make_forgejo_case "forgejo-no-$tool")
    mirror_path_without "$case_dir/no$tool" "$tool" "$case_dir/fakebin"
    PATH="$case_dir/no$tool" command -v "$other" >/dev/null 2>&1 \
      || fail "forgejo-no-$tool: the $tool-free search path lost the $other mock as well"

    set +e
    FM_HOME="${FM_TEST_HOME:-$case_dir/home}" \
    FM_ROOT_OVERRIDE="$ROOT" \
    FM_STATE_OVERRIDE="$case_dir/state" \
    FM_TEST_GH_AXI_LOG="$case_dir/gh-axi.log" \
    FM_TEST_TEA_LOG="$case_dir/tea.log" \
    PATH="$case_dir/no$tool" \
      "$PR_MERGE" task-x1 "$FJ_URL" > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e

    expect_code 1 "$rc" "forgejo-no-$tool: fm-pr-merge should refuse"
    assert_grep "error: merging a Forgejo pull request requires $tool on PATH" \
      "$case_dir/stderr" "forgejo-no-$tool: refusal did not name the missing tool"
    assert_no_grep "pr=$FJ_URL" "$case_dir/state/task-x1.meta" \
      "forgejo-no-$tool: a PR reference was recorded despite the missing tool"
    assert_absent "$case_dir/state/task-x1.check.sh" \
      "forgejo-no-$tool: a merge poll was armed despite the missing tool"
  done
  pass "fm-pr-merge refuses before recording anything when tea or jq is absent"
}

# The single most consequential finding in docs/forgejo-tea-integration.md:
# "tea api" reports an HTTP-level failure (a head-out-of-date rejection
# included) with exit status 0, verified against a real instance. A rejected
# merge here must therefore be caught only by the follow-up confirm read, not
# by trusting this mock's own (successful) exit status.
test_forgejo_rejected_merge_is_never_trusted_by_exit_status() {
  local case_dir rc
  case_dir=$(make_forgejo_case forgejo-rejected-merge)
  : > "$case_dir/tea-merge-fails"

  set +e
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "forgejo-rejected-merge: a rejected merge must fail even though tea api itself exits 0"
  assert_grep "Forgejo did not confirm $FJ_URL as merged" "$case_dir/stderr" \
    "forgejo-rejected-merge: refusal did not report the unconfirmed merge"
  assert_grep '"message":"merge failed"' "$case_dir/stderr" \
    "forgejo-rejected-merge: the forge's own rejection body was not quoted"
  [ ! -e "$case_dir/tea-merged" ] || fail "forgejo-rejected-merge: the mock recorded a landed merge"
  pass "fm-pr-merge never trusts tea api's exit status alone; a rejected merge is caught by the confirm read"
}

test_forgejo_transient_confirm_read_failure_still_persists_authority() {
  local case_dir rc
  case_dir=$(make_forgejo_case forgejo-confirm-retry)
  printf '2\n' > "$case_dir/tea-post-merge-view-failures"

  set +e
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "forgejo-confirm-retry: a landed merge must not fail on a transient read-back failure"
  [ -e "$case_dir/tea-merged" ] || fail "forgejo-confirm-retry: the mock did not record the merge"
  [ "$(cat "$case_dir/tea-post-merge-view-failures")" = 0 ] \
    || fail "forgejo-confirm-retry: the confirmation read was not retried"
  [ "$(sed -n 6p "$case_dir/state/task-x1.merge-authority" 2>/dev/null || true)" = attended ] \
    || fail "forgejo-confirm-retry: the merge authority was not persisted: $(cat "$case_dir/state/task-x1.merge-authority" 2>/dev/null || true)"
  if grep -q "did not confirm" "$case_dir/stderr"; then
    fail "forgejo-confirm-retry: a landed merge was reported as unconfirmed"
  fi
  pass "fm-pr-merge retries a failed Forgejo confirmation read and persists the merge authority"
}

test_forgejo_merge_method_and_extra_args() {
  local case_dir rc merge_line style variant

  # With no method named, the repository's own default_merge_style decides,
  # whichever style it is.
  for style in squash rebase merge; do
    case_dir=$(make_forgejo_case "forgejo-default-method-$style")
    printf '{"default_merge_style":"%s"}\n' "$style" > "$case_dir/tea-repo.json"
    run_pr_merge "$case_dir" task-x1 "$FJ_URL" \
      > "$case_dir/stdout" 2> "$case_dir/stderr" \
      || fail "forgejo-default-method-$style: an unqualified merge should succeed: $(cat "$case_dir/stderr")"
    [ "$(cat "$case_dir/tea-merge-do" 2>/dev/null)" = "$style" ] \
      || fail "forgejo-default-method-$style: the unqualified merge did not use the repository's default style"
  done

  # A named method wins without the repository read deciding anything.
  case_dir=$(make_forgejo_case forgejo-named-beats-default)
  printf '{"default_merge_style":"rebase"}\n' > "$case_dir/tea-repo.json"
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" -- --merge \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "forgejo-named-beats-default: --merge should succeed"
  [ "$(cat "$case_dir/tea-merge-do" 2>/dev/null)" = merge ] \
    || fail "forgejo-named-beats-default: a named method was overridden by the repository default"

  # An unreadable or unrecognized default refuses before any merge.
  for variant in unreadable unknown missing; do
    case_dir=$(make_forgejo_case "forgejo-default-$variant")
    case "$variant" in
      unreadable) : > "$case_dir/tea-repo-fails" ;;
      unknown) printf '{"default_merge_style":"manually-merged"}\n' > "$case_dir/tea-repo.json" ;;
      missing) printf '{"message":"not found"}\n' > "$case_dir/tea-repo.json" ;;
    esac
    set +e
    run_pr_merge "$case_dir" task-x1 "$FJ_URL" \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e
    expect_code 1 "$rc" "forgejo-default-$variant: a merge with no readable default style must be refused"
    assert_grep "the repository's default merge style could not be read" "$case_dir/stderr" \
      "forgejo-default-$variant: refusal did not name the unreadable default style"
    [ -z "$(tea_merge_line "$case_dir/tea.log")" ] \
      || fail "forgejo-default-$variant: a merge was attempted without a readable default style"
  done

  case_dir=$(make_forgejo_case forgejo-squash-method)
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" -- --squash \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "forgejo-squash-method: --squash should succeed"
  [ "$(cat "$case_dir/tea-merge-do" 2>/dev/null)" = squash ] \
    || fail "forgejo-squash-method: --squash did not select Do=squash"

  case_dir=$(make_forgejo_case forgejo-unsupported-arg)
  set +e
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" -- --admin-something-unrecognized \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "forgejo-unsupported-arg: an unrecognized extra argument must be refused"
  assert_grep 'extra merge arguments are not yet supported for Forgejo merges' "$case_dir/stderr" \
    "forgejo-unsupported-arg: refusal did not name the unsupported-argument reason"
  [ -z "$(tea_merge_line "$case_dir/tea.log")" ] \
    || fail "forgejo-unsupported-arg: a merge was attempted despite the unsupported argument"

  pass "fm-pr-merge maps --squash/--rebase to Forgejo's Do field, defaults to the repository's default merge style, and refuses any other extra argument"
}

# Gitea/Forgejo recompute mergeability asynchronously after a status change or
# rejected merge, so mergeable can transiently read false when every other
# pre-merge condition holds. A short bounded re-read resolves it and merges.
test_forgejo_mergeable_transient_false_retries_and_merges() {
  local case_dir rc merge_line
  case_dir=$(make_forgejo_case forgejo-mergeable-transient-false)
  printf '%s\n' false true > "$case_dir/tea-pr-sequence"

  set +e
  FM_PR_FORGEJO_MERGEABLE_RETRY_DELAY=0 \
    run_pr_merge "$case_dir" task-x1 "$FJ_URL" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "forgejo-mergeable-transient-false: a transient mergeable=false should merge once it resolves to true: $(cat "$case_dir/stderr")"
  [ "$(cat "$case_dir/tea-pr-calls" 2>/dev/null || echo 0)" -eq 2 ] \
    || fail "forgejo-mergeable-transient-false: expected 2 pre-merge PR reads, got $(cat "$case_dir/tea-pr-calls" 2>/dev/null || echo 0)"
  [ "$(grep -c '/pulls/9$' "$case_dir/tea.log")" -eq 3 ] \
    || fail "forgejo-mergeable-transient-false: expected 3 total PR reads (2 pre-merge + 1 confirm), got $(grep -c '/pulls/9$' "$case_dir/tea.log")"
  merge_line=$(tea_merge_line "$case_dir/tea.log")
  case "$merge_line" in
    *"-X POST /repos/{owner}/{repo}/pulls/9/merge -f Do=merge -f head_commit_id=$FJ_HEAD"*) : ;;
    *) fail "forgejo-mergeable-transient-false: unexpected merge invocation: '$merge_line'" ;;
  esac
  assert_grep "pr=$FJ_URL" "$case_dir/state/task-x1.meta" \
    "forgejo-mergeable-transient-false: pr= was not recorded"
  pass "fm-pr-merge retries a transient Forgejo mergeable=false read and merges once it becomes true"
}

# Persistent mergeable=false still refuses with the exact same refusal message
# after the 5-attempt bound is spent, never attempting a merge.
test_forgejo_mergeable_persistent_false_refuses_after_bound() {
  local case_dir rc
  case_dir=$(make_forgejo_case forgejo-mergeable-persistent-false mergeable=false)

  set +e
  FM_PR_FORGEJO_MERGEABLE_RETRY_DELAY=0 \
    run_pr_merge "$case_dir" task-x1 "$FJ_URL" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "forgejo-mergeable-persistent-false: persistent mergeable=false must still refuse"
  [ "$(grep -c '/pulls/9$' "$case_dir/tea.log")" -eq 5 ] \
    || fail "forgejo-mergeable-persistent-false: expected 5 bounded PR reads, got $(grep -c '/pulls/9$' "$case_dir/tea.log")"
  assert_grep "error: refusing to merge $FJ_URL" "$case_dir/stderr" \
    "forgejo-mergeable-persistent-false: refusal did not name the pull request"
  assert_grep 'mergeable is "false", not true' "$case_dir/stderr" \
    "forgejo-mergeable-persistent-false: refusal did not preserve the mergeable message"
  [ -z "$(tea_merge_line "$case_dir/tea.log")" ] \
    || fail "forgejo-mergeable-persistent-false: a merge was attempted despite persistent mergeable=false"
  pass "fm-pr-merge still refuses a persistent Forgejo mergeable=false with the same message after the bound"
}

# Any other refusal alongside mergeable=false must refuse at once with a single
# PR read and no retry sleep, even when the retry delay is non-zero. The
# no-retry proof is a recording sleep, not a wall clock: a busy machine makes
# elapsed time lie in both directions, while a sleep that records every call
# proves the retry never slept on any machine, and still fails when a retry
# really happens because the recorded call shows up.
test_forgejo_other_refusals_do_not_wait_for_mergeable() {
  local case_dir rc name needle
  for name in closed draft red-checks missing-checks changed-head stale-base; do
    set --
    case "$name" in
      closed)
        case_dir=$(make_forgejo_case "forgejo-nowait-$name" state=closed mergeable=false)
        needle='state is "closed", not open'
        ;;
      draft)
        case_dir=$(make_forgejo_case "forgejo-nowait-$name" draft=true mergeable=false)
        needle='the pull request is a draft'
        ;;
      red-checks)
        case_dir=$(make_forgejo_case "forgejo-nowait-$name" mergeable=false)
        write_forgejo_status_json "$case_dir/tea-status.json" state=failure
        needle='the combined commit status is "failure", not success'
        ;;
      missing-checks)
        case_dir=$(make_forgejo_case "forgejo-nowait-$name" mergeable=false)
        write_forgejo_status_json "$case_dir/tea-status.json" total_count=0
        needle='the combined commit status is "none", not success'
        ;;
      changed-head)
        case_dir=$(make_forgejo_case "forgejo-nowait-$name" mergeable=false)
        set -- --expected-head "$FJ_STALE_HEAD"
        needle="the live head is \"$FJ_HEAD\", not the expected head $FJ_STALE_HEAD"
        ;;
      stale-base)
        case_dir=$(make_forgejo_case "forgejo-nowait-$name" mergeable=false)
        printf '{"total_commits":2,"commits":[]}\n' > "$case_dir/tea-compare.json"
        needle="head $FJ_HEAD is 2 commit(s) behind base branch main"
        ;;
    esac

    mkdir -p "$case_dir/sleepbin"
    cat > "$case_dir/sleepbin/sleep" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$case_dir/sleep.log"
SH
    chmod +x "$case_dir/sleepbin/sleep"

    set +e
    FM_PR_FORGEJO_MERGEABLE_RETRY_DELAY=10 \
      PATH="$case_dir/sleepbin:$PATH" \
      run_pr_merge "$case_dir" task-x1 "$FJ_URL" "$@" \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e

    expect_code 1 "$rc" "forgejo-nowait-$name: fm-pr-merge should refuse"
    [ "$(grep -c '/pulls/9$' "$case_dir/tea.log")" -eq 1 ] \
      || fail "forgejo-nowait-$name: expected 1 PR read with no retry, got $(grep -c '/pulls/9$' "$case_dir/tea.log")"
    [ ! -e "$case_dir/sleep.log" ] \
      || fail "forgejo-nowait-$name: slept $(tr '\n' ' ' < "$case_dir/sleep.log") instead of refusing at once"
    assert_grep "$needle" "$case_dir/stderr" \
      "forgejo-nowait-$name: refusal did not name the other failing condition"
    assert_grep 'mergeable is "false", not true' "$case_dir/stderr" \
      "forgejo-nowait-$name: refusal dropped the mergeable condition"
    [ -z "$(tea_merge_line "$case_dir/tea.log")" ] \
      || fail "forgejo-nowait-$name: a merge was attempted despite the refusal"
  done
  pass "fm-pr-merge refuses Forgejo PRs immediately without waiting when any condition other than mergeable fails"
}

# A head commit that changes while re-reading mergeable must refuse on that
# read rather than merging or continuing to retry against the new head.
test_forgejo_mergeable_retry_refuses_when_head_changes_between_reads() {
  local case_dir rc

  case_dir=$(make_forgejo_case forgejo-head-changes-becomes-true)
  printf '%s\n' "false $FJ_HEAD" "true $FJ_STALE_HEAD" > "$case_dir/tea-pr-sequence"
  set +e
  FM_PR_FORGEJO_MERGEABLE_RETRY_DELAY=0 \
    run_pr_merge "$case_dir" task-x1 "$FJ_URL" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "forgejo-head-changes-becomes-true: a head change between reads must refuse"
  [ "$(grep -c '/pulls/9$' "$case_dir/tea.log")" -eq 2 ] \
    || fail "forgejo-head-changes-becomes-true: expected 2 PR reads, got $(grep -c '/pulls/9$' "$case_dir/tea.log")"
  assert_grep "the live head changed from $FJ_HEAD to $FJ_STALE_HEAD" "$case_dir/stderr" \
    "forgejo-head-changes-becomes-true: refusal did not report the changed head"
  [ -z "$(tea_merge_line "$case_dir/tea.log")" ] \
    || fail "forgejo-head-changes-becomes-true: a merge was attempted after the head changed"

  case_dir=$(make_forgejo_case forgejo-head-changes-stays-false)
  printf '%s\n' "false $FJ_HEAD" "false $FJ_STALE_HEAD" > "$case_dir/tea-pr-sequence"
  set +e
  FM_PR_FORGEJO_MERGEABLE_RETRY_DELAY=0 \
    run_pr_merge "$case_dir" task-x1 "$FJ_URL" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "forgejo-head-changes-stays-false: a head change with mergeable=false must stop retrying and refuse"
  [ "$(grep -c '/pulls/9$' "$case_dir/tea.log")" -eq 2 ] \
    || fail "forgejo-head-changes-stays-false: expected exactly 2 PR reads, got $(grep -c '/pulls/9$' "$case_dir/tea.log")"
  assert_grep "the live head changed from $FJ_HEAD to $FJ_STALE_HEAD" "$case_dir/stderr" \
    "forgejo-head-changes-stays-false: refusal did not report the changed head"
  assert_grep 'mergeable is "false", not true' "$case_dir/stderr" \
    "forgejo-head-changes-stays-false: refusal dropped mergeable=false"
  [ -z "$(tea_merge_line "$case_dir/tea.log")" ] \
    || fail "forgejo-head-changes-stays-false: a merge was attempted after the head changed"

  case_dir=$(make_forgejo_case forgejo-head-changes-with-expected-head)
  printf '%s\n' "false $FJ_HEAD" "true $FJ_STALE_HEAD" > "$case_dir/tea-pr-sequence"
  set +e
  FM_PR_FORGEJO_MERGEABLE_RETRY_DELAY=0 \
    run_pr_merge "$case_dir" task-x1 "$FJ_URL" --expected-head "$FJ_HEAD" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "forgejo-head-changes-with-expected-head: a head change under --expected-head must refuse"
  [ "$(grep -c '/pulls/9$' "$case_dir/tea.log")" -eq 2 ] \
    || fail "forgejo-head-changes-with-expected-head: expected 2 PR reads, got $(grep -c '/pulls/9$' "$case_dir/tea.log")"
  assert_grep "the live head is \"$FJ_STALE_HEAD\", not the expected head $FJ_HEAD" "$case_dir/stderr" \
    "forgejo-head-changes-with-expected-head: refusal did not report the expected-head mismatch"
  [ -z "$(tea_merge_line "$case_dir/tea.log")" ] \
    || fail "forgejo-head-changes-with-expected-head: a merge was attempted after the head changed"

  pass "fm-pr-merge refuses a Forgejo merge when the head changes while re-reading mergeable"
}

# GitHub and GitLab pre-merge verification keeps its existing behavior under
# the shared retry helper: GitHub still retries only UNKNOWN and refuses
# CONFLICTING at once, and GitLab still refuses a non-mergeable MR on one read.
test_forgejo_mergeable_retry_leaves_github_and_gitlab_unchanged() {
  local case_dir rc head
  head=4747474747474747474747474747474747474747

  case_dir=$(make_case forgejo-retry-github-unchanged)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  printf '%s\n' UNKNOWN MERGEABLE > "$case_dir/mergeable-sequence"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"
  set +e
  FM_TEST_GH_MERGEABLE_SEQUENCE="$case_dir/mergeable-sequence" \
  FM_PR_GITHUB_MERGEABLE_RETRY_DELAY=0 \
  FM_PR_FORGEJO_MERGEABLE_RETRY_DELAY=10 \
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/88 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 0 "$rc" "forgejo-retry-github-unchanged: GitHub UNKNOWN retry should still succeed using its own delay"
  [ "$(grep -c '^pr view .*statusCheckRollup' "$case_dir/gh.log")" -eq 2 ] \
    || fail "forgejo-retry-github-unchanged: expected 2 GitHub reads, got $(grep -c '^pr view .*statusCheckRollup' "$case_dir/gh.log")"

  case_dir=$(make_gitlab_case forgejo-retry-gitlab-unchanged detail=checking)
  set +e
  FM_PR_FORGEJO_MERGEABLE_RETRY_DELAY=0 \
    run_pr_merge "$case_dir" task-x1 "$MR_URL" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "forgejo-retry-gitlab-unchanged: GitLab non-mergeable status must still refuse"
  [ "$(grep -c ' mr view ' "$case_dir/glab.log")" -eq 1 ] \
    || fail "forgejo-retry-gitlab-unchanged: GitLab should still perform 1 view read, got $(grep -c ' mr view ' "$case_dir/glab.log")"
  assert_grep 'detailed_merge_status is "checking", not mergeable' "$case_dir/stderr" \
    "forgejo-retry-gitlab-unchanged: GitLab refusal message changed"
  [ -z "$(glab_merge_line "$case_dir/glab.log")" ] \
    || fail "forgejo-retry-gitlab-unchanged: GitLab attempted a merge despite non-mergeable status"

  pass "fm-pr-merge leaves GitHub and GitLab mergeability behavior unchanged"
}

test_gitlab_head_override_args_refuse_before_recording() {
  local case_dir rc
  case_dir=$(make_gitlab_case gitlab-head-override)

  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" -- --sha "$MR_STALE_HEAD" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "gitlab-head-override: fm-pr-merge should refuse a caller head override"
  assert_grep 'extra merge arguments must not override the head commit' "$case_dir/stderr" \
    "gitlab-head-override: refusal did not explain the head override"
  assert_no_grep "pr=$MR_URL" "$case_dir/state/task-x1.meta" \
    "gitlab-head-override: the URL was recorded before rejecting the head override"
  assert_absent "$case_dir/state/task-x1.check.sh" \
    "gitlab-head-override: a head override armed a merge poll"
  [ ! -s "$case_dir/glab.log" ] || fail "gitlab-head-override: glab was invoked despite the head override"
  pass "fm-pr-merge refuses a GitLab head override before recording state"
}

# --allow-no-pipeline is for a GitLab repository that deliberately runs no merge
# request pipeline: it waives only a head_pipeline GitLab reports as null, and
# the merge stays bound to the verified head.
test_allow_no_pipeline_merges_only_a_null_head_pipeline() {
  local case_dir rc merge_line name spec expected
  case_dir=$(make_gitlab_case gitlab-no-pipeline-waived pipeline=null)
  run_pr_merge "$case_dir" task-x1 "$MR_URL" --allow-no-pipeline \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "gitlab-no-pipeline-waived: a merge request with no head pipeline should merge: $(cat "$case_dir/stderr")"
  merge_line=$(glab_merge_line "$case_dir/glab.log")
  [ "$merge_line" = "GITLAB_HOST=$MR_HOST mr merge 7 -R $MR_PROJECT_URL --sha $MR_HEAD --yes" ] \
    || fail "gitlab-no-pipeline-waived: unexpected merge invocation: '$merge_line'"
  assert_grep "at head $MR_HEAD, with no head pipeline, waived by --allow-no-pipeline" "$case_dir/stderr" \
    "gitlab-no-pipeline-waived: the waived verification was not reported"

  case_dir=$(make_gitlab_case gitlab-no-pipeline-flag-absent pipeline=null)
  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "gitlab-no-pipeline-flag-absent: no head pipeline must still refuse by default"
  assert_grep 'the head pipeline status is "none", not success' "$case_dir/stderr" \
    "gitlab-no-pipeline-flag-absent: the refusal did not name the missing pipeline"
  [ -z "$(glab_merge_line "$case_dir/glab.log")" ] \
    || fail "gitlab-no-pipeline-flag-absent: a merge was attempted without the waiver"

  # A pipeline that exists is a verdict, never an absence, so the waiver does
  # not reach it; and every other condition still holds beside the waiver.
  set -- \
    "failed|pipeline_status=failed|the head pipeline status is \"failed\", not success" \
    "running|pipeline_status=running|the head pipeline status is \"running\", not success" \
    "canceled|pipeline_status=canceled|the head pipeline status is \"canceled\", not success" \
    "stale|pipeline_sha=$MR_STALE_HEAD|the head pipeline ran at \"$MR_STALE_HEAD\", not at the current head $MR_HEAD" \
    "not-mergeable|pipeline=null detail=ci_must_pass|detailed_merge_status is \"ci_must_pass\", not mergeable" \
    "discussions|pipeline=null discussions=false|blocking_discussions_resolved is \"false\", not true" \
    "conflicts|pipeline=null conflicts=true|has_conflicts is \"true\", not false"
  for spec in "$@"; do
    name=${spec%%|*}
    expected=${spec##*|}
    spec=${spec#*|}
    # shellcheck disable=SC2086 # the field list is deliberately word-split
    case_dir=$(make_gitlab_case "gitlab-no-pipeline-refuse-$name" ${spec%%|*})
    set +e
    run_pr_merge "$case_dir" task-x1 "$MR_URL" --allow-no-pipeline \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e
    expect_code 1 "$rc" "gitlab-no-pipeline-refuse-$name: the waiver must not merge"
    assert_grep "$expected" "$case_dir/stderr" \
      "gitlab-no-pipeline-refuse-$name: the refusal did not name the failing condition"
    [ -z "$(glab_merge_line "$case_dir/glab.log")" ] \
      || fail "gitlab-no-pipeline-refuse-$name: a merge was attempted despite the refusal"
  done

  # An absent head_pipeline field is unreadable state, not a reported absence.
  case_dir=$(make_gitlab_case gitlab-no-pipeline-field-missing)
  "$JQ_BIN" -c 'del(.head_pipeline)' "$case_dir/mr.json" > "$case_dir/mr.json.new"
  mv "$case_dir/mr.json.new" "$case_dir/mr.json"
  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" --allow-no-pipeline \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "gitlab-no-pipeline-field-missing: an unread pipeline field must not be waived"
  [ -z "$(glab_merge_line "$case_dir/glab.log")" ] \
    || fail "gitlab-no-pipeline-field-missing: a merge was attempted on an unread pipeline field"
  pass "fm-pr-merge --allow-no-pipeline waives only a null GitLab head pipeline and keeps every other condition"
}

test_allow_no_pipeline_is_attended_only_and_refused_on_github() {
  local case_dir rc head
  case_dir=$(make_gitlab_case gitlab-no-pipeline-away pipeline=null)
  write_away_record "$case_dir" --words 'merge task-x1'
  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" --allow-no-pipeline \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 2 "$rc" "gitlab-no-pipeline-away: the waiver must be refused while away"
  assert_grep '--allow-no-pipeline is attended-only' "$case_dir/stderr" \
    "gitlab-no-pipeline-away: the refusal did not name attended-only"
  [ -z "$(glab_merge_line "$case_dir/glab.log")" ] \
    || fail "gitlab-no-pipeline-away: glab merged despite an away waiver"

  case_dir=$(make_gitlab_case gitlab-no-pipeline-equals pipeline=null)
  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" --allow-no-pipeline=true \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 2 "$rc" "gitlab-no-pipeline-equals: a value must be refused"
  [ ! -s "$case_dir/glab.log" ] || fail "gitlab-no-pipeline-equals: glab ran for a valued flag"

  head=abababababababababababababababababababab
  case_dir=$(make_case github-no-pipeline)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/88 --allow-no-pipeline \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 2 "$rc" "github-no-pipeline: the waiver must not apply on GitHub"
  assert_grep '--allow-no-pipeline applies only to GitLab and Forgejo' "$case_dir/stderr" \
    "github-no-pipeline: the refusal did not name the forges it applies to"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "github-no-pipeline: gh pr merge ran despite the waiver"

  case_dir=$(make_forgejo_case forgejo-no-pipeline-away)
  write_forgejo_status_json "$case_dir/tea-status.json" total_count=0
  write_away_record "$case_dir"
  set +e
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" --allow-no-pipeline \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 2 "$rc" "forgejo-no-pipeline-away: the waiver must be refused while away"
  assert_grep '--allow-no-pipeline is attended-only' "$case_dir/stderr" \
    "forgejo-no-pipeline-away: the refusal did not name attended-only"
  [ ! -e "$case_dir/tea-merge-called" ] || fail "forgejo-no-pipeline-away: tea merged despite an away waiver"
  pass "fm-pr-merge --allow-no-pipeline is attended-only, takes no value, and is refused on GitHub"
}

# --allow-no-pipeline on Forgejo is for a repository with no CI: it waives only
# a head whose combined status positively reports zero statuses.
test_forgejo_allow_no_pipeline_merges_only_a_head_with_no_status() {
  local case_dir rc name payload expected

  # Forgejo reports an empty state for such a head, Gitea reports pending.
  for payload in \
    '{"state":"","total_count":0,"statuses":null}' \
    '{"state":"pending","total_count":0,"statuses":null}' \
    '{"state":"","total_count":0,"statuses":[]}'; do
    case_dir=$(make_forgejo_case forgejo-no-status-waived)
    printf '%s\n' "$payload" > "$case_dir/tea-status.json"
    run_pr_merge "$case_dir" task-x1 "$FJ_URL" --allow-no-pipeline \
      > "$case_dir/stdout" 2> "$case_dir/stderr" \
      || fail "forgejo-no-status-waived: $payload should merge: $(cat "$case_dir/stderr")"
    [ -e "$case_dir/tea-merge-called" ] || fail "forgejo-no-status-waived: $payload did not merge"
    assert_grep "at head $FJ_HEAD, with no commit status, waived by --allow-no-pipeline" "$case_dir/stderr" \
      "forgejo-no-status-waived: the waived verification was not reported"
    assert_grep "pr=$FJ_URL" "$case_dir/state/task-x1.meta" \
      "forgejo-no-status-waived: the merge was not recorded"
    rm -rf "$case_dir"
  done

  case_dir=$(make_forgejo_case forgejo-no-status-flag-absent)
  printf '{"state":"pending","total_count":0,"statuses":null}\n' > "$case_dir/tea-status.json"
  set +e
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "forgejo-no-status-flag-absent: no status must still refuse by default"
  assert_grep 'the combined commit status is "none", not success' "$case_dir/stderr" \
    "forgejo-no-status-flag-absent: the refusal did not name the missing status"
  [ ! -e "$case_dir/tea-merge-called" ] || fail "forgejo-no-status-flag-absent: merged without the waiver"

  while IFS='|' read -r name expected payload; do
    case_dir=$(make_forgejo_case "forgejo-no-status-refuse-$name")
    printf '%s\n' "$payload" > "$case_dir/tea-status.json"
    set +e
    run_pr_merge "$case_dir" task-x1 "$FJ_URL" --allow-no-pipeline \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e
    expect_code 1 "$rc" "forgejo-no-status-refuse-$name: the waiver must not merge"
    assert_grep "the combined commit status is \"$expected\", not success" "$case_dir/stderr" \
      "forgejo-no-status-refuse-$name: the refusal did not name the status"
    [ ! -e "$case_dir/tea-merge-called" ] \
      || fail "forgejo-no-status-refuse-$name: a merge was attempted despite the refusal"
  done <<'CASES'
pending|pending|{"state":"pending","total_count":1,"statuses":[{"context":"ci","status":"pending"}]}
failure|failure|{"state":"failure","total_count":1,"statuses":[{"context":"ci","status":"failure"}]}
error|error|{"state":"error","total_count":1,"statuses":[{"context":"ci","status":"error"}]}
mixed|failure|{"state":"failure","total_count":2,"statuses":[{"context":"a","status":"success"},{"context":"b","status":"failure"}]}
count-without-list|none|{"state":"pending","total_count":3,"statuses":null}
no-count|none|{"state":"","statuses":[]}
no-list|none|{"state":"","total_count":0}
failed-state|none|{"state":"failure","total_count":0,"statuses":null}
CASES

  case_dir=$(make_forgejo_case forgejo-no-status-later-page)
  write_forgejo_status_json "$case_dir/tea-status-page2.json" state=failure
  set +e
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" --allow-no-pipeline \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "forgejo-no-status-later-page: a later failing page must refuse"

  case_dir=$(make_forgejo_case forgejo-no-status-unreadable)
  : > "$case_dir/tea-status-fails"
  set +e
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" --allow-no-pipeline \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "forgejo-no-status-unreadable: an unreadable status must not be waived"

  case_dir=$(make_forgejo_case forgejo-no-status-draft draft=true)
  write_forgejo_status_json "$case_dir/tea-status.json" total_count=0
  set +e
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" --allow-no-pipeline \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "forgejo-no-status-draft: every other condition still holds"
  assert_grep 'the pull request is a draft' "$case_dir/stderr" \
    "forgejo-no-status-draft: the refusal did not name the draft"
  pass "fm-pr-merge --allow-no-pipeline waives only a Forgejo head with zero statuses"
}

test_gitlab_stale_base_refuses_and_override_waives() {
  local case_dir rc

  case_dir=$(make_gitlab_case gitlab-stale-base diverged=2 target=release-1)
  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "gitlab-stale-base: a diverged merge request must refuse"
  assert_grep '2 commit(s) behind' "$case_dir/stderr" "gitlab-stale-base: the refusal did not state the divergence"
  assert_grep 'behind base branch release-1' "$case_dir/stderr" "gitlab-stale-base: the refusal did not name the target branch"
  assert_grep 'merge or rebase the base branch into the pull request, re-validate, then retry' "$case_dir/stderr" \
    "gitlab-stale-base: the refusal did not name the remedy"
  assert_no_grep 'mr merge' "$case_dir/glab.log" "gitlab-stale-base: glab merged a stale base"

  case_dir=$(make_gitlab_case gitlab-stale-base-current diverged=0)
  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 0 "$rc" "gitlab-stale-base-current: an up-to-date head should merge: $(cat "$case_dir/stderr")"

  case_dir=$(make_gitlab_case gitlab-stale-base-override diverged=2)
  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" --allow-stale-base > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 0 "$rc" "gitlab-stale-base-override: the override should merge: $(cat "$case_dir/stderr")"

  case_dir=$(make_gitlab_case gitlab-stale-base-unreadable diverged=null)
  set +e
  run_pr_merge "$case_dir" task-x1 "$MR_URL" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "gitlab-stale-base-unreadable: an unreadable divergence must refuse"
  assert_grep 'could not determine whether head' "$case_dir/stderr" \
    "gitlab-stale-base-unreadable: the refusal did not say the count was unreadable"
  pass "fm-pr-merge refuses a head behind the target branch on GitLab and honours the attended override"
}

test_forgejo_stale_base_refuses_and_override_waives() {
  local case_dir rc

  case_dir=$(make_forgejo_case forgejo-stale-base)
  printf '{"total_commits":4,"commits":[]}\n' > "$case_dir/tea-compare.json"
  set +e
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "forgejo-stale-base: a head behind the base must refuse"
  assert_grep '4 commit(s) behind base branch main' "$case_dir/stderr" \
    "forgejo-stale-base: the refusal did not state how far behind the head is"
  assert_grep 'merge or rebase the base branch into the pull request, re-validate, then retry' "$case_dir/stderr" \
    "forgejo-stale-base: the refusal did not name the remedy"
  [ ! -e "$case_dir/tea-merge-called" ] || fail "forgejo-stale-base: tea merged a stale base"

  case_dir=$(make_forgejo_case forgejo-stale-base-current)
  set +e
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 0 "$rc" "forgejo-stale-base-current: an up-to-date head should merge: $(cat "$case_dir/stderr")"

  case_dir=$(make_forgejo_case forgejo-stale-base-override)
  printf '{"total_commits":4,"commits":[]}\n' > "$case_dir/tea-compare.json"
  set +e
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" --allow-stale-base > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 0 "$rc" "forgejo-stale-base-override: the override should merge: $(cat "$case_dir/stderr")"

  case_dir=$(make_forgejo_case forgejo-stale-base-unreadable)
  : > "$case_dir/tea-compare-fails"
  set +e
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "forgejo-stale-base-unreadable: an unanswerable compare must refuse"
  assert_grep 'could not determine whether head' "$case_dir/stderr" \
    "forgejo-stale-base-unreadable: the refusal did not say the compare was unreadable"
  pass "fm-pr-merge refuses a head behind the base branch on Forgejo and honours the attended override"
}

test_gitlab_url_resolves_and_merges
test_gitlab_host_comes_from_the_url
test_gitlab_imposes_no_merge_method
test_gitlab_extra_args_forwarded
test_gitlab_merge_failure_propagates
test_gitlab_each_condition_refuses_independently
test_gitlab_reports_every_failing_condition
test_gitlab_stale_recorded_head_is_reported
test_gitlab_unreadable_state_refuses
test_gitlab_invalid_head_refuses
test_gitlab_missing_tool_refuses_before_recording
test_forgejo_digest_owner_case_still_pauses
test_forgejo_url_resolves_and_merges
test_forgejo_login_resolves_from_the_host
test_forgejo_refuses_when_login_is_ambiguous
test_forgejo_each_condition_refuses_independently
test_forgejo_unconfigured_ci_refuses_as_none
test_forgejo_combined_status_reads_every_page
test_forgejo_stale_recorded_head_is_reported
test_forgejo_invalid_head_refuses
test_forgejo_missing_tool_refuses_before_recording
test_forgejo_rejected_merge_is_never_trusted_by_exit_status
test_forgejo_transient_confirm_read_failure_still_persists_authority
test_forgejo_merge_method_and_extra_args
test_forgejo_mergeable_transient_false_retries_and_merges
test_forgejo_mergeable_persistent_false_refuses_after_bound
test_forgejo_other_refusals_do_not_wait_for_mergeable
test_forgejo_mergeable_retry_refuses_when_head_changes_between_reads
test_forgejo_mergeable_retry_leaves_github_and_gitlab_unchanged
test_gitlab_head_override_args_refuse_before_recording
test_allow_no_pipeline_merges_only_a_null_head_pipeline
test_allow_no_pipeline_is_attended_only_and_refused_on_github
test_forgejo_allow_no_pipeline_merges_only_a_head_with_no_status
test_gitlab_stale_base_refuses_and_override_waives
test_forgejo_stale_base_refuses_and_override_waives
