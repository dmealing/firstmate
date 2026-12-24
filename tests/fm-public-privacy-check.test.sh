#!/usr/bin/env bash
# Behavior tests for bin/fm-public-privacy-check.sh:
# - clean paraphrases pass across intent files, git commits/diffs, PR title/body
# - home-directory paths, host names, account names, private-list entries, and
#   copied runs of words from ## Captain's intent are caught with target, line,
#   and kind, without ever printing the matched private value
# - added lines flag only this account's own home, while prose flags any home path
# - added and renamed file paths are checked and never printed
# - exact config/public-privacy-allow entries are the only way past a finding
# - base..HEAD scoping ignores pre-existing lines on base and never rewrites text
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

CHECK="$ROOT/bin/fm-public-privacy-check.sh"
TMP_ROOT=$(fm_test_tmproot fm-public-privacy-check)
fm_git_identity fmtest fmtest@example.invalid
BASE_PATH=${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}
REAL_GIT=$(command -v git) || fail "git not found"
REAL_PYTHON3=$(command -v python3) || fail "python3 not found"

# Build synthetic home paths without literal home-root strings in source so
# this test script itself stays clean under bin/fm-public-privacy-check.sh.
HOME_ROOT="/$(printf '%s' home)"
USERS_ROOT="/$(printf '%s' Users)"
TILDE_PREFIX="$(printf '%s' '~')/"

make_env() {  # <name> [<host>] [<account>]
  local name=$1 host=${2:-cedar-box.local} acct=${3:-mira_acct} dir fakebin
  dir="$TMP_ROOT/$name"
  fakebin="$dir/fakebin"
  mkdir -p "$dir/home/config" "$dir/home/data/task-1" "$dir/home/state" "$dir/repo" "$fakebin"
  ln -sf "$REAL_GIT" "$fakebin/git"
  ln -sf "$REAL_PYTHON3" "$fakebin/python3"
  cat > "$fakebin/hostname" <<SH
#!/usr/bin/env bash
printf '%s\n' '$host'
SH
  cat > "$fakebin/id" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = "-un" ]; then
  printf '%s\n' '$acct'
  exit 0
fi
printf '%s\n' '$acct'
SH
  chmod +x "$fakebin/hostname" "$fakebin/id"
  printf '%s\n' "$dir"
}

init_repo() {  # <repo-dir>
  local repo=$1
  git -C "$repo" init -q -b main
  printf 'initial line on base\n' > "$repo/app.txt"
  git -C "$repo" add app.txt
  git -C "$repo" commit -q -m 'Initial base commit'
}

write_brief() {  # <dir> <captain-intent>
  cat > "$1/home/data/task-1/brief.md" <<EOF
# Task
## Captain's intent
$2

## Firstmate spec
Keep the change focused and add tests.
EOF
}

run_check() {  # <dir> [args...]
  local dir=$1
  shift
  HOME="$HOME_ROOT/mira_home" \
  USER="mira_acct" \
  LOGNAME="mira_acct" \
  PATH="$dir/fakebin:$BASE_PATH" \
  FM_HOME="$dir/home" \
  FM_CONFIG_OVERRIDE="$dir/home/config" \
  FM_DATA_OVERRIDE="$dir/home/data" \
  FM_STATE_OVERRIDE="$dir/home/state" \
  "$CHECK" "$@" > "$dir/out" 2> "$dir/err"
}

test_clean_paraphrase_passes() {
  local dir rc=0
  dir=$(make_env clean-paraphrase)
  init_repo "$dir/repo"
  write_brief "$dir" \
    "When a repository is publicly visible, strip identifying hostnames, local account details, and verbatim user sentences from every outbound artifact before anything gets published."

  git -C "$dir/repo" checkout -q -b feature/clean
  printf 'See https://example.com%s/guide and src%s/index.sh for docs.\n' "$HOME_ROOT" "$HOME_ROOT" >> "$dir/repo/app.txt"
  printf 'The machine uses macOS tooling cleanly.\n' >> "$dir/repo/app.txt"
  git -C "$dir/repo" add app.txt
  git -C "$dir/repo" commit -q -m 'Add outbound privacy checks for public repositories'

  cat > "$dir/intent.txt" <<'EOF'
For public repositories, restate requested requirements in fresh prose and exclude machine, account, and path identifiers across intent, commit, and pull request artifacts prior to publication.
EOF
  cat > "$dir/pr-body.md" <<EOF
Summarizes the pre-publish privacy guard for public targets.
Reference: https://example.com${HOME_ROOT}/docs
EOF

  run_check "$dir" --repo "$dir/repo" --base main --task task-1 \
    --intent-file "$dir/intent.txt" \
    --pr-title "Add pre-publish privacy guard for public repos" \
    --pr-body-file "$dir/pr-body.md" || rc=$?
  [ "$rc" -eq 0 ] || fail "clean paraphrase failed (rc=$rc): out=$(cat "$dir/out") err=$(cat "$dir/err")"
  [ ! -s "$dir/out" ] || fail "clean paraphrase printed unexpected findings: $(cat "$dir/out")"
  pass "clean paraphrase with benign web URLs passes with exit 0"
}

