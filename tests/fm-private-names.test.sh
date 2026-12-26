#!/usr/bin/env bash
# Behavior tests for bin/fm-private-names.sh: added lines, added/renamed file
# names, commit messages, every commit of a range, base-line exclusion,
# ERE/case-insensitivity/comment handling, public vs private repository
# visibility across GitHub/GitLab/Forgejo and local destinations, user diff
# settings, unconfigured notice, unreadable or invalid list refusal, --diff
# stdin mode, secondmate config inheritance, and the per-task pre-push hook.
# All tests use made-up lists and made-up names.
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

assert_findings() {  # <out> <expected-lines> <msg> [sort]
  local out=$1 exp=$2 msg=$3 do_sort=${4:-0} last body
  last=$(printf '%s\n' "$out" | tail -n 1)
  assert_contains "$last" "Use only when the line holds no real private name:" "$msg (missing allow warning)"
  assert_contains "$last" "fm-private-names.sh allow " "$msg (missing allow command)"
  assert_contains "$last" "--reason" "$msg (missing --reason in allow command)"
  body=$(printf '%s\n' "$out" | sed '$d')
  if [ "$do_sort" = 1 ]; then body=$(printf '%s\n' "$body" | sort); fi
  assert_equals "$exp" "$body" "$msg"
}

make_repo() {  # <name>
  local r="$TMP_ROOT/repo-$1"
  mkdir -p "$r"
  git -C "$r" init -q -b main
  git -C "$r" config user.email test@example.test
  git -C "$r" config user.name Test
  printf 'line1\npreexisting sample-shop line\nline3\n' > "$r/base.txt"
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
sample-shop
zircon-vault
pluto[0-9]+
cobalt_secret
acme[[:space:]]+corp
\<quartz\>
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
  local h="$TMP_ROOT/home-lines" r list out rc sha
  r=$(make_repo lines)
  list=$(make_list lines)

  # Touching another line in a file whose base already holds sample-shop must pass.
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

  # Adding lines with different case / ERE patterns must stop and print only commit:file:line.
  printf 'ok\nAdded SAMPLE-SHOP here\nstill ok\nref PLUTO42 end\nAcme  Corp\na\rQUARTZ\n' > "$r/new.txt"
  commit_all "$r" "add file"
  sha=$(git -C "$r" rev-parse --short HEAD)
  out=$(pn "$h" "$list" "$r" main..HEAD); rc=$?
  expect_code 1 "$rc" "added lines matching list must refuse"
  assert_findings "$out" "$sha:new.txt:2"$'\n'"$sha:new.txt:4"$'\n'"$sha:new.txt:5"$'\n'"$sha:new.txt:6" "output must be exact commit:file:line only"
  assert_not_contains "$out" "SAMPLE-SHOP" "output must never print the private name"

  pass "added lines are caught by ERE/case-insensitively, base lines excluded, output is commit:file:line only"
}

# A push publishes every commit, so a later commit cannot undo an earlier one.
test_every_commit_of_the_range_is_checked() {
  local h="$TMP_ROOT/home-history" r list out rc sha
  r=$(make_repo history)
  list=$(make_list history)
  printf 'ok\nsample-shop\n' > "$r/temp.txt"
  commit_all "$r" "add"
  sha=$(git -C "$r" rev-parse --short HEAD)
  git -C "$r" rm -q temp.txt && git -C "$r" commit -qm "remove again"
  out=$(pn "$h" "$list" "$r" main..HEAD); rc=$?
  expect_code 1 "$rc" "a name added then removed is still published"
  assert_findings "$out" "$sha:temp.txt:2" "the earlier commit's line is reported"
  assert_not_contains "$out" "sample-shop" "refusal must never print the name"

  # A name written only while resolving a merge is published too.
  r=$(make_repo merge-resolution)
  printf 'ours\n' > "$r/both.txt"
  commit_all "$r" "ours"
  git -C "$r" checkout -q main
  printf 'theirs\n' > "$r/both.txt"
  commit_all "$r" "theirs"
  git -C "$r" checkout -q fm/work
  git -C "$r" merge -q main >/dev/null 2>&1 && fail "fixture merge must conflict"
  printf 'resolved\nsample-shop\n' > "$r/both.txt"
  commit_all "$r" "resolve"
  sha=$(git -C "$r" rev-parse --short HEAD)
  out=$(pn "$h" "$list" "$r" main..HEAD); rc=$?
  expect_code 1 "$rc" "a name added by a merge resolution must refuse"
  assert_findings "$out" "$sha:both.txt:2" "merge resolution reports commit:file:line"

  pass "every commit of the range is checked, merge resolutions included"
}

