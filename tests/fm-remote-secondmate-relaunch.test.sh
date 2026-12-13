#!/usr/bin/env bash
# tests/fm-remote-secondmate-relaunch.test.sh - regression coverage for
# bin/fm-remote-secondmate-relaunch.sh: the parent-side tool an operator runs
# to move a remote secondmate onto a new harness, model, or effort.
#
# Reproduces the observed defect: running
# bin/fm-on.sh <id> fm-remote-secondmate-control.sh relaunch <id> <harness>
# <model> <effort> relaunches the agent on its host, but that host-local verb
# can only rewrite its own endpoint record. The parent's own state/<id>.meta
# kept naming the runtime the mate used to run. The wrapper drives the same
# host-local relaunch and then republishes this home's own record from the
# identity the host confirmed.
#
# The remote transport is faked at the SSH boundary, exactly as the other
# remote-secondmate suites fake it, rather than exercising a real host.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-pr-lib.sh
. "$ROOT/bin/fm-pr-lib.sh"

command -v perl >/dev/null 2>&1 || { echo "skip: perl not found"; exit 0; }

TMP=$(fm_test_tmproot fm-remote-secondmate-relaunch)
HOME_DIR="$TMP/home"
FAKEBIN=$(fm_fakebin "$TMP/fake")
mkdir -p "$HOME_DIR/data" "$HOME_DIR/state" "$HOME_DIR/config"

printf -- '- ios - iOS delivery (host: remote-mac; root: /srv/fm; home: /srv/fm-home; scope: iOS; projects: alpha; added 2026-08-01)\n' \
  > "$HOME_DIR/data/secondmates.md"

reset_meta() {
  fm_write_meta "$HOME_DIR/state/ios.meta" \
    "window=remote:ios" \
    "endpoint_task_id=ios" \
    "worktree=/srv/fm-home" \
    "project=/srv/fm" \
    "harness=pi" \
    "kind=secondmate" \
    "mode=secondmate" \
    "yolo=off" \
    "model=openai-codex/gpt-5.6-sol" \
    "effort=medium" \
    "home=/srv/fm-home" \
    "projects=alpha" \
    "remote_host=remote-mac" \
    "remote_root=/srv/fm" \
    "remote_backend=herdr" \
    "remote_herdr_session=fm-remote" \
    "remote_target=fm-remote:w1:p1"
}

cat > "$FAKEBIN/fake-ssh" <<'SH'
#!/usr/bin/env bash
if [ -n "${FM_FAKE_SSH_LOG:-}" ]; then
  printf 'invoked\n' >> "$FM_FAKE_SSH_LOG"
fi
if [ -n "${FM_FAKE_LOCK_PROBE:-}" ] && [ -n "${FM_FAKE_LOCK_PROBE_OUT:-}" ]; then
  # shellcheck disable=SC1090
  . "$FM_FAKE_WAKE_LIB"
  if fm_lock_try_acquire "$FM_FAKE_LOCK_PROBE"; then
    fm_lock_release "$FM_FAKE_LOCK_PROBE" || true
    printf 'free\n' > "$FM_FAKE_LOCK_PROBE_OUT"
  else
    printf 'held\n' > "$FM_FAKE_LOCK_PROBE_OUT"
  fi
fi
while [ "$#" -gt 0 ]; do
  case "$1" in -o) shift 2 ;; --) shift; break ;; *) exit 90 ;; esac
done
host=$1
entry=$2
shift 2
[ "$host" = remote-mac ] || exit 91
[ "$entry" = fm-remote-entrypoint.sh ] || exit 92
argv_b64=$4
command_fields=$(perl -MMIME::Base64=decode_base64 -e '
  my $data=decode_base64($ARGV[0]);
  my @args=split(/\0/, $data);
  print join("\t", map { defined $_ ? $_ : "" } @args[0..5]);
' "$argv_b64")
IFS=$'\t' read -r cmd action id harness model effort <<EOF
$command_fields
EOF
[ "$cmd" = fm-remote-secondmate-control.sh ] || exit 93
[ "$action" = relaunch ] || exit 94
case "$FM_FAKE_RELAUNCH_MODE" in
  refuse)
    printf 'error: unverified remote secondmate harness: %s\n' "$harness" >&2
    exit 1
    ;;
  fail-code)
    printf 'error: remote relaunch failed with custom status\n' >&2
    exit "${FM_FAKE_RELAUNCH_EXIT:-42}"
    ;;
  hang)
    [ -z "${FM_FAKE_SLEEP_READY:-}" ] || : > "$FM_FAKE_SLEEP_READY"
    exec sleep 30
    ;;
  confirm-other)
    harness=claude
    model=claude-opus-5-5
    effort=medium
    ;;