test_copied_intent_caught_without_printing() {
  local dir rc=0 secret_sentence intent_before head_before
  dir=$(make_env copied-intent)
  init_repo "$dir/repo"
  secret_sentence="Please rewrite the quarterly billing reconciliation workflow before Friday afternoon so downstream audits stay deterministic."
  write_brief "$dir" "$secret_sentence"

  git -C "$dir/repo" checkout -q -b feature/copy
  printf 'note: Please rewrite the quarterly billing\nreconciliation workflow before Friday afternoon.\n' > "$dir/repo/notes.txt"
  git -C "$dir/repo" add notes.txt
  git -C "$dir/repo" commit -q -m "Please rewrite the quarterly billing reconciliation workflow before Friday afternoon"
  head_before=$(git -C "$dir/repo" rev-parse HEAD)

  printf 'Intro line.\n%s\n' "$secret_sentence" > "$dir/intent.txt"
  intent_before=$(cat "$dir/intent.txt")
  printf 'Summary\n\n%s\n' "$secret_sentence" > "$dir/pr-body.md"

  run_check "$dir" --repo "$dir/repo" --base main --task task-1 \
    --intent-file "$dir/intent.txt" \
    --pr-title "Please rewrite the quarterly billing reconciliation workflow before Friday" \
    --pr-body-file "$dir/pr-body.md" || rc=$?
  [ "$rc" -eq 1 ] || fail "copied intent should exit 1, got $rc (err=$(cat "$dir/err"))"

  assert_contains "$(cat "$dir/out")" "intent-file:2: copied-intent" "intent file copied sentence not reported with line"
  assert_contains "$(cat "$dir/out")" "pr-title:1: copied-intent" "PR title copied sentence not reported"
  assert_contains "$(cat "$dir/out")" "pr-body:3: copied-intent" "PR body copied sentence not reported with line"
  assert_contains "$(cat "$dir/out")" "notes.txt:1: copied-intent" "wrapped copied sentence in diff not reported at starting line"
  assert_contains "$(cat "$dir/out")" ":1: copied-intent" "commit message copied sentence not reported"

  # Must never print the copied words on stdout or stderr.
  assert_not_contains "$(cat "$dir/out" "$dir/err")" "quarterly" "copied sentence leaked to output"
  assert_not_contains "$(cat "$dir/out" "$dir/err")" "reconciliation" "copied sentence leaked to output"

  # Must not rewrite files or commits automatically.
  assert_equals "$intent_before" "$(cat "$dir/intent.txt")" "script must not rewrite intent file"
  assert_equals "$head_before" "$(git -C "$dir/repo" rev-parse HEAD)" "script must not rewrite commits"
  pass "copied sentence from Captain's intent is caught across all targets without printing or rewriting"
}