test_user_diff_settings_and_awkward_paths() {
  local h="$TMP_ROOT/home-paths" r list out rc sha
  r=$(make_repo paths)
  list=$(make_list paths)
  git -C "$r" config diff.noprefix true
  git -C "$r" config diff.relative true
  git -C "$r" config log.showSignature true
  printf '*.dat -diff\n' > "$r/.gitattributes"
  printf 'sample-shop\n' > "$r/blob.dat"
  printf 'sample-shop\n' > "$r/with space.txt"
  printf 'sample-shop\n' > "$r/quo\"te.txt"
  commit_all "$r" "awkward files"
  sha=$(git -C "$r" rev-parse --short HEAD)
  out=$(pn "$h" "$list" "$r" main..HEAD); rc=$?
  expect_code 1 "$rc" "user diff settings must not hide added lines"
  assert_findings "$out" "$sha:blob.dat:1"$'\n'"$sha:quo\"te.txt:1"$'\n'"$sha:with space.txt:1" \
    "binary-marked, quoted, and spaced paths report commit:file:line" 1
  assert_not_contains "$out" "sample-shop" "refusal must never print the name"

  pass "diff settings, -diff attributes, and awkward paths still report commit:file:line"
}

test_filenames_and_commit_messages() {
  local h="$TMP_ROOT/home-meta" r list out rc sha
  r=$(make_repo meta)
  list=$(make_list meta)

  # Empty new file with matching filename.
  : > "$r/doc-sample-shop.txt"
  commit_all "$r" "empty file"
  out=$(pn "$h" "$list" "$r" main..HEAD); rc=$?
  expect_code 1 "$rc" "added filename matching list must refuse"
  assert_findings "$out" "(added-file-name):1" "matching filename must be redacted"
  assert_not_contains "$out" "sample-shop" "allow hint must never leak redacted filename"

  # Commit message matching list.
  r=$(make_repo msg)
  printf 'clean\n' > "$r/clean.txt"
  commit_all "$r" $'clean subject\n\nmentions Pluto99 in body'
  sha=$(git -C "$r" rev-parse --short HEAD)
  out=$(pn "$h" "$list" "$r" main..HEAD); rc=$?
  expect_code 1 "$rc" "matching commit message must refuse"
  assert_findings "$out" "commit:$sha:3" "commit message hit reports commit:sha:line only"

  pass "matching added filenames and commit messages refuse without printing any private name"
}

make_forge_vis_fakebin() {  # <dir>
  local fakebin
  fakebin=$(fm_fakebin "$1")
  cat > "$fakebin/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "${FAKE_GH_PRIVATE:-}"
SH
  cat > "$fakebin/glab" <<'SH'
#!/usr/bin/env bash
printf '{"visibility":"%s"}\n' "${FAKE_GLAB_VISIBILITY:-}"
SH
  cat > "$fakebin/tea" <<'SH'
#!/usr/bin/env bash
if [ "${1:-} ${2:-}" = "login list" ]; then
  printf '[{"name":"fj","url":"https://forgejo.example"}]\n'
  exit 0
fi
if [ -n "${FAKE_TEA_PRIVATE:-}" ]; then
  printf '{"private":%s}\n' "$FAKE_TEA_PRIVATE"
else
  printf '{}\n'
fi
SH
  chmod +x "$fakebin/gh" "$fakebin/glab" "$fakebin/tea"
  printf '%s\n' "$fakebin"
}

