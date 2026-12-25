#!/usr/bin/env bash
# Behavior tests for bin/fm-private-names.sh: added lines, added/renamed file
# names, commit messages, every commit of a range, base-line exclusion,
# ERE/case-insensitivity/comment handling, public vs private repository
# visibility, user diff settings, unconfigured notice, unreadable or invalid
# list refusal, --diff stdin mode, and the per-task pre-push hook. All tests use
# made-up lists and made-up names.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-private-names)
SCRIPT="$ROOT/bin/fm-private-names.sh"

# pn <home> <list-path|''> [script args...]; '' leaves the home unconfigured.
pn() {
  local h=$1 list=$2
  shift 2
  mkdir -p "$h/config"
  rm -f "$h/config/private-names-list"
  [ -z "$list" ] || printf '%s\n' "$list" > "$h/config/private-names-list"
  FM_HOME="$h" FM_CONFIG_OVERRIDE="$h/config" bash "$SCRIPT" "$@" 2>&1
}

make_repo() {  # <name>
  local r="$TMP_ROOT/repo-$1"
  mkdir -p "$r"
  git -C "$r" init -q -b main
  git -C "$r" config user.email test@example.test
  git -C "$r" config user.name Test
  printf 'line1\npreexisting zircon-vault line\nline3\n' > "$r/base.txt"
  git -C "$r" add base.txt && git -C "$r" commit -qm "initial commit"
  git -C "$r" update-ref refs/remotes/origin/main HEAD
  git -C "$r" checkout -qb fm/work
  printf '%s\n' "$r"
}

make_list() {  # <name>
  local f="$TMP_ROOT/list-$1.txt"
  cat > "$f" <<'LIST'
# comment line

  # indented comment
zircon-vault
pluto[0-9]+
cobalt_secret
LIST
  printf '%s\n' "$f"
}

commit_all() {  # <repo> <message>
  git -C "$1" add -A && git -C "$1" commit -qm "$2"
}

test_unconfigured_and_unreadable_list() {
  local h="$TMP_ROOT/home-cfg" r out rc
  r=$(make_repo cfg)
  printf 'clean\n' >> "$r/base.txt"
  commit_all "$r" "clean change"

  out=$(pn "$h" '' "$r" main..HEAD); rc=$?
  expect_code 0 "$rc" "unconfigured list must exit 0"
  assert_contains "$out" "no private-names list configured" "unconfigured list prints one notice"
  assert_equals 1 "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" "unconfigured notice is one line"

  out=$(pn "$h" "$TMP_ROOT/does-not-exist" "$r" main..HEAD); rc=$?
  expect_code 1 "$rc" "missing list target must refuse"
  assert_contains "$out" "cannot be read" "missing list explains refusal"

  printf 'unclosed[bracket-marker\n' > "$TMP_ROOT/bad-regex.txt"
  out=$(pn "$h" "$TMP_ROOT/bad-regex.txt" "$r" main..HEAD); rc=$?
  expect_code 1 "$rc" "invalid regex must refuse"
  assert_not_contains "$out" "bracket-marker" "invalid regex refusal must never print the entry"

  pass "unconfigured list skips with one notice; unreadable or invalid configured list refuses"
}

test_added_lines_base_exclusion_and_no_leak() {
  local h="$TMP_ROOT/home-lines" r list out rc
  r=$(make_repo lines)
  list=$(make_list lines)

  # Touching another line in a file whose base already holds zircon-vault must pass.
  printf 'ordinary line\n' >> "$r/base.txt"
  commit_all "$r" "harmless append"
  out=$(pn "$h" "$list" "$r" main..HEAD); rc=$?
  expect_code 0 "$rc" "base-only match must never count"
  assert_equals "" "$out" "clean branch prints nothing"

  # Even when base moves ahead and deletes a line, a line still on merge-base must not count.
  git -C "$r" checkout -q main
  printf 'line1\nline3\n' > "$r/base.txt"
  commit_all "$r" "base cleanup"
  git -C "$r" checkout -q fm/work
  out=$(pn "$h" "$list" "$r" main..HEAD); rc=$?
  expect_code 0 "$rc" "line already on merge-base must never count when base moved"

  # Adding lines with different case / ERE patterns must stop and print only file:line.
  printf 'ok\nAdded ZIRCON-VAULT here\nstill ok\nref PLUTO42 end\n' > "$r/new.txt"
  commit_all "$r" "add file"
  out=$(pn "$h" "$list" "$r" main..HEAD); rc=$?
  expect_code 1 "$rc" "added lines matching list must refuse"
  assert_equals $'new.txt:2\nnew.txt:4' "$out" "output must be exact file:line only"

  pass "added lines are caught by ERE/case-insensitively, base lines excluded, output is file:line only"
}