test_paths_host_account_and_private_list_caught_without_printing() {
  local dir rc=0 path_home path_users path_tilde path_env_home
  dir=$(make_env identifiers cedar-box.local mira_acct)
  init_repo "$dir/repo"
  write_brief "$dir" "Update the build script to keep output deterministic."

  printf '# Confidential terms\nNorthstar Holdings\nsecret-codename-77\n' > "$dir/home/config/public-privacy-deny"

  path_home="${HOME_ROOT}/elena/work/log.txt"
  path_users="${USERS_ROOT}/mira_acct/dev/app.sh"
  path_tilde="${TILDE_PREFIX}.config/sample"
  path_env_home="${HOME_ROOT}/mira_home/cache"

  git -C "$dir/repo" checkout -q -b feature/leaks
  printf 'first clean line\npath=%s\nhost=CEDAR-BOX\nwrapped Northstar\nHoldings entry\n' \
    "$path_users" > "$dir/repo/script.sh"
  git -C "$dir/repo" add script.sh
  git -C "$dir/repo" commit -q -m "Fix script built by mira_acct on cedar-box.local"

  printf 'See %s for traces.\n' "$path_env_home" > "$dir/intent.txt"
  printf 'Clean title with secret-codename-77\n' > "$dir/pr-title.txt"
  printf 'Line one\nRead %s\nAnd %s\n' "$path_home" "$path_tilde" > "$dir/pr-body.md"

  run_check "$dir" --repo "$dir/repo" --base main --task task-1 \
    --intent-file "$dir/intent.txt" \
    --pr-title-file "$dir/pr-title.txt" \
    --pr-body-file "$dir/pr-body.md" || rc=$?
  [ "$rc" -eq 1 ] || fail "identifier leaks should exit 1, got $rc (err=$(cat "$dir/err"))"

  local out combined
  out=$(cat "$dir/out")
  combined=$(cat "$dir/out" "$dir/err")
  assert_contains "$out" "intent-file:1: home-path" "HOME path in intent file not caught"
  assert_contains "$out" "pr-title:1: private-list" "private-list entry in PR title not caught"
  assert_contains "$out" "pr-body:2: home-path" "home path in PR body not caught"
  assert_contains "$out" "pr-body:3: home-path" "tilde path in PR body not caught"
  assert_contains "$out" "script.sh:2: home-path" "Users path in added diff line not caught"
  assert_contains "$out" "script.sh:3: host-name" "short host name in added diff line not caught"
  assert_contains "$out" "script.sh:4: private-list" "wrapped private-list entry in diff not caught at starting line"
  assert_contains "$out" ":1: account-name" "account name in commit message not caught"
  assert_contains "$out" ":1: host-name" "full host name in commit message not caught"

  # Never print any matched private value.
  for secret in "$path_home" "$path_users" "$path_tilde" "$path_env_home" \
    "cedar-box" "CEDAR-BOX" "mira_acct" "mira_home" "Northstar" "Holdings" "secret-codename-77"; do
    assert_not_contains "$combined" "$secret" "matched private value leaked to output"
  done
  pass "home paths, host names, account names, and private-list entries are caught without printing matched values"
}

test_captain_allow_list_is_the_only_way_past() {
  local dir rc=0
  # Hostname 'falcon' and account 'runner' are ordinary words in this fixture.
  dir=$(make_env ordinary-word falcon.local runner)
  printf 'Northstar Holdings\n' > "$dir/home/config/public-privacy-deny"
  printf 'The test runner checks falcon telemetry.\n' > "$dir/pr-body.md"

  run_check "$dir" --no-git --task task-1 --pr-body-file "$dir/pr-body.md" || rc=$?
  [ "$rc" -eq 1 ] || fail "ordinary-word hit should fail without allow, got $rc"
  assert_contains "$(cat "$dir/out")" "pr-body:1: account-name" "expected account-name finding"
  assert_contains "$(cat "$dir/out")" "pr-body:1: host-name" "expected host-name finding"

  rc=0
  run_check "$dir" --no-git --task task-1 --pr-body-file "$dir/pr-body.md" \
    --allow-word runner --allow-reason "attempted bypass" || rc=$?
  [ "$rc" -eq 2 ] || fail "a per-run override must not exist, got $rc"

  printf '# Ordinary words on this host\nrunner # CI user word\nfalcon # project noun\nNorthstar Holdings # must NOT bypass deny list\n' \
    > "$dir/home/config/public-privacy-allow"
  rc=0
  run_check "$dir" --no-git --task task-1 --pr-body-file "$dir/pr-body.md" || rc=$?
  [ "$rc" -eq 0 ] || fail "config/public-privacy-allow should pass, got $rc: $(cat "$dir/out")"
  assert_contains "$(cat "$dir/err")" "allowed ordinary-word match via allow-list" "stderr must note allow-list match"

  printf 'Mentions Northstar Holdings and %s.ssh/config\n' "$TILDE_PREFIX" > "$dir/pr-body.md"
  rc=0
  run_check "$dir" --no-git --task task-1 --pr-body-file "$dir/pr-body.md" || rc=$?
  [ "$rc" -eq 1 ] || fail "the allow list must not bypass private-list or home-path (rc=$rc)"
  assert_contains "$(cat "$dir/out")" "pr-body:1: private-list" "private-list must not be bypassed"
  assert_contains "$(cat "$dir/out")" "pr-body:1: home-path" "home-path must not be bypassed"
  pass "captain allow-list entries are the only way past, and never clear private-list or home-path"
}

