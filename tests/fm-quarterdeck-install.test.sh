#!/usr/bin/env bash
# Tests for bin/fm-quarterdeck-install.sh and the `answered-with` predicate of
# bin/fm-captain-hold.sh it relies on. Quarterdeck itself is a small fixture
# repository; gh, npm, systemctl, curl and the page command are fakes on PATH, so
# no real package, service, database or page is ever touched.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

for tool in jq tasks-axi sqlite3 node git; do
  command -v "$tool" >/dev/null 2>&1 || { echo "skip: $tool not found"; exit 0; }
done

TMP_ROOT=$(fm_test_tmproot fm-quarterdeck-install)
TASKS_AXI_BIN=$(command -v tasks-axi)
export XDG_DATA_HOME="$TMP_ROOT/xdg-data"
export FM_QUARTERDECK_RUNTIME_DIR="$TMP_ROOT/runtime"
unset WORK_DB_PATH FIRSTMATE_WORK_DB QUARTERDECK_FLEET_HOMES
mkdir -p "$XDG_DATA_HOME" "$FM_QUARTERDECK_RUNTIME_DIR" "$TMP_ROOT/user-home"

# shellcheck source=tests/captain-hold-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/captain-hold-helpers.sh"
export HOME="$TMP_ROOT/user-home"

PR_BASE=https://github.com/example/quarterdeck/pull

# --- fixture Quarterdeck repository -----------------------------------------
# Each commit is one pull request: 10 at database version 3, then 11 at version
# 3, 12 at version 4, and 13 at version 4 with an `upgrade` command.

SOURCE="$TMP_ROOT/source"
mkdir -p "$SOURCE/dist/src"
git -C "$SOURCE" init -q
git -C "$SOURCE" config user.name fixture
git -C "$SOURCE" config user.email fixture@example.com
printf '{"name":"firstmate-quarterdeck","type":"module"}\n' > "$SOURCE/package.json"
cat > "$SOURCE/dist/src/work-questions.js" <<'JS'
export const resolveQuestionsConfig = () => ({ workDbPath: process.env.FIXTURE_DB });
JS
cat > "$SOURCE/dist/src/fleet.js" <<'JS'
export const resolveFleetHomes = () => [
  { estate: "main", path: process.env.FIXTURE_MAIN }, { estate: "other", path: process.env.FIXTURE_OTHER }];
JS
# `import` upgrades the database it is pointed at, as opening a copy does. Like the
# real one, a build without `upgrade` exits 2 for it.
cat > "$SOURCE/dist/src/work-cli.js" <<'JS'
import { appendFileSync, copyFileSync } from "node:fs";
import { execFileSync } from "node:child_process";
import * as db from "./work-db.js";
const v = db.CURRENT_WORK_SCHEMA_VERSION;
const args = process.argv.slice(2);
appendFileSync(process.env.FIXTURE_LOG, `work-axi ${args.join(" ")}\n`);
if (args[0] === "import") {
  if (process.env.FIXTURE_REHEARSAL === "fail") process.exit(1);
  execFileSync("sqlite3", [process.env.WORK_DB_PATH, `PRAGMA user_version = ${v};`]);
  if (process.env.FIXTURE_LATE_CARD) copyFileSync(process.env.FIXTURE_LATE_CARD, process.env.FIXTURE_CARDS);
}
if (args[0] === "upgrade") {
  if (!db.UPGRADE_COMMAND) process.exit(2);
  if (args[1] === "--help") process.exit(process.env.FIXTURE_UPGRADE === "unknown" ? 1 : 0);
  if (process.env.FIXTURE_UPGRADE === "fail") process.exit(1);
  execFileSync("sqlite3", [process.env.WORK_DB_PATH, `PRAGMA user_version = ${v};`]);
}
JS
commit_version() {  # <pr> <version> [<more of work-db.js>]
  printf 'export const CURRENT_WORK_SCHEMA_VERSION = %s; // %s\n' "$2" "$1" > "$SOURCE/dist/src/work-db.js"
  printf '%s\n' "${3:-}" >> "$SOURCE/dist/src/work-db.js"
  git -C "$SOURCE" add -A
  git -C "$SOURCE" commit -qm "change $1"
  git -C "$SOURCE" rev-parse HEAD
}
C10=$(commit_version 10 3)
C11=$(commit_version 11 3)
C12=$(commit_version 12 4)
C13=$(commit_version 13 4 'export const UPGRADE_COMMAND = true;')
# A failed check prints a log longer than the 20 lines the command shows, so the
# kept full log and the printed tail can be told apart.
cat > "$SOURCE/dist/src/round-trip.js" <<'JS'
import { appendFileSync } from "node:fs";
appendFileSync(process.env.FIXTURE_LOG, `round-trip ${process.argv.slice(2).join(" ")}\n`);
if (process.env.FIXTURE_ROUND_TRIP === "fail") {
  for (let i = 1; i <= 25; i++) console.error(`round-trip log line ${String(i).padStart(3, "0")}`);
  process.exit(1);
}
JS
C14=$(commit_version 14 3)
printf '%s 10\n%s 11\n%s 12\n%s 13\n%s 14\n' "$C10" "$C11" "$C12" "$C13" "$C14" > "$TMP_ROOT/pulls"