esac
printf 'relaunched %s harness=%s from=pi model=%s effort=%s backend=herdr endpoint=fm-remote:w1:p1 worktree=/srv/fm-home\n' \
  "$id" "$harness" "$model" "$effort"
printf 'schema=fm-remote-secondmate-control.v1\n'
printf 'backend=herdr\n'
printf 'target=fm-remote:w1:p1\n'
printf 'herdr_session=fm-remote\n'
printf 'harness=%s\n' "$harness"
printf 'model=%s\n' "$model"
printf 'effort=%s\n' "$effort"
SH
chmod +x "$FAKEBIN/fake-ssh"

run_relaunch() {  # <args...>
  env FM_HOME="$HOME_DIR" FM_SSH_BIN="$FAKEBIN/fake-ssh" \
    FM_FAKE_RELAUNCH_MODE="${FM_FAKE_RELAUNCH_MODE:-}" \
    FM_FAKE_RELAUNCH_EXIT="${FM_FAKE_RELAUNCH_EXIT:-}" \
    FM_FAKE_SSH_LOG="${FM_FAKE_SSH_LOG:-}" \
    FM_FAKE_LOCK_PROBE="${FM_FAKE_LOCK_PROBE:-}" \
    FM_FAKE_LOCK_PROBE_OUT="${FM_FAKE_LOCK_PROBE_OUT:-}" \
    FM_FAKE_WAKE_LIB="${FM_FAKE_WAKE_LIB:-}" \
    FM_FAKE_SLEEP_READY="${FM_FAKE_SLEEP_READY:-}" \
    "$ROOT/bin/fm-remote-secondmate-relaunch.sh" "$@" 2>&1
}

# --- a successful relaunch republishes the parent's own route record --------
reset_meta
OUT=$(run_relaunch ios claude claude-opus-5-5 medium); RC=$?
expect_code 0 "$RC" "a confirmed remote relaunch should succeed"$'\n'"$OUT"
assert_contains "$OUT" "relaunched ios harness=claude" \
  "the wrapper should still print the host's own confirmation line"
assert_grep 'harness=claude' "$HOME_DIR/state/ios.meta" \
  "the parent record did not pick up the confirmed harness"
assert_grep 'model=claude-opus-5-5' "$HOME_DIR/state/ios.meta" \
  "the parent record did not pick up the confirmed model"
assert_grep 'effort=medium' "$HOME_DIR/state/ios.meta" \
  "the parent record did not pick up the confirmed effort"
assert_no_grep 'harness=pi' "$HOME_DIR/state/ios.meta" \
  "the stale runtime should not still be recorded"
assert_no_grep 'model=openai-codex/gpt-5.6-sol' "$HOME_DIR/state/ios.meta" \
  "the stale model should not still be recorded"
assert_grep 'remote_host=remote-mac' "$HOME_DIR/state/ios.meta" \
  "unrelated route fields must survive the update"
assert_grep 'window=remote:ios' "$HOME_DIR/state/ios.meta" \
  "unrelated identity fields must survive the update"
pass "a successful remote relaunch republishes the parent's harness, model, and effort"

# --- the parent records what the host confirmed, not what it was asked ------
reset_meta
FM_FAKE_RELAUNCH_MODE=confirm-other
OUT=$(run_relaunch ios default default default); RC=$?
unset FM_FAKE_RELAUNCH_MODE
expect_code 0 "$RC" "a relaunch whose host resolves a different identity should succeed"$'\n'"$OUT"
assert_grep 'harness=claude' "$HOME_DIR/state/ios.meta" \
  "the parent record should follow the host's confirmed harness"
assert_grep 'model=claude-opus-5-5' "$HOME_DIR/state/ios.meta" \
  "the parent record should follow the host's confirmed model"
assert_no_grep 'harness=default' "$HOME_DIR/state/ios.meta" \
  "the parent record must not keep the unresolved request"
pass "a remote relaunch records the identity the host confirmed"

