#!/usr/bin/env bash
# Behavior tests for bin/fm-private-names.sh: added lines, added/renamed file
# names, commit messages, base-line exclusion, ERE/case-insensitivity/comment
# handling, public vs private repository visibility, unconfigured notice,
# unreadable or invalid list refusal, and --diff stdin mode. All tests use
# made-up lists and made-up names.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-private-names)
SCRIPT="$ROOT/bin/fm-private-names.sh"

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

test_unconfigured_and_unreadable_list() {
  local h="$TMP_ROOT/home-cfg" r out rc
  mkdir -p "$h/config"
  r=$(make_repo cfg)
  printf 'clean\n' >> "$r/base.txt"
  git -C "$r" add base.txt && git -C "$r" commit -qm "clean change"

  out=$(METAFORGE_DENYLIST='' FM_HOME="$h" FM_CONFIG_OVERRIDE="$h/config" \
    bash "$SCRIPT" "$r" main..HEAD 2>&1); rc=$?
  expect_code 0 "$rc" "unconfigured list must exit 0"
  assert_contains "$out" "no private-names list configured" "unconfigured list prints one notice"
  assert_equals 1 "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" "unconfigured notice is one line"

  # Configured via env var but missing -> refuse.
  out=$(METAFORGE_DENYLIST="$TMP_ROOT/does-not-exist" FM_HOME="$h" FM_CONFIG_OVERRIDE="$h/config" \
    bash "$SCRIPT" "$r" main..HEAD 2>&1); rc=$?
  expect_code 1 "$rc" "missing env list must refuse"
  assert_contains "$out" "cannot be read" "missing env list explains refusal"

  # Configured via config/private-names-list pointing to missing file -> refuse.
  printf '%s\n' "$TMP_ROOT/also-missing" > "$h/config/private-names-list"
  out=$(METAFORGE_DENYLIST='' FM_HOME="$h" FM_CONFIG_OVERRIDE="$h/config" \
    bash "$SCRIPT" "$r" main..HEAD 2>&1); rc=$?
  expect_code 1 "$rc" "missing config list target must refuse"

  # Configured via config/private-names-list with invalid regex -> refuse without leaking pattern.
  printf 'unclosed[bracket-marker\n' > "$TMP_ROOT/bad-regex.txt"
  printf '%s\n' "$TMP_ROOT/bad-regex.txt" > "$h/config/private-names-list"
  out=$(METAFORGE_DENYLIST='' FM_HOME="$h" FM_CONFIG_OVERRIDE="$h/config" \
    bash "$SCRIPT" "$r" main..HEAD 2>&1); rc=$?
  expect_code 1 "$rc" "invalid regex must refuse"
  assert_not_contains "$out" "bracket-marker" "invalid regex refusal must never print the entry"

  pass "unconfigured list skips with one notice; unreadable or invalid configured list refuses"
}

test_added_lines_base_exclusion_and_no_leak() {
  local h="$TMP_ROOT/home-lines" r list out rc
  mkdir -p "$h/config"
  r=$(make_repo lines)
  list=$(make_list lines)

  # Touching another line in a file whose base already holds zircon-vault must pass.
  printf 'ordinary line\n' >> "$r/base.txt"
  git -C "$r" add base.txt && git -C "$r" commit -qm "harmless append"
  out=$(METAFORGE_DENYLIST="$list" FM_HOME="$h" FM_CONFIG_OVERRIDE="$h/config" \
    bash "$SCRIPT" "$r" main..HEAD 2>&1); rc=$?
  expect_code 0 "$rc" "base-only match must never count"
  assert_equals "" "$out" "clean branch prints nothing"

  # Even when base moves ahead and deletes a line, a line still on merge-base must not count.
  git -C "$r" checkout -q main
  printf 'line1\nline3\n' > "$r/base.txt"
  git -C "$r" add base.txt && git -C "$r" commit -qm "base cleanup"
  git -C "$r" checkout -q fm/work
  out=$(METAFORGE_DENYLIST="$list" FM_HOME="$h" FM_CONFIG_OVERRIDE="$h/config" \
    bash "$SCRIPT" "$r" main..HEAD 2>&1); rc=$?
  expect_code 0 "$rc" "line already on merge-base must never count when base moved"

  # Adding lines with different case / ERE patterns must stop and print only file:line.
  printf 'ok\nAdded ZIRCON-VAULT here\nstill ok\nref PLUTO42 end\n' > "$r/new.txt"
  git -C "$r" add new.txt && git -C "$r" commit -qm "add file"
  out=$(METAFORGE_DENYLIST='' FM_HOME="$h" FM_CONFIG_OVERRIDE="$h/config" \
    bash -c 'printf "%s\n" "$1" > "$2/config/private-names-list" && "$3" "$4" main..HEAD' _ "$list" "$h" "$SCRIPT" "$r" 2>&1); rc=$?
  expect_code 1 "$rc" "added lines matching list must refuse"
  assert_equals $'new.txt:2\nnew.txt:4' "$out" "output must be exact file:line only"
  assert_not_contains "$out" "ZIRCON" "output must never include matched text"
  assert_not_contains "$out" "PLUTO" "output must never include matched ERE text"

  pass "added lines are caught by ERE/case-insensitively, base lines excluded, output is file:line only"
}