# --- one throwaway home with its fakes ---------------------------------------

new_home() {  # <name>; sets H and the FIXTURE_* paths
  H=$(make_home "$1")
  export QUARTERDECK_HOME="$H/quarterdeck"
  mkdir -p "$QUARTERDECK_HOME"
  export FIXTURE_DB="$H/work.sqlite" FIXTURE_LOG="$H/calls.log" FIXTURE_CARDS="$H/cards.json"
  export FIXTURE_PACKAGES="$H/packages" FIXTURE_SOURCE="$SOURCE" FIXTURE_PULLS="$TMP_ROOT/pulls"
  export FIXTURE_MAIN="$H/main-home" FIXTURE_OTHER="$H/other-home"
  mkdir -p "$FIXTURE_MAIN/state" "$FIXTURE_OTHER/state"
  ln -s "$ROOT/bin" "$FIXTURE_MAIN/bin"
  unset FIXTURE_REHEARSAL FIXTURE_LATE_CARD FIXTURE_UPGRADE FIXTURE_NOTE_HOME FIXTURE_ROUND_TRIP
  : > "$FIXTURE_LOG"
  printf '{"items":[]}\n' > "$FIXTURE_CARDS"
  sqlite3 "$FIXTURE_DB" 'CREATE TABLE t(x); INSERT INTO t VALUES (1); PRAGMA user_version = 3;'
  mkdir -p "$FIXTURE_PACKAGES/firstmate-quarterdeck"
  printf 'old\n' > "$FIXTURE_PACKAGES/firstmate-quarterdeck/which"
  printf '%s\n' "$C10" > "$FIXTURE_PACKAGES/firstmate-quarterdeck/.fm-installed-commit"
  printf 'repo=Example/quarterdeck\nunit=fixture-web.service\n' > "$H/config/quarterdeck"
  cat > "$H/fakebin/gh" <<'SH'
#!/usr/bin/env bash
case "$1 $2" in
  "repo clone") exec git clone -q "$FIXTURE_SOURCE" "$4" ;;
  "api --paginate")
    sha=${3#repos/*/*/commits/}
    grep "^${sha%/pulls} " "$FIXTURE_PULLS" | cut -d' ' -f2 | grep . ;;
  *) exit 99 ;;
esac
SH
  cat > "$H/fakebin/npm" <<'SH'
#!/usr/bin/env bash
case "$1" in
  root) printf '%s\n' "$FIXTURE_PACKAGES" ;;
  ci|run) ;;
  pack) tar -czf package.tgz dist package.json && echo package.tgz ;;
  install)
    printf 'npm install\n' >> "$FIXTURE_LOG"
    rm -rf -- "${FIXTURE_PACKAGES:?}/firstmate-quarterdeck"
    mkdir -p "$FIXTURE_PACKAGES/firstmate-quarterdeck"
    tar -xzf "$3" -C "$FIXTURE_PACKAGES/firstmate-quarterdeck" ;;
  *) exit 99 ;;