# --- a refused relaunch leaves the parent's record untouched -----------------
reset_meta
cp "$HOME_DIR/state/ios.meta" "$TMP/ios-before-refusal.meta"
FM_FAKE_RELAUNCH_MODE=refuse
OUT=$(run_relaunch ios notaharness - -); RC=$?
unset FM_FAKE_RELAUNCH_MODE
[ "$RC" -ne 0 ] || fail "a refused host relaunch must not be reported as successful"
assert_contains "$OUT" "unverified remote secondmate harness" \
  "the refusal reason should reach the caller"
cmp -s "$TMP/ios-before-refusal.meta" "$HOME_DIR/state/ios.meta" \
  || fail "a refused relaunch must not touch the parent's record"
pass "a refused remote relaunch leaves the parent's record untouched"

# --- a local (non-remote) secondmate is refused, not silently mishandled ----
fm_write_meta "$HOME_DIR/state/local1.meta" \
  "window=firstmate:fm-local1" "endpoint_task_id=local1" \
  "worktree=/srv/local1" "project=/srv/local1" "harness=codex" \
  "kind=secondmate" "mode=secondmate" "yolo=off" "home=/srv/local1"
OUT=$(run_relaunch local1 claude - -); RC=$?
[ "$RC" -ne 0 ] || fail "a local secondmate must not be accepted by the remote relaunch tool"
assert_contains "$OUT" "not a remotely placed secondmate" \
  "the refusal should explain the tool this task needs instead"
pass "a local secondmate is refused by the remote relaunch tool"

# --- a relaunch keeps an already-armed PR poll authenticating ---------------
# fm-pr-check.sh now refuses to arm a poll on a kind=secondmate record, but a
# record armed before that refusal can still carry the block until the
# watcher retires it. fm-pr-check.sh wrote pr= (and, when a forge head was
# readable, pr_head=) as the LAST lines of the record, and
# fm_pr_metadata_identity_parse treats any other key appearing after pr= as
# invalid, so this wrapper must not append its harness=/model=/effort= lines
# after that identity block. The fixture is seeded the way such a record was
# really written: pr= appended last to the meta, then the poll artifacts
# published through the same fm_pr_poll_prepare/fm_pr_poll_publish_prepared
# pair fm-pr-check.sh uses, since the refused entry point cannot arm it.
reset_meta
printf 'pr=https://github.com/example/repo/pull/1\n' >> "$HOME_DIR/state/ios.meta" \
  || fail "could not write the pr= identity for the relaunch-ordering test"
fm_pr_poll_prepare "$HOME_DIR/state" ios github \
  https://github.com/example/repo/pull/1 github.com example/repo 1 \
  "$ROOT/bin/fm-pr-poll.sh" \
  || fail "could not prepare the PR poll fixture for the relaunch-ordering test"
fm_pr_poll_publish_prepared \
  || fail "could not publish the PR poll fixture for the relaunch-ordering test"
fm_pr_poll_artifacts_valid "$HOME_DIR/state" ios "$ROOT/bin/fm-pr-poll.sh" \
  || fail "PR poll fixture did not authenticate before the relaunch"
OUT=$(run_relaunch ios claude claude-opus-5-5 medium); RC=$?
expect_code 0 "$RC" "a confirmed remote relaunch should succeed with an armed PR poll"$'\n'"$OUT"
fm_pr_poll_artifacts_valid "$HOME_DIR/state" ios "$ROOT/bin/fm-pr-poll.sh" \
  || fail "a remote relaunch broke PR poll authentication by writing harness/model/effort after pr="
pass "a remote relaunch keeps an already-armed PR poll authenticating"

# --- liveness lock serialization and cleanup ---------------------------------
LIVENESS_LOCK="$HOME_DIR/state/.secondmate-liveness-ios.lock"

liveness_lock_is_free() {
  [ ! -e "$LIVENESS_LOCK" ] || return 1
  # shellcheck disable=SC2016 # Positional parameters expand in the child shell.
  FM_HOME="$HOME_DIR" STATE="$HOME_DIR/state" bash -c '
    . "$1"
    fm_lock_try_acquire "$2" || exit 1
    fm_lock_release "$2"
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$LIVENESS_LOCK"
}