test_allow_entry_clears_a_required_string_in_added_lines_only() {
  local dir rc=0 wording
  dir=$(make_env required-string)
  init_repo "$dir/repo"
  wording="Your session has expired so please sign in again to continue"
  write_brief "$dir" "Show this exact banner: $wording"
  git -C "$dir/repo" checkout -q -b feature/banner
  printf 'banner="%s"\n' "$wording" >> "$dir/repo/app.txt"
  git -C "$dir/repo" commit -qam 'Add the expiry banner'

  run_check "$dir" --repo "$dir/repo" --base main --task task-1 || rc=$?
  [ "$rc" -eq 1 ] || fail "a copied string in an added line should fail without allow, got $rc"
  assert_contains "$(cat "$dir/out")" "app.txt:2: copied-intent" "copied string in added line not reported"

  printf 'expired\n' > "$dir/home/config/public-privacy-allow"
  rc=0
  run_check "$dir" --repo "$dir/repo" --base main --task task-1 || rc=$?
  [ "$rc" -eq 1 ] || fail "a one-word allow entry must not split a copied run, got $rc"

  printf '%s\n' "$wording" > "$dir/home/config/public-privacy-allow"
  rc=0
  run_check "$dir" --repo "$dir/repo" --base main --task task-1 || rc=$?
  [ "$rc" -eq 0 ] || fail "an exact allow entry should clear the added line, got $rc: $(cat "$dir/out")"

  printf '%s\n' "$wording" > "$dir/pr-body.md"
  rc=0
  run_check "$dir" --repo "$dir/repo" --base main --task task-1 --pr-body-file "$dir/pr-body.md" || rc=$?
  [ "$rc" -eq 1 ] || fail "an allow entry must not clear copied intent in prose, got $rc"
  assert_equals "pr-body:1: copied-intent" "$(cat "$dir/out")" "only the prose copy must be reported"
  pass "an exact allow entry clears a required string in added lines and never in prose"
}

test_generic_home_paths_pass_in_added_lines_only() {
  local dir rc=0 generic own line
  dir=$(make_env generic-paths cedar-box.local mira_acct)
  init_repo "$dir/repo"
  git -C "$dir/repo" checkout -q -b feature/generic
  generic=$(printf 'config=%s.config/app\nci=%s/runner/work\nmac=%s/elena/x\n' \
    "$TILDE_PREFIX" "$HOME_ROOT" "$USERS_ROOT")
  printf '%s\n' "$generic" >> "$dir/repo/app.txt"
  git -C "$dir/repo" commit -qam 'Add default locations'

  run_check "$dir" --repo "$dir/repo" --base main || rc=$?
  [ "$rc" -eq 0 ] || fail "generic home paths in added lines must pass, got $rc: $(cat "$dir/out")"

  printf '%s\n' "$generic" > "$dir/pr-body.md"
  rc=0
  run_check "$dir" --no-git --pr-body-file "$dir/pr-body.md" || rc=$?
  [ "$rc" -eq 1 ] || fail "generic home paths in prose must fail, got $rc"
  for line in 1 2 3; do
    assert_contains "$(cat "$dir/out")" "pr-body:$line: home-path" "generic path on prose line $line not caught"
  done

  own=$(printf 'a=%s/mira_home/cache\nb=%s/mira_acct/x\nc=%smira_acct/y\n' \
    "$HOME_ROOT" "$HOME_ROOT" "${TILDE_PREFIX%/}")
  printf '%s\n' "$own" > "$dir/repo/own.txt"
  git -C "$dir/repo" add own.txt
  git -C "$dir/repo" commit -qm 'Add local locations'
  rc=0
  run_check "$dir" --repo "$dir/repo" --base main --only home-path || rc=$?
  [ "$rc" -eq 1 ] || fail "this account's home in added lines must fail, got $rc"
  for line in 1 2 3; do
    assert_contains "$(cat "$dir/out")" "own.txt:$line: home-path" "own home on added line $line not caught"
  done
  pass "added lines flag only this account's home while prose flags any home path"
}