esac
SH
  cat > "$H/fakebin/systemctl" <<'SH'
#!/usr/bin/env bash
[ "$2" = cat ] || printf 'systemctl %s\n' "$*" >> "$FIXTURE_LOG"
SH
  cat > "$H/fakebin/curl" <<'SH'
#!/usr/bin/env bash
printf 'curl %s\n' "${!#}" >> "$FIXTURE_LOG"
# The page hands a note to the main home's command; FIXTURE_NOTE_HOME is the home
# whose settings the page was started with.
case "${!#}" in
  */api/inbox)
    while [ "$1" != --data ]; do shift; done
    home=${FIXTURE_NOTE_HOME:-$FIXTURE_MAIN}
    [ "$home" != none ] || exit 22
    FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
      "$FIXTURE_MAIN/bin/fm-inbox.sh" note "$(jq -r .text <<<"$2")" >/dev/null ;;
esac
SH
  cat > "$H/fakebin/firstmate-quarterdeck" <<'SH'
#!/usr/bin/env bash
[ "$1" = list ] && [ "$2 $3" = "--status open,snoozed" ] && exec cat "$FIXTURE_CARDS"
exit 0
SH
  chmod +x "$H/fakebin/"*
}

install_cmd() {  # <args...>; sets OUT and RC
  RC=0
  OUT=$(PATH="$H/fakebin:$PATH" REAL_TASKS_AXI="$TASKS_AXI_BIN" FM_HOME="$H" \
    FM_STATE_OVERRIDE="$H/state" FM_DATA_OVERRIDE="$H/data" FM_CONFIG_OVERRIDE="$H/config" \
    bash "$ROOT/bin/fm-quarterdeck-install.sh" "$@" 2>&1) || RC=$?
}

expect_clear() {  # <what> <args...>
  local what=$1
  shift
  install_cmd "$@"
  [ "$RC" -eq 0 ] || fail "$what: expected clear, got $RC: $OUT"
  assert_contains "$OUT" "clear: " "$what"
}

expect_refused() {  # <what> <text> <args...>
  local what=$1 text=$2
  shift 2
  install_cmd "$@"
  [ "$RC" -eq 1 ] || fail "$what: expected a refusal, got $RC: $OUT"
  assert_contains "$OUT" "refused: " "$what"
  assert_contains "$OUT" "$text" "$what"
  assert_untouched "$what"
}

assert_untouched() {  # <what>
  [ "$(cat "$FIXTURE_PACKAGES/firstmate-quarterdeck/which" 2>/dev/null)" = old ] \
    || fail "$1: the installed package changed"
  [ "$(sqlite3 "$FIXTURE_DB" 'PRAGMA user_version;')" = 3 ] || fail "$1: the live database changed"
  ! grep -q '^npm install\|^systemctl\|^curl\|setup' "$FIXTURE_LOG" \
    || fail "$1: something was installed: $(cat "$FIXTURE_LOG")"
}

WORDS4="Upgrade the work database to version 4"

ask() {  # <version>
  run_captain "$H" hold "quarterdeck-db-v$1" --title "Upgrade the work database" --repo sample \
    --reason "May the install upgrade the shared work database?" \
    --option "Upgrade the work database to version $1" --option "Not yet" \
    --recommend "Not yet" >/dev/null 2>"$H/err" \
    || fail "could not ask about version $1: $(cat "$H/err")"
}

answer() {  # <version> <words>
  printf '%s' "$2" > "$H/decision"
  run_captain "$H" answer "quarterdeck-db-v$1" --decision-file "$H/decision" --source chat >/dev/null 2>"$H/err" \
    || fail "could not record the answer about version $1: $(cat "$H/err")"
}

card() {  # <kind> <status> <url>
  jq -n --arg kind "$1" --arg status "$2" --arg url "$3" --arg body "about $PR_BASE/11" \
    '{items:[{key:"fm:other:some-task:1:0",kind:$kind,status:$status,body:$body,links:[{url:$url,label:"PR"}]}]}'
}

# --- the database rule ---------------------------------------------------------