# 1. With the liveness lock held by a live process, refuse non-zero with the
#    retry message, never call fm-on.sh, and leave metadata unchanged.
reset_meta
cp "$HOME_DIR/state/ios.meta" "$TMP/ios-before-busy.meta"
HOLDER_READY="$TMP/liveness-holder.ready"
HOLDER_RELEASE="$TMP/liveness-holder.release"
SSH_LOG="$TMP/ssh-busy.log"
rm -f "$HOLDER_READY" "$HOLDER_RELEASE" "$SSH_LOG"
# shellcheck disable=SC2016 # Positional parameters expand in the child shell.
FM_HOME="$HOME_DIR" STATE="$HOME_DIR/state" bash -c '
  . "$1"
  fm_lock_acquire_wait "$2" || exit 1
  trap "fm_lock_release \"\$2\" || true; exit 0" TERM INT
  : > "$3"
  while [ ! -f "$4" ] && kill -0 "$FM_TEST_SUITE_PID" 2>/dev/null \
    && [ "$SECONDS" -lt "$FM_TEST_STUB_MAX_BLOCK_SECONDS" ]; do sleep 0.02; done
  fm_lock_release "$2"
' _ "$ROOT/bin/fm-wake-lib.sh" "$LIVENESS_LOCK" "$HOLDER_READY" "$HOLDER_RELEASE" &
holder_pid=$!
wait_i=0
while [ ! -f "$HOLDER_READY" ]; do
  kill -0 "$holder_pid" 2>/dev/null || fail "liveness lock holder exited before acquiring the lock"
  wait_i=$((wait_i + 1))
  [ "$wait_i" -le 250 ] || fail "liveness lock holder never acquired the lock"
  sleep 0.02
done
[ "$(cat "$LIVENESS_LOCK/pid" 2>/dev/null)" = "$holder_pid" ] \
  || fail "liveness lock holder did not own its acquired lock"
FM_FAKE_SSH_LOG="$SSH_LOG"
OUT=$(run_relaunch ios claude claude-opus-5-5 medium); RC=$?
unset FM_FAKE_SSH_LOG
[ "$RC" -ne 0 ] || fail "a remote relaunch must refuse when the liveness lock is held"
assert_contains "$OUT" "a secondmate liveness check is in progress for ios; nothing was changed - retry the relaunch" \
  "the busy refusal should carry the standard retry message"
[ ! -e "$SSH_LOG" ] || fail "a busy liveness lock must refuse before calling fm-on.sh"
cmp -s "$TMP/ios-before-busy.meta" "$HOME_DIR/state/ios.meta" \
  || fail "a busy liveness lock refusal must leave parent metadata unchanged"
[ "$(cat "$LIVENESS_LOCK/pid" 2>/dev/null)" = "$holder_pid" ] \
  || fail "a refused remote relaunch must not remove or steal the holder's liveness lock"
: > "$HOLDER_RELEASE"
wait "$holder_pid" 2>/dev/null || true
liveness_lock_is_free || fail "test fixture holder did not release its liveness lock"
pass "a remote relaunch refuses without calling fm-on.sh while the liveness lock is held"

# 2 & 3. The liveness lock is held while fm-on.sh runs, and free after success.
reset_meta
PROBE_OUT="$TMP/lock-probe-ok.out"
rm -f "$PROBE_OUT"
FM_FAKE_LOCK_PROBE="$LIVENESS_LOCK"
FM_FAKE_LOCK_PROBE_OUT="$PROBE_OUT"
FM_FAKE_WAKE_LIB="$ROOT/bin/fm-wake-lib.sh"
OUT=$(run_relaunch ios claude claude-opus-5-5 medium); RC=$?
unset FM_FAKE_LOCK_PROBE FM_FAKE_LOCK_PROBE_OUT FM_FAKE_WAKE_LIB
expect_code 0 "$RC" "a remote relaunch with a free liveness lock should succeed"$'\n'"$OUT"
[ -f "$PROBE_OUT" ] && [ "$(cat "$PROBE_OUT")" = held ] \
  || fail "the liveness lock must be held while fm-on.sh runs (observed: $(cat "$PROBE_OUT" 2>/dev/null || echo missing))"
liveness_lock_is_free \
  || fail "the liveness lock must be free after a successful remote relaunch"
assert_grep 'harness=claude' "$HOME_DIR/state/ios.meta" \
  "the parent metadata should be republished after holding the liveness lock"
pass "a remote relaunch holds the liveness lock during fm-on.sh and releases it after success"