test_added_and_renamed_file_paths_are_checked() {
  local dir rc=0 empty_commit gone_commit
  dir=$(make_env file-paths cedar-box.local mira_acct)
  init_repo "$dir/repo"
  git -C "$dir/repo" checkout -q -b feature/paths
  : > "$dir/repo/notes-cedar-box.txt"
  git -C "$dir/repo" add notes-cedar-box.txt
  git -C "$dir/repo" commit -qm 'Add an empty file'
  empty_commit=$(git -C "$dir/repo" log -1 --format=%h)
  mkdir "$dir/repo/mira_acct"
  git -C "$dir/repo" mv app.txt mira_acct/config
  git -C "$dir/repo" commit -qm 'Move the app file'
  : > "$dir/repo/zz-cedar-box.bin"
  git -C "$dir/repo" add zz-cedar-box.bin
  git -C "$dir/repo" commit -qm 'Add a scratch file'
  gone_commit=$(git -C "$dir/repo" log -1 --format=%h)
  git -C "$dir/repo" rm -q zz-cedar-box.bin
  git -C "$dir/repo" commit -qm 'Drop the scratch file'

  run_check "$dir" --repo "$dir/repo" --base main || rc=$?
  [ "$rc" -eq 1 ] || fail "private file paths should exit 1, got $rc (err=$(cat "$dir/err"))"
  grep -qx 'added file path:1: account-name' "$dir/out" || fail "renamed path not caught: $(cat "$dir/out")"
  grep -qx 'added file path:2: host-name' "$dir/out" || fail "empty file path not caught: $(cat "$dir/out")"
  grep -qx "commit $empty_commit added file path:1: host-name" "$dir/out" \
    || fail "path added by a commit not caught: $(cat "$dir/out")"
  grep -qx "commit $gone_commit added file path:1: host-name" "$dir/out" \
    || fail "path removed by a later commit not caught: $(cat "$dir/out")"
  assert_not_contains "$(cat "$dir/out" "$dir/err")" "cedar-box" "host name in a path leaked to output"
  assert_not_contains "$(cat "$dir/out" "$dir/err")" "mira_acct" "account name in a path leaked to output"
  pass "added and renamed file paths are checked, including later-removed ones, without printing them"
}

test_base_prefers_the_remote_ref() {
  local dir rc=0
  dir=$(make_env remote-base cedar-box.local mira_acct)
  init_repo "$dir/repo"
  printf 'upstream line\n' >> "$dir/repo/app.txt"
  git -C "$dir/repo" commit -qam 'Upstream change on cedar-box'
  git -C "$dir/repo" update-ref refs/remotes/origin/main HEAD
  git -C "$dir/repo" checkout -q -b feature/fresh
  git -C "$dir/repo" branch -q -f main HEAD~1
  printf 'clean\n' >> "$dir/repo/app.txt"
  git -C "$dir/repo" commit -qam 'Clean branch commit'

  run_check "$dir" --repo "$dir/repo" --base main || rc=$?
  [ "$rc" -eq 0 ] || fail "commits already on origin/<base> must not be checked, got $rc: $(cat "$dir/out")"
  pass "--base prefers the remote ref over a local branch that is behind"
}

test_base_scoping_and_pr_commits_json_and_broken_list() {
  local dir rc=0
  dir=$(make_env scoping cedar-box.local mira_acct)
  init_repo "$dir/repo"
  # Pre-existing base line carrying the host name must NOT fail base..HEAD.
  printf 'legacy cedar-box reference already on base\n' >> "$dir/repo/app.txt"
  git -C "$dir/repo" add app.txt
  git -C "$dir/repo" commit -q -m 'Pre-existing base commit on cedar-box'

  git -C "$dir/repo" checkout -q -b feature/scoped
  printf 'clean addition only\n' >> "$dir/repo/app.txt"
  git -C "$dir/repo" add app.txt
  git -C "$dir/repo" commit -q -m 'Clean branch commit'

  run_check "$dir" --repo "$dir/repo" --base main || rc=$?
  [ "$rc" -eq 0 ] || fail "pre-existing base lines must not trigger base..HEAD check (rc=$rc): $(cat "$dir/out")"

  # Paginated concatenated PR commits JSON catches commit message findings.
  cat > "$dir/commits.json" <<'EOF'
[{"sha":"aaaa11122223333","commit":{"message":"Clean first commit"}}]
[{"sha":"bbbb44455556666","commit":{"message":"Second commit\nBuilt on cedar-box"}}]
EOF
  rc=0
  run_check "$dir" --no-git --pr-commits-json "$dir/commits.json" || rc=$?
  [ "$rc" -eq 1 ] || fail "paginated PR commits JSON should catch host name (rc=$rc)"
  assert_contains "$(cat "$dir/out")" "commit bbbb444:2: host-name" "paginated commit finding missing short sha and line"
  assert_not_contains "$(cat "$dir/out" "$dir/err")" "cedar-box" "host name leaked from commits JSON"

  # Broken symlink private list fails closed with exit 2.
  ln -s "$dir/does-not-exist" "$dir/home/config/public-privacy-deny"
  rc=0
  run_check "$dir" --no-git --pr-title "Clean title" || rc=$?
  [ "$rc" -eq 2 ] || fail "broken symlink public-privacy-deny must fail closed with exit 2, got $rc"
  pass "base..HEAD scoping, paginated PR commits JSON, and fail-closed private list work"
}

