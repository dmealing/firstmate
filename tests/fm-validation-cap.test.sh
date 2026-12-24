#!/usr/bin/env bash
# Behavioral coverage for the temporary one-project validation cap
# (bin/fm-validation-cap-lib.sh) through bin/fm-validation-admit.sh: other
# projects unchanged, one start at a time over a made-up run database, the slot
# claim and its three ends, a local-folder or repo= origin and a test command
# that waits with no bound even in a wait-no-turns home, keeps the slot while
# it runs, and gives back its branch's own go claim once it ends, including
# through a memory shortage in between, memory holds with one notice each way
# and a fresh episode to the current caller's home when an old hold file is
# left stale, an unreadable database, the bounded foreground wait, and the off
# switch.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v sqlite3 >/dev/null 2>&1 || { echo "skip: sqlite3 not found"; exit 0; }

BASE_PATH=${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}
TMP_ROOT=$(fm_test_tmproot fm-validation-cap)
ADMIT="$ROOT/bin/fm-validation-admit.sh"

# world <name>: a fresh home, setting, run database, project checkout on branch
# mine, and stand-in probes with healthy memory. Sets W.
# The stand-in sleep returns at once after running $W/on-sleep when present; the
# stand-in date adds $W/clock seconds, so a test can move time forward.
world() {
  local fakebin
  W="$TMP_ROOT/$1"
  mkdir -p "$W/home" "$W/nm"
  fakebin=$(fm_fakebin "$W")
  printf 'repo=acme/widget\n' > "$W/cap"
  # Only the host probe asks for -s; the lock code must see the real system.
  printf '#!/usr/bin/env bash\n[ "$*" = -s ] || exec %s "$@"\necho Darwin\n' "$(command -v uname)" > "$fakebin/uname"
  cat > "$fakebin/sysctl" <<SH
#!/usr/bin/env bash
case "\$2" in
  vm.loadavg) echo '{ 1.00 1.00 1.00 }' ;;
  kern.memorystatus_level) cat "$W/free" ;;
  kern.memorystatus_vm_pressure_level) cat "$W/pressure" ;;
  hw.memsize) echo 68719476736 ;;
  hw.logicalcpu) echo 8 ;;
esac
SH
  cat > "$fakebin/vm_stat" <<SH
