#!/usr/bin/env bash
# Behavior tests for bin/fm-public-privacy.sh and the unified privacy checks in
# bin/fm-private-names.sh:
# - Git 2.54+ hook.<name>.event/.command install, status, remove via GIT_CONFIG_GLOBAL
#   (never writing core.hooksPath; works alongside worktree config.worktree core.hooksPath)
# - pre-commit, commit-msg, and pre-push refusal on public/unknown repos for listed
#   words (sample-shop), home paths, hostname, and account name across added lines,
#   added/renamed filenames, commit messages, and branch names, never printing the word
# - report-only everywhere by default, refusing only axi-toolkit, flipped by one setting
# - no bypass switch (--enforce off/none/false refused)
# - gh wrapper blanking private details in public PR titles/descriptions (flags, files,
#   and stdin) while passing private repos and non-PR commands untouched
# - fail-closed refusal when list is missing/empty on an installed computer in every mode
#   (including report-only, fm-private-names.sh, and gh wrapper), while staying a no-op
#   for unconfigured computers without the hook installed and for private repositories
# - binary-safe scanning: real PNG, ZIP, and gzip files containing private text do not
#   raise false alarms, while binary filenames and plain text files still stop leaks
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

PUB="$ROOT/bin/fm-public-privacy.sh"
PN="$ROOT/bin/fm-private-names.sh"
TMP_ROOT=$(fm_test_tmproot fm-public-privacy)
fm_git_identity fmtest fmtest@example.invalid
HOME_ROOT="/$(printf '%s' home)"