test_check_changes_nothing() {
  new_home check
  expect_clear "an install without a database upgrade" --check "$C11"
  assert_untouched "check-only mode"
  assert_absent "$H/data/quarterdeck-installs" "check-only mode wrote a backup"
  pass "check-only mode prints the verdict and changes nothing"
}

test_upgrade_needs_the_exact_answer() {
  new_home upgrade
  expect_refused "no answer" "from version 3 to 4" "$C12"
  assert_contains "$OUT" "quarterdeck-db-v4" "the refusal names the task to answer"
  ask 4
  expect_refused "an unanswered question" "$WORDS4" --check "$C12"
  answer 4 "$WORDS4, but wait for my word"
  expect_refused "an answer with other words" "$WORDS4" --check "$C12"
  ask 5
  answer 5 "Upgrade the work database to version 5"
  expect_refused "an answer about another version" "$WORDS4" --check "$C12"
  pass "a database upgrade is refused without the captain's exact answer for that version"
}

test_upgrade_with_the_answer() {
  new_home approved
  ask 4
  answer 4 "$WORDS4"
  expect_clear "an answer recorded from chat" --check "$C12"

  new_home approved-page
  ask 4
  printf 'quarterdeck-db-v4\t%s\t\tdone\n' "$WORDS4" \
    | run_captain "$H" answers --source "Quarterdeck" >/dev/null 2>&1 || fail "the keyed answer was not recorded"
  expect_clear "an answer recorded from the page" --check "$C12"
  pass "the captain's recorded answer for that version lets the upgrade through"
}

test_answered_with() {
  local rc
  new_home predicate
  answered() { rc=0; run_captain "$H" answered-with "$@" >/dev/null 2>&1 || rc=$?; }
  answered absent-task yes
  [ "$rc" -eq 1 ] || fail "an absent task answered $rc"
  ask 4
  answer 4 "$WORDS4"
  answered quarterdeck-db-v4 "$WORDS4"
  [ "$rc" -eq 0 ] || fail "the recorded answer was not recognized: $rc"
  answered quarterdeck-db-v4 "Upgrade the work database"
  [ "$rc" -eq 1 ] || fail "part of the answer counted as the answer: $rc"
  printf 'backend = "markdown"\n[markdown]\npath = "data/backlog.md"\narchive = "data/done-archive.md"\ndone_keep = 0\n' > "$H/.tasks.toml"
  tasks_in "$H" add newer "Newer finished work" --repo sample --start >/dev/null || fail "could not add the newer work"
  tasks_in "$H" "done" newer >/dev/null || fail "could not finish the newer work"
  assert_no_grep "quarterdeck-db-v4" "$H/data/backlog.md" "the answered call did not move to the archive"
  answered quarterdeck-db-v4 "$WORDS4"
  [ "$rc" -eq 0 ] || fail "the archived answer was not recognized: $rc"
  printf 'backend = "nonsense"\n' > "$H/.tasks.toml"
  answered quarterdeck-db-v4 "$WORDS4"
  [ "$rc" -eq 2 ] || fail "unreadable records answered $rc"
  expect_refused "unreadable answers" "must be readable" --check "$C12"
  pass "answered-with accepts only the exact recorded answer and says when it cannot read"
}

test_older_build_is_refused() {
  new_home older
  sqlite3 "$FIXTURE_DB" 'PRAGMA user_version = 9;'
  install_cmd --check "$C11"
  [ "$RC" -eq 1 ] || fail "a build older than the database was accepted: $OUT"
  assert_contains "$OUT" "Choose a newer commit" "older build"
  pass "a build that cannot open the live database is refused"
}

# --- the open question rule ----------------------------------------------------

test_open_page_card_refuses() {
  local status
  new_home cards
  for status in open snoozed; do
    card question "$status" "$PR_BASE/11/files" > "$FIXTURE_CARDS"
    expect_refused "a question ($status)" "fm:other:some-task:1:0" "$C11"
    assert_contains "$OUT" "$PR_BASE/11" "the refusal names the pull request"
  done
  card question open "$PR_BASE/11" > "$FIXTURE_CARDS"
  ask 4
  answer 4 "$WORDS4"
  expect_refused "an earlier change under a later commit" "$PR_BASE/11" --check "$C13"
  # The body names pull request 11 in both; only links count.
  card question open "$PR_BASE/10" > "$FIXTURE_CARDS"
  expect_clear "a question about an installed change" --check "$C11"
  card info open "$PR_BASE/11" > "$FIXTURE_CARDS"
  expect_clear "a notice that asks nothing" --check "$C11"
  pass "an open page question refuses only when it links a pull request the install carries"
}