test_unusual_added_lines_and_paths() {
  local dir rc=0
  dir=$(make_env unusual cedar-box.local mira_acct)
  init_repo "$dir/repo"
  git -C "$dir/repo" checkout -q -b feature/unusual
  # Added lines that look like diff syntax, or that hold a form feed or CR.
  printf 'initial line on base\n++ built on cedar-box\nplain\n@@ -1 +1 @@ cedar-box\nx\fcedar-box\ny\rcedar-box\n' \
    > "$dir/repo/app.txt"
  printf 'by mira_acct\n' > "$dir/repo/cedar-box.txt"
  git -C "$dir/repo" add app.txt cedar-box.txt
  git -C "$dir/repo" commit -q -m 'Add unusual lines'

  run_check "$dir" --repo "$dir/repo" --base main --task task-1 || rc=$?
  [ "$rc" -eq 1 ] || fail "unusual added lines should exit 1, got $rc (err=$(cat "$dir/err"))"
  for line in 2 4 5 6; do
    assert_contains "$(cat "$dir/out")" "app.txt:$line: host-name" "unusual added line $line not caught"
  done
  assert_contains "$(cat "$dir/out")" "path withheld" "finding in a privately named file not reported"
  assert_contains "$(cat "$dir/out")" ":1: account-name" "finding in a privately named file lost its line and kind"
  assert_not_contains "$(cat "$dir/out" "$dir/err")" "cedar-box" "host name in a file path leaked to output"
  assert_contains "$(cat "$dir/err")" "copied-intent was not checked" "missing brief must be announced"
  pass "diff-like and control-character lines are checked, and private file paths are withheld"
}

test_value_removed_by_later_commit_is_caught() {
  local dir rc=0 added
  dir=$(make_env add-remove cedar-box.local mira_acct)
  init_repo "$dir/repo"
  git -C "$dir/repo" checkout -q -b feature/add-remove
  printf 'initial line on base\nplain\nbuilt on cedar-box\n' > "$dir/repo/app.txt"
  git -C "$dir/repo" commit -qam 'Add build note'
  added=$(git -C "$dir/repo" log -1 --format=%h)
  printf 'initial line on base\nplain\n' > "$dir/repo/app.txt"
  git -C "$dir/repo" commit -qam 'Drop build note'

  run_check "$dir" --repo "$dir/repo" --base main || rc=$?
  [ "$rc" -eq 1 ] || fail "a value removed by a later commit should exit 1, got $rc (err=$(cat "$dir/err"))"
  assert_equals "commit $added app.txt:3: host-name" "$(cat "$dir/out")" \
    "add-then-remove must report exactly the adding commit, file, line, and kind"
  assert_not_contains "$(cat "$dir/out" "$dir/err")" "cedar-box" "removed host name leaked to output"
  pass "a value added in one commit and removed in a later one is caught at the adding commit"
}