test_filenames_and_commit_messages() {
  local h="$TMP_ROOT/home-meta" r list out rc sha
  mkdir -p "$h/config"
  r=$(make_repo meta)
  list=$(make_list meta)

  # Empty new file with matching filename.
  : > "$r/doc-cobalt_secret.txt"
  git -C "$r" add . && git -C "$r" commit -qm "empty file"
  out=$(METAFORGE_DENYLIST="$list" FM_HOME="$h" FM_CONFIG_OVERRIDE="$h/config" \
    bash "$SCRIPT" "$r" main..HEAD 2>&1); rc=$?
  expect_code 1 "$rc" "added filename matching list must refuse"
  assert_equals "(added-file-name):0" "$out" "matching filename must be redacted"
  assert_not_contains "$out" "cobalt_secret" "matching filename must never be printed"

  # Commit message matching list.
  r=$(make_repo msg)
  printf 'clean\n' > "$r/clean.txt"
  git -C "$r" add clean.txt && git -C "$r" commit -qm $'clean subject\n\nmentions Pluto99 in body'
  sha=$(git -C "$r" rev-parse --short HEAD)
  out=$(METAFORGE_DENYLIST="$list" FM_HOME="$h" FM_CONFIG_OVERRIDE="$h/config" \
    bash "$SCRIPT" "$r" main..HEAD 2>&1); rc=$?
  expect_code 1 "$rc" "matching commit message must refuse"
  assert_equals "commit:$sha:3" "$out" "commit message hit reports commit:sha:line only"
  assert_not_contains "$out" "Pluto99" "commit message text must never be printed"

  pass "matching added filenames and commit messages refuse without printing any private name"
}

test_public_vs_private_visibility() {
  local h="$TMP_ROOT/home-vis" r list fakebin out rc
  mkdir -p "$h/config"
  r=$(make_repo vis)
  list=$(make_list vis)
  git -C "$r" remote add origin "git@github.com:example/sample.git"
  printf 'zircon-vault\n' > "$r/hit.txt"
  git -C "$r" add hit.txt && git -C "$r" commit -qm "hit"

  fakebin=$(fm_fakebin "$TMP_ROOT/gh-vis")
  cat > "$fakebin/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$FAKE_GH_PRIVATE"
SH
  chmod +x "$fakebin/gh"

  # Private GitHub repo -> skipped (exit 0).
  out=$(PATH="$fakebin:$PATH" FAKE_GH_PRIVATE=true METAFORGE_DENYLIST="$list" \
    FM_HOME="$h" FM_CONFIG_OVERRIDE="$h/config" bash "$SCRIPT" "$r" main..HEAD 2>&1); rc=$?
  expect_code 0 "$rc" "private GitHub repo must skip check"

  # Public GitHub repo -> checked and refused.
  out=$(PATH="$fakebin:$PATH" FAKE_GH_PRIVATE=false METAFORGE_DENYLIST="$list" \
    FM_HOME="$h" FM_CONFIG_OVERRIDE="$h/config" bash "$SCRIPT" "$r" main..HEAD 2>&1); rc=$?
  expect_code 1 "$rc" "public GitHub repo must refuse"
  assert_equals "hit.txt:1" "$out" "public GitHub repo reports file:line"

  # Unreadable visibility -> fail closed and check.
  out=$(PATH="$fakebin:$PATH" FAKE_GH_PRIVATE='' METAFORGE_DENYLIST="$list" \
    FM_HOME="$h" FM_CONFIG_OVERRIDE="$h/config" bash "$SCRIPT" "$r" main..HEAD 2>&1); rc=$?
  expect_code 1 "$rc" "unknown visibility must fail closed and refuse"
  assert_equals "hit.txt:1" "$out" "unknown visibility reports file:line"

  pass "private GitHub repos skip; public and unknown-visibility repos are checked"
}

test_diff_stdin_mode_with_context_and_tricky_lines() {
  local h="$TMP_ROOT/home-diff" list out rc commits="$TMP_ROOT/commits.txt" diff_f="$TMP_ROOT/sample.diff"
  mkdir -p "$h/config"
  list=$(make_list diff)
  cat > "$commits" <<'EOF'
===COMMIT abc12345===
normal subject
body with pluto7
EOF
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
DIFF
  out=$(METAFORGE_DENYLIST="$list" FM_HOME="$h" FM_CONFIG_OVERRIDE="$h/config" \
    bash "$SCRIPT" --diff --commits-file "$commits" < "$diff_f" 2>&1); rc=$?
  expect_code 1 "$rc" "--diff mode must refuse on added line and commit message"
  assert_equals $'app.txt:3\ncommit:abc12345:2' "$out" "--diff mode tracks exact line numbers and ignores context/removed lines"
  assert_not_contains "$out" "cobalt_secret" "--diff mode never prints matched content"
  assert_not_contains "$out" "pluto7" "--diff mode never prints commit message content"

  pass "--diff mode parses context hunks, tricky ++ lines, and commits without leaking names"
}

test_unconfigured_and_unreadable_list
test_added_lines_base_exclusion_and_no_leak
test_filenames_and_commit_messages
test_public_vs_private_visibility
test_diff_stdin_mode_with_context_and_tricky_lines

echo '# all fm-private-names tests passed'