test_open_backlog_hold_refuses() {
  new_home backlog
  tasks_in "$H" add ship-eleven "Ship $PR_BASE/11" --repo sample >/dev/null || fail "could not add the task"
  expect_clear "a task that is not a question" --check "$C11"
  run_captain "$H" hold ship-eleven --reason "Is this wanted?" --needs action --no-follow-ups >/dev/null 2>"$H/err" \
    || fail "could not hold the task: $(cat "$H/err")"
  expect_refused "an open question in the backlog" "open question ship-eleven" "$C11"
  pass "an open question in this home's backlog refuses even when the page does not list it"
}

# --- what cannot be read -------------------------------------------------------

test_unreadable_refuses() {
  new_home unreadable
  printf 'not json\n' > "$FIXTURE_CARDS"
  expect_refused "an unreadable page" "open questions on the Quarterdeck page" "$C11"
  printf '{"items":[]}\n' > "$FIXTURE_CARDS"
  FIXTURE_PULLS=/dev/null expect_refused "unknown pull requests" "which pull requests" "$C11"
  FIXTURE_DB="$H/none.sqlite" install_cmd "$C11"
  [ "$RC" -eq 1 ] || fail "a missing database was accepted: $OUT"
  assert_contains "$OUT" "live work database's version must be readable" "missing database"
  assert_absent "$H/none.sqlite" "reading a missing database created it"
  expect_refused "a short commit" "full 40-character id" "${C11:0:12}"
  expect_refused "a commit without the installed one" "contains the installed commit" --installed "$C10" "$(
    git -C "$SOURCE" commit-tree -m other "$C10^{tree}")"
  rm -f -- "$FIXTURE_PACKAGES/firstmate-quarterdeck/.fm-installed-commit"
  expect_refused "no recorded commit" "--installed" "$C11"
  expect_clear "a stated installed commit" --check --installed "$C10" "$C11"
  pass "anything that cannot be read refuses"
}

# --- installing ----------------------------------------------------------------

test_install() {
  local backup
  new_home install
  ask 4
  answer 4 "$WORDS4"
  install_cmd "$C12"
  [ "$RC" -eq 0 ] || fail "the install failed: $OUT"
  assert_contains "$OUT" "installed: $C12" "install"
  backup=$(printf '%s\n' "$OUT" | sed -n 's/^backup: //p')
  [ "$(cat "$backup/package/which")" = old ] || fail "the old package was not backed up"
  [ "$(sqlite3 "$backup/work.sqlite" 'PRAGMA user_version; SELECT x FROM t;')" = $'3\n1' ] \
    || fail "the database was not backed up"
  [ "$(sqlite3 "$FIXTURE_DB" 'PRAGMA user_version;')" = 3 ] || fail "the rehearsal wrote to the live database"
  [ "$(cat "$FIXTURE_PACKAGES/firstmate-quarterdeck/.fm-installed-commit")" = "$C12" ] \
    || fail "the installed commit was not recorded"
  [ "$(sed 's/ .*//' "$FIXTURE_LOG" | uniq | tr '\n' ' ')" = "work-axi npm systemctl work-axi curl " ] \
    || fail "the steps ran out of order: $(cat "$FIXTURE_LOG")"
  assert_grep "import $FIXTURE_MAIN --home main --host rehearsal" "$FIXTURE_LOG" "a home was not rehearsed as a copy"
  assert_grep "systemctl --user restart fixture-web.service" "$FIXTURE_LOG" "the service was not restarted"
  # Pull request 12 is installed now, so a question about it no longer counts.
  sqlite3 "$FIXTURE_DB" 'PRAGMA user_version = 4;'
  card question open "$PR_BASE/12" > "$FIXTURE_CARDS"
  expect_clear "the next install" --check "$C13"
  pass "an install backs up, rehearses on a copy, installs, restarts, checks the page and records the commit"
}