test_merge_of_base_is_not_flagged() {
  local dir rc=0 merge
  dir=$(make_env merge-base cedar-box.local mira_acct)
  init_repo "$dir/repo"
  git -C "$dir/repo" checkout -q -b feature/merge
  printf 'branch line\n' > "$dir/repo/app.txt"
  git -C "$dir/repo" commit -qam 'Clean branch change'
  git -C "$dir/repo" checkout -q main
  printf 'base says cedar-box\n' > "$dir/repo/app.txt"
  printf 'also cedar-box\n' > "$dir/repo/other.txt"
  git -C "$dir/repo" add app.txt other.txt
  git -C "$dir/repo" commit -qm 'Base change naming cedar-box'
  git -C "$dir/repo" checkout -q feature/merge
  git -C "$dir/repo" merge -q main >/dev/null 2>&1 && fail "fixture merge should conflict"

  # Resolution keeps both sides: base's own line must stay unreported.
  printf 'base says cedar-box\nbranch line\n' > "$dir/repo/app.txt"
  git -C "$dir/repo" add app.txt
  git -C "$dir/repo" commit -qm 'Merge base'
  run_check "$dir" --repo "$dir/repo" --base main || rc=$?
  [ "$rc" -eq 0 ] || fail "lines merged in from base must not be flagged (rc=$rc): $(cat "$dir/out" "$dir/err")"

  # A line written in the merge itself is the branch's own, even if removed later.
  printf 'base says cedar-box\nbranch line\nmira_acct resolved this\n' > "$dir/repo/app.txt"
  git -C "$dir/repo" commit -qa --amend -m 'Merge base'
  merge=$(git -C "$dir/repo" log -1 --format=%h)
  printf 'base says cedar-box\nbranch line\n' > "$dir/repo/app.txt"
  git -C "$dir/repo" commit -qam 'Tidy'
  rc=0
  run_check "$dir" --repo "$dir/repo" --base main || rc=$?
  [ "$rc" -eq 1 ] || fail "a line written in the merge should exit 1, got $rc"
  assert_equals "commit $merge app.txt:3: account-name" "$(cat "$dir/out")" \
    "only the line written in the merge must be reported"
  pass "lines from a merge of base are not flagged, and lines written in the merge are"
}

test_files_git_calls_binary_are_still_read() {
  local dir rc=0
  dir=$(make_env binary-text cedar-box.local mira_acct)
  init_repo "$dir/repo"
  git -C "$dir/repo" checkout -q -b feature/binary
  printf '*.snap -diff\n' > "$dir/repo/.gitattributes"
  printf 'built on cedar-box\n' > "$dir/repo/x.snap"
  printf 'b\0y\0 \0m\0i\0r\0a\0_\0a\0c\0c\0t\0\n\0' > "$dir/repo/wide.txt"
  git -C "$dir/repo" add .gitattributes x.snap wide.txt
  git -C "$dir/repo" commit -q -m 'Add generated files'

  run_check "$dir" --repo "$dir/repo" --base main || rc=$?
  [ "$rc" -eq 1 ] || fail "files git calls binary should be checked, got $rc (err=$(cat "$dir/err"))"
  assert_contains "$(cat "$dir/out")" "x.snap:1: host-name" "a -diff file was not read"
  assert_contains "$(cat "$dir/out")" "wide.txt:1: account-name" "UTF-16 text was not read"
  pass "files git would show as binary are still read line by line"
}

test_internal_failure_is_not_a_finding() {
  local dir rc=0
  dir=$(make_env internal-failure)
  rm -f "$dir/fakebin/python3"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$dir/fakebin/python3"
  chmod +x "$dir/fakebin/python3"
  run_check "$dir" --no-git --pr-title "Clean title" || rc=$?
  [ "$rc" -eq 2 ] || fail "a crashed matcher must exit 2, got $rc"

  rc=0
  TMPDIR="$dir/absent" run_check "$dir" --no-git --pr-title "Clean title" || rc=$?
  [ "$rc" -eq 2 ] || fail "an unusable TMPDIR must exit 2, got $rc"
  pass "an internal failure exits 2, never the findings status"
}

test_files_git_calls_binary_are_still_read
test_internal_failure_is_not_a_finding
test_clean_paraphrase_passes
test_copied_intent_caught_without_printing
test_paths_host_account_and_private_list_caught_without_printing
test_captain_allow_list_is_the_only_way_past
test_allow_entry_clears_a_required_string_in_added_lines_only
test_generic_home_paths_pass_in_added_lines_only
test_added_and_renamed_file_paths_are_checked
test_base_prefers_the_remote_ref
test_base_scoping_and_pr_commits_json_and_broken_list
test_unusual_added_lines_and_paths
test_value_removed_by_later_commit_is_caught
test_merge_of_base_is_not_flagged

echo "all fm-public-privacy-check tests passed"