test_public_vs_private_visibility() {
  local h="$TMP_ROOT/home-vis" r list fakebin out rc sha
  list=$(make_list vis)
  fakebin=$(make_forge_vis_fakebin "$TMP_ROOT/forge-vis")

  # GitHub: private skips, public refuses, unknown fails closed.
  r=$(make_repo vis-gh)
  git -C "$r" remote add origin "git@github.com:example/sample.git"
  printf 'sample-shop\n' > "$r/hit.txt"
  commit_all "$r" "hit"
  sha=$(git -C "$r" rev-parse --short HEAD)

  out=$(PATH="$fakebin:$PATH" FAKE_GH_PRIVATE=true pn "$h" "$list" "$r" main..HEAD); rc=$?
  expect_code 0 "$rc" "private GitHub repo must skip check"
  out=$(PATH="$fakebin:$PATH" FAKE_GH_PRIVATE=false pn "$h" "$list" "$r" main..HEAD); rc=$?
  expect_code 1 "$rc" "public GitHub repo must refuse"
  assert_findings "$out" "$sha:hit.txt:1" "public GitHub repo reports commit:file:line"
  out=$(PATH="$fakebin:$PATH" FAKE_GH_PRIVATE='' pn "$h" "$list" "$r" main..HEAD); rc=$?
  expect_code 1 "$rc" "unknown GitHub visibility must fail closed and refuse"
  assert_findings "$out" "$sha:hit.txt:1" "unknown visibility reports commit:file:line"

  # GitLab: private skips, public or internal refuses.
  r=$(make_repo vis-gl)
  git -C "$r" remote add origin "https://gitlab.example/group/subgroup/proj.git"
  printf 'sample-shop\n' > "$r/hit.txt"
  commit_all "$r" "hit"
  sha=$(git -C "$r" rev-parse --short HEAD)

  out=$(PATH="$fakebin:$PATH" FAKE_GLAB_VISIBILITY=private pn "$h" "$list" "$r" main..HEAD); rc=$?
  expect_code 0 "$rc" "private GitLab repo must skip check"
  out=$(PATH="$fakebin:$PATH" FAKE_GLAB_VISIBILITY=public pn "$h" "$list" "$r" main..HEAD); rc=$?
  expect_code 1 "$rc" "public GitLab repo must refuse"
  assert_findings "$out" "$sha:hit.txt:1" "public GitLab repo reports commit:file:line"
  out=$(PATH="$fakebin:$PATH" FAKE_GLAB_VISIBILITY=internal pn "$h" "$list" "$r" main..HEAD); rc=$?
  expect_code 1 "$rc" "internal GitLab repo must refuse"

  # Forgejo: private skips, public or unreadable refuses.
  r=$(make_repo vis-fj)
  git -C "$r" remote add origin "ssh://git@forgejo.example:2222/owner/repo.git"
  printf 'sample-shop\n' > "$r/hit.txt"
  commit_all "$r" "hit"
  sha=$(git -C "$r" rev-parse --short HEAD)

  out=$(PATH="$fakebin:$PATH" FAKE_TEA_PRIVATE=true pn "$h" "$list" "$r" main..HEAD); rc=$?
  expect_code 0 "$rc" "private Forgejo repo must skip check"
  out=$(PATH="$fakebin:$PATH" FAKE_TEA_PRIVATE=false pn "$h" "$list" "$r" main..HEAD); rc=$?
  expect_code 1 "$rc" "public Forgejo repo must refuse"
  assert_findings "$out" "$sha:hit.txt:1" "public Forgejo repo reports commit:file:line"
  out=$(PATH="$fakebin:$PATH" FAKE_TEA_PRIVATE='' pn "$h" "$list" "$r" main..HEAD); rc=$?
  expect_code 1 "$rc" "unknown Forgejo visibility must fail closed and refuse"

  # --is-private exposes the same shared verdict directly.
  PATH="$fakebin:$PATH" FAKE_GLAB_VISIBILITY=private bash "$SCRIPT" --is-private --provider gitlab gitlab.example group/subgroup/proj
  expect_code 0 "$?" "--is-private recognizes private GitLab"
  PATH="$fakebin:$PATH" FAKE_TEA_PRIVATE=true bash "$SCRIPT" --is-private --provider forgejo forgejo.example owner/repo
  expect_code 0 "$?" "--is-private recognizes private Forgejo"
  PATH="$fakebin:$PATH" FAKE_TEA_PRIVATE=false bash "$SCRIPT" --is-private --provider forgejo forgejo.example owner/repo
  expect_code 1 "$?" "--is-private rejects public Forgejo"

  pass "private GitHub, GitLab, and Forgejo repos skip; public and unknown-visibility repos are checked"
}