test_install_upgrades_by_command() {
  local backup
  new_home upgrades
  expect_refused "an upgrade without the captain's answer" "$WORDS4" "$C13"
  assert_no_grep "work-axi upgrade" "$FIXTURE_LOG" "the upgrade ran without the captain's answer"
  ask 4
  answer 4 "$WORDS4"
  FIXTURE_UPGRADE=unknown expect_refused "a build that cannot say" "whether it has an upgrade command" "$C13"
  : > "$FIXTURE_LOG"
  install_cmd "$C13"
  [ "$RC" -eq 0 ] || fail "the install failed: $OUT"
  [ "$(sqlite3 "$FIXTURE_DB" 'PRAGMA user_version;')" = 4 ] || fail "the live database was not upgraded"
  backup=$(printf '%s\n' "$OUT" | sed -n 's/^backup: //p')
  [ "$(sqlite3 "$backup/work.sqlite" 'PRAGMA user_version;')" = 3 ] || fail "the backup was not made before the upgrade"
  [ "$(grep -v '^curl' "$FIXTURE_LOG" | cut -d' ' -f1,2 | uniq | tr '\n' ';')" \
    = "work-axi upgrade;work-axi import;npm install;work-axi upgrade;systemctl --user;work-axi setup;" ] \
    || fail "the steps ran out of order: $(cat "$FIXTURE_LOG")"

  new_home upgrades-current
  sqlite3 "$FIXTURE_DB" 'PRAGMA user_version = 4;'
  install_cmd "$C13"
  [ "$RC" -eq 0 ] || fail "an install on a current database failed: $OUT"
  assert_contains "$OUT" "installed: $C13" "current database"

  new_home upgrades-fails
  ask 4
  answer 4 "$WORDS4"
  FIXTURE_UPGRADE=fail install_cmd "$C13"
  [ "$RC" -eq 1 ] || fail "a failed upgrade passed as an install: $OUT"
  assert_contains "$OUT" "the work database was not upgraded" "failed upgrade"
  assert_no_grep "systemctl" "$FIXTURE_LOG" "the service was restarted on a database that was not upgraded"
  pass "a build with an upgrade command upgrades the live database after the backup and before the restart"
}

# No home was woken, holds a waiting note, or still expects a test note.
assert_no_note_left() {  # <what>
  local home
  for home in "$H" "$FIXTURE_MAIN" "$FIXTURE_OTHER"; do
    [ ! -s "$home/state/.wake-queue" ] || fail "$1: a home was woken: $(cat "$home/state/.wake-queue")"
    [ -z "$(find "$home/state/inbox" -maxdepth 1 -name '*.note' 2>/dev/null)" ] || fail "$1: a note still waits in $home"
    [ -z "$(find "$home/state/inbox/.test-notes" -type f 2>/dev/null)" ] || fail "$1: $home still expects a test note"
  done
}

test_install_proves_notes_arrive() {
  new_home notes
  install_cmd "$C11"
  [ "$RC" -eq 0 ] || fail "the install failed: $OUT"
  assert_contains "$OUT" "notes: a test note from the page reached the main home" "delivered note"
  [ -n "$(find "$FIXTURE_MAIN/state/inbox/handled" -name '*.note')" ] || fail "the test note never reached the main home"
  assert_no_note_left "a delivered test note"

  new_home notes-caller
  FIXTURE_NOTE_HOME="$H" install_cmd "$C11"
  [ "$RC" -eq 1 ] || fail "a note in the caller's home passed: $OUT"
  assert_contains "$OUT" "reached $H instead of only the main home $FIXTURE_MAIN" "note in the caller's home"
  assert_no_note_left "a test note in the caller's home"

  new_home notes-other
  FIXTURE_NOTE_HOME="$FIXTURE_OTHER" install_cmd "$C11"
  [ "$RC" -eq 1 ] || fail "a note in another home passed: $OUT"
  assert_contains "$OUT" "reached $FIXTURE_OTHER instead" "note in another home"
  assert_no_note_left "a test note in another home"

  new_home notes-lost
  FIXTURE_NOTE_HOME=none install_cmd "$C11"
  [ "$RC" -eq 1 ] || fail "a lost note passed: $OUT"
  assert_contains "$OUT" "did not reach the main home" "lost note"
  assert_no_note_left "a lost test note"

  new_home notes-old-main
  rm -f -- "$FIXTURE_MAIN/bin"
  mkdir "$FIXTURE_MAIN/bin"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$FIXTURE_MAIN/bin/fm-inbox.sh"
  chmod +x "$FIXTURE_MAIN/bin/fm-inbox.sh"
  install_cmd "$C11"
  [ "$RC" -eq 1 ] || fail "a main home that cannot expect a test note passed: $OUT"
  assert_contains "$OUT" "so nothing was installed" "main home without test notes"
  assert_untouched "a main home without test notes"
  pass "an install passes only when a test note reaches the main home, and the note wakes nobody"
}