#!/usr/bin/env bash
n=\$((\$(cat "$W/swapouts") + \$(cat "$W/swap-step"))); echo "\$n" > "$W/swapouts"
printf 'Mach Virtual Memory Statistics: (page size of 16384 bytes)\nSwapins: 9.\nSwapouts: %s.\n' "\$n"
SH
  printf '#!/usr/bin/env bash\n[ ! -f "%s/on-sleep" ] || . "%s/on-sleep"\n' "$W" "$W" > "$fakebin/sleep"
  # shellcheck disable=SC2016
  printf '#!/usr/bin/env bash\n[ "$*" = +%%s ] || exec /bin/date "$@"\necho $(( $(/bin/date +%%s) + $(cat "%s/clock") ))\n' "$W" > "$fakebin/date"
  chmod +x "$fakebin"/*
  echo 60 > "$W/free"; echo 1 > "$W/pressure"; echo 900000 > "$W/swapouts"; echo 0 > "$W/swap-step"; echo 0 > "$W/clock"
  checkout mine git@github.com:Acme/widget.git
  db "create table repos (id text, upstream_url text);
      create table runs (id text, repo_id text, branch text, status text, created_at integer, awaiting_agent_since integer);
      create table step_results (run_id text, step_name text, status text);
      insert into repos values ('ssh', 'git@github.com:acme/widget.git'), ('https', 'https://github.com/Acme/Widget'), ('other', 'git@github.com:acme/widget-two.git'), ('fake', 'git@github.com:x/acme-widget.git');"
}

db() { sqlite3 "$W/nm/state.sqlite" "$1" || fail "fixture database: $1"; }

# run_row <id> <repo> <branch> <run status> <test status> [<waiting since>]
run_row() {
  db "insert into runs values ('$1', '$2', '$3', '$4', $(date +%s) + $(cat "$W/clock"), ${6:-null});
      insert into step_results values ('$1', 'review', 'completed'), ('$1', 'test', '$5');"
}

checkout() {  # <branch> <origin>: a project worktree at $W/<branch>
  if ! { git init -q "$W/$1" && git -C "$W/$1" symbolic-ref HEAD "refs/heads/$1" && git -C "$W/$1" remote add origin "$2"; }; then
    fail "fixture checkout $1"
  fi
}

ask() {  # <checkout> [args...]
  local dir=$1 home=${ASK_HOME:-$W/home}
  shift
  (cd "$W/$dir" && PATH="$W/fakebin:$BASE_PATH" FM_VALIDATION_CAP_FILE="$W/cap" FM_VALIDATION_START_FILE="$W/start" \
    FM_HOME="$home" FM_CONFIG_OVERRIDE="$home/config" FM_STATE_OVERRIDE='' NM_HOME="$W/nm" "$ADMIT" --interval 0 "$@" 2>&1)
}

expect_go() {  # <what> <checkout> [args...]
  local what=$1 out rc
  shift
  out=$(ask "$@"); rc=$?
  expect_code 0 "$rc" "$what: $out"
  assert_contains "$out" 'validation-cap: go reason=free' "$what must go"
}

expect_wait() {  # <what> <reason> <checkout> [args...]
  local what=$1 reason=$2 out rc
  shift 2
  out=$(ask "$@"); rc=$?
  expect_code 75 "$rc" "$what: $out"
  assert_contains "$out" "validation-cap: wait reason=$reason" "$what must wait"
}

notes() { cat "${2:-$W/home}/state/inbox/"*.note 2>/dev/null | grep -c "$1"; }

test_other_projects_are_unchanged() {
  local plain out
  world other
  run_row r1 ssh theirs running running
  echo 4 > "$W/pressure"
  checkout neighbor https://github.com/acme/widget-two.git
  out=$(ask neighbor)
  plain=$(rm "$W/cap"; ask neighbor)
  assert_equals "$plain" "$out" "another project must get the same output with the cap on"
  assert_equals 1 "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" "another project must get one line"
  assert_contains "$out" 'validation-admit: admit reason=ok' "another project must start"
  [ ! -e "$W/start.cap-claim" ] || fail "another project must take no slot"
  assert_equals "$plain" "$(ask mine)" "with no setting the project itself is not capped"
  pass "other projects, and every project with the setting absent, start as before"
}

test_second_run_waits_for_the_first() {
  local out rc
  world second
  run_row r1 https theirs running running
  cat > "$W/on-sleep" <<SH
echo x >> "$W/naps"
[ "\$(wc -l < "$W/naps")" -lt 9 ] || sqlite3 "$W/nm/state.sqlite" "update step_results set status = 'completed' where step_name = 'test'"
SH
  out=$(ask mine --wait 2); rc=$?
  expect_code 0 "$rc" "the second start: $out"
  assert_contains "$out" 'validation-cap: wait reason=slot' "the second start must wait and say why"
  assert_contains "$out" 'run r1 on theirs has not finished its tests (test step: running)' "the wait must name the run"
  assert_contains "$(printf '%s\n' "$out" | tail -1)" 'validation-cap: go' "it must go by itself, past --wait, once the first run's tests end"
  assert_equals running "$(sqlite3 "$W/nm/state.sqlite" "select status from runs")" "the first run must be left alone"
  pass "a second start waits past --wait and goes once the first run's tests end"
}

test_which_runs_hold_the_slot() {
  local row repo status test now
  now=$(date +%s)
  for row in 'ssh running pending' 'https pending pending' 'ssh running fixing' 'ssh brand-new running' "ssh running awaiting_approval $((now - 60))"; do
    world "holds-${row//[ \/]/-}"
    # shellcheck disable=SC2086
    set -- $row; repo=$1 status=$2 test=$3
    run_row r1 "$repo" theirs "$status" "$test" "${4:-}"
    expect_wait "[$row]" slot mine
  done
  for row in 'ssh running completed' 'ssh running skipped' 'ssh completed running' 'ssh failed failed' 'ssh cancelled running' \
    'ssh ci_monitor_interrupted running' 'other running running' 'fake running running' "ssh running awaiting_approval $((now - 7200))"; do
    world "free-${row//[ \/]/-}"
    # shellcheck disable=SC2086
    set -- $row; repo=$1 status=$2 test=$3
    run_row r1 "$repo" theirs "$status" "$test" "${4:-}"
    expect_go "[$row]" mine
  done
  world own
  run_row r1 ssh mine running running
  expect_go "a caller whose own branch is the active run" mine
  pass "only an unfinished test step holds the slot, and a long-unanswered question lets go"
}

test_claim_closes_the_start_gap() {
  local i goes
  world claim
  for i in 1 2 3 4; do checkout "lane$i" https://github.com/acme/widget; done
  for i in 1 2 3 4; do ask "lane$i" > "$W/out$i" & done
  wait
  goes=$(cat "$W"/out? | grep -c 'validation-cap: go')
  assert_equals 1 "$goes" "of four starts at once exactly one may go: $(cat "$W"/out?)"
  i=$(grep -l 'validation-cap: go' "$W"/out?); i=${i##*out}
  expect_wait "a later start while the claimed run has not appeared" slot mine
  expect_go "the claiming branch asking again" "lane$i"
  run_row r1 ssh "lane$i" running running
  expect_wait "a start while the claimed run tests" slot mine
  db "update step_results set status = 'completed' where step_name = 'test'"
  expect_go "a start once the claimed run's tests end" mine
  pass "a go takes the slot at once, and the claim ends when its run appears"
}

test_abandoned_claims_end() {
  local rc
  world expiry
  checkout gone https://github.com/acme/widget
  expect_go "the first claim" gone
  echo 800 > "$W/clock"
  expect_wait "a start inside the claim's life" slot mine
  echo 901 > "$W/clock"
  expect_go "a start after the claim expired" mine

  # A session is a process named like a harness; it dies right after its go.
  world death
  checkout gone https://github.com/acme/widget
  ln -s "$BASH" "$W/claude"
  # shellcheck disable=SC2016
  (cd "$W/gone" && PATH="$W/fakebin:$BASE_PATH" FM_VALIDATION_CAP_FILE="$W/cap" FM_VALIDATION_START_FILE="$W/start" \
    FM_HOME="$W/home" FM_CONFIG_OVERRIDE="$W/home/config" NM_HOME="$W/nm" \
    "$W/claude" -c '"$1" > "$2"; cp "$3" "$4"; exit 0' _ "$ADMIT" "$W/out" "$W/start.cap-claim" "$W/claim-seen"); rc=$?
  expect_code 0 "$rc" "the stand-in session"
  assert_contains "$(cat "$W/out")" 'validation-cap: go' "the session must get the slot"
  grep -q '^[0-9]*|[0-9]' "$W/claim-seen" || fail "the claim must record the session, or this case proves nothing: $(cat "$W/claim-seen")"
  expect_go "a start after the claiming session died" mine
  pass "an abandoned claim ends when its session dies or after fifteen minutes"
}

test_local_origin_shares_the_slot() {
  local out rc
  world local-origin
  checkout local "$W/upstream"
  checkout local2 "$W/upstream-two"
  run_row r1 ssh theirs running running
  assert_equals 1 "$(ask local | wc -l | tr -d ' ')" "with only repo= a local-folder origin is not capped"
  printf 'local=%s\n' "$W/upstream" >> "$W/cap"
  expect_wait "a local checkout while the project tests" slot local
  assert_equals 1 "$(ask local2 | wc -l | tr -d ' ')" "another local folder is not capped"
  db "update step_results set status = 'completed' where step_name = 'test'"
  expect_go "a local checkout once the slot is free" local
  expect_wait "a project start after the local checkout's go" slot mine
  rm "$W/start.cap-claim"
  db "insert into repos values ('local', '$W/upstream')"
  run_row r2 local elsewhere running running
  expect_wait "a project start while a recorded run of the local folder tests" slot mine
  echo "local=$W/up'stream" > "$W/cap"; echo 'repo=acme/widget' >> "$W/cap"
  out=$(ask mine); rc=$?
  expect_code 0 "$rc" "an unusable local line: $out"
  assert_contains "$out" 'has an unusable local=<absolute path> line' "an unusable local line must be reported"
  assert_contains "$out" 'validation-cap: go' "an unusable local line must leave the project capped"
  pass "a checkout of the named local folder shares the one slot in both directions"
}

test_command_waits_with_no_wait_flag_then_runs() {
  local out rc
  world waits
  checkout local "$W/upstream"
  printf 'local=%s\n' "$W/upstream" >> "$W/cap"
  run_row r1 ssh theirs running running
  cat > "$W/on-sleep" <<SH
echo x >> "$W/naps"
[ "\$(wc -l < "$W/naps")" -lt 3 ] || sqlite3 "$W/nm/state.sqlite" "update step_results set status = 'completed' where step_name = 'test'"
SH
  out=$(ask local -- touch "$W/ran"); rc=$?
  expect_code 0 "$rc" "a hand-run test command with no --wait: $out"
  assert_contains "$out" 'validation-cap: wait reason=slot' "it must wait while another run tests, not take a load or spacing slot"
  assert_contains "$(printf '%s\n' "$out" | tail -1)" 'validation-cap: go' "it must go by itself once the first run's tests end"
  [ -e "$W/ran" ] || fail "the command must run once the slot is free"
  pass "a hand-run test command with no --wait waits for the slot without a bound, then runs"
}

test_command_matched_by_origin_holds_the_slot() {
  local rc
  world origin-command
  checkout elsewhere https://github.com/Acme/Widget
  mkfifo "$W/started" "$W/finish"
  # shellcheck disable=SC2016
  ask mine -- /bin/bash -c 'echo > "$1"; read -r _ <> "$2"' _ "$W/started" "$W/finish" > "$W/out" &
  read -r -t 30 _ <> "$W/started" || fail "the origin-matched test command did not start: $(cat "$W/out")"
  expect_wait "another checkout while an origin-matched test command runs" slot elsewhere
  echo > "$W/finish"
  wait "$!"; rc=$?
  expect_code 0 "$rc" "the origin-matched test command's own status: $(cat "$W/out")"
  expect_go "a start once the origin-matched command ended" elsewhere
  pass "a test command matched by repo= origin (not local=) holds the slot exactly as a local-folder one does"
}

test_hold_gives_back_the_branch_own_go() {
  local rc
  world restore
  checkout other https://github.com/Acme/Widget
  expect_go "the first go on mine" mine
  mkfifo "$W/started" "$W/finish"
  # shellcheck disable=SC2016
  ask mine -- /bin/bash -c 'echo > "$1"; read -r _ <> "$2"' _ "$W/started" "$W/finish" > "$W/out" &
  read -r -t 30 _ <> "$W/started" || fail "the test command on the claimed branch did not start: $(cat "$W/out")"
  echo > "$W/finish"
  wait "$!"; rc=$?
  expect_code 0 "$rc" "the test command's own status: $(cat "$W/out")"
  expect_wait "a different branch after the test command ends" slot other
  pass "a hold on the branch holding the go gives that go back, with its original claim, once the command ends"
}

test_hold_on_own_branch_survives_memory_shortage() {
  local rc bgpid
  world survives-memory
  checkout other https://github.com/Acme/Widget
  expect_go "the first go on mine" mine
  echo 2 > "$W/pressure"
  cat > "$W/on-sleep" <<SH
c=\$(cat "$W/clock"); c=\$((c + 60)); echo "\$c" > "$W/clock"
[ "\$c" -lt 60 ] || echo 1 > "$W/pressure"
SH
  mkfifo "$W/started" "$W/finish"
  # shellcheck disable=SC2016
  ask mine -- /bin/bash -c 'echo > "$1"; read -r _ <> "$2"' _ "$W/started" "$W/finish" > "$W/out" &
  bgpid=$!
  read -r -t 30 _ <> "$W/started" || fail "the held test command did not start once memory recovered: $(cat "$W/out")"
  echo > "$W/finish"
  wait "$bgpid"; rc=$?
  expect_code 0 "$rc" "the held test command's own status: $(cat "$W/out")"
  expect_wait "a different branch after a hold that survived a memory shortage ends" slot other
  pass "a hold on the branch holding the go keeps that go through a memory shortage and gives it back once the command ends"
}

test_wait_no_turns_test_command_waits_without_bound() {
  local out rc
  world wait-no-turns-command
  mkdir -p "$W/home/config"; touch "$W/home/config/wait-no-turns"
  checkout local "$W/upstream"
  printf 'local=%s\n' "$W/upstream" >> "$W/cap"
  run_row r1 ssh theirs running running
  cat > "$W/on-sleep" <<SH
echo x >> "$W/naps"
[ "\$(wc -l < "$W/naps")" -lt 3 ] || sqlite3 "$W/nm/state.sqlite" "update step_results set status = 'completed' where step_name = 'test'"
SH
  out=$(ask local -- touch "$W/ran"); rc=$?
  expect_code 0 "$rc" "a hand-run test command with no --wait in a wait-no-turns home: $out"
  assert_contains "$out" 'validation-cap: wait reason=slot' "it must wait while another run tests, not answer at once with no --wait"
  assert_contains "$(printf '%s\n' "$out" | tail -1)" 'validation-cap: go' "it must go by itself once the first run's tests end, even in a wait-no-turns home"
  [ -e "$W/ran" ] || fail "the command must run once the slot is free"
  pass "a hand-run test command with no --wait waits without a bound even in a home with config/wait-no-turns"
}

test_stale_memory_hold_file_gets_a_new_episode() {
  world stale-memory
  mkdir -p "$W/home2"
  echo 2 > "$W/pressure"
  expect_wait "the first shortage" memory mine
  assert_equals 1 "$(notes 'are on hold')" "the first shortage must leave one notice"
  echo 1 > "$W/pressure"
  echo 50000 > "$W/clock"
  echo 4 > "$W/pressure"
  ASK_HOME="$W/home2" expect_wait "a new shortage from another home, long after the old, uncleared hold" memory mine
  assert_equals 1 "$(notes 'are on hold')" "the old hold's home must not get a second notice for the new shortage"
  assert_equals 1 "$(notes 'are on hold' "$W/home2")" "the new shortage must leave its own notice to the current caller's home"
  pass "a memory hold left behind with no later go starts a fresh episode, to the current caller's home, on the next shortage"
}

test_command_keeps_the_slot_while_it_runs() {
  local out rc
  world command
  checkout local "$W/upstream"
  printf 'local=%s\n' "$W/upstream" >> "$W/cap"
  # The command itself waits for the assertions below, then ends with status 7.
  mkfifo "$W/started" "$W/finish"
  # shellcheck disable=SC2016
  ask local -- /bin/bash -c 'echo > "$1"; read -r -t 60 _ <> "$2"; exit 7' _ "$W/started" "$W/finish" > "$W/out" &
  read -r -t 30 _ <> "$W/started" || fail "the test command did not start: $(cat "$W/out")"
  expect_wait "a project start while the test command runs" slot mine
  echo 5000 > "$W/clock"
  out=$(ask mine)
  assert_contains "$out" 'a test command on local has run for 5' "the slot must outlast the fifteen minutes and name its holder"
  expect_wait "the same checkout while its test command runs" slot local
  echo > "$W/finish"
  wait "$!"; rc=$?
  expect_code 7 "$rc" "the test command's own status: $(cat "$W/out")"
  expect_go "a project start once the test command ended" mine
  pass "a test command holds the slot exactly as long as it runs"
}

test_memory_hold_tells_firstmate_once() {
  world memory
  echo 2 > "$W/pressure"
  expect_wait "a start under kernel memory pressure" memory mine
  expect_wait "the next check" memory mine
  assert_equals 1 "$(notes 'are on hold')" "one hold must leave one notice"
  assert_equals 1 "$(notes '^machine=1')" "the notice must be a machine note"
  [ ! -e "$W/start.cap-claim" ] || fail "a start held on memory must not keep the slot"
  echo 1 > "$W/pressure"
  expect_wait "a start right after a short reading" memory mine
  assert_equals 0 "$(notes 'no longer on hold')" "a brief dip must not end the hold"
  echo 400 > "$W/clock"
  expect_go "a start once memory stayed fine" mine
  assert_equals 1 "$(notes 'no longer on hold')" "the end of the hold must leave one notice"
  expect_go "a later start" mine
  assert_equals 2 "$(notes '^machine=1')" "healthy starts must leave no notice"
  echo 4 > "$W/pressure"
  expect_wait "a second shortage" memory mine
  assert_equals 2 "$(notes 'are on hold')" "a new hold must leave its own notice"
  pass "a memory hold waits and tells firstmate once when it begins and once when it ends"
}

test_memory_signals() {
  world swap-used
  expect_go "swap written long ago but not growing" mine
  world swap-growing
  echo 5000 > "$W/swap-step"
  expect_wait "a machine writing to swap now" memory mine
  world low-available
  echo 10 > "$W/free"
  expect_wait "available memory under the floor" memory mine
  world unknown
  echo > "$W/pressure"; echo > "$W/free"
  expect_go "unreadable memory probes" mine
  pass "pressure, low available memory, and growing swap hold a start; swap merely in use does not"
}

test_unreadable_database_waits() {
  world no-db
  rm "$W/nm/state.sqlite"
  expect_wait "a missing run database" database mine
  [ ! -e "$W/nm/state.sqlite" ] || fail "the check must not create the database"
  echo 'not a database, just some text that is long enough to be read as a header' > "$W/nm/state.sqlite"
  expect_wait "a corrupt run database" database mine
  assert_contains "$(ask mine)" "cannot read $W/nm/state.sqlite" "the wait must say why"
  pass "an unreadable run database waits and says why"
}

test_foreground_home_gets_a_return() {
  local out
  world foreground
  mkdir -p "$W/home/config"; touch "$W/home/config/wait-no-turns"
  run_row r1 ssh theirs running running
  expect_wait "a bounded foreground wait" slot mine --wait 5
  out=$(ask mine --wait 5)
  assert_contains "$(printf '%s\n' "$out" | tail -1)" 'validation-cap: wait' "the last line must say it is still waiting"
  pass "a home whose workers wait in the foreground gets a return at --wait"
}

test_setting() {
  local out rc
  world off-switch
  run_row r1 ssh theirs running running
  printf 'rm -f "%s/cap"\n' "$W" > "$W/on-sleep"
  out=$(ask mine --wait 5); rc=$?
  expect_code 0 "$rc" "removing the setting while a start waits: $out"
  world bad-setting
  run_row r1 ssh theirs running running
  echo "repo=acme/wid'get" > "$W/cap"
  out=$(ask mine); rc=$?
  expect_code 0 "$rc" "an unusable setting"
  assert_contains "$out" 'has no usable repo=<owner>/<name> line' "an unusable setting must be reported"
  pass "removing the setting releases waiting starts, and an unusable one is reported"
}

test_other_projects_are_unchanged
test_second_run_waits_for_the_first
test_which_runs_hold_the_slot
test_claim_closes_the_start_gap
test_abandoned_claims_end
test_local_origin_shares_the_slot
test_command_waits_with_no_wait_flag_then_runs
test_command_matched_by_origin_holds_the_slot
test_hold_gives_back_the_branch_own_go
test_hold_on_own_branch_survives_memory_shortage
test_wait_no_turns_test_command_waits_without_bound
test_stale_memory_hold_file_gets_a_new_episode
test_command_keeps_the_slot_while_it_runs
test_memory_hold_tells_firstmate_once
test_memory_signals
test_unreadable_database_waits
test_foreground_home_gets_a_return
test_setting

echo '# all fm-validation-cap tests passed'