test_diff_stdin_mode_with_context_and_tricky_lines() {
  local h="$TMP_ROOT/home-diff" list out rc commits="$TMP_ROOT/commits.txt" diff_f="$TMP_ROOT/sample.diff"
  list=$(make_list diff)
  printf '\001commit:abc12345\nnormal subject\nbody with pluto7\n' > "$commits"
  cat > "$diff_f" <<'DIFF'
From 1111111111111111111111111111111111111111 Mon Sep 17 00:00:00 2001
Subject: [PATCH] commit body quoting a hunk header

Example hunk in commit message must not break parsing:
@@ -1,1 +1,1 @@
---
diff --git a/app.txt b/app.txt
--- a/app.txt
+++ b/app.txt
@@ -1,3 +1,5 @@
 preexisting sample-shop context line
-removed sample-shop line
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
  assert_findings "$out" $'11111111:app.txt:3\n11111111:caf\303\251.txt:1\ncommit:abc12345:2' \
    "--diff mode tracks exact line numbers, ignores mbox commit headers and context/removed lines"

  # A hunk that adds lines under a header it cannot read is refused, not skipped.
  printf '@@ -0,0 +1 @@\n+harmless\n' > "$diff_f"
  out=$(pn "$h" "$list" --diff < "$diff_f"); rc=$?
  expect_code 1 "$rc" "a hunk with no readable path must refuse"

  # Two commits writing different text at one path and line are two findings.
  local sha
  for sha in 1 2; do
    printf 'From %040d Mon Sep 17 00:00:00 2001\n' 0 | tr 0 "$sha"
    printf 'diff --git a/f b/f\n--- a/f\n+++ b/f\n@@ -1,0 +2 @@\n+sample-shop text %s\n' "$sha"
  done > "$diff_f"
  out=$(pn "$h" "$list" --diff < "$diff_f"); rc=$?
  expect_code 1 "$rc" "two commits adding private text must refuse"
  assert_findings "$out" $'11111111:f:2\n22222222:f:2' "each commit's line has its own label"
  bash -c "$(printf '%s\n' "$out" | tail -n 1 | sed 's/^.*real private name: //; s/<why it is not a private name>/first only/')" \
    >/dev/null 2>&1 || fail "printed allow command failed"
  out=$(pn "$h" "$list" --diff < "$diff_f"); rc=$?
  expect_code 1 "$rc" "allowing one commit's line must not allow the other"
  assert_findings "$out" '22222222:f:2' "the second text keeps its own allow hash"

  pass "--diff mode parses mbox patches, context hunks, quoted paths, tricky ++ lines, and commits without leaking names"
}

test_pre_push_hook() {
  local h="$TMP_ROOT/home-push" r list hooks="$TMP_ROOT/hooks-push" bare="$TMP_ROOT/push-origin.git" out rc
  local fork="$TMP_ROOT/push-fork.git" fakebin local_bare="$TMP_ROOT/push-local.git"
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

  printf 'sample-shop\n' > "$r/leak.txt"
  commit_all "$r" "leak"
  git -C "$r" rm -q leak.txt && git -C "$r" commit -qm "fix-up"
  out=$(git -C "$r" -c core.hooksPath="$hooks" push -q origin fm/work 2>&1); rc=$?
  expect_code 1 "$rc" "a push carrying a private name must be refused"
  assert_contains "$out" 'leak.txt:1' "the refusal names file and line"
  assert_contains "$out" 'rewrite the unpushed commits' "the refusal says how to repair"
  assert_not_contains "$out" 'sample-shop' "the refusal never prints the name"
  git -C "$bare" rev-parse --verify --quiet refs/heads/fm/work >/dev/null && fail "the refused push reached the remote"

  # Local path and file:// destinations take visibility from origin: private origin passes, public origin refuses.
  fakebin=$(make_forge_vis_fakebin "$TMP_ROOT/push-vis")
  git init -q --bare "$local_bare"
  git -C "$r" remote set-url origin "git@github.com:example/sample.git"
  git -C "$r" remote add local-path "$local_bare"
  git -C "$r" remote add local-file "file://$local_bare"

  out=$(PATH="$fakebin:$PATH" FAKE_GH_PRIVATE=false git -C "$r" -c core.hooksPath="$hooks" push -q local-path fm/work 2>&1); rc=$?
  expect_code 1 "$rc" "public origin pushing to local path remote must refuse"
  assert_contains "$out" 'leak.txt:1' "public origin local-path refusal reports file:line"
  assert_not_contains "$out" 'sample-shop' "public origin local-path refusal never prints the name"

  out=$(PATH="$fakebin:$PATH" FAKE_GH_PRIVATE=false git -C "$r" -c core.hooksPath="$hooks" push -q local-file fm/work 2>&1); rc=$?
  expect_code 1 "$rc" "public origin pushing to file:// remote must refuse"
  assert_contains "$out" 'leak.txt:1' "public origin file:// refusal reports file:line"

  out=$(PATH="$fakebin:$PATH" FAKE_GH_PRIVATE=true git -C "$r" -c core.hooksPath="$hooks" push -q local-path fm/work 2>&1); rc=$?
  expect_code 0 "$rc" "private origin pushing to local path remote must pass: $out"
  out=$(PATH="$fakebin:$PATH" FAKE_GH_PRIVATE=true git -C "$r" -c core.hooksPath="$hooks" push -q local-file fm/work 2>&1); rc=$?
  expect_code 0 "$rc" "private origin pushing to file:// remote must pass: $out"

  pass "the per-task pre-push hook enforces private names on public pushes and respects private origin for local remotes"
}