# Build an isolated environment with fake hostname, id, and gh binaries.
make_env() {  # <name> [host] [acct]
  local name=$1 host=${2:-cedar-box.local} acct=${3:-mira_acct} d fb real_gh_dir
  d="$TMP_ROOT/$name"
  fb="$d/fakebin"
  real_gh_dir="$d/real-gh-bin"
  mkdir -p "$d/home/config" "$d/home/data" "$d/home/state" "$fb" "$real_gh_dir" "$d/gh-wrap-bin"
  cat > "$fb/hostname" <<SH
#!/usr/bin/env bash
printf '%s\n' '$host'
SH
  cat > "$fb/id" <<SH
#!/usr/bin/env bash
printf '%s\n' '$acct'
SH
  cat > "$real_gh_dir/gh" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = api ]; then
  case "${2:-}" in
    repos/*/private-*|repos/*/*-private) printf 'true\n'; exit 0 ;;
    repos/*/unknown-*) exit 1 ;;
    *) printf 'false\n'; exit 0 ;;
  esac
fi
if [ -n "${FAKE_GH_LOG:-}" ]; then
  {
    printf 'ARGS:'
    for a in "$@"; do printf ' [%s]' "$a"; done
    printf '\n'
    i=1
    while [ "$i" -le "$#" ]; do
      arg="${!i}"
      case "$arg" in
        -F|--body-file)
          nxt=$((i + 1))
          val="${!nxt}"
          if [ "$val" = "-" ]; then
            printf 'BODY_STDIN:%s\n' "$(cat)"
          else
            printf 'BODY_FILE:%s\n' "$(cat "$val")"
          fi
          ;;
        --body-file=*)
          val=${arg#--body-file=}
          if [ "$val" = "-" ]; then
            printf 'BODY_STDIN:%s\n' "$(cat)"
          else
            printf 'BODY_FILE:%s\n' "$(cat "$val")"
          fi
          ;;
      esac
      i=$((i + 1))
    done
  } >> "$FAKE_GH_LOG"
fi
printf 'https://github.com/example/axi-toolkit/pull/99\n'
SH
  chmod +x "$fb/hostname" "$fb/id" "$real_gh_dir/gh"
  printf 'sample-shop\n' > "$d/list.txt"
  printf '%s\n' "$d/list.txt" > "$d/home/config/private-names-list"
  printf '%s\n' "$d"
}

allow_from_stop() {  # <env-dir> <stop-output> [reason]
  local cmd
  cmd=$(printf '%s\n' "$2" | grep 'Use only when the line holds no real private name:' | tail -n 1 | sed "s/^.*real private name: //; s/<why it is not a private name>/${3:-generic word}/")
  run_in_env "$1" bash -c "$cmd" 2>&1
}

run_in_env() {  # <env-dir> <cmd...>
  local d=$1; shift
  GIT_CONFIG_GLOBAL="$d/gitconfig" \
  HOME="$HOME_ROOT/mira_home" \
  USER="mira_acct" \
  LOGNAME="mira_acct" \
  FM_HOME="$d/home" \
  FM_CONFIG_OVERRIDE="$d/home/config" \
  PATH="$d/gh-wrap-bin:$d/fakebin:$d/real-gh-bin:$PATH" \
  "$@"
}

init_repo() {  # <dir> <origin-url>
  local r=$1 url=$2
  mkdir -p "$r"
  git -C "$r" init -q -b main
  git -C "$r" config user.email test@example.test
  git -C "$r" config user.name Test
  [ -z "$url" ] || git -C "$r" remote add origin "$url"
  printf 'base clean line\n' > "$r/base.txt"
  git -C "$r" add base.txt
  GIT_CONFIG_GLOBAL=/dev/null git -C "$r" commit -qm "initial"
}

test_install_status_remove_and_no_bypass() {
  local d out rc
  d=$(make_env lifecycle)

  # Before install: status exits 1 and says installed: no.
  out=$(run_in_env "$d" bash "$PUB" status --gh-dir "$d/gh-wrap-bin" 2>&1); rc=$?
  expect_code 1 "$rc" "status before install must exit 1"
  assert_contains "$out" "installed: no" "status reports not installed"

  # No bypass switch allowed on install.
  for bad in off none false 0 disable; do
    out=$(run_in_env "$d" bash "$PUB" install --config "$d/home/config" --enforce "$bad" 2>&1); rc=$?
    expect_code 2 "$rc" "install --enforce $bad must be refused"
    assert_contains "$out" "no bypass switch" "refusal explains no bypass switch"
  done

  # Install hooks + gh wrapper symlink into throwaway GIT_CONFIG_GLOBAL.
  out=$(run_in_env "$d" bash "$PUB" install --config "$d/home/config" --gh-dir "$d/gh-wrap-bin" 2>&1); rc=$?
  expect_code 0 "$rc" "install must succeed: $out"
  assert_contains "$out" "installed: yes" "install reports installed"
  assert_contains "$out" "enforce: axi-toolkit" "default enforce is axi-toolkit"

  # Verify Git 2.54+ hook.<name>.event/.command entries exist and core.hooksPath is NEVER set.
  out=$(GIT_CONFIG_GLOBAL="$d/gitconfig" git config --global --get-regexp '^hook\.' 2>&1)
  assert_contains "$out" "hook.fm-public-privacy-pre-commit.event pre-commit" "pre-commit event registered"
  assert_contains "$out" "hook.fm-public-privacy-commit-msg.event commit-msg" "commit-msg event registered"
  assert_contains "$out" "hook.fm-public-privacy-pre-push.event pre-push" "pre-push event registered"
  if GIT_CONFIG_GLOBAL="$d/gitconfig" git config --global --get core.hooksPath >/dev/null 2>&1; then
    fail "install must never set core.hooksPath"
  fi

  # Status after install: exit 0, list present, gh wrapper active.
  out=$(run_in_env "$d" bash "$PUB" status --gh-dir "$d/gh-wrap-bin" 2>&1); rc=$?
  expect_code 0 "$rc" "status after install must exit 0: $out"
  assert_contains "$out" "installed: yes" "status reports installed"
  assert_contains "$out" "list: present" "status reports list present"
  assert_contains "$out" "gh_wrapper: active" "status reports gh wrapper active"
  assert_not_contains "$out" "sample-shop" "status must never print list entries"

  # Remove cleans git config entries and gh wrapper symlink without touching non-wrapper binaries.
  out=$(run_in_env "$d" bash "$PUB" remove --gh-dir "$d/gh-wrap-bin" 2>&1); rc=$?
  expect_code 0 "$rc" "remove must succeed"
  assert_contains "$out" "installed: no" "remove reports uninstalled"
  [ ! -e "$d/gh-wrap-bin/gh" ] || fail "remove must delete wrapper symlink"
  if GIT_CONFIG_GLOBAL="$d/gitconfig" git config --global --get-regexp '^hook\.fm-public-privacy' >/dev/null 2>&1; then
    fail "remove left hook entries behind"
  fi
  # Refuse to overwrite an existing non-wrapper gh binary.
  printf '#!/bin/sh\necho real\n' > "$d/gh-wrap-bin/gh"
  chmod +x "$d/gh-wrap-bin/gh"
  out=$(run_in_env "$d" bash "$PUB" install --config "$d/home/config" --gh-dir "$d/gh-wrap-bin" 2>&1); rc=$?
  expect_code 1 "$rc" "install must refuse to overwrite a non-wrapper gh binary"
  assert_contains "$out" "refusing to overwrite" "overwrite refusal explains why"

  pass "install, status, remove use Git 2.54+ hook config, never core.hooksPath, and forbid bypass"
}

test_commit_push_all_kinds_and_worktree_hookspath() {
  local d r bare out rc
  d=$(make_env hooks)
  run_in_env "$d" bash "$PUB" install --config "$d/home/config" >/dev/null 2>&1 || fail "install failed"

  # Public axi-toolkit repo (enforced by default).
  r="$d/axi-toolkit"
  bare="$d/axi-toolkit.git"
  git init -q --bare "$bare"
  init_repo "$r" "git@github.com:dmealing/axi-toolkit.git"
  git -C "$r" remote add dest "$bare"
  GIT_CONFIG_GLOBAL=/dev/null git -C "$r" push -q dest main

  # 1. pre-commit stops listed word, home path, hostname, account name in added lines and filename.
  git -C "$r" checkout -q -b feature/ok
  printf 'listed sample-shop\npath %s/mira_home/file\nhost cedar-box\nacct mira_acct\n' "$HOME_ROOT" > "$r/doc.txt"
  : > "$r/named-sample-shop.txt"
  git -C "$r" add doc.txt named-sample-shop.txt
  out=$(run_in_env "$d" git -C "$r" commit -m "clean msg" 2>&1); rc=$?
  expect_code 1 "$rc" "pre-commit must stop public axi-toolkit commit with private details"
  assert_contains "$out" "project=dmealing/axi-toolkit" "reports project"
  assert_contains "$out" "private-list=" "reports private-list kind and count"
  assert_contains "$out" "home-path=" "reports home-path kind and count"
  assert_contains "$out" "host-name=" "reports host-name kind and count"
  assert_contains "$out" "account-name=" "reports account-name kind and count"
  assert_contains "$out" "(added-file-name):2: private-list" "redacts private filename"
  assert_contains "$out" "doc.txt:1: private-list" "reports file:line"
  assert_not_contains "$out" "sample-shop" "never prints listed word"
  assert_not_contains "$out" "cedar-box" "never prints hostname"
  assert_not_contains "$out" "mira_acct" "never prints account name"
  assert_not_contains "$out" "mira_home" "never prints home path"
  git -C "$r" reset -q HEAD doc.txt named-sample-shop.txt
  rm -f "$r/doc.txt" "$r/named-sample-shop.txt"

  # 2. commit-msg stops private word and home path in commit message.
  printf 'clean content\n' > "$r/clean.txt"
  git -C "$r" add clean.txt
  out=$(run_in_env "$d" git -C "$r" commit -m "mentions sample-shop and ~/secret" 2>&1); rc=$?
  expect_code 1 "$rc" "commit-msg must stop private details in commit message"
  assert_contains "$out" "commit-message:1: private-list" "reports commit-message finding"
  assert_contains "$out" "commit-message:1: home-path" "reports home-path in prose"
  assert_not_contains "$out" "sample-shop" "never prints listed word in commit-msg refusal"

  # 3. pre-commit stops private branch name without printing the branch name.
  git -C "$r" checkout -q -b feat/sample-shop-work
  out=$(run_in_env "$d" git -C "$r" commit -m "clean message" 2>&1); rc=$?
  expect_code 1 "$rc" "pre-commit must stop private branch name"
  assert_contains "$out" "(branch-name):1: private-list" "reports redacted branch-name finding"
  assert_not_contains "$out" "sample-shop" "never prints private branch name"

  # 4. Simulate no-mistakes worktree with config.worktree core.hooksPath override pushing
  #    a detached SHA to a URL-style remote (<sha>:refs/heads/<branch>).
  git -C "$r" checkout -q -b fm/leak-push
  printf 'clean\n' > "$r/clean.txt"
  git -C "$r" add clean.txt
  GIT_CONFIG_GLOBAL=/dev/null git -C "$r" commit -qm "clean commit"
  printf 'bad sample-shop\n' > "$r/leak.txt"
  git -C "$r" add leak.txt
  GIT_CONFIG_GLOBAL=/dev/null git -C "$r" commit -qm "add leak"
  local sha short_sha; sha=$(git -C "$r" rev-parse HEAD); short_sha=$(git -C "$r" rev-parse --short HEAD)
  git -C "$r" config extensions.worktreeConfig true
  mkdir -p "$d/empty-hooks"
  git -C "$r" config --worktree core.hooksPath "$d/empty-hooks"
  out=$(run_in_env "$d" git -C "$r" push "$bare" "$sha:refs/heads/fm/sample-shop-branch" 2>&1); rc=$?
  expect_code 1 "$rc" "pre-push must still run and refuse even when config.worktree overrides core.hooksPath"
  assert_contains "$out" "hook=pre-push" "identifies pre-push hook"
  assert_contains "$out" "$short_sha:leak.txt:1: private-list" "reports leaked commit:file:line"
  assert_contains "$out" "(branch-name):1: private-list" "reports leaked pushed branch name"
  assert_not_contains "$out" "sample-shop" "never prints listed word on push refusal"
  if git -C "$bare" rev-parse --verify --quiet refs/heads/fm/sample-shop-branch >/dev/null 2>&1; then
    fail "refused push must not reach remote"
  fi

  # 5. config/public-privacy-allow clears an allowed host or account name globally.
  printf 'cedar-box # allowed machine label\n' > "$d/home/config/public-privacy-allow"
  git -C "$r" checkout -q -b fm/allow-test main
  printf 'mentions cedar-box cleanly\n' > "$r/ok-host.txt"
  git -C "$r" add ok-host.txt
  out=$(run_in_env "$d" git -C "$r" commit -m "allowed host" 2>&1); rc=$?
  expect_code 0 "$rc" "allow-list must clear allowed host-name: $out"

  pass "hooks catch all 4 kinds across added lines, filenames, commit messages, and branch names even with worktree core.hooksPath"
}

test_report_only_default_and_one_setting_flip() {
  local d r out rc
  d=$(make_env report-only)
  run_in_env "$d" bash "$PUB" install --config "$d/home/config" >/dev/null 2>&1 || fail "install failed"

  # Non-axi-toolkit public repo: report-only by default (reports findings, exits 0).
  r="$d/other-public"
  init_repo "$r" "git@github.com:dmealing/other-public.git"
  git -C "$r" checkout -q -b feat/check
  printf 'has sample-shop\n' > "$r/a.txt"
  git -C "$r" add a.txt
  out=$(run_in_env "$d" git -C "$r" commit -m "clean" 2>&1); rc=$?
  expect_code 0 "$rc" "non-axi-toolkit public repo must be report-only by default: $out"
  assert_contains "$out" "project=dmealing/other-public" "report-only names project"
  assert_contains "$out" "mode=report-only" "report-only states mode"
  assert_contains "$out" "private-list=1" "report-only reports kind and count"
  assert_not_contains "$out" "sample-shop" "report-only never prints matched word"

  # Flip the ONE setting to enforce everywhere.
  GIT_CONFIG_GLOBAL="$d/gitconfig" git config --global hook.fm-public-privacy.enforce all
  printf 'another sample-shop\n' > "$r/b.txt"
  git -C "$r" add b.txt
  out=$(run_in_env "$d" git -C "$r" commit -m "clean" 2>&1); rc=$?
  expect_code 1 "$rc" "setting hook.fm-public-privacy.enforce=all must refuse on other public repos"
  assert_contains "$out" "mode=enforce" "enforced mode stated"
  assert_not_contains "$out" "sample-shop" "never prints matched word"

  pass "report-only outside axi-toolkit by default; one git config setting enforces everywhere"
}

test_gh_wrapper_blanks_public_pr_text_and_skips_private() {
  local d out rc log
  d=$(make_env gh-wrap)
  run_in_env "$d" bash "$PUB" install --config "$d/home/config" --gh-dir "$d/gh-wrap-bin" >/dev/null 2>&1 || fail "install failed"
  log="$d/gh.log"

  # 1. Public PR create with inline title + stdin body-file (-F -): private parts blanked, text passes, count printed.
  printf 'Fix for sample-shop at %s/mira_home/work on cedar-box by mira_acct\n' "$HOME_ROOT" > "$d/in-body.txt"
  out=$(FAKE_GH_LOG="$log" run_in_env "$d" gh pr create --repo dmealing/axi-toolkit \
    --title "Update sample-shop helper" --body-file - < "$d/in-body.txt" 2>&1); rc=$?
  expect_code 0 "$rc" "public gh pr create must pass after blanking: $out"
  assert_contains "$out" "blanked 5 private match(es) in PR text" "prints blanked count"
  assert_contains "$out" "project=dmealing/axi-toolkit" "names project in blanking summary"
  assert_not_contains "$out" "sample-shop" "never prints private word in stderr"
  assert_not_contains "$out" "cedar-box" "never prints hostname in stderr"
  assert_grep '[Update [redacted] helper]' "$log" "title passed to real gh is blanked"
  assert_grep 'BODY_STDIN:Fix for [redacted] at [redacted] on [redacted] by [redacted]' "$log" "stdin body passed to real gh is blanked"
  assert_no_regex 'sample-shop|cedar-box|mira_acct|mira_home' "$log" "real gh never receives private details"

  # 2. Public PR edit with --body-file <path>: original file stays untouched, temp blanked file sent to real gh.
  : > "$log"
  printf 'Notes about sample-shop\n' > "$d/orig-body.md"
  out=$(FAKE_GH_LOG="$log" run_in_env "$d" gh pr edit 42 --repo dmealing/axi-toolkit --body-file "$d/orig-body.md" 2>&1); rc=$?
  expect_code 0 "$rc" "public gh pr edit must pass after blanking: $out"
  assert_contains "$out" "blanked 1 private match(es)" "prints blanked count on edit"
  assert_grep 'BODY_FILE:Notes about [redacted]' "$log" "body file passed to real gh is blanked"
  assert_grep 'sample-shop' "$d/orig-body.md" "caller original body file is not mutated"

  # 3. Private repo PR create passes through completely untouched (no blanking).
  : > "$log"
  out=$(FAKE_GH_LOG="$log" run_in_env "$d" gh pr create --repo dmealing/private-app \
    --title "Private sample-shop" --body "Runs on cedar-box" 2>&1); rc=$?
  expect_code 0 "$rc" "private gh pr create must pass untouched: $out"
  assert_not_contains "$out" "blanked" "private PR prints no blanking notice"
  assert_grep '[Private sample-shop]' "$log" "private PR title is untouched"
  assert_grep '[Runs on cedar-box]' "$log" "private PR body is untouched"

  # 4. Non-PR gh commands pass straight through untouched.
  : > "$log"
  out=$(FAKE_GH_LOG="$log" run_in_env "$d" gh issue list --repo dmealing/axi-toolkit 2>&1); rc=$?
  expect_code 0 "$rc" "non-PR gh command passes through"
  assert_grep '[issue] [list]' "$log" "real gh received non-PR command"

  # 5. A public PR whose text comes from a source the wrapper does not read is refused.
  local args
  for args in 'create --fill' 'new --title T --fill' 'create -t T -b B --web' 'create -t T -b B -de' \
    'create --title T --body B --recover f.json' 'create --template x.md --title T' 'create' 'edit 42'; do
    : > "$log"
    # shellcheck disable=SC2086
    out=$(FAKE_GH_LOG="$log" run_in_env "$d" gh pr $args --repo dmealing/axi-toolkit 2>&1); rc=$?
    expect_code 1 "$rc" "public gh pr $args must be refused: $out"
    assert_contains "$out" "pass --title and --body or --body-file" "refusal says what to pass"
    [ ! -s "$log" ] || fail "real gh must not run for gh pr $args"
  done
  out=$(FAKE_GH_LOG="$log" run_in_env "$d" gh pr edit 42 --add-label bug --repo dmealing/axi-toolkit 2>&1); rc=$?
  expect_code 0 "$rc" "an edit that changes no text passes: $out"
  out=$(FAKE_GH_LOG="$log" run_in_env "$d" gh pr create --fill --repo dmealing/private-app 2>&1); rc=$?
  expect_code 0 "$rc" "private targets are unchanged: $out"
  : > "$log"
  printf 'first line\nsee sample-shop\nlast\n' > "$d/multi.md"
  printf 'sample-shop$\n' > "$d/list.txt"
  out=$(FAKE_GH_LOG="$log" run_in_env "$d" gh pr new -dt "Clean" -F "$d/multi.md" --repo dmealing/axi-toolkit 2>&1); rc=$?
  expect_code 0 "$rc" "gh pr new blanks like create: $out"
  assert_grep 'see [redacted]' "$log" "a line anchor applies to each body line"
  assert_no_grep 'sample-shop' "$log" "real gh never receives the listed word"

  # 6. PR URL argument beats GH_REPO and -R; remote fallback treats public/unknown upstream as public.
  printf 'sample-shop\nshop-admin\nacme[[:space:]]+corp\n' > "$d/list.txt"
  : > "$log"
  out=$(FAKE_GH_LOG="$log" GH_REPO="dmealing/private-app" run_in_env "$d" \
    gh pr edit https://github.com/dmealing/axi-toolkit/pull/1 --body "has sample-shop and Acme  Corp" 2>&1); rc=$?
  expect_code 0 "$rc" "public PR URL must beat private GH_REPO: $out"
  assert_grep '[has [redacted] and [redacted]]' "$log" "PR URL target blanks even with private GH_REPO and grep -E classes"
  assert_no_regex 'sample-shop|Acme  Corp' "$log" "real gh never receives unblanked text for public PR URL"

  : > "$log"
  out=$(FAKE_GH_LOG="$log" run_in_env "$d" \
    gh pr edit -R dmealing/private-app https://github.com/dmealing/axi-toolkit/pull/1 --body "has sample-shop" 2>&1); rc=$?
  expect_code 0 "$rc" "public PR URL must beat private -R: $out"
  assert_grep '[has [redacted]]' "$log" "PR URL target blanks even with private -R"

  local r_fork="$d/fork-repo"
  init_repo "$r_fork" "git@github.com:dmealing/private-fork.git"
  git -C "$r_fork" remote add upstream "git@github.com:dmealing/axi-toolkit.git"
  : > "$log"
  out=$(cd "$r_fork" && FAKE_GH_LOG="$log" run_in_env "$d" \
    gh pr create --title "Fork PR" --body "mentions sample-shop" 2>&1); rc=$?
  expect_code 0 "$rc" "private origin with public upstream must blank PR text: $out"
  assert_grep '[mentions [redacted]]' "$log" "public upstream forces blanking on remote fallback"
  git -C "$r_fork" remote set-url upstream "git@github.com:dmealing/private-upstream.git"
  : > "$log"
  out=$(cd "$r_fork" && FAKE_GH_LOG="$log" run_in_env "$d" \
    gh pr create --title "Private fork PR" --body "mentions sample-shop" 2>&1); rc=$?
  expect_code 0 "$rc" "private origin with private upstream stays untouched: $out"
  assert_grep '[mentions sample-shop]' "$log" "both remotes private passes untouched"

  # 7. Overlapping list matches merge spans so the whole union is blanked.
  : > "$log"
  out=$(FAKE_GH_LOG="$log" run_in_env "$d" gh pr create --repo dmealing/axi-toolkit \
    --title "Fix sample-shop-admin" --body "see sample-shop-admin here" 2>&1); rc=$?
  expect_code 0 "$rc" "overlapping list patterns must pass after union blanking: $out"
  assert_grep '[Fix [redacted]]' "$log" "title blanks whole overlapping union"
  assert_grep '[see [redacted] here]' "$log" "body blanks whole overlapping union without leaving -admin"
  assert_no_regex 'sample-shop|shop-admin|-admin' "$log" "overlapping match leaves no trailing fragment"

  pass "gh wrapper blanks private details in public PR titles/descriptions, prints count, and skips private repos"
}

test_missing_list_refuses_when_installed_and_spares_private_and_uninstalled() {
  local d r_pub r_priv bare_priv out rc log
  d=$(make_env no-list)
  run_in_env "$d" bash "$PUB" install --config "$d/home/config" --gh-dir "$d/gh-wrap-bin" >/dev/null 2>&1 || fail "install failed"
  # Remove the list setting completely.
  rm -f "$d/home/config/private-names-list" "$d/list.txt"
  log="$d/gh.log"

  # 1. Installed computer without list refuses public commit EVEN in report-only repo.
  r_pub="$d/other-public"
  init_repo "$r_pub" "git@github.com:dmealing/other-public.git"
  printf 'completely clean\n' > "$r_pub/clean.txt"
  git -C "$r_pub" add clean.txt
  out=$(run_in_env "$d" git -C "$r_pub" commit -m "clean" 2>&1); rc=$?
  expect_code 1 "$rc" "missing list must refuse even in report-only mode"
  assert_contains "$out" "refusing to publish to a public project" "missing-list message is clear"

  # 2. Installed computer without list refuses bin/fm-private-names.sh on public repo.
  GIT_CONFIG_GLOBAL=/dev/null git -C "$r_pub" commit -qm "clean"
  out=$(run_in_env "$d" bash "$PN" "$r_pub" main~1..HEAD 2>&1); rc=$?
  expect_code 1 "$rc" "fm-private-names.sh must refuse without list when check is installed"

  # 3. Installed computer without list refuses gh pr create on public repo before calling real gh.
  : > "$log"
  out=$(FAKE_GH_LOG="$log" run_in_env "$d" gh pr create --repo dmealing/other-public --title "Clean" --body "Clean" 2>&1); rc=$?
  expect_code 1 "$rc" "gh wrapper must refuse public PR without list"
  [ ! -s "$log" ] || fail "real gh must not be called when list is missing"

  # 4. Private repository STILL works cleanly on an installed computer without list!
  r_priv="$d/private-app"
  bare_priv="$d/private-app.git"
  git init -q --bare "$bare_priv"
  init_repo "$r_priv" "git@github.com:dmealing/private-app.git"
  git -C "$r_priv" remote add dest "$bare_priv"
  printf 'contains sample-shop and cedar-box\n' > "$r_priv/work.txt"
  git -C "$r_priv" add work.txt
  out=$(run_in_env "$d" git -C "$r_priv" commit -m "private commit with sample-shop" 2>&1); rc=$?
  expect_code 0 "$rc" "private repo commit must pass even without list: $out"
  out=$(run_in_env "$d" git -C "$r_priv" push -q dest main 2>&1); rc=$?
  expect_code 0 "$rc" "private repo push must pass even without list: $out"
  out=$(FAKE_GH_LOG="$log" run_in_env "$d" gh pr create --repo dmealing/private-app --title "Private" --body "Private" 2>&1); rc=$?
  expect_code 0 "$rc" "private repo gh pr create must pass even without list: $out"

  # 5. Uninstalled computer (other users of public code) without list: fm-private-names.sh still skips cleanly.
  run_in_env "$d" bash "$PUB" remove --gh-dir "$d/gh-wrap-bin" >/dev/null 2>&1 || fail "remove failed"
  out=$(run_in_env "$d" bash "$PN" "$r_pub" main~1..HEAD 2>&1); rc=$?
  expect_code 0 "$rc" "uninstalled computer without list must keep skipping cleanly: $out"
  assert_contains "$out" "no private-names list configured" "uninstalled notice preserved"

  pass "missing list refuses public publishing in every mode when installed, spares private repos and uninstalled users"
}

test_binary_images_and_archives_no_false_alarm() {
  local d r bare out rc
  d=$(make_env binary)
  run_in_env "$d" bash "$PUB" install --config "$d/home/config" --enforce all >/dev/null 2>&1 || fail "install failed"

  r="$d/axi-toolkit"
  bare="$d/axi-toolkit.git"
  git init -q --bare "$bare"
  init_repo "$r" "git@github.com:dmealing/axi-toolkit.git"
  git -C "$r" remote add dest "$bare"
  GIT_CONFIG_GLOBAL=/dev/null git -C "$r" push -q dest main
  git -C "$r" checkout -q -b feat/assets

  # Generate a real PNG, a real ZIP archive, and a real gzip archive whose bytes contain sample-shop + host/acct/home.
  python3 - "$r" "$HOME_ROOT" <<'PY'
import gzip, os, struct, sys, zipfile, zlib
repo, hroot = sys.argv[1:3]
payload = f"sample-shop cedar-box mira_acct {hroot}/mira_home".encode()
# Valid 1x1 PNG with uncompressed tEXt chunk carrying the payload bytes verbatim.
def chunk(t, b): return struct.pack(">I", len(b)) + t + b + struct.pack(">I", zlib.crc32(t + b) & 0xffffffff)
ihdr = struct.pack(">IIBBBBB", 1, 1, 8, 2, 0, 0, 0)
idat = zlib.compress(b"\x00\x00\x00\x00")
png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"tEXt", b"Comment\x00" + payload) + chunk(b"IDAT", idat) + chunk(b"IEND", b"")
open(os.path.join(repo, "logo.png"), "wb").write(png)
# Valid ZIP archive (stored uncompressed so payload bytes appear verbatim inside).
with zipfile.ZipFile(os.path.join(repo, "bundle.zip"), "w", compression=zipfile.ZIP_STORED) as zf:
    zf.writestr("meta.txt", payload)
# Valid gzip archive.
with gzip.open(os.path.join(repo, "data.gz"), "wb") as gf:
    gf.write(payload)
PY
  git -C "$r" add logo.png bundle.zip data.gz
  out=$(run_in_env "$d" git -C "$r" commit -m "add binary image and archives" 2>&1); rc=$?
  expect_code 0 "$rc" "binary PNG/ZIP/gzip must not raise a false alarm on pre-commit: $out"
  out=$(run_in_env "$d" git -C "$r" push -q dest feat/assets 2>&1); rc=$?
  expect_code 0 "$rc" "binary PNG/ZIP/gzip must not raise a false alarm on pre-push: $out"

  # A binary image whose FILENAME contains a private word MUST still be caught (without printing the filename).
  cp "$r/logo.png" "$r/sample-shop.png"
  git -C "$r" add sample-shop.png
  out=$(run_in_env "$d" git -C "$r" commit -m "bad binary filename" 2>&1); rc=$?
  expect_code 1 "$rc" "private word in binary filename must still be caught"
  assert_contains "$out" "(added-file-name):1: private-list" "binary filename hit is redacted"
  assert_not_contains "$out" "sample-shop" "never prints private binary filename"
  git -C "$r" reset -q HEAD sample-shop.png && rm -f "$r/sample-shop.png"

  # Plain text file with private detail is STILL stopped in the same public repo.
  printf 'plain text with sample-shop\n' > "$r/notes.txt"
  git -C "$r" add notes.txt
  out=$(run_in_env "$d" git -C "$r" commit -m "plain leak" 2>&1); rc=$?
  expect_code 1 "$rc" "plain text with private detail must still stop"
  assert_contains "$out" "notes.txt:1: private-list" "reports plain text file:line"

  pass "images and archives raise no false alarms while private binary filenames and plain text leaks still stop"
}

test_false_match_allow_override_across_all_stops() {
  local d r bare hooks out rc state_file perms sm_home sha hash
  d=$(make_env allow-override)
  run_in_env "$d" bash "$PUB" install --config "$d/home/config" --enforce all >/dev/null 2>&1 || fail "install failed"
  state_file="$d/home/state/private-names-allow.jsonl"

  r="$d/axi-toolkit"
  bare="$d/axi-toolkit.git"
  git init -q --bare "$bare"
  init_repo "$r" "git@github.com:dmealing/axi-toolkit.git"
  git -C "$r" remote add dest "$bare"
  GIT_CONFIG_GLOBAL=/dev/null git -C "$r" push -q dest main
  git -C "$r" update-ref refs/remotes/origin/main main
  git -C "$r" checkout -q -b feat/false-match

  # 1. Without --reason (or blank reason), allow refuses cleanly.
  printf 'clean\nfalse hit sample-shop in test fixture\n' > "$r/fixture.txt"
  hash=$(printf '%064d' 0)
  out=$(run_in_env "$d" bash "$PN" allow "$hash" 2>&1); rc=$?
  expect_code 2 "$rc" "allow without --reason must refuse"
  assert_contains "$out" "--reason" "refusal explains --reason requirement"
  out=$(run_in_env "$d" bash "$PN" allow "$hash" --reason "   " 2>&1); rc=$?
  expect_code 2 "$rc" "allow with whitespace-only --reason must refuse"
  [ ! -e "$state_file" ] || fail "refused allow must not create state file"

  # 2. Match stops at pre-commit and ends with exact allow command + warning.
  git -C "$r" add fixture.txt
  out=$(run_in_env "$d" git -C "$r" commit -m "clean subject" 2>&1); rc=$?
  expect_code 1 "$rc" "match must stop at pre-commit before allow"
  local last_line
  last_line=$(printf '%s\n' "$out" | tail -n 1)
  assert_contains "$last_line" "Use only when the line holds no real private name:" "stop ends with safety warning"
  assert_contains "$last_line" "# fixture.txt:2" "stop names the finding its allow command covers"

  # 3. Allow with a reason writes hashed record (0600, no matched text, no list entry) and passes pre-commit + commit-msg.
  out=$(FM_TASK_ID="task-override-1" allow_from_stop "$d" "$out" "test fixture label, not a real name"); rc=$?
  expect_code 0 "$rc" "allow with reason must succeed: $out"
  assert_not_contains "$out" "sample-shop" "allow stdout must never print matched text"
  [ -f "$state_file" ] || fail "allow must create machine-wide state file"
  perms=$(python3 -c 'import os,sys; print(oct(os.stat(sys.argv[1]).st_mode & 0o777))' "$state_file")
  assert_equals "0o600" "$perms" "allow state file must be private (0600)"
  assert_not_contains "$(cat "$state_file")" "sample-shop" "state record must never hold matched text or list entry"
  assert_not_contains "$(cat "$state_file")" "false hit" "state record must never hold line text"
  assert_contains "$(cat "$state_file")" '"reason":"test fixture label, not a real name"' "state record stores reason"
  assert_contains "$(cat "$state_file")" '"task":"task-override-1"' "state record stores task"
  assert_contains "$(cat "$state_file")" '"time":"' "state record stores timestamp"

  # Commit now passes pre-commit, AND commit-msg false match can be overridden too.
  out=$(run_in_env "$d" git -C "$r" commit -m "document sample-shop fixture" 2>&1); rc=$?
  expect_code 1 "$rc" "commit-msg match must still stop until overridden"
  last_line=$(printf '%s\n' "$out" | tail -n 1)
  assert_contains "$last_line" "# commit-message:1" "commit-msg stop names its finding"
  out=$(FM_TASK_ID="task-override-1" allow_from_stop "$d" "$out"); rc=$?
  expect_code 0 "$rc" "allow commit-message:1 must succeed: $out"
  out=$(run_in_env "$d" git -C "$r" commit -m "document sample-shop fixture" 2>&1); rc=$?
  expect_code 0 "$rc" "commit passes after allowing both file line and commit message: $out"

  # 4. Same allowed lines now pass at: machine-wide pre-push, per-task pre-push, validation-admit, gate-skip, and merge!
  out=$(run_in_env "$d" git -C "$r" push -q dest feat/false-match 2>&1); rc=$?
  expect_code 0 "$rc" "machine-wide pre-push must pass after allow: $out"

  # Per-task pre-push hook (even from a secondmate home with its own FM_HOME/FM_STATE_OVERRIDE).
  sm_home="$d/secondmate-home"
  mkdir -p "$sm_home/config" "$sm_home/state"
  printf '%s\n' "$d/list.txt" > "$sm_home/config/private-names-list"
  hooks="$d/per-task-hooks"
  FM_HOME="$sm_home" FM_CONFIG_OVERRIDE="$sm_home/config" "$ROOT/bin/fm-git-strip-ai-trailers.sh" install "$hooks" "$r" || fail "per-task hook install failed"
  out=$(FM_HOME="$sm_home" FM_STATE_OVERRIDE="$sm_home/state" GIT_CONFIG_GLOBAL="$d/gitconfig" PATH="$d/fakebin:$d/real-gh-bin:$PATH" \
    git -C "$r" -c core.hooksPath="$hooks" push -q dest feat/false-match 2>&1); rc=$?
  expect_code 0 "$rc" "per-task pre-push in secondmate home must share machine-wide allow state: $out"

  # Validation start (fm-validation-admit.sh).
  local probe_bin="$d/probe-bin"
  mkdir -p "$probe_bin"
  printf '#!/usr/bin/env bash\nprintf "load averages: 0.50 0.50 0.50\\n"\n' > "$probe_bin/uptime"
  printf '#!/usr/bin/env bash\nprintf "4\\n"\n' > "$probe_bin/nproc"
  printf '#!/usr/bin/env bash\nprintf "Mem: 16384 1024 8192 0 0 8192\\n"\n' > "$probe_bin/free"
  chmod +x "$probe_bin/uptime" "$probe_bin/nproc" "$probe_bin/free"
  out=$(cd "$r" && FM_HOME="$sm_home" FM_CONFIG_OVERRIDE="$sm_home/config" FM_STATE_OVERRIDE="$sm_home/state" \
    GIT_CONFIG_GLOBAL="$d/gitconfig" PATH="$probe_bin:$d/fakebin:$d/real-gh-bin:$PATH" \
    bash "$ROOT/bin/fm-validation-admit.sh" 2>&1); rc=$?
  expect_code 0 "$rc" "validation-admit must pass after allow: $out"
  assert_contains "$out" "validation-admit: admit" "validation-admit admits allowed lines"

  # Merge step (fm-pr-merge.sh check path: public worktree diff + PR title/body text).
  sha=$(git -C "$r" rev-parse HEAD)
  out=$(FM_HOME="$sm_home" FM_CONFIG_OVERRIDE="$sm_home/config" FM_STATE_OVERRIDE="$sm_home/state" \
    GIT_CONFIG_GLOBAL="$d/gitconfig" PATH="$d/fakebin:$d/real-gh-bin:$PATH" \
    bash "$PN" --public "$r" main.."$sha" 2>&1); rc=$?
  expect_code 0 "$rc" "merge worktree scan must pass after allow: $out"

  # PR text stops at the merge diff check, then passes after its printed allow command.
  printf '\001pr-title\nUpdate sample-shop helper\n' > "$d/pr-text.txt"
  out=$(run_in_env "$d" bash "$PN" --diff --commits-file "$d/pr-text.txt" < /dev/null 2>&1); rc=$?
  expect_code 1 "$rc" "PR title false match must stop before allow"
  out=$(allow_from_stop "$d" "$out"); rc=$?
  expect_code 0 "$rc" "allow for the PR title must succeed: $out"
  out=$(run_in_env "$d" bash "$PN" --diff --commits-file "$d/pr-text.txt" < /dev/null 2>&1); rc=$?
  expect_code 0 "$rc" "PR title passes at merge after allow: $out"

  # 5. Changed line is checked again and stops at commit, validation, and merge!
  printf 'clean\nfalse hit sample-shop edited\n' > "$r/fixture.txt"
  git -C "$r" add fixture.txt
  out=$(run_in_env "$d" git -C "$r" commit -m "edit line" 2>&1); rc=$?
  expect_code 1 "$rc" "changed line must stop again at pre-commit"
  assert_contains "$out" "fixture.txt:2: private-list" "changed line reports file:line"
  GIT_CONFIG_GLOBAL=/dev/null git -C "$r" commit -qm "bypass commit to test validation and merge"
  local sha_edit; sha_edit=$(git -C "$r" rev-parse --short HEAD)
  out=$(cd "$r" && FM_HOME="$sm_home" FM_CONFIG_OVERRIDE="$sm_home/config" FM_STATE_OVERRIDE="$sm_home/state" \
    GIT_CONFIG_GLOBAL="$d/gitconfig" PATH="$probe_bin:$d/fakebin:$d/real-gh-bin:$PATH" \
    bash "$ROOT/bin/fm-validation-admit.sh" 2>&1); rc=$?
  expect_code 1 "$rc" "changed line must stop again at validation-admit"
  last_line=$(printf '%s\n' "$out" | tail -n 1)
  assert_contains "$last_line" "Use only when the line holds no real private name:" "validation-admit ends with allow warning"
  assert_contains "$last_line" "# $sha_edit:fixture.txt:2" "validation-admit ends with the allow command for the changed line and commit"

  # 6. Unreadable list still stops even when allow state exists!
  printf '%s\n' "$d/missing-list.txt" > "$d/home/config/private-names-list"
  out=$(run_in_env "$d" bash "$PN" --public "$r" main..HEAD 2>&1); rc=$?
  expect_code 1 "$rc" "unreadable list must still stop even with allow state present"
  assert_contains "$out" "cannot be read" "unreadable list explains refusal"

  pass "allow override passes exact line across all stops, re-checks changed lines, refuses empty reason, keeps state text-free, and keeps unreadable list fatal"
}

# A false match on a file name or branch name is overridable and re-checked on
# change; editor commits ignore git's comment template.
test_name_allow_and_editor_comments() {
  local d r out rc
  d=$(make_env name-allow)
  run_in_env "$d" bash "$PUB" install --config "$d/home/config" --enforce all >/dev/null 2>&1 || fail "install failed"
  r="$d/axi-toolkit"
  init_repo "$r" "git@github.com:dmealing/axi-toolkit.git"

  git -C "$r" checkout -q -b feat/names
  printf 'clean\n' > "$r/sample-shop.py"
  git -C "$r" add sample-shop.py
  out=$(run_in_env "$d" git -C "$r" commit -m "add" 2>&1); rc=$?
  expect_code 1 "$rc" "file name match stops: $out"
  assert_not_contains "$out" "sample-shop" "file name is never printed"
  out=$(allow_from_stop "$d" "$out"); rc=$?
  expect_code 0 "$rc" "printed allow command works for a file name: $out"
  out=$(run_in_env "$d" git -C "$r" commit -m "add" 2>&1); rc=$?
  expect_code 0 "$rc" "allowed file name passes: $out"
  git -C "$r" mv sample-shop.py sample-shop2.py
  out=$(run_in_env "$d" git -C "$r" commit -m "rename" 2>&1); rc=$?
  expect_code 1 "$rc" "a changed file name stops again: $out"
  git -C "$r" reset -q --hard

  git -C "$r" checkout -q -b feat/sample-shop
  printf 'more\n' >> "$r/base.txt"
  git -C "$r" add base.txt
  out=$(run_in_env "$d" git -C "$r" commit -m "branch" 2>&1); rc=$?
  expect_code 1 "$rc" "branch name match stops: $out"
  out=$(allow_from_stop "$d" "$out"); rc=$?
  expect_code 0 "$rc" "printed allow command works for a branch name: $out"
  out=$(run_in_env "$d" git -C "$r" commit -m "branch" 2>&1); rc=$?
  expect_code 0 "$rc" "allowed branch name passes: $out"
  git -C "$r" checkout -q -b feat/sample-shop-2
  printf 'again\n' >> "$r/base.txt"
  git -C "$r" add base.txt
  out=$(run_in_env "$d" git -C "$r" commit -m "branch" 2>&1); rc=$?
  expect_code 1 "$rc" "a changed branch name stops again: $out"

  git -C "$r" checkout -q -b feat/editor
  cat > "$d/editor" <<'SH'
#!/bin/sh
{ echo clean subject; cat "$1"; } > "$1.new" && mv "$1.new" "$1"
SH
  chmod +x "$d/editor"
  git -C "$r" rm -qf sample-shop.py
  out=$(GIT_EDITOR="$d/editor" run_in_env "$d" git -C "$r" commit -v 2>&1); rc=$?
  expect_code 0 "$rc" "git's comments and scissors section are not scanned: $out"

  pass "file and branch name matches are overridable until changed; editor comments are ignored"
}

# Two unpushed commits touching the same path and line give two separate stops
# carrying their short commits, and printed allow commands work as printed for
# both normal files and lines inside hidden-named files.
test_two_commits_same_line_and_hidden_file_allow() {
  local d r bare c1 c2 c3 c4 out rc
  d=$(make_env two-commits)
  run_in_env "$d" bash "$PUB" install --config "$d/home/config" --enforce all >/dev/null 2>&1 || fail "install failed"
  printf 'sample-shop\nacme[[:space:]]+corp\nclient-[[:digit:]]+\n\\<quartz\\>\n' > "$d/list.txt"

  r="$d/axi-toolkit"
  bare="$d/axi-toolkit.git"
  git init -q --bare "$bare"
  init_repo "$r" "git@github.com:dmealing/axi-toolkit.git"
  git -C "$r" remote add dest "$bare"
  GIT_CONFIG_GLOBAL=/dev/null git -C "$r" push -q dest main
  git -C "$r" checkout -q -b feat/two-commits

  # Verify grep -E POSIX classes and word boundaries in pre-commit (plain file:line label).
  printf 'ok\nAcme  Corp client-7 quartz\n' > "$r/ere.txt"
  git -C "$r" add ere.txt
  out=$(run_in_env "$d" git -C "$r" commit -m "ere test" 2>&1); rc=$?
  expect_code 1 "$rc" "grep -E POSIX classes must stop on pre-commit"
  assert_contains "$out" "ere.txt:2: private-list" "pre-commit keeps plain file:line label"
  git -C "$r" reset -q HEAD ere.txt && rm -f "$r/ere.txt"

  # Two commits writing different text to fixture.txt:2 must produce two separate stops with short commits.
  printf 'line1\nfirst commit sample-shop\n' > "$r/fixture.txt"
  git -C "$r" add fixture.txt
  GIT_CONFIG_GLOBAL=/dev/null git -C "$r" commit -qm "c1"
  c1=$(git -C "$r" rev-parse --short HEAD)
  printf 'line1\nsecond commit sample-shop\n' > "$r/fixture.txt"
  git -C "$r" add fixture.txt
  GIT_CONFIG_GLOBAL=/dev/null git -C "$r" commit -qm "c2"
  c2=$(git -C "$r" rev-parse --short HEAD)

  out=$(run_in_env "$d" git -C "$r" push -q dest feat/two-commits 2>&1); rc=$?
  expect_code 1 "$rc" "two commits on same path:line must stop on pre-push"
  assert_contains "$out" "$c2:fixture.txt:2: private-list" "newer commit has its own commit:file:line stop"
  assert_contains "$out" "$c1:fixture.txt:2: private-list" "older commit has its own commit:file:line stop"
  assert_contains "$out" "# $c2:fixture.txt:2" "hint names exact commit and line"
  assert_not_contains "$out" "sample-shop" "never prints matched text"

  # Allowing c2 leaves c1 stopped with c1's own commit hint.
  out=$(allow_from_stop "$d" "$out" "c2 false match"); rc=$?
  expect_code 0 "$rc" "printed allow command for c2 must succeed: $out"
  out=$(run_in_env "$d" git -C "$r" push -q dest feat/two-commits 2>&1); rc=$?
  expect_code 1 "$rc" "older commit c1 must stay stopped after c2 is allowed"
  assert_not_contains "$out" "$c2:fixture.txt:2" "allowed c2 is no longer listed"
  assert_contains "$out" "$c1:fixture.txt:2: private-list" "older commit c1 still stops"
  assert_contains "$out" "# $c1:fixture.txt:2" "hint now names c1 commit and line"

  # Allowing c1's printed command lets the push succeed.
  out=$(allow_from_stop "$d" "$out" "c1 false match"); rc=$?
  expect_code 0 "$rc" "printed allow command for c1 must succeed: $out"
  out=$(run_in_env "$d" git -C "$r" push -q dest feat/two-commits 2>&1); rc=$?
  expect_code 0 "$rc" "push passes once both commit lines are allowed: $out"

  # Hidden-named file touched in two commits: filename + two separate redacted-file commit stops, all overridable as printed.
  git -C "$r" checkout -q -b feat/hidden-file main
  printf 'hidden first sample-shop\n' > "$r/sample-shop.py"
  git -C "$r" add sample-shop.py
  GIT_CONFIG_GLOBAL=/dev/null git -C "$r" commit -qm "c3"
  c3=$(git -C "$r" rev-parse --short HEAD)
  printf 'hidden second sample-shop\n' > "$r/sample-shop.py"
  git -C "$r" add sample-shop.py
  GIT_CONFIG_GLOBAL=/dev/null git -C "$r" commit -qm "c4"
  c4=$(git -C "$r" rev-parse --short HEAD)

  out=$(run_in_env "$d" git -C "$r" push -q dest feat/hidden-file 2>&1); rc=$?
  expect_code 1 "$rc" "hidden-named file with two commits must stop"
  assert_contains "$out" "(added-file-name):1: private-list" "stops on hidden file name"
  assert_contains "$out" "$c4:(redacted-file-1):1: private-list" "stops on c4 line in hidden file with short commit"
  assert_contains "$out" "$c3:(redacted-file-1):1: private-list" "stops on c3 line in hidden file with short commit"
  assert_not_contains "$out" "sample-shop" "never prints hidden file name or content"
  out=$(allow_from_stop "$d" "$out" "allow hidden filename"); rc=$?
  expect_code 0 "$rc" "printed allow works for hidden file name: $out"
  out=$(run_in_env "$d" git -C "$r" push -q dest feat/hidden-file 2>&1); rc=$?
  expect_code 1 "$rc" "c4 and c3 lines still stop after filename allow"
  assert_contains "$out" "# $c4:(redacted-file-1):1" "hint names c4 redacted-file line"
  out=$(allow_from_stop "$d" "$out" "allow c4 hidden line"); rc=$?
  expect_code 0 "$rc" "printed allow works for c4 hidden-file line: $out"
  out=$(run_in_env "$d" git -C "$r" push -q dest feat/hidden-file 2>&1); rc=$?
  expect_code 1 "$rc" "c3 hidden-file line still stops after c4 allow"
  assert_contains "$out" "# $c3:(redacted-file-1):1" "hint names c3 redacted-file line"
  out=$(allow_from_stop "$d" "$out" "allow c3 hidden line"); rc=$?
  expect_code 0 "$rc" "printed allow works for c3 hidden-file line: $out"
  out=$(run_in_env "$d" git -C "$r" push -q dest feat/hidden-file 2>&1); rc=$?
  expect_code 0 "$rc" "push passes once hidden filename and both commit lines are allowed: $out"

  pass "two commits on the same path:line and hidden-named files report separate commit-tagged stops and pass via printed allow commands"
}

test_name_allow_and_editor_comments
test_two_commits_same_line_and_hidden_file_allow
test_install_status_remove_and_no_bypass
test_commit_push_all_kinds_and_worktree_hookspath
test_report_only_default_and_one_setting_flip
test_gh_wrapper_blanks_public_pr_text_and_skips_private
test_missing_list_refuses_when_installed_and_spares_private_and_uninstalled
test_binary_images_and_archives_no_false_alarm
test_false_match_allow_override_across_all_stops

echo '# all fm-public-privacy tests passed'