# A push publishes every commit, so a later commit cannot undo an earlier one.
test_every_commit_of_the_range_is_checked() {
  local h="$TMP_ROOT/home-history" r list out rc
  r=$(make_repo history)
  list=$(make_list history)
  printf 'ok\nzircon-vault\n' > "$r/temp.txt"
  commit_all "$r" "add"
  git -C "$r" rm -q temp.txt && git -C "$r" commit -qm "remove again"
  out=$(pn "$h" "$list" "$r" main..HEAD); rc=$?
  expect_code 1 "$rc" "a name added then removed is still published"
  assert_equals "temp.txt:2" "$out" "the earlier commit's line is reported"

  # A name written only while resolving a merge is published too.
  r=$(make_repo merge-resolution)
  printf 'ours\n' > "$r/both.txt"
  commit_all "$r" "ours"
  git -C "$r" checkout -q main
  printf 'theirs\n' > "$r/both.txt"
  commit_all "$r" "theirs"
  git -C "$r" checkout -q fm/work
  git -C "$r" merge -q main >/dev/null 2>&1 && fail "fixture merge must conflict"
  printf 'resolved\ncobalt_secret\n' > "$r/both.txt"
  commit_all "$r" "resolve"
  out=$(pn "$h" "$list" "$r" main..HEAD); rc=$?
  expect_code 1 "$rc" "a name added by a merge resolution must refuse"
  assert_equals "both.txt:2" "$out" "merge resolution reports file:line"

  pass "every commit of the range is checked, merge resolutions included"
}

test_user_diff_settings_and_awkward_paths() {
  local h="$TMP_ROOT/home-paths" r list out rc
  r=$(make_repo paths)
  list=$(make_list paths)
  git -C "$r" config diff.noprefix true
  git -C "$r" config log.showSignature true
  printf '*.dat -diff\n' > "$r/.gitattributes"
  printf 'zircon-vault\n' > "$r/blob.dat"
  printf 'zircon-vault\n' > "$r/with space.txt"
  printf 'zircon-vault\n' > "$r/quo\"te.txt"
  commit_all "$r" "awkward files"
  out=$(pn "$h" "$list" "$r" main..HEAD); rc=$?
  expect_code 1 "$rc" "user diff settings must not hide added lines"
  assert_equals $'blob.dat:1\nquo"te.txt:1\nwith space.txt:1' "$(printf '%s\n' "$out" | sort)" \
    "binary-marked, quoted, and spaced paths report file:line"

  pass "diff settings, -diff attributes, and awkward paths still report file:line"
}

test_filenames_and_commit_messages() {
  local h="$TMP_ROOT/home-meta" r list out rc sha
  r=$(make_repo meta)
  list=$(make_list meta)

  # Empty new file with matching filename.
  : > "$r/doc-cobalt_secret.txt"
  commit_all "$r" "empty file"
  out=$(pn "$h" "$list" "$r" main..HEAD); rc=$?
  expect_code 1 "$rc" "added filename matching list must refuse"
  assert_equals "(added-file-name):0" "$out" "matching filename must be redacted"

  # Commit message matching list.
  r=$(make_repo msg)
  printf 'clean\n' > "$r/clean.txt"
  commit_all "$r" $'clean subject\n\nmentions Pluto99 in body'
  sha=$(git -C "$r" rev-parse --short HEAD)
  out=$(pn "$h" "$list" "$r" main..HEAD); rc=$?
  expect_code 1 "$rc" "matching commit message must refuse"
  assert_equals "commit:$sha:3" "$out" "commit message hit reports commit:sha:line only"

  pass "matching added filenames and commit messages refuse without printing any private name"
}

test_public_vs_private_visibility() {
  local h="$TMP_ROOT/home-vis" r list fakebin out rc
  r=$(make_repo vis)
  list=$(make_list vis)
  git -C "$r" remote add origin "git@github.com:example/sample.git"
  printf 'zircon-vault\n' > "$r/hit.txt"
  commit_all "$r" "hit"

  fakebin=$(fm_fakebin "$TMP_ROOT/gh-vis")
  cat > "$fakebin/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$FAKE_GH_PRIVATE"
SH
  chmod +x "$fakebin/gh"

  # Private GitHub repo -> skipped (exit 0).
  out=$(PATH="$fakebin:$PATH" FAKE_GH_PRIVATE=true pn "$h" "$list" "$r" main..HEAD); rc=$?
  expect_code 0 "$rc" "private GitHub repo must skip check"

  # Public GitHub repo -> checked and refused.
  out=$(PATH="$fakebin:$PATH" FAKE_GH_PRIVATE=false pn "$h" "$list" "$r" main..HEAD); rc=$?
  expect_code 1 "$rc" "public GitHub repo must refuse"
  assert_equals "hit.txt:1" "$out" "public GitHub repo reports file:line"

  # Unreadable visibility -> fail closed and check.
  out=$(PATH="$fakebin:$PATH" FAKE_GH_PRIVATE='' pn "$h" "$list" "$r" main..HEAD); rc=$?
  expect_code 1 "$rc" "unknown visibility must fail closed and refuse"
  assert_equals "hit.txt:1" "$out" "unknown visibility reports file:line"

  pass "private GitHub repos skip; public and unknown-visibility repos are checked"
}