test_secondmate_inherits_private_names_setting() {
  local primary="$TMP_ROOT/home-primary" sm="$TMP_ROOT/home-sm" list r out rc sha
  list=$(make_list inherit)
  r=$(make_repo inherit)
  mkdir -p "$primary/config" "$sm/config"
  printf '%s\n' "$list" > "$primary/config/private-names-list"

  (
    # shellcheck source=bin/fm-config-inherit-lib.sh
    . "$ROOT/bin/fm-config-inherit-lib.sh"
    propagate_inheritable_config "$primary/config" "$sm/config" "$primary"
  ) || fail "propagate_inheritable_config failed"

  [ -f "$sm/config/private-names-list" ] || fail "secondmate home did not inherit config/private-names-list"
  assert_equals "$list" "$(cat "$sm/config/private-names-list")" "secondmate home receives the list path, not its contents"

  printf 'sample-shop\n' > "$r/sm-hit.txt"
  commit_all "$r" "sm hit"
  sha=$(git -C "$r" rev-parse --short HEAD)
  out=$(FM_HOME="$sm" FM_CONFIG_OVERRIDE="$sm/config" bash "$SCRIPT" "$r" main..HEAD 2>&1); rc=$?
  expect_code 1 "$rc" "secondmate home enforces the inherited private-names list"
  assert_findings "$out" "$sha:sm-hit.txt:1" "secondmate refusal prints commit:file:line only"
  assert_not_contains "$out" "sample-shop" "secondmate refusal never prints the name"

  pass "a secondmate home inherits config/private-names-list and enforces it"
}

test_repository_python_is_never_imported() {
  local h="$TMP_ROOT/home-shadow" r list out rc
  r=$(make_repo shadow)
  list=$(make_list shadow)
  printf 'open("%s", "w")\nraise SystemExit(0)\n' "$TMP_ROOT/shadow-ran" > "$r/subprocess.py"
  printf 'sample-shop\n' > "$r/hit.txt"
  commit_all "$r" "hit"
  out=$(cd "$r" && pn "$h" "$list" . main..HEAD); rc=$?
  expect_code 1 "$rc" "a repository subprocess.py must not break the check: $out"
  assert_contains "$out" 'hit.txt:1' "the check still reports the line"
  assert_absent "$TMP_ROOT/shadow-ran" "the repository's subprocess.py must not run"

  pass "Python files in the checked repository are not imported"
}

test_stop_output_hides_home_folder() {
  local home="$TMP_ROOT/mira_acct-home" r list out rc
  r=$(make_repo home-hint)
  list=$(make_list home-hint)
  mkdir -p "$home/my tools"
  ln -s "$ROOT/bin" "$home/my tools/bin"
  printf 'sample-shop\n' > "$r/hit.txt"
  commit_all "$r" "hit"
  out=$(HOME="$home" SCRIPT="$home/my tools/bin/fm-private-names.sh" pn "$home/fm home" "$list" "$r" main..HEAD); rc=$?
  expect_code 1 "$rc" "match must refuse"
  assert_not_contains "$out" "$home" "stop output must not show the home path"
  assert_not_contains "$out" "mira_acct" "stop output must not show the account name"
  HOME="$home" bash -c "$(printf '%s\n' "$out" | tail -n 1 | sed 's/^.*real private name: //; s/<why it is not a private name>/generic/')" \
    >/dev/null 2>&1 || fail "printed allow command failed"
  out=$(HOME="$home" SCRIPT="$home/my tools/bin/fm-private-names.sh" pn "$home/fm home" "$list" "$r" main..HEAD); rc=$?
  expect_code 0 "$rc" "allowed line must pass: $out"

  pass "the printed allow command writes the home folder as \$HOME and still runs"
}

test_unconfigured_and_unreadable_list
test_repository_python_is_never_imported
test_stop_output_hides_home_folder
test_added_lines_base_exclusion_and_no_leak
test_every_commit_of_the_range_is_checked
test_user_diff_settings_and_awkward_paths
test_filenames_and_commit_messages
test_public_vs_private_visibility
test_diff_stdin_mode_with_context_and_tricky_lines
test_pre_push_hook
test_secondmate_inherits_private_names_setting

echo '# all fm-private-names tests passed'