test_failed_round_trip_stops_the_install() {
  new_home round-trip
  export FIXTURE_ROUND_TRIP=fail
  install_cmd "$C14"
  [ "$RC" -eq 1 ] || fail "a failed round-trip check still installed: $OUT"
  assert_contains "$OUT" "failed: The round-trip check failed" "failed round trip"
  assert_grep "round-trip --firstmate $ROOT --db " "$FIXTURE_LOG" "the round-trip check did not run on the copy"
  assert_untouched "a failed round-trip check"
  unset FIXTURE_ROUND_TRIP
  pass "a failed round-trip check on the copy stops before the install"
}

test_failed_round_trip_keeps_its_full_log() {
  local backup kept lines
  new_home round-trip-log
  export FIXTURE_ROUND_TRIP=fail
  install_cmd "$C14"
  [ "$RC" -eq 1 ] || fail "a failed round-trip check still installed: $OUT"
  backup=$(printf '%s\n' "$OUT" | sed -n 's/^backup: //p')
  [ -n "$backup" ] || fail "the install named no backup directory: $OUT"
  kept="$backup/install.log"
  assert_present "$kept" "the full log was not kept beside the backup"
  lines=$(wc -l < "$kept")
  [ "$lines" -gt 20 ] || fail "the kept log holds only $lines lines, not the full log"
  assert_grep "round-trip log line 001" "$kept" "the kept log misses the lines the tail dropped"
  assert_grep "round-trip log line 025" "$kept" "the kept log misses the end of the log"
  assert_contains "$OUT" "$kept" "the failure message does not name the kept log"
  assert_contains "$OUT" "round-trip log line 025" "the printed tail lost its last lines"
  assert_not_contains "$OUT" "round-trip log line 001" "the printed tail showed more than the last 20 lines"
  assert_untouched "a failed round-trip check"
  unset FIXTURE_ROUND_TRIP
  pass "a failed round-trip check keeps the full log in the backup directory and names its path"
}

test_stops_before_installing() {
  new_home stops
  export FIXTURE_REHEARSAL=fail
  install_cmd "$C11"
  [ "$RC" -eq 1 ] || fail "a failed rehearsal still installed: $OUT"
  assert_contains "$OUT" "failed: The rehearsal failed" "failed rehearsal"
  assert_untouched "a failed rehearsal"
  unset FIXTURE_REHEARSAL
  card question open "$PR_BASE/11" > "$H/late.json"
  export FIXTURE_LATE_CARD="$H/late.json"
  expect_refused "a question opened during the rehearsal" "$PR_BASE/11" "$C11"
  pass "a failed rehearsal or a question opened meanwhile stops before the install"
}

test_failed_round_trip_stops_the_install
test_failed_round_trip_keeps_its_full_log
test_check_changes_nothing
test_upgrade_needs_the_exact_answer
test_upgrade_with_the_answer
test_answered_with
test_older_build_is_refused
test_open_page_card_refuses
test_open_backlog_hold_refuses
test_unreadable_refuses
test_install
test_install_upgrades_by_command
test_install_proves_notes_arrive
test_stops_before_installing