test_diff_stdin_mode_with_context_and_tricky_lines() {
  local h="$TMP_ROOT/home-diff" list out rc commits="$TMP_ROOT/commits.txt" diff_f="$TMP_ROOT/sample.diff"
  list=$(make_list diff)
  printf '\001commit:abc12345\nnormal subject\nbody with pluto7\n' > "$commits"
  cat > "$diff_f" <<'DIFF'
diff --git a/app.txt b/app.txt
--- a/app.txt
+++ b/app.txt
@@ -1,3 +1,5 @@
 preexisting zircon-vault context line
-removed zircon-vault line
+++ b/fake-header-inside-hunk
+added cobalt_secret line
 trailing context
diff --git "a/caf\303\251.txt" "b/caf\303\251.txt"
--- "a/caf\303\251.txt"
+++ "b/caf\303\251.txt"
@@ -0,0 +1 @@
+pluto3
DIFF
  out=$(pn "$h" "$list" --diff --commits-file "$commits" < "$diff_f"); rc=$?
  expect_code 1 "$rc" "--diff mode must refuse on added line and commit message"
  assert_equals $'app.txt:3\ncaf\303\251.txt:1\ncommit:abc12345:2' "$out" \
    "--diff mode tracks exact line numbers and ignores context/removed lines"

  # A hunk that adds lines under a header it cannot read is refused, not skipped.
  printf '@@ -0,0 +1 @@\n+harmless\n' > "$diff_f"
  out=$(pn "$h" "$list" --diff < "$diff_f"); rc=$?
  expect_code 1 "$rc" "a hunk with no readable path must refuse"

  pass "--diff mode parses context hunks, quoted paths, tricky ++ lines, and commits without leaking names"
}

test_pre_push_hook() {
  local h="$TMP_ROOT/home-push" r list hooks="$TMP_ROOT/hooks-push" bare="$TMP_ROOT/push-origin.git" out rc
  local fork="$TMP_ROOT/push-fork.git"
  r=$(make_repo push)
  list=$(make_list push)
  git init -q --bare "$bare"
  git init -q --bare "$fork"
  git -C "$r" remote add origin "$bare"
  git -C "$r" remote add fork "$fork"
  git -C "$r" push -q origin main 2>/dev/null || fail "seeding origin failed"
  mkdir -p "$h/config"
  printf '%s\n' "$list" > "$h/config/private-names-list"
  FM_HOME="$h" FM_CONFIG_OVERRIDE="$h/config" "$ROOT/bin/fm-git-strip-ai-trailers.sh" install "$hooks" "$r" \
    || fail "install should succeed"
  printf '#!/usr/bin/env bash\ncat >> "%s"\n' "$TMP_ROOT/repo-pre-push.log" > "$r/.git/hooks/pre-push"
  chmod +x "$r/.git/hooks/pre-push"

  # History the destination's origin already publishes is not rechecked, also on
  # a remote with no tracking refs.
  printf 'clean\n' > "$r/clean.txt"
  commit_all "$r" "clean"
  out=$(git -C "$r" -c core.hooksPath="$hooks" push -q fork fm/work 2>&1); rc=$?
  expect_code 0 "$rc" "a clean branch must push: $out"
  assert_grep 'refs/heads/fm/work' "$TMP_ROOT/repo-pre-push.log" "the repository's own pre-push still gets the ref lines"

  printf 'zircon-vault\n' > "$r/leak.txt"
  commit_all "$r" "leak"
  git -C "$r" rm -q leak.txt && git -C "$r" commit -qm "fix-up"
  out=$(git -C "$r" -c core.hooksPath="$hooks" push -q origin fm/work 2>&1); rc=$?
  expect_code 1 "$rc" "a push carrying a private name must be refused"
  assert_contains "$out" 'leak.txt:1' "the refusal names file and line"
  assert_contains "$out" 'rewrite the unpushed commits' "the refusal says how to repair"
  assert_not_contains "$out" 'zircon-vault' "the refusal never prints the name"
  git -C "$bare" rev-parse --verify --quiet refs/heads/fm/work >/dev/null && fail "the refused push reached the remote"

  pass "the per-task pre-push hook refuses a private name before anything is pushed"
}

test_unconfigured_and_unreadable_list
test_added_lines_base_exclusion_and_no_leak
test_every_commit_of_the_range_is_checked
test_user_diff_settings_and_awkward_paths
test_filenames_and_commit_messages
test_public_vs_private_visibility
test_diff_stdin_mode_with_context_and_tricky_lines
test_pre_push_hook

echo '# all fm-private-names tests passed'