# 4. The liveness lock is free after a failed relaunch, keeping the original exit code.
reset_meta
cp "$HOME_DIR/state/ios.meta" "$TMP/ios-before-failcode.meta"
PROBE_OUT="$TMP/lock-probe-fail.out"
rm -f "$PROBE_OUT"
FM_FAKE_RELAUNCH_MODE=fail-code
FM_FAKE_RELAUNCH_EXIT=42
FM_FAKE_LOCK_PROBE="$LIVENESS_LOCK"
FM_FAKE_LOCK_PROBE_OUT="$PROBE_OUT"
FM_FAKE_WAKE_LIB="$ROOT/bin/fm-wake-lib.sh"
OUT=$(run_relaunch ios claude claude-opus-5-5 medium); RC=$?
unset FM_FAKE_RELAUNCH_MODE FM_FAKE_RELAUNCH_EXIT FM_FAKE_LOCK_PROBE FM_FAKE_LOCK_PROBE_OUT FM_FAKE_WAKE_LIB
expect_code 42 "$RC" "a failed remote relaunch must keep fm-on.sh's original exit code"$'\n'"$OUT"
[ -f "$PROBE_OUT" ] && [ "$(cat "$PROBE_OUT")" = held ] \
  || fail "the liveness lock must be held during a failing fm-on.sh call (observed: $(cat "$PROBE_OUT" 2>/dev/null || echo missing))"
liveness_lock_is_free \
  || fail "the liveness lock must be free after a failed remote relaunch"
cmp -s "$TMP/ios-before-failcode.meta" "$HOME_DIR/state/ios.meta" \
  || fail "a failed remote relaunch must leave parent metadata unchanged"
pass "a failed remote relaunch releases the liveness lock and keeps its original exit code"

# 5. The liveness lock is free after a signal interrupts an in-flight relaunch.
reset_meta
cp "$HOME_DIR/state/ios.meta" "$TMP/ios-before-signal.meta"
PROBE_OUT="$TMP/lock-probe-sig.out"
SLEEP_READY="$TMP/hang.ready"
rm -f "$PROBE_OUT" "$SLEEP_READY"
env FM_HOME="$HOME_DIR" FM_SSH_BIN="$FAKEBIN/fake-ssh" \
  FM_FAKE_RELAUNCH_MODE=hang \
  FM_FAKE_SLEEP_READY="$SLEEP_READY" \
  FM_FAKE_LOCK_PROBE="$LIVENESS_LOCK" \
  FM_FAKE_LOCK_PROBE_OUT="$PROBE_OUT" \
  FM_FAKE_WAKE_LIB="$ROOT/bin/fm-wake-lib.sh" \
  "$ROOT/bin/fm-remote-secondmate-relaunch.sh" ios claude claude-opus-5-5 medium \
  > "$TMP/sig.out" 2>&1 &
relaunch_pid=$!
wait_i=0
while [ ! -f "$SLEEP_READY" ]; do
  kill -0 "$relaunch_pid" 2>/dev/null || fail "hanging remote relaunch exited before entering fake-ssh"
  wait_i=$((wait_i + 1))
  [ "$wait_i" -le 250 ] || fail "hanging remote relaunch never reached fake-ssh"
  sleep 0.02
done
[ -f "$PROBE_OUT" ] && [ "$(cat "$PROBE_OUT")" = held ] \
  || fail "the liveness lock must be held before signal delivery (observed: $(cat "$PROBE_OUT" 2>/dev/null || echo missing))"
[ "$(cat "$LIVENESS_LOCK/pid" 2>/dev/null)" = "$relaunch_pid" ] \
  || fail "the liveness lock should be owned by the relaunch process before SIGTERM"
kill -TERM "$relaunch_pid" 2>/dev/null || true
wait "$relaunch_pid"; sig_rc=$?
[ "$sig_rc" -ne 0 ] || fail "a signaled remote relaunch must exit non-zero"
liveness_lock_is_free \
  || fail "the liveness lock must be free after SIGTERM interrupts a remote relaunch"
cmp -s "$TMP/ios-before-signal.meta" "$HOME_DIR/state/ios.meta" \
  || fail "a signaled remote relaunch must leave parent metadata unchanged"
pass "a signaled remote relaunch releases the liveness lock on exit"

echo "ALL TESTS PASSED"
