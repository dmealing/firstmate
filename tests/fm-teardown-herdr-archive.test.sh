#!/usr/bin/env bash
# Tests for bin/fm-teardown.sh's Herdr endpoint/projection cleanup, forced
# secondmate descendant locks, startup-source preflight, status archival,
# record export, and merge-chain guard.
# The rest of the teardown matrix lives in tests/fm-teardown.test.sh,
# tests/fm-teardown-locks-slots.test.sh, and tests/fm-teardown-keep-branch.test.sh.
# Shared fixtures live in tests/teardown-helpers.sh.
set -u

# shellcheck source=tests/teardown-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/teardown-helpers.sh"

test_teardown_missing_busy_sidecar_completes() {
  local case_dir gen rc
  case_dir=$(make_case missing-busy-sidecar)
  write_meta "$case_dir" local-only ship
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$case_dir/state" task-x1)
  printf 'busy_gen=%s\n' "$gen" >> "$case_dir/state/task-x1.meta"
  rm -f "$case_dir/state/task-x1.busy-gen"

  set +e
  run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "missing-busy-sidecar: teardown should treat the incarnation as already retired"
  assert_absent "$case_dir/state/task-x1.busy-state" \
    "missing-busy-sidecar: teardown left the orphan busy record"
  assert_absent "$case_dir/state/task-x1.meta" \
    "missing-busy-sidecar: teardown remained incomplete"
  pass "teardown completes when an exact busy-state sidecar is already absent"
}

test_teardown_removes_opencode_busy_plugin_on_pool_return() {
  local case_dir rc plugin
  case_dir=$(make_case opencode-busy-wiring)
  write_meta "$case_dir" local-only ship
  printf 'harness=opencode\n' >> "$case_dir/state/task-x1.meta"
  # Keep scratch cleanup from removing the file independently of hook retirement.
  printf '.opencode/\n' >> "$(git -C "$case_dir/wt" rev-parse --git-path info/exclude)"
  plugin="$case_dir/wt/.opencode/plugins/fm-busy-state.js"
  mkdir -p "$(dirname "$plugin")"
  printf 'prior busy plugin\n' > "$plugin"
  rc=0
  run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "opencode-busy-wiring: teardown should succeed ($(cat "$case_dir/stderr"))"
  # Like the Orca and child returns, the pool return removes firstmate's own busy
  # plugin so a reused slot cannot fire busy events for a dead task.
  assert_absent "$plugin" "opencode-busy-wiring: pool return must remove firstmate's busy plugin"
  pass "teardown removes opencode's busy plugin from the returned pool worktree"
}

test_teardown_retires_polytoken_wiring_on_pool_return() {
  local case_dir rc
  case_dir=$(make_case polytoken-wiring)
  write_meta "$case_dir" local-only ship
  printf 'harness=polytoken\n' >> "$case_dir/state/task-x1.meta"
  seed_polytoken_wiring "$case_dir"
  rc=0
  run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "polytoken-wiring: teardown should succeed ($(cat "$case_dir/stderr"))"
  assert_absent "$case_dir/wt/.polytoken/hooks.json" \
    "polytoken-wiring: the generated hook layer survived pool return"
  assert_absent "$case_dir/wt/.polytoken/facets/firstmate-worker.md" \
    "polytoken-wiring: the generated worker facet survived pool return"
  pass "teardown retires a polytoken task's generated worktree wiring on pool return"
}

test_teardown_preserves_tracked_polytoken_layer() {
  local case_dir rc
  case_dir=$(make_case polytoken-tracked)
  write_meta "$case_dir" local-only ship
  printf 'harness=polytoken\n' >> "$case_dir/state/task-x1.meta"
  seed_polytoken_wiring "$case_dir"
  git -C "$case_dir/wt" add -f .polytoken/hooks.json
  git -C "$case_dir/wt" -c user.email=t@t -c user.name=t commit -q -m "project hook layer"
  rc=0
  run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "polytoken-tracked: teardown should succeed ($(cat "$case_dir/stderr"))"
  [ -f "$case_dir/wt/.polytoken/hooks.json" ] \
    || fail "polytoken-tracked: teardown deleted the project's tracked hook layer"
  assert_absent "$case_dir/wt/.polytoken/facets/firstmate-worker.md" \
    "polytoken-tracked: the untracked generated facet survived pool return"
  pass "teardown never deletes a tracked .polytoken hook layer"
}

test_teardown_preserves_ignored_project_polytoken_layer() {
  local case_dir rc
  case_dir=$(make_case polytoken-project-own)
  # Scratch/--force cleanup deliberately discards non-ignored untracked
  # files. An ignored project layer isolates the adapter ownership check.
  printf '.polytoken/\n' >> "$(git -C "$case_dir/wt" rev-parse --git-path info/exclude)"
  write_meta "$case_dir" local-only ship
  printf 'harness=polytoken\n' >> "$case_dir/state/task-x1.meta"
  mkdir -p "$case_dir/wt/.polytoken"
  printf '[{"name":"project-own","event":"stop","handler":{"bash":"/bin/true"}}]\n' \
    > "$case_dir/wt/.polytoken/hooks.json"
  rc=0
  run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "polytoken-project-own: teardown should succeed ($(cat "$case_dir/stderr"))"
  assert_contains "$(cat "$case_dir/wt/.polytoken/hooks.json" 2>/dev/null)" "project-own" \
    "polytoken-project-own: teardown deleted a hook layer firstmate did not generate"
  pass "teardown never deletes a .polytoken hook layer firstmate did not generate"
}

test_teardown_leaves_polytoken_layer_for_other_harnesses() {
  local case_dir rc
  case_dir=$(make_case polytoken-other-harness)
  # Scratch/--force cleanup deliberately discards non-ignored untracked
  # files. An ignored project layer isolates the adapter ownership check.
  printf '.polytoken/\n' >> "$(git -C "$case_dir/wt" rev-parse --git-path info/exclude)"
  write_meta "$case_dir" local-only ship
  printf 'harness=claude\n' >> "$case_dir/state/task-x1.meta"
  seed_polytoken_wiring "$case_dir"
  rc=0
  run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "polytoken-other-harness: teardown should succeed ($(cat "$case_dir/stderr"))"
  [ -f "$case_dir/wt/.polytoken/hooks.json" ] \
    || fail "polytoken-other-harness: a non-polytoken teardown removed .polytoken/hooks.json"
  [ -f "$case_dir/wt/.polytoken/facets/firstmate-worker.md" ] \
    || fail "polytoken-other-harness: a non-polytoken teardown removed the facet file"
  pass "teardown scopes .polytoken wiring removal to polytoken tasks"
}

test_herdr_teardown_clears_escalation_marker() {
  local case_dir marker
  case_dir=$(make_case herdr-marker-cleanup)
  write_meta "$case_dir" local-only ship
  sed -i.bak 's/^window=.*/window=default:wG:pQ/' "$case_dir/state/task-x1.meta"
  rm -f "$case_dir/state/task-x1.meta.bak"
  printf '%s\n' \
    'backend=herdr' \
    'herdr_session=default' \
    'herdr_workspace_id=wG' \
    'herdr_tab_id=wG:tQ' \
    'herdr_pane_id=wG:pQ' >> "$case_dir/state/task-x1.meta"
  # A reachable session whose exact pane is already structurally gone: the
  # locked close is a no-op and the record gate sees a confirmed-gone pane.
  cat > "$case_dir/fakebin/herdr" <<SH
#!/usr/bin/env bash
case "\${1:-} \${2:-}" in
  "session list") printf '%s\n' '{"sessions":[{"name":"default","running":true,"socket_path":"$case_dir/herdr.sock"}]}' ;;
  "status --json") printf '%s\n' '{"server":{"running":true}}' ;;
  "pane get") printf '%s\n' '{"error":{"code":"pane_not_found"}}'; exit 1 ;;
  *) exit 0 ;;
esac
SH
  chmod +x "$case_dir/fakebin/herdr"
  marker="$case_dir/state/.herdr-escalated-default_wG_pQ"
  : > "$marker"

  run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "herdr-marker-cleanup: forced teardown failed: $(cat "$case_dir/stderr")"
  [ ! -e "$marker" ] || fail "herdr-marker-cleanup: teardown left the pane's escalation marker behind"
  pass "herdr teardown removes pane-owned escalation dedupe state"
}

test_herdr_flat_teardown_refuses_orphaning_records_then_retry_completes() {
  local case_dir log closed lock ready release holder_pid rc thlog
  case_dir=$(make_case herdr-orphan-refusal)
  write_meta "$case_dir" local-only ship
  configure_flat_herdr_teardown_case "$case_dir"
  log="$case_dir/herdr.log"; : > "$log"
  closed="$case_dir/closed"
  : > "$case_dir/state/task-x1.status"
  : > "$case_dir/state/task-x1.turn-ended"
  # Record every treehouse invocation: the contended-lock refusal must fire
  # BEFORE the isolated copy is returned, so phase 1 may not invoke it at all.
  thlog="$case_dir/treehouse.log"; : > "$thlog"
  cat > "$case_dir/fakebin/treehouse" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$thlog"
exit 0
SH
  chmod +x "$case_dir/fakebin/treehouse"

  lock=$(FM_FAKE_HERDR_LOG="$log" FM_FAKE_HERDR_CLOSED="$closed" PATH="$case_dir/fakebin:$PATH" \
    bash -c '. "$0/bin/backends/herdr.sh"; fm_backend_herdr_presentation_session_lock_path default' "$ROOT") \
    || fail "herdr-orphan-refusal: could not resolve the fixture presentation lock path"
  ready="$case_dir/lock-ready"; release="$case_dir/lock-release"
  ROOT="$ROOT" LOCK="$lock" READY="$ready" RELEASE="$release" bash -c '
    . "$ROOT/bin/fm-wake-lib.sh"
    fm_lock_try_acquire "$LOCK" || exit 1
    : > "$READY"
    while [ ! -e "$RELEASE" ]; do sleep 0.1; done
    fm_lock_release "$LOCK"
  ' &
  holder_pid=$!
  local waited=0
  while [ ! -e "$ready" ] && [ "$waited" -lt 50 ]; do sleep 0.1; waited=$((waited + 1)); done
  [ -e "$ready" ] || fail "herdr-orphan-refusal: the contending lock holder never started"

  rc=0
  FM_FAKE_HERDR_LOG="$log" FM_FAKE_HERDR_CLOSED="$closed" \
    run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  if [ "$rc" -eq 0 ]; then
    : > "$release"; wait "$holder_pid" 2>/dev/null || true
    fail "herdr-orphan-refusal: teardown reported success while the exact pane still existed under lock contention"
  fi
  [ -e "$case_dir/state/task-x1.meta" ] || { : > "$release"; fail "herdr-orphan-refusal: refusal erased the durable endpoint metadata"; }
  [ -e "$case_dir/state/task-x1.status" ] || { : > "$release"; fail "herdr-orphan-refusal: refusal erased the task status record"; }
  [ -e "$case_dir/state/task-x1.turn-ended" ] || { : > "$release"; fail "herdr-orphan-refusal: refusal erased the turn-end record"; }
  assert_grep "presentation lock is contended" "$case_dir/stderr" \
    "herdr-orphan-refusal: the pre-return refusal was not explained visibly"
  if [ -s "$thlog" ]; then
    : > "$release"; fail "herdr-orphan-refusal: the contended refusal still returned the isolated copy: $(cat "$thlog")"
  fi
  [ -d "$case_dir/wt" ] || { : > "$release"; fail "herdr-orphan-refusal: the contended refusal removed the isolated copy"; }
  if [ "$(git -C "$case_dir/wt" rev-parse --abbrev-ref HEAD 2>/dev/null)" != "fm/task-x1" ]; then
    : > "$release"; fail "herdr-orphan-refusal: the contended refusal dropped the task branch before refusing"
  fi
  if grep -q "teardown task-x1 complete" "$case_dir/stdout"; then
    : > "$release"; fail "herdr-orphan-refusal: refusal still reported cleanup complete"
  fi
  if grep -q "^pane close" "$log"; then
    : > "$release"; fail "herdr-orphan-refusal: an unlocked pane close was attempted under contention"
  fi

  : > "$release"
  wait "$holder_pid" 2>/dev/null || true
  FM_FAKE_HERDR_LOG="$log" FM_FAKE_HERDR_CLOSED="$closed" FM_BACKEND_HERDR_IDLE_SHELL_PROOF_POLLS=1 \
    run_teardown "$case_dir" --force > "$case_dir/stdout2" 2> "$case_dir/stderr2" \
    || fail "herdr-orphan-refusal: the retry after lock release failed: $(cat "$case_dir/stderr2")"
  [ -e "$closed" ] || fail "herdr-orphan-refusal: the retry never closed the pane under the lock"
  [ -s "$thlog" ] || fail "herdr-orphan-refusal: the successful retry never returned the isolated copy"
  [ ! -e "$case_dir/state/task-x1.meta" ] || fail "herdr-orphan-refusal: the successful retry left the metadata behind"
  [ ! -e "$case_dir/state/task-x1.status" ] || fail "herdr-orphan-refusal: the successful retry left the status record behind"
  grep -q "teardown task-x1 complete" "$case_dir/stdout2" \
    || fail "herdr-orphan-refusal: the successful retry did not report completion"
  pass "herdr flat teardown refuses before returning the isolated copy under lock contention and the retry completes cleanly"
}

test_herdr_flat_teardown_refuses_records_on_unparseable_presence() {
  local case_dir log closed rc
  case_dir=$(make_case herdr-garbage-presence)
  write_meta "$case_dir" local-only ship
  configure_flat_herdr_teardown_case "$case_dir"
  log="$case_dir/herdr.log"; : > "$log"
  closed="$case_dir/closed"
  : > "$case_dir/state/task-x1.status"
  rc=0
  FM_FAKE_HERDR_LOG="$log" FM_FAKE_HERDR_CLOSED="$closed" FM_FAKE_HERDR_PANE_GET_GARBAGE=1 \
    FM_BACKEND_HERDR_IDLE_SHELL_PROOF_POLLS=1 \
    run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  [ "$rc" -ne 0 ] \
    || fail "herdr-garbage-presence: teardown erased records on an unparseable pane presence"
  [ -e "$case_dir/state/task-x1.meta" ] \
    || fail "herdr-garbage-presence: ambiguous presence erased the durable endpoint metadata"
  [ -e "$case_dir/state/task-x1.status" ] \
    || fail "herdr-garbage-presence: ambiguous presence erased the task status record"
  assert_grep "ambiguous structured presence" "$case_dir/stderr" \
    "herdr-garbage-presence: the ambiguity refusal was not explained visibly"
  pass "herdr flat teardown never erases records when pane presence is unparseable"
}

test_herdr_flat_teardown_preflight_refuses_before_changes() {
  assert_herdr_teardown_preflight_refuses_before_changes unresolvable-lock
  assert_herdr_teardown_preflight_refuses_before_changes missing-adapter
  assert_herdr_teardown_preflight_refuses_before_changes missing-parser
  assert_herdr_teardown_preflight_refuses_before_changes missing-explicit-close-helper
  pass "herdr flat teardown preflight refuses before every destructive change"
}

test_herdr_teardown_presentation_lock_namespace_is_per_account() {
  local fake_uid own_ns legacy legacy_before legacy_after own_before case_dir rc lock linux_arms=0
  fake_uid=$(herdr_lock_ns_fake_uid)
  [ "$fake_uid" != "$(id -u)" ] || fail "herdr-lock-ns: fixture account uid collides with the running account"
  own_ns="/tmp/firstmate-herdr-presentation-$fake_uid"
  legacy=/tmp/firstmate-herdr-presentation
  [ ! -e "$own_ns" ] && [ ! -L "$own_ns" ] \
    || fail "herdr-lock-ns: fixture namespace $own_ns already exists; refusing to reuse it"
  printf '%s\n' "$own_ns" >> "$FM_TEST_CLEANUP_REGISTRY"
  mkdir -m 700 "$own_ns" || fail "herdr-lock-ns: could not stage $own_ns"
  legacy_before=$(herdr_lock_ns_path_state "$legacy")

  # This account's own name, really owned by another uid, is still refused and
  # is left exactly as it was.
  own_before=$(herdr_lock_ns_path_state "$own_ns")
  case_dir=$(new_herdr_lock_ns_case herdr-lock-ns-foreign-owner)
  rc=0; run_herdr_lock_ns_teardown "$case_dir" "$fake_uid" || rc=$?
  [ "$rc" -ne 0 ] || fail "herdr-lock-ns-foreign-owner: teardown adopted a namespace another uid owns"
  assert_herdr_lock_ns_refused "$case_dir" herdr-lock-ns-foreign-owner
  [ "$(herdr_lock_ns_path_state "$own_ns")" = "$own_before" ] \
    || fail "herdr-lock-ns-foreign-owner: refusal changed the foreign-owned namespace: $(herdr_lock_ns_path_state "$own_ns")"

  if [ "$(uname -s)" != Darwin ]; then
    linux_arms=1
    # The old shared name is owned by another uid whenever it exists here, as
    # on a host where a second account created it first; this account's
    # teardown no longer consults it and completes in its own namespace.
    case_dir=$(new_herdr_lock_ns_case herdr-lock-ns-other-account)
    run_herdr_lock_ns_teardown "$case_dir" "$fake_uid" "$own_ns:$fake_uid:700" \
      || fail "herdr-lock-ns-other-account: teardown was blocked: $(cat "$case_dir/stderr")"
    [ -e "$case_dir/closed" ] || fail "herdr-lock-ns-other-account: the pane was not closed under the lock"
    [ ! -e "$case_dir/state/task-x1.meta" ] || fail "herdr-lock-ns-other-account: teardown left the metadata behind"
    grep -q "teardown task-x1 complete" "$case_dir/stdout" \
      || fail "herdr-lock-ns-other-account: teardown did not report completion"
    lock=$(FM_FAKE_ACCOUNT_UID="$fake_uid" FM_FAKE_NS_STAT="$own_ns:$fake_uid:700" \
      FM_FAKE_HERDR_LOG="$case_dir/herdr.log" FM_FAKE_HERDR_CLOSED="$case_dir/closed" \
      PATH="$case_dir/fakebin:$PATH" \
      bash -c '. "$0/bin/backends/herdr.sh"; fm_backend_herdr_presentation_session_lock_path default' "$ROOT") \
      || fail "herdr-lock-ns-other-account: could not resolve the fixture account's lock path"
    case "$lock" in
      "$own_ns"/order-*.lock) ;;
      *) fail "herdr-lock-ns-other-account: the lock is not in this account's namespace: $lock" ;;
    esac

    # This account's own name with the right owner but the wrong mode is refused.
    case_dir=$(new_herdr_lock_ns_case herdr-lock-ns-wrong-mode)
    rc=0; run_herdr_lock_ns_teardown "$case_dir" "$fake_uid" "$own_ns:$fake_uid:755" || rc=$?
    [ "$rc" -ne 0 ] || fail "herdr-lock-ns-wrong-mode: teardown adopted a namespace that is not mode 700"
    assert_herdr_lock_ns_refused "$case_dir" herdr-lock-ns-wrong-mode
    [ -d "$own_ns" ] || fail "herdr-lock-ns-wrong-mode: refusal removed the namespace"
  fi

  legacy_after=$(herdr_lock_ns_path_state "$legacy")
  [ "$legacy_after" = "$legacy_before" ] \
    || fail "herdr-lock-ns: teardown changed the old shared namespace: $legacy_before -> $legacy_after"
  rm -rf "$own_ns"
  if [ "$linux_arms" = 1 ]; then
    pass "herdr teardown takes its lock in a per-account namespace another account cannot block, and still refuses a foreign-owned or wrong-mode one"
  else
    pass "herdr teardown refuses a foreign-owned per-account namespace (owner-shim arms need the non-Darwin stat branch; skipped on Darwin)"
  fi
}

test_forced_secondmate_herdr_child_preflight_refuses_before_changes() {
  local case_dir home log closed rc thlog
  case_dir=$(make_case herdr-child-preflight)
  write_meta "$case_dir" local-only secondmate
  configure_secondmate_with_herdr_child "$case_dir"
  home="$case_dir/secondmate-home"
  log="$case_dir/herdr.log"; closed="$case_dir/closed"; thlog="$case_dir/treehouse.log"
  : > "$log"; : > "$thlog"
  cat > "$case_dir/fakebin/treehouse" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$thlog"
exit 0
SH
  chmod +x "$case_dir/fakebin/treehouse"
  rc=0
  FM_FAKE_HERDR_LOG="$log" FM_FAKE_HERDR_CLOSED="$closed" \
    FM_FAKE_HERDR_SESSION_LIST_GARBAGE=1 \
    run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  [ "$rc" -ne 0 ] || fail "herdr-child-preflight: teardown continued through an unresolvable child lock"
  [ -e "$case_dir/state/task-x1.meta" ] || fail "herdr-child-preflight: refusal erased the parent record"
  [ -e "$home/state/child-herdr.meta" ] || fail "herdr-child-preflight: refusal erased the child record"
  [ -e "$home/state/child-herdr.status" ] || fail "herdr-child-preflight: refusal erased child status"
  [ -d "$home" ] || fail "herdr-child-preflight: refusal removed the secondmate home"
  [ ! -s "$thlog" ] || fail "herdr-child-preflight: refusal returned work before child preflight"
  [ ! -e "$closed" ] || fail "herdr-child-preflight: refusal attempted a child close"
  assert_grep "nothing was changed" "$case_dir/stderr" \
    "herdr-child-preflight: refusal did not explain its non-mutating boundary"
  pass "forced secondmate teardown preflights every Herdr child before cleanup mutation"
}

test_forced_secondmate_teardown_holds_descendant_lifecycle_locks() {
  local case_dir home lock ready release holder_pid rc waited=0 child
  case_dir=$(make_case descendant-locks)
  write_meta "$case_dir" local-only secondmate
  configure_secondmate_with_tmux_children "$case_dir"
  home="$case_dir/secondmate-home"
  : > "$case_dir/kill.log"
  : > "$case_dir/treehouse.log"
  cat > "$case_dir/fakebin/tmux" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$case_dir/kill.log"
exit 0
SH
  cat > "$case_dir/fakebin/treehouse" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$case_dir/treehouse.log"
exit 0
SH
  chmod +x "$case_dir/fakebin/tmux" "$case_dir/fakebin/treehouse"

  lock="$home/state/.control-child-b.lock"
  ready="$case_dir/lock-ready"
  release="$case_dir/lock-release"
  ROOT="$ROOT" LOCK="$lock" READY="$ready" RELEASE="$release" \
    HOME_STATE="$home/state" OWNER_PID="$$" bash -c '
    export FM_STATE_OVERRIDE="$HOME_STATE"
    . "$ROOT/bin/fm-wake-lib.sh"
    fm_lock_try_acquire "$LOCK" || exit 1
    : > "$READY"
    while [ ! -e "$RELEASE" ] && kill -0 "$OWNER_PID" 2>/dev/null; do sleep 0.1; done
    fm_lock_release "$LOCK"
  ' &
  holder_pid=$!
  while [ ! -e "$ready" ] && [ "$waited" -lt 50 ]; do
    sleep 0.1
    waited=$((waited + 1))
  done
  [ -e "$ready" ] || fail "descendant-locks: the contending lifecycle action never acquired its lock"

  rc=0
  run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  if [ "$rc" -eq 0 ]; then
    : > "$release"
    wait "$holder_pid" 2>/dev/null || true
    fail "descendant-locks: forced teardown ignored a descendant lifecycle lock"
  fi
  assert_grep "descendant task child-b has a lifecycle action in flight" "$case_dir/stderr" \
    "descendant-locks: refusal did not name the contended descendant"
  [ ! -e "$home/state/.control-child-a.lock" ] \
    && [ ! -e "$home/state/.meta-child-a.lock" ] \
    || { : > "$release"; wait "$holder_pid" 2>/dev/null || true; fail "descendant-locks: refusal leaked earlier descendant locks"; }
  [ ! -s "$case_dir/kill.log" ] \
    || { : > "$release"; wait "$holder_pid" 2>/dev/null || true; fail "descendant-locks: refusal killed an endpoint"; }
  [ ! -s "$case_dir/treehouse.log" ] \
    || { : > "$release"; wait "$holder_pid" 2>/dev/null || true; fail "descendant-locks: refusal returned a worktree"; }
  [ -e "$case_dir/state/task-x1.meta" ] && [ -d "$home" ] \
    || { : > "$release"; wait "$holder_pid" 2>/dev/null || true; fail "descendant-locks: refusal removed parent state"; }
  for child in child-a child-b; do
    [ -e "$home/state/$child.meta" ] && [ -d "$case_dir/$child-wt" ] \
      || { : > "$release"; wait "$holder_pid" 2>/dev/null || true; fail "descendant-locks: refusal removed $child state or worktree"; }
  done

  : > "$release"
  wait "$holder_pid" 2>/dev/null || true
  rc=0
  run_teardown "$case_dir" --force > "$case_dir/retry.stdout" 2> "$case_dir/retry.stderr" || rc=$?
  expect_code 0 "$rc" "descendant-locks: uncontended retry should complete"
  [ ! -e "$case_dir/state/task-x1.meta" ] && [ ! -d "$home" ] \
    || fail "descendant-locks: uncontended retry retained retired task state"
  [ -s "$case_dir/kill.log" ] && [ -s "$case_dir/treehouse.log" ] \
    || fail "descendant-locks: uncontended retry did not perform endpoint and worktree cleanup"
  pass "forced secondmate teardown holds every descendant lifecycle and metadata lock"
}

test_forced_secondmate_herdr_child_retains_records_when_close_unconfirmed() {
  local case_dir home log closed rc
  case_dir=$(make_case herdr-child-unconfirmed-close)
  write_meta "$case_dir" local-only secondmate
  configure_secondmate_with_herdr_child "$case_dir"
  home="$case_dir/secondmate-home"
  log="$case_dir/herdr.log"; closed="$case_dir/closed"; : > "$log"
  rc=0
  FM_FAKE_HERDR_LOG="$log" FM_FAKE_HERDR_CLOSED="$closed" FM_FAKE_HERDR_PRESENCE_UNKNOWN=1 \
    run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  [ "$rc" -ne 0 ] || fail "herdr-child-unconfirmed-close: teardown erased records after an ambiguous close"
  [ -e "$closed" ] || fail "herdr-child-unconfirmed-close: fixture did not attempt the child close"
  [ -e "$home/state/child-herdr.meta" ] || fail "herdr-child-unconfirmed-close: ambiguous close erased child metadata"
  [ -e "$home/state/child-herdr.status" ] || fail "herdr-child-unconfirmed-close: ambiguous close erased child status"
  [ -e "$case_dir/state/task-x1.meta" ] || fail "herdr-child-unconfirmed-close: failed child cleanup erased parent metadata"
  [ -d "$home" ] || fail "herdr-child-unconfirmed-close: failed child cleanup removed the secondmate home"
  assert_grep "retaining that child's durable identity records" "$case_dir/stderr" \
    "herdr-child-unconfirmed-close: refusal did not explain child record retention"
  pass "forced secondmate teardown retains Herdr child identity until exact pane disappearance"
}

test_forced_teardown_retains_nested_secondmate_home_when_grandchild_close_unconfirmed() {
  local case_dir home nested_home log closed rc
  case_dir=$(make_case herdr-grandchild-unconfirmed-close)
  write_meta "$case_dir" local-only secondmate
  configure_nested_secondmate_with_herdr_grandchild "$case_dir"
  home="$case_dir/secondmate-home"; nested_home="$home/nested-home"
  log="$case_dir/herdr.log"; closed="$case_dir/closed"; : > "$log"
  rc=0
  FM_FAKE_HERDR_LOG="$log" FM_FAKE_HERDR_CLOSED="$closed" \
    run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  [ "$rc" -ne 0 ] \
    || fail "herdr-grandchild-unconfirmed-close: teardown erased records after an ambiguous grandchild close"
  [ -e "$closed" ] \
    || fail "herdr-grandchild-unconfirmed-close: fixture did not attempt the grandchild close"
  [ -d "$nested_home" ] \
    || fail "herdr-grandchild-unconfirmed-close: the recursive failure still removed the nested secondmate home"
  [ -e "$nested_home/state/grandchild-herdr.meta" ] \
    || fail "herdr-grandchild-unconfirmed-close: ambiguous close erased the grandchild's metadata"
  [ -e "$nested_home/state/grandchild-herdr.status" ] \
    || fail "herdr-grandchild-unconfirmed-close: ambiguous close erased the grandchild's status record"
  [ -e "$home/state/nested-sm.meta" ] \
    || fail "herdr-grandchild-unconfirmed-close: the recursive failure erased the nested secondmate's own record"
  [ -e "$case_dir/state/task-x1.meta" ] \
    || fail "herdr-grandchild-unconfirmed-close: the recursive failure erased the top-level secondmate's record"
  pass "forced teardown retains a nested secondmate home and its grandchild's Herdr identity when the grandchild close is unconfirmed"
}

test_herdr_projection_teardown_retires_journal_only_after_confirmed_close() {
  local case_dir log closed restored
  case_dir=$(make_case herdr-projection-confirmed-close)
  write_meta "$case_dir" local-only ship
  configure_herdr_projection_teardown_case "$case_dir"
  log="$case_dir/herdr.log"; closed="$case_dir/closed"; restored="$case_dir/restored"; : > "$log"

  FM_FAKE_HERDR_LOG="$log" FM_FAKE_HERDR_CLOSED="$closed" FM_FAKE_HERDR_RESTORED="$restored" \
    run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "herdr-projection-confirmed-close: forced teardown failed"
  [ ! -e "$case_dir/state/task-x1.herdr-presentation" ] \
    || fail "confirmed exact-pane close did not retire the presentation journal"
  assert_not_contains "$(cat "$log")" "workspace close" \
    "projected teardown must never call workspace close"
  assert_contains "$(cat "$log")" "tab focus w2:t2" \
    "projected teardown did not restore the exact pre-close active tab"
  pass "herdr projection teardown retires its journal only after confirming the exact recorded pane is gone"
}

test_herdr_projection_teardown_retains_journal_when_close_unconfirmed() {
  local case_dir log closed restored
  case_dir=$(make_case herdr-projection-unconfirmed-close)
  write_meta "$case_dir" local-only ship
  configure_herdr_projection_teardown_case "$case_dir"
  log="$case_dir/herdr.log"; closed="$case_dir/closed"; restored="$case_dir/restored"; : > "$log"

  local rc=0
  FM_FAKE_HERDR_LOG="$log" FM_FAKE_HERDR_CLOSED="$closed" FM_FAKE_HERDR_RESTORED="$restored" FM_FAKE_HERDR_PRESENCE_UNKNOWN=1 \
    run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  [ "$rc" -ne 0 ] \
    || fail "herdr-projection-unconfirmed-close: teardown reported success after an unknown post-close presence read"
  [ -e "$closed" ] \
    || fail "herdr-projection-unconfirmed-close: regression did not exercise an attempted close"
  [ -e "$case_dir/state/task-x1.herdr-presentation" ] \
    || fail "unconfirmed task-pane close incorrectly retired the presentation journal"
  [ -e "$case_dir/state/task-x1.meta" ] \
    || fail "unconfirmed task-pane close erased the durable endpoint metadata"
  assert_grep "close could not be confirmed" "$case_dir/stderr" \
    "unconfirmed projected close did not explain why the journal was retained"
  assert_grep "not confirmed gone" "$case_dir/stderr" \
    "unconfirmed projected close did not explain why the records were retained"
  assert_not_contains "$(cat "$log")" "workspace close" \
    "unconfirmed projected close must not escalate to workspace cleanup"
  pass "herdr projection teardown retains every record when post-close presence is unknown"
}

test_herdr_projection_teardown_surfaces_restore_failure_without_blocking_cleanup() {
  local case_dir log closed restored
  case_dir=$(make_case herdr-projection-restore-failure)
  write_meta "$case_dir" local-only ship
  configure_herdr_projection_teardown_case "$case_dir"
  log="$case_dir/herdr.log"; closed="$case_dir/closed"; restored="$case_dir/restored"; : > "$log"

  FM_FAKE_HERDR_LOG="$log" FM_FAKE_HERDR_CLOSED="$closed" FM_FAKE_HERDR_RESTORED="$restored" \
    FM_FAKE_HERDR_RESTORE_FAIL=1 \
    run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "herdr-projection-restore-failure: a confirmed close with a failed focus restore blocked teardown"
  [ -e "$closed" ] \
    || fail "herdr-projection-restore-failure: regression did not exercise the exact projected-pane close"
  [ ! -e "$case_dir/state/task-x1.herdr-presentation" ] \
    || fail "herdr-projection-restore-failure: confirmed closure did not retire the presentation journal"
  assert_grep "exact-tab restoration failed" "$case_dir/stderr" \
    "herdr-projection-restore-failure: teardown swallowed the focus helper's restore warning"
  pass "herdr projection teardown surfaces failed focus restoration without turning confirmed cleanup into a hard failure"
}

# A fresh Herdr task's pane shell lives in its leased copy, and `treehouse
# return` ends every process there, so returning the copy first kills the pane
# outside the focus-preserving close; Herdr below 0.8.0 then moves focus to a
# neighbouring workspace with nothing to restore it. This fake return models
# exactly that pane death and focus move.
test_herdr_projection_teardown_closes_pane_before_returning_its_copy() {
  local case_dir log closed restored
  case_dir=$(make_case herdr-projection-close-before-return)
  write_meta "$case_dir" local-only ship
  configure_herdr_projection_teardown_case "$case_dir"
  log="$case_dir/herdr.log"; closed="$case_dir/closed"; restored="$case_dir/restored"; : > "$log"
  cat > "$case_dir/fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = return ]; then
  printf 'treehouse %s\n' "$*" >> "${FM_FAKE_HERDR_LOG:?}"
  : > "${FM_FAKE_HERDR_CLOSED:?}"
fi
exit 0
SH
  chmod +x "$case_dir/fakebin/treehouse"

  FM_FAKE_HERDR_LOG="$log" FM_FAKE_HERDR_CLOSED="$closed" FM_FAKE_HERDR_RESTORED="$restored" \
    run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "herdr-projection-close-before-return: forced teardown failed: $(cat "$case_dir/stderr")"
  assert_contains "$(cat "$log")" "treehouse return" \
    "herdr-projection-close-before-return: regression did not exercise the copy return"
  [ "$(awk '/pane close/ { print "close"; exit } /treehouse return/ { print "return"; exit }' "$log")" = close ] \
    || fail "herdr-projection-close-before-return: teardown returned the copy before closing the exact pane: $(cat "$log")"
  assert_contains "$(cat "$log")" "tab focus w2:t2" \
    "herdr-projection-close-before-return: teardown did not restore the exact pre-close active tab"
  pass "herdr projection teardown closes its exact pane, restoring focus, before returning the copy that holds its shell"
}

test_herdr_projection_teardown_refused_close_preserves_task_and_copy() {
  local case_dir log closed restored wt process_pid rc=0 process_survived=0
  case_dir=$(make_case herdr-projection-refused-close)
  write_meta "$case_dir" local-only ship
  configure_herdr_projection_teardown_case "$case_dir"
  printf 'running\n' > "$case_dir/state/task-x1.status"
  wt="$case_dir/wt"
  log="$case_dir/herdr.log"; closed="$case_dir/closed"; restored="$case_dir/restored"; : > "$log"
  cat > "$case_dir/fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
printf 'treehouse %s\n' "$*" >> "${FM_FAKE_HERDR_LOG:?}"
exit 0
SH
  chmod +x "$case_dir/fakebin/treehouse"

  perl -e 'chdir $ARGV[0] or die $!; exec "sleep", "300" or die $!' "$wt" &
  process_pid=$!
  sleep 0.1
  FM_FAKE_HERDR_LOG="$log" FM_FAKE_HERDR_CLOSED="$closed" FM_FAKE_HERDR_RESTORED="$restored" \
    FM_FAKE_HERDR_CLOSE_FAIL=1 \
    run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  kill -0 "$process_pid" 2>/dev/null && process_survived=1
  kill "$process_pid" 2>/dev/null || true
  wait "$process_pid" 2>/dev/null || true

  expect_code 1 "$rc" "herdr-projection-refused-close: teardown should fail after the exact pane remains present"
  [ "$process_survived" = 1 ] \
    || fail "herdr-projection-refused-close: teardown reaped the pane shell in the task copy after the close was refused"
  assert_not_contains "$(cat "$log")" "treehouse return" \
    "herdr-projection-refused-close: teardown returned the task copy after the close was refused"
  assert_present "$case_dir/state/task-x1.meta" \
    "herdr-projection-refused-close: refusal erased the task metadata"
  assert_present "$case_dir/state/task-x1.status" \
    "herdr-projection-refused-close: refusal erased the task status"
  assert_present "$case_dir/state/task-x1.herdr-presentation" \
    "herdr-projection-refused-close: refusal erased the presentation journal"
  assert_grep "not confirmed gone" "$case_dir/stderr" \
    "herdr-projection-refused-close: refusal did not explain why teardown stopped"
  pass "herdr projection teardown retains the task, pane shell, and leased copy after a refused close"
}

test_teardown_retires_task_watcher_markers_and_orphan_journal() {
  local case_dir log closed restored marker
  case_dir=$(make_case retire-watcher-markers)
  write_meta "$case_dir" local-only ship
  configure_herdr_projection_teardown_case "$case_dir"
  log="$case_dir/herdr.log"; closed="$case_dir/closed"; restored="$case_dir/restored"; : > "$log"
  # The projected workspace is already gone before teardown runs, so the close
  # path cannot match the journal to a live workspace and leaves it behind.
  : > "$closed"
  seed_watcher_markers "$case_dir" task-x1
  seed_watcher_markers "$case_dir" task-y2
  seed_watcher_markers "$case_dir" task-x1_extra
  printf '%s\n' 'version=1' 'task_id=task-y2' 'projection_id=ZyXwVuTsRqPoNmLkJiHgFe' \
    > "$case_dir/state/task-y2.herdr-presentation"

  FM_FAKE_HERDR_LOG="$log" FM_FAKE_HERDR_CLOSED="$closed" FM_FAKE_HERDR_RESTORED="$restored" \
    run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "retire-watcher-markers: teardown failed: $(cat "$case_dir/stderr")"
  for marker in .seen-task-x1_status .seen-task-x1_turn-ended .hb-surfaced-task-x1 task-x1.herdr-presentation; do
    assert_absent "$case_dir/state/$marker" "teardown left the torn-down task's $marker behind"
  done
  for marker in .seen-task-y2_status .seen-task-y2_turn-ended .hb-surfaced-task-y2 task-y2.herdr-presentation \
    .seen-task-x1_extra_status .seen-task-x1_extra_turn-ended .hb-surfaced-task-x1_extra; do
    assert_present "$case_dir/state/$marker" "teardown removed another task's $marker"
  done
  pass "teardown retires the task's own watcher markers and orphaned presentation journal, leaving other tasks' markers alone"
}

test_teardown_retains_journal_bound_to_another_pane() {
  local case_dir log closed restored
  case_dir=$(make_case retain-drifted-journal)
  write_meta "$case_dir" local-only ship
  configure_herdr_projection_teardown_case "$case_dir"
  log="$case_dir/herdr.log"; closed="$case_dir/closed"; restored="$case_dir/restored"; : > "$log"
  : > "$closed"
  # A version 2 binding that advanced to a replacement pane the metadata never
  # recorded may still name a live quarantined space; only the sweep may judge it.
  printf '%s\n' 'version=2' 'task_id=task-x1' 'projection_id=AbCdEfGhIjKlMnOpQrStUv' \
    "home=$case_dir" 'session=fmtest' 'workspace_id=w1' 'tab_id=w1:t2' 'pane_id=w1:p9' \
    'parent_workspace_id=w0' 'parent_label=firstmate' \
    'workspace_label=└ task-x1 · p:AbCdEfGhIjKlMnOpQrStUv' 'task_label=fm-task-x1' \
    > "$case_dir/state/task-x1.herdr-presentation"

  FM_FAKE_HERDR_LOG="$log" FM_FAKE_HERDR_CLOSED="$closed" FM_FAKE_HERDR_RESTORED="$restored" \
    run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "retain-drifted-journal: teardown failed: $(cat "$case_dir/stderr")"
  assert_present "$case_dir/state/task-x1.herdr-presentation" \
    "teardown retired a journal bound to a pane it never proved gone"
  assert_absent "$case_dir/state/task-x1.meta" "retain-drifted-journal: teardown did not complete"
  assert_grep "retaining herdr presentation journal" "$case_dir/stderr" \
    "teardown kept the drifted journal without saying why"
  pass "teardown retains a presentation journal bound to a pane other than the closed endpoint"
}

test_teardown_retires_v1_journal_when_projected_workspace_gone() {
  local case_dir log closed
  case_dir=$(make_case retire-v1-journal-workspace-gone)
  write_meta "$case_dir" local-only ship
  configure_herdr_v1_orphan_workspace_case "$case_dir"
  log="$case_dir/herdr.log"; closed="$case_dir/closed"; : > "$log"

  FM_FAKE_HERDR_LOG="$log" FM_FAKE_HERDR_CLOSED="$closed" FM_FAKE_HERDR_WS_COLLAPSED=1 \
    run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "retire-v1-journal-workspace-gone: teardown failed: $(cat "$case_dir/stderr")"
  assert_absent "$case_dir/state/task-x1.herdr-presentation" \
    "a v1 journal whose token workspace is confirmed gone was not retired"
  assert_absent "$case_dir/state/task-x1.meta" \
    "retire-v1-journal-workspace-gone: teardown did not complete"
  assert_not_contains "$(cat "$log")" "workspace close" \
    "retire-v1-journal-workspace-gone: teardown must never call workspace close"
  pass "teardown retires a v1 presentation journal once its token workspace is confirmed gone"
}

test_teardown_retains_v1_journal_when_projected_workspace_present() {
  local case_dir log closed
  case_dir=$(make_case retain-v1-journal-workspace-present)
  write_meta "$case_dir" local-only ship
  configure_herdr_v1_orphan_workspace_case "$case_dir"
  log="$case_dir/herdr.log"; closed="$case_dir/closed"; : > "$log"

  FM_FAKE_HERDR_LOG="$log" FM_FAKE_HERDR_CLOSED="$closed" \
    run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "retain-v1-journal-workspace-present: teardown failed: $(cat "$case_dir/stderr")"
  assert_present "$case_dir/state/task-x1.herdr-presentation" \
    "a v1 journal whose token workspace is still present was wrongly retired, stranding the workspace"
  assert_absent "$case_dir/state/task-x1.meta" \
    "retain-v1-journal-workspace-present: teardown did not complete"
  assert_grep "retaining herdr presentation journal" "$case_dir/stderr" \
    "teardown retained the v1 journal without saying why"
  assert_not_contains "$(cat "$log")" "workspace close" \
    "retain-v1-journal-workspace-present: teardown must not escalate to workspace cleanup"
  pass "teardown retains a v1 presentation journal while its token workspace is still present"
}

test_teardown_retains_v1_journal_when_workspace_query_ambiguous() {
  local case_dir log closed
  case_dir=$(make_case retain-v1-journal-workspace-ambiguous)
  write_meta "$case_dir" local-only ship
  configure_herdr_v1_orphan_workspace_case "$case_dir"
  log="$case_dir/herdr.log"; closed="$case_dir/closed"; : > "$log"

  # A malformed workspace-list entry makes the token query ambiguous: teardown
  # cannot prove the token workspace gone, so it must keep the journal.
  FM_FAKE_HERDR_LOG="$log" FM_FAKE_HERDR_CLOSED="$closed" FM_FAKE_HERDR_WS_MALFORMED=1 \
    run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "retain-v1-journal-workspace-ambiguous: teardown failed: $(cat "$case_dir/stderr")"
  assert_present "$case_dir/state/task-x1.herdr-presentation" \
    "a v1 journal was retired even though the workspace query was ambiguous"
  assert_absent "$case_dir/state/task-x1.meta" \
    "retain-v1-journal-workspace-ambiguous: teardown did not complete"
  assert_grep "retaining herdr presentation journal" "$case_dir/stderr" \
    "teardown retained the v1 journal without saying why"
  assert_not_contains "$(cat "$log")" "workspace close" \
    "retain-v1-journal-workspace-ambiguous: teardown must not escalate to workspace cleanup"
  pass "teardown retains a v1 presentation journal when the workspace query is ambiguous"
}

test_missing_startup_source_refuses_before_cleanup() {
  local case_dir rc
  case_dir=$(make_case missing-startup-source)
  write_meta "$case_dir" local-only ship
  prepare_teardown_source_copy "$case_dir"
  rm -f "$case_dir/test-root/bin/fm-nm-run-lib.sh"
  rc=0
  run_copied_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  assert_source_refusal_preserved_state "$case_dir" "missing-startup-source" "required source fm-nm-run-lib.sh"
  pass "a missing teardown startup source refuses before cleanup"
}

test_unreadable_startup_source_refuses_before_cleanup() {
  local case_dir rc
  case_dir=$(make_case unreadable-startup-source)
  write_meta "$case_dir" local-only ship
  prepare_teardown_source_copy "$case_dir"
  rm -f "$case_dir/test-root/bin/fm-nm-run-lib.sh"
  cp "$ROOT/bin/fm-nm-run-lib.sh" "$case_dir/test-root/bin/fm-nm-run-lib.sh"
  chmod 000 "$case_dir/test-root/bin/fm-nm-run-lib.sh"
  if [ -r "$case_dir/test-root/bin/fm-nm-run-lib.sh" ]; then
    pass "unreadable startup source skipped: this user can read mode-000 files"
    return 0
  fi
  rc=0
  run_copied_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  assert_source_refusal_preserved_state "$case_dir" "unreadable-startup-source" "required source fm-nm-run-lib.sh"
  pass "an unreadable teardown startup source refuses before cleanup"
}

test_missing_adapter_sibling_refuses_before_cleanup() {
  local case_dir rc
  case_dir=$(make_case missing-adapter-sibling)
  write_meta "$case_dir" local-only ship
  prepare_teardown_source_copy "$case_dir"
  rm -f "$case_dir/test-root/bin/fm-session-lock-lib.sh"
  rc=0
  run_copied_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  assert_source_refusal_preserved_state "$case_dir" "missing-adapter-sibling" "required tmux source"
  pass "a missing adapter sibling refuses before cleanup"
}

test_forced_child_missing_adapter_sibling_refuses_before_cleanup() {
  local case_dir home rc
  case_dir=$(make_case missing-child-adapter-sibling)
  write_meta "$case_dir" local-only secondmate
  configure_secondmate_with_herdr_child "$case_dir"
  home="$case_dir/secondmate-home"
  prepare_teardown_source_copy "$case_dir"
  rm -f "$case_dir/test-root/bin/fm-transition-lib.sh"
  rc=0
  run_copied_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  assert_source_refusal_preserved_state "$case_dir" "missing-child-source" "required herdr source"
  [ -e "$home/state/child-herdr.meta" ] || fail "missing-child-source: the refusal erased the child record"
  [ -d "$home" ] || fail "missing-child-source: the refusal removed the secondmate home"
  pass "a forced descendant with a missing adapter sibling refuses before cleanup"
}

test_forced_secondmate_own_missing_adapter_sibling_refuses_before_child_cleanup() {
  local case_dir home rc
  case_dir=$(make_case missing-own-adapter-sibling)
  fm_write_meta "$case_dir/state/task-x1.meta" \
    "window=zs:3" \
    "endpoint_task_id=task-x1" \
    "worktree=$case_dir/wt" \
    "project=$case_dir/project" \
    "kind=secondmate" \
    "mode=local-only" \
    "backend=zellij" \
    "zellij_session=zs" \
    "zellij_tab_id=1" \
    "zellij_pane_id=3" \
    "spawn_gen=teardown-test-task-x1"
  home="$case_dir/secondmate-home"
  mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects"
  printf '%s\n' task-x1 > "$home/.fm-secondmate-home"
  printf '%s\n' "home=$home" >> "$case_dir/state/task-x1.meta"
  fm_write_meta "$home/state/child-tmux.meta" \
    "window=childsession:fm-child-tmux" \
    "endpoint_task_id=child-tmux" \
    "worktree=$case_dir/wt" \
    "project=$case_dir/project" \
    "kind=ship" \
    "mode=local-only"
  : > "$home/state/child-tmux.status"
  prepare_teardown_source_copy "$case_dir"
  cat > "$case_dir/fakebin/tmux" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$case_dir/tmux.log"
exit 0
SH
  chmod +x "$case_dir/fakebin/tmux"
  : > "$case_dir/tmux.log"
  rm -f "$case_dir/test-root/bin/fm-backend-hometag-lib.sh"
  rc=0
  run_copied_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  assert_source_refusal_preserved_state "$case_dir" "missing-own-source" "required zellij source"
  [ -e "$home/state/child-tmux.meta" ] || fail "missing-own-source: the refusal erased the child record"
  [ -e "$home/state/child-tmux.status" ] || fail "missing-own-source: the refusal erased the child status"
  [ -d "$home" ] || fail "missing-own-source: the refusal removed the secondmate home"
  if grep -q "kill" "$case_dir/tmux.log"; then
    fail "missing-own-source: the refusal killed the child endpoint: $(cat "$case_dir/tmux.log")"
  fi
  pass "a forced secondmate with a missing own adapter sibling refuses before child cleanup"
}

test_retained_sources_still_reach_the_ordinary_refusal() {
  local case_dir rc
  case_dir=$(make_case retained-sources)
  prepare_teardown_source_copy "$case_dir"
  rc=0
  FM_HOME="$case_dir/home" \
  FM_ROOT_OVERRIDE="$ROOT" \
  FM_STATE_OVERRIDE="$case_dir/state" \
  FM_DATA_OVERRIDE="$case_dir/data" \
  FM_CONFIG_OVERRIDE="$case_dir/config" \
  PATH="$case_dir/fakebin:$PATH" \
    "$case_dir/test-root/bin/fm-teardown.sh" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  [ "$rc" -eq 2 ] || fail "retained-sources: a present source tree should still reject a request with no task id (rc=$rc)"
  assert_grep "invalid teardown request" "$case_dir/stderr" \
    "retained-sources: the ordinary refusal was replaced"
  pass "present required sources still reach the ordinary teardown refusal"
}

# An orphan status log archived by record hygiene must survive status-archive
# retention: the prune counts 30 days from archive time, not the log's last write.
test_record_hygiene_archive_survives_status_archive_prune() {
  local case_dir rc=0
  case_dir=$(make_case record-hygiene-archive-retention)
  write_meta "$case_dir" local-only ship
  touch "$case_dir/config/status-archive"
  printf 'done: complete\n' > "$case_dir/state/task-x1.status"
  printf 'failed [at=1]: orphan from a lost task\n' > "$case_dir/state/orphan-x2.status"
  touch -t 200001010000 "$case_dir/state/orphan-x2.status"
  FM_TEST_LIB_SOURCED=1 bash -c '
    SCRIPT_DIR="$1/bin"; STATE="$2/state"; DATA="$2/data"
    # shellcheck source=bin/fm-classify-lib.sh
    . "$SCRIPT_DIR/fm-classify-lib.sh"
    # shellcheck source=bin/fm-tasks-axi-lib.sh
    . "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
    # shellcheck source=bin/fm-backlog-transition-lib.sh
    . "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
    # shellcheck source=bin/fm-backend.sh
    . "$SCRIPT_DIR/fm-backend.sh"
    # shellcheck source=bin/fm-timeout-lib.sh
    . "$SCRIPT_DIR/fm-timeout-lib.sh"
    # shellcheck source=bin/fm-record-hygiene-lib.sh
    . "$SCRIPT_DIR/fm-record-hygiene-lib.sh"
    record_hygiene_report
  ' _ "$ROOT" "$case_dir" > "$case_dir/hygiene.out" 2>&1 || fail "record hygiene archive pass failed: $(cat "$case_dir/hygiene.out")"
  assert_present "$case_dir/data/orphan-x2/status.log" "record hygiene did not archive the orphan status log"
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "status-archive teardown after record hygiene: $(cat "$case_dir/stderr")"
  assert_present "$case_dir/data/task-x1/status.log" "status-archive teardown did not archive its own task"
  assert_present "$case_dir/data/orphan-x2/status.log" "teardown pruned a status log record hygiene just archived"
  pass "a status log archived by record hygiene survives the next status-archive teardown"
}

# Archive coverage uses the real teardown entry point over isolated homes.
test_status_archive_opt_in() {
  local case_dir rc mode
  for mode in off on; do
    case_dir=$(make_case "status-archive-$mode")
    write_meta "$case_dir" local-only ship
    printf 'working: started\nneeds-decision [key=choice]: choose\nresolved [key=choice]: chosen\ndone: complete\n' > "$case_dir/state/task-x1.status"
    printf 'marker\n' > "$case_dir/state/.paused-overdue-task-x1"
    cp "$case_dir/state/task-x1.status" "$case_dir/expected"
    mkdir -p "$case_dir/data/old"
    printf 'old archive\n' > "$case_dir/data/old/status.log"
    touch -t 200001010000 "$case_dir/data/old/status.log"
    [ "$mode" = off ] || touch "$case_dir/config/status-archive"
    rc=0
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 0 "$rc" "status archive $mode teardown"
    assert_absent "$case_dir/state/task-x1.status" "live status survived teardown"
    assert_absent "$case_dir/state/.paused-overdue-task-x1" "overdue marker survived task teardown"
    if [ "$mode" = on ]; then
      cmp -s "$case_dir/expected" "$case_dir/data/task-x1/status.log" || fail "opt-in archive lost history"
    else
      assert_absent "$case_dir/data/task-x1/status.log" "default-off teardown created an archive"
      assert_present "$case_dir/data/old/status.log" "default-off teardown pruned an archive"
    fi
  done
  pass "status archival is opt-in and preserves the complete log"
}

test_record_export_config_absent_never_reads_the_exporter() {
  local case_dir rc=0
  case_dir=$(make_case record-export-off)
  write_meta "$case_dir" local-only ship
  prepare_teardown_source_copy "$case_dir"
  rm -f "$case_dir/test-root/bin/fm-record-export.sh"
  mkdir -p "$case_dir/state/task-x1.inbox/handled"
  printf 'pending\n' > "$case_dir/state/task-x1.inbox/001.msg"
  run_copied_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "config-absent teardown without exporter: $(cat "$case_dir/stderr")"
  assert_absent "$case_dir/state/task-x1.meta" "config-absent teardown retained metadata"
  assert_absent "$case_dir/state/task-x1.status" "config-absent teardown retained status"
  assert_absent "$case_dir/state/task-x1.inbox" "config-absent teardown retained inbox"
  pass "config-absent teardown does not read or invoke record export"
}

test_record_export_unopted_symlinked_config_does_not_block_teardown() {
  local case_dir rc=0
  case_dir=$(make_case record-export-symlink-config-off)
  write_meta "$case_dir" local-only ship
  prepare_teardown_source_copy "$case_dir"
  rm -f "$case_dir/test-root/bin/fm-record-export.sh"
  mv "$case_dir/config" "$case_dir/config-target"
  ln -s "$case_dir/config-target" "$case_dir/config"
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "unopted symlinked config teardown: $(cat "$case_dir/stderr")"
  assert_absent "$case_dir/state/task-x1.meta" "unopted symlinked config retained metadata"
  assert_absent "$case_dir/state/task-x1.status" "unopted symlinked config retained status"
  pass "unopted teardown ignores symlinked config when record export is absent"
}

test_record_export_archives_before_teardown_or_preserves_sources_on_failure() {
  local case_dir export_root archive rc mode
  for mode in success failure inaccessible-config; do
    case_dir=$(make_case "record-export-$mode")
    write_meta "$case_dir" local-only ship
    export_root="$TMP_ROOT/record-export-$mode-out"
    printf '%s\n' "$export_root" > "$case_dir/config/record-export-root"
    mkdir -p "$case_dir/state/task-x1.inbox/handled"
    printf 'working: export me\ndone: complete\n' > "$case_dir/state/task-x1.status"
    printf 'pending captain text\n' > "$case_dir/state/task-x1.inbox/001.msg"
    printf 'handled captain text\n' > "$case_dir/state/task-x1.inbox/handled/002.msg"
    cp "$case_dir/state/task-x1.meta" "$case_dir/expected.meta"
    cp "$case_dir/state/task-x1.status" "$case_dir/expected.status"
    if [ "$mode" = failure ]; then
      printf 'not an export directory\n' > "$export_root"
    elif [ "$mode" = inaccessible-config ]; then
      mv "$case_dir/config" "$case_dir/config-target"
      ln -s "$case_dir/config-target" "$case_dir/config"
    fi
    rc=0
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    if [ "$mode" = success ]; then
      expect_code 0 "$rc" "record export teardown: $(cat "$case_dir/stderr")"
      archive="$export_root/archive/task-x1/teardown-test-task-x1"
      cmp -s "$case_dir/expected.meta" "$archive/meta" || fail "teardown archive lost metadata"
      cmp -s "$case_dir/expected.status" "$archive/status" || fail "teardown archive lost status"
      assert_grep 'pending captain text' "$archive/inbox/001.msg" "teardown archive lost a pending steer"
      assert_grep 'handled captain text' "$archive/inbox/handled/002.msg" "teardown archive lost a handled steer"
      assert_present "$archive/manifest.v1.json" "teardown archive did not commit its manifest"
      assert_absent "$case_dir/state/task-x1.meta" "successful export retained metadata"
      assert_absent "$case_dir/state/task-x1.status" "successful export retained status"
      assert_absent "$case_dir/state/task-x1.inbox" "successful export retained inbox"
    else
      [ "$rc" -ne 0 ] || fail "teardown ignored a record export failure in $mode mode: $(cat "$case_dir/stderr")"
      assert_grep 'record export' "$case_dir/stderr" \
        "teardown did not report the export failure reason"
      assert_grep 'retaining task records for retry' "$case_dir/stderr" \
        "teardown did not explain its record-preservation refusal"
      assert_present "$case_dir/state/task-x1.meta" "failed export removed metadata"
      assert_present "$case_dir/state/task-x1.status" "failed export removed status"
      assert_present "$case_dir/state/task-x1.inbox/001.msg" "failed export removed a pending steer"
      assert_present "$case_dir/state/task-x1.inbox/handled/002.msg" "failed export removed a handled steer"
    fi
  done
  pass "teardown commits the record archive before deleting sources and fails closed when export cannot commit"
}

test_record_export_captures_forced_secondmate_sub_state() {
  local case_dir home export_root archive rc=0
  case_dir=$(make_case record-export-secondmate-child)
  write_meta "$case_dir" local-only secondmate
  home="$case_dir/secondmate-home"
  export_root="$TMP_ROOT/record-export-secondmate-child-out"
  mkdir -p "$home/state/child.inbox/handled" "$home/data" "$home/config" "$home/projects"
  printf 'task-x1\n' > "$home/.fm-secondmate-home"
  printf 'home=%s\n' "$home" >> "$case_dir/state/task-x1.meta"
  fm_write_meta "$home/state/child.meta" \
    "window=firstmate:fm-child" \
    "kind=scout" \
    "mode=local-only" \
    "project=$case_dir/project" \
    "worktree=$case_dir/wt" \
    "spawn_gen=child-generation"
  printf 'done: child complete\n' > "$home/state/child.status"
  printf 'pending child steer\n' > "$home/state/child.inbox/001.msg"
  printf 'handled child steer\n' > "$home/state/child.inbox/handled/002.msg"
  printf '%s\n' "$export_root" > "$case_dir/config/record-export-root"
  run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "forced secondmate record export: $(cat "$case_dir/stderr")"
  archive="$export_root/archive/child/child-generation"
  assert_present "$archive/meta" "secondmate child archive lost metadata"
  assert_grep 'done: child complete' "$archive/status" "secondmate child archive lost status"
  assert_grep 'pending child steer' "$archive/inbox/001.msg" "secondmate child archive lost pending inbox"
  assert_grep 'handled child steer' "$archive/inbox/handled/002.msg" "secondmate child archive lost handled inbox"
  assert_present "$archive/manifest.v1.json" "secondmate child archive did not commit"
  assert_absent "$home" "forced secondmate teardown retained the child home"
  pass "forced secondmate teardown exports task records from the child sub-state"
}

test_record_export_waits_for_endpoint_quiescence_before_archiving() {
  local case_dir export_root archive rc=0
  case_dir=$(make_case record-export-close-retry)
  write_meta "$case_dir" local-only ship
  export_root="$TMP_ROOT/record-export-close-retry-out"
  printf '%s\n' "$export_root" > "$case_dir/config/record-export-root"
  mkdir -p "$case_dir/state/task-x1.inbox/handled"
  printf 'done: before refusal\n' > "$case_dir/state/task-x1.status"
  printf 'before refusal\n' > "$case_dir/state/task-x1.inbox/001.msg"
  cat > "$case_dir/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  kill-window) exit 1 ;;
  list-windows) printf '%s\n' fm-task-x1 ;;
esac
exit 0
SH
  chmod +x "$case_dir/fakebin/tmux"

  run_teardown "$case_dir" > "$case_dir/first.stdout" 2> "$case_dir/first.stderr" || rc=$?
  expect_code 1 "$rc" "record-export-close-retry: endpoint close should refuse"
  assert_grep "could not be closed" "$case_dir/first.stderr" \
    "record-export-close-retry: first attempt did not reach endpoint refusal"
  assert_absent "$export_root/archive/task-x1/teardown-test-task-x1" \
    "record-export-close-retry: archive published while the endpoint remained live"
  assert_present "$case_dir/state/task-x1.meta" \
    "record-export-close-retry: endpoint refusal removed metadata"

  printf 'done: after refusal\n' > "$case_dir/state/task-x1.status"
  printf 'after refusal\n' > "$case_dir/state/task-x1.inbox/001.msg"
  cat > "$case_dir/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$case_dir/fakebin/tmux"
  rc=0
  run_teardown "$case_dir" > "$case_dir/retry.stdout" 2> "$case_dir/retry.stderr" || rc=$?
  expect_code 0 "$rc" "record-export-close-retry: retry should complete"
  archive="$export_root/archive/task-x1/teardown-test-task-x1"
  assert_grep "done: after refusal" "$archive/status" \
    "record-export-close-retry: retry archive contains status from before endpoint quiescence"
  assert_grep "after refusal" "$archive/inbox/001.msg" \
    "record-export-close-retry: retry archive contains inbox from before endpoint quiescence"
  assert_absent "$case_dir/state/task-x1.meta" \
    "record-export-close-retry: successful retry retained task metadata"
  pass "record export waits for endpoint quiescence and retry captures records changed after refusal"
}

test_status_archive_reuse_and_retention() {
  local case_dir rc archive
  case_dir=$(make_case status-archive-reuse)
  write_meta "$case_dir" local-only ship
  touch "$case_dir/config/status-archive"
  mkdir -p "$case_dir/data/task-x1" "$case_dir/data/old" "$case_dir/outside"
  printf 'first generation\n' > "$case_dir/data/task-x1/status.log"
  printf 'outside sentinel\n' > "$case_dir/outside/status.log"
  ln -s "$case_dir/outside/status.log" "$case_dir/data/task-x1/status.1.log"
  ln -s "$case_dir/outside" "$case_dir/data/symlink-task"
  printf 'expired\n' > "$case_dir/data/old/status.log"
  printf 'report survives\n' > "$case_dir/data/old/report.md"
  printf 'unowned file survives\n' > "$case_dir/data/old/status.notes.log"
  touch -t 200001010000 "$case_dir/data/old/"* "$case_dir/outside/status.log"
  printf 'done: second generation\n' > "$case_dir/state/task-x1.status"
  touch -t 200001010000 "$case_dir/state/task-x1.status"
  rc=0
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "status archive reuse"
  assert_grep 'first generation' "$case_dir/data/task-x1/status.log" "first archive overwritten"
  archive="$case_dir/data/task-x1/status.2.log"
  assert_grep 'second generation' "$archive" "reused ID did not select a fresh archive"
  assert_grep 'outside sentinel' "$case_dir/outside/status.log" "archive or pruning followed a symlink"
  [ -L "$case_dir/data/task-x1/status.1.log" ] || fail "archive replaced an existing symlink"
  assert_absent "$case_dir/data/old/status.log" "expired status archive survived pruning"
  assert_present "$case_dir/data/old/report.md" "pruning removed other task data"
  assert_present "$case_dir/data/old/status.notes.log" "pruning removed an unowned filename"
  pass "reused task IDs never overwrite archives and retention removes only old owned logs"
}

test_status_archive_unsafe_paths_refuse() {
  local case_dir rc unsafe
  for unsafe in source data task children; do
    case_dir=$(make_case "status-archive-unsafe-$unsafe")
    write_meta "$case_dir" local-only ship
    touch "$case_dir/config/status-archive"
    mkdir -p "$case_dir/outside"
    printf 'untouched\n' > "$case_dir/outside/sentinel"
    printf 'done: complete\n' > "$case_dir/state/task-x1.status"
    case "$unsafe" in
      source) rm "$case_dir/state/task-x1.status"; ln -s "$case_dir/outside/sentinel" "$case_dir/state/task-x1.status" ;;
      data) rmdir "$case_dir/data"; ln -s "$case_dir/outside" "$case_dir/data" ;;
      task) ln -s "$case_dir/outside" "$case_dir/data/task-x1" ;;
      children) mkdir -p "$case_dir/data/task-x1"; ln -s "$case_dir/outside" "$case_dir/data/task-x1/children" ;;
    esac
    rc=0
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    if [ "$unsafe" = data ]; then
      expect_code 0 "$rc" "configured symlinked data root"
      assert_grep 'done: complete' "$case_dir/outside/task-x1/status.log" "archive did not use physical data root"
    elif [ "$unsafe" = children ]; then
      expect_code 0 "$rc" "pruning ignores symlinked children: $(cat "$case_dir/stderr")"
    else
      [ "$rc" -ne 0 ] || fail "unsafe $unsafe archive path accepted"
      assert_present "$case_dir/state/task-x1.status" "refusal lost status"
    fi
    assert_grep 'untouched' "$case_dir/outside/sentinel" "unsafe path changed outside data"
    assert_absent "$case_dir/outside/status.log" "archive escaped through symlink"
  done
  pass "archive sources and directories reject symlinks; pruning never follows children links"
}

test_status_archive_failed_publish_preserves_presentation() {
  local case_dir rc
  case_dir=$(make_case status-archive-failed-publish)
  prepare_status_archive_presentation "$case_dir"
  cp "$case_dir/state/.status-presentation-cursor" "$case_dir/cursor.before"
  cp "$case_dir/state/.seen-task-x1_status" "$case_dir/seen.before"
  install_status_archive_publish_probe "$case_dir"
  rc=0
  FM_ARCHIVE_TEST_CASE="$case_dir" FM_ARCHIVE_TEST_MODE=fail \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "failed archive publication"
  assert_present "$case_dir/publish-entered" "fixture never attempted publication"
  cmp -s "$case_dir/cursor.before" "$case_dir/state/.status-presentation-cursor" || fail "failed archive retired presentation cursor"
  cmp -s "$case_dir/seen.before" "$case_dir/state/.seen-task-x1_status" || fail "failed archive cleared seen marker"
  assert_present "$case_dir/state/.task-x1.home-appends" "failed archive cleared home append ledger"
  assert_present "$case_dir/state/task-x1.status" "failed archive lost live history"
  assert_present "$case_dir/state/task-x1.meta" "failed archive removed task metadata"
  FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/state" FM_CONFIG_OVERRIDE="$case_dir/config" FM_DATA_OVERRIDE="$case_dir/data" \
    bash "$ROOT/bin/fm-wake-drain.sh" > "$case_dir/after" 2>> "$case_dir/drain.err" || fail "retry presentation failed"
  assert_no_grep 'archived note' "$case_dir/after" "failed archive re-presented note"
  assert_no_grep 'archived outcome' "$case_dir/after" "failed archive re-presented outcome"
  pass "failed archive publication preserves presentation and watcher bookkeeping"
}

test_status_archive_cursor_failure_retries_without_duplicate() {
  local case_dir rc
  case_dir=$(make_case status-archive-cursor-retry)
  prepare_status_archive_presentation "$case_dir"
  cp "$case_dir/state/task-x1.status" "$case_dir/expected"
  cp "$case_dir/state/.status-presentation-cursor" "$case_dir/cursor.before"
  printf 'broken\tidentity\tnot-an-offset\t0\n' >> "$case_dir/state/.status-presentation-cursor"
  cp "$case_dir/state/.status-presentation-cursor" "$case_dir/cursor.malformed"
  rc=0
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "malformed presentation cursor"
  assert_present "$case_dir/state/task-x1.status" "cursor failure lost live history"
  cmp -s "$case_dir/cursor.malformed" "$case_dir/state/.status-presentation-cursor" \
    || fail "cursor failure changed presentation rows"
  assert_absent "$case_dir/data/task-x1/status.log" "failed retirement left a duplicate archive"
  assert_present "$case_dir/state/task-x1.meta" "cursor failure removed task metadata"
  cp "$case_dir/cursor.before" "$case_dir/state/.status-presentation-cursor"
  rc=0
  run_teardown "$case_dir" > "$case_dir/retry.stdout" 2> "$case_dir/retry.stderr" || rc=$?
  expect_code 0 "$rc" "retry after cursor repair"
  cmp -s "$case_dir/expected" "$case_dir/data/task-x1/status.log" || fail "retry archive lost history"
  assert_absent "$case_dir/state/task-x1.status" "successful retry retained live status"
  assert_absent "$case_dir/data/task-x1/status.1.log" "retry wrote a duplicate archive"
  pass "cursor retirement failure removes its archive so retry publishes one history"
}

test_status_archive_publish_and_cold_log_stay_inert() {
  local case_dir rc text
  case_dir=$(make_case status-archive-inert)
  prepare_status_archive_presentation "$case_dir"
  install_status_archive_publish_probe "$case_dir"
  rc=0
  FM_ARCHIVE_TEST_CASE="$case_dir" FM_ARCHIVE_TEST_MODE=scan \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "archive publication: $(cat "$case_dir/stderr")"
  assert_present "$case_dir/publish-entered" "fixture never attempted publication"
  [ ! -s "$case_dir/publish-signals" ] || fail "archival caused a spurious watcher wake"
  assert_present "$case_dir/data/task-x1/status.log" "archive absent"
  for text in task-x1.status .task-x1.home-appends .seen-task-x1_status .hb-surfaced-task-x1 .task-x1.open-decisions-cursor; do
    assert_absent "$case_dir/state/$text" "retirement left live bookkeeping"
  done
  assert_no_grep 'task-x1' "$case_dir/state/.status-presentation-cursor" "retirement left presentation cursor"
  printf 'blocked: archive must stay cold\n' >> "$case_dir/data/task-x1/status.log"
  FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/state" FM_CONFIG_OVERRIDE="$case_dir/config" FM_DATA_OVERRIDE="$case_dir/data" \
    bash "$ROOT/bin/fm-wake-drain.sh" > "$case_dir/after" 2>> "$case_dir/drain.err" || fail "post-retirement presentation failed"
  for text in task-x1 'archive must stay cold' 'archived note'; do
    assert_no_grep "$text" "$case_dir/after" "archive re-presented"
  done
  FM_STATE_OVERRIDE="$case_dir/state" FM_DATA_OVERRIDE="$case_dir/data" bash -c '
    . "$1/bin/fm-watch.sh"
    scan_signals
    status_presentation_snapshot "$STATE"
  ' _ "$ROOT" > "$case_dir/snapshot" || fail "cold archive snapshot failed"
  [ ! -s "$case_dir/snapshot" ] || fail "watcher or snapshot consumed archive"
  pass "archive publication and cold logs never re-wake or re-present"
}

test_status_archive_pruning_failure_warns_and_completes() {
  local case_dir rc operation
  for operation in rm find; do
    case_dir=$(make_case "status-archive-prune-failure-$operation")
    write_meta "$case_dir" local-only ship
    touch "$case_dir/config/status-archive"
    printf 'done: current history\n' > "$case_dir/state/task-x1.status"
    mkdir -p "$case_dir/data/unrelated-old"
    printf 'expired\n' > "$case_dir/data/unrelated-old/status.log"
    touch -t 200001010000 "$case_dir/data/unrelated-old/status.log"
    cat > "$case_dir/fakebin/$operation" <<'SH'
#!/usr/bin/env bash
for arg in "$@"; do
  case "$arg" in */unrelated-old|*/unrelated-old/status.log) exit 1 ;; esac
done
exec "${FM_ARCHIVE_TEST_COMMAND:?}" "$@"
SH
    chmod +x "$case_dir/fakebin/$operation"
    rc=0
    FM_ARCHIVE_TEST_COMMAND="$(command -v "$operation")" run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 0 "$rc" "unrelated archive $operation failure aborted teardown"
    grep -E 'warning:.*unrelated-old' "$case_dir/stderr" >/dev/null || fail "pruning failure did not name its path"
    assert_grep 'current history' "$case_dir/data/task-x1/status.log" "pruning failure lost current archive"
    assert_absent "$case_dir/state/task-x1.meta" "pruning failure retained current metadata"
    assert_present "$case_dir/data/unrelated-old/status.log" "failure fixture did not preserve expired archive"
  done
  pass "retention failures warn without aborting unrelated teardown"
}

test_status_archive_missing_status_noop() {
  local case_dir rc tool real_tool lock_path contended
  case_dir=$(make_case status-archive-missing-status)
  write_meta "$case_dir" local-only ship
  touch "$case_dir/config/status-archive"
  lock_path="$case_dir/state/.status-presentation-lock"
  contended="$case_dir/lock-contended"
  mkdir -p "$lock_path"
  printf '%s\n' "$$" > "$lock_path/pid"
  printf 'neighbor\tidentity\t0\t0\n' > "$case_dir/state/.status-presentation-cursor"
  cp "$case_dir/state/.status-presentation-cursor" "$case_dir/cursor.before"
  # Prove teardown never attempts to acquire the held presentation lock without
  # relying on a wall-clock timeout: if a regression touches the lock, record
  # the attempt and release the fixture lock so the failure returns immediately.
  for tool in mktemp mkdir cat; do
    real_tool=$(command -v "$tool")
    cat > "$case_dir/fakebin/$tool" <<SH
#!/usr/bin/env bash
for arg in "\$@"; do
  case "\$arg" in
    "$lock_path"|"$lock_path"/*|"$lock_path".*)
      if [ ! -e "$contended" ]; then
        rm -rf -- "$lock_path"
      fi
      printf '%s\n' "$tool" >> "$contended"
      break
      ;;
  esac
done
exec "$real_tool" "\$@"
SH
    chmod +x "$case_dir/fakebin/$tool"
  done
  rc=0
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "local missing-status retirement: $(cat "$case_dir/stderr")"
  assert_absent "$contended" "missing-status no-op attempted to acquire presentation lock ($(cat "$contended" 2>/dev/null || true))"
  cmp -s "$case_dir/cursor.before" "$case_dir/state/.status-presentation-cursor" || fail "missing-status no-op rewrote neighboring cursor"
  assert_present "$lock_path" "missing-status no-op contended with presentation lock"
  assert_absent "$case_dir/data/task-x1" "missing-status no-op created empty archive"
  pass "local missing-status retirement stays lock-free without creating an archive"
}

test_status_archive_nested_secondmate_children() {
  local case_dir home nested_home rc unsafe
  for unsafe in none children; do
    case_dir=$(make_case "status-archive-nested-$unsafe")
    write_meta "$case_dir" local-only secondmate
    home="$case_dir/secondmate-home"
    nested_home="$home/nested-home"
    mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects" \
      "$nested_home/state" "$nested_home/data" "$nested_home/config" "$nested_home/projects"
    printf 'task-x1\n' > "$home/.fm-secondmate-home"
    printf 'nested-sm\n' > "$nested_home/.fm-secondmate-home"
    printf 'home=%s\n' "$home" >> "$case_dir/state/task-x1.meta"
    fm_write_meta "$home/state/nested-sm.meta" "window=firstmate:fm-nested-sm" \
      "kind=secondmate" "mode=local-only" "home=$nested_home" "project=$case_dir/project" "worktree=$case_dir/wt"
    fm_write_meta "$nested_home/state/grandchild.meta" "window=firstmate:fm-grandchild" \
      "kind=scout" "mode=local-only" "project=$case_dir/project" "worktree=$case_dir/wt"
    touch "$case_dir/config/status-archive"
    printf 'done: parent history\n' > "$case_dir/state/task-x1.status"
    printf 'done: child history\n' > "$home/state/nested-sm.status"
    printf 'done: grandchild history\n' > "$nested_home/state/grandchild.status"
    printf 'marker\n' > "$case_dir/state/.paused-overdue-task-x1"
    printf 'marker\n' > "$home/state/.paused-overdue-nested-sm"
    printf 'marker\n' > "$nested_home/state/.paused-overdue-grandchild"
    if [ "$unsafe" = children ]; then
      mkdir -p "$case_dir/data/task-x1" "$case_dir/outside"
      ln -s "$case_dir/outside" "$case_dir/data/task-x1/children"
    fi
    rc=0
    run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    if [ "$unsafe" = children ]; then
      expect_code 1 "$rc" "symlinked child archive directory"
      assert_present "$nested_home/state/grandchild.status" "unsafe child archive lost history"
      assert_absent "$case_dir/outside/nested-sm" "child archive escaped through symlink"
    else
      expect_code 0 "$rc" "nested secondmate status archive: $(cat "$case_dir/stderr")"
      assert_grep 'parent history' "$case_dir/data/task-x1/status.log" "parent history missing"
      assert_grep 'child history' "$case_dir/data/task-x1/children/nested-sm/status.log" "child history missing"
      assert_grep 'grandchild history' "$case_dir/data/task-x1/children/nested-sm/children/grandchild/status.log" "grandchild history missing"
      assert_absent "$case_dir/state/.paused-overdue-task-x1" "parent overdue marker survived teardown"
      assert_absent "$home/state/.paused-overdue-nested-sm" "child overdue marker survived teardown"
      assert_absent "$nested_home/state/.paused-overdue-grandchild" "grandchild overdue marker survived teardown"
      assert_absent "$home" "forced retirement retained secondmate home"
    fi
  done
  pass "forced secondmate retirement preserves two descendant levels and refuses linked child directories"
}

# A fake lsof marks the first reaper scan and writes the worker's last change
# after the initial landed-work proof. No real endpoint or pool is touched.
test_work_written_at_reap_boundary_is_preserved() {
  local backend change case_dir rc before kind replay_rc failed=0
  for backend in orca tmux; do
    for change in reap-refusal tracked untracked commit clean force scout; do
      (
      case_dir=$(make_case "post-reap-$backend-$change")
      kind=ship
      [ "$change" != scout ] || kind=scout
      write_meta "$case_dir" no-mistakes "$kind"
      wt_commit_file "$case_dir" worker.txt baseline
      add_fork_with_pushed_branch "$case_dir"
      before=$(git -C "$case_dir/wt" rev-parse HEAD)
      seed_backlog_in_flight "$case_dir" "$kind"
      mkdir -p "$case_dir/data/task-x1" "$case_dir/state/task-x1.inbox"
      printf 'report\n' > "$case_dir/data/task-x1/report.md"
      printf 'working: retained history\n' > "$case_dir/state/task-x1.status"
      printf 'retained steer\n' > "$case_dir/state/task-x1.inbox/001.msg"
      printf 'decisions_reviewed=1\ndecision_keys=\n' >> "$case_dir/state/task-x1.meta"
      if [ "$backend" = orca ]; then
        sed 's/^window=.*/window=fm-task-x1/' "$case_dir/state/task-x1.meta" > "$case_dir/meta-new"
        mv "$case_dir/meta-new" "$case_dir/state/task-x1.meta"
        printf 'backend=orca\nterminal=term-test\norca_worktree_id=wt-test::/orca/wt-test\n' >> "$case_dir/state/task-x1.meta"
      fi
      cat > "$case_dir/fakebin/lsof" <<'SH'
#!/usr/bin/env bash
if [ ! -e "$FM_REAP_CASE/reap-boundary" ]; then
  : > "$FM_REAP_CASE/reap-boundary"
  case "$FM_REAP_CHANGE" in
    reap-refusal|tracked|force|scout) printf 'late edit\n' > "$FM_REAP_CASE/wt/worker.txt" ;;
    untracked) printf 'late file\n' > "$FM_REAP_CASE/wt/late.txt" ;;
    commit)
      printf 'late commit\n' > "$FM_REAP_CASE/wt/worker.txt"
      "$REAL_GIT_FOR_TEST" -C "$FM_REAP_CASE/wt" add worker.txt
      "$REAL_GIT_FOR_TEST" -C "$FM_REAP_CASE/wt" commit -qm 'late worker commit' || exit 2
      ;;
  esac
fi
[ "$FM_REAP_CHANGE" != reap-refusal ] || exit 1
exit 0
SH
      cat > "$case_dir/fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
printf 'return\n' >> "$FM_REAP_CASE/removal.log"
exit 0
SH
      cat > "$case_dir/fakebin/orca" <<'SH'
#!/usr/bin/env bash
case "${1:-} ${2:-}" in
  'worktree show')
    printf '{"ok":true,"result":{"worktree":{"id":"wt-test::/orca/wt-test","path":"%s"}}}\n' "$FM_REAP_CASE/wt" ;;
  'worktree rm')
    printf 'remove\n' >> "$FM_REAP_CASE/removal.log"
    printf '{"ok":true,"result":{}}\n' ;;
  'terminal close') printf '{"ok":true,"result":{}}\n' ;;
  *) printf '{"ok":true,"result":{}}\n' ;;
esac
SH
      chmod +x "$case_dir/fakebin/lsof" "$case_dir/fakebin/treehouse" "$case_dir/fakebin/orca"
      rc=0
      if [ "$change" = force ]; then
        FM_PROC_ROOT_OVERRIDE="$case_dir/no-proc" \
        FM_HOME="$case_dir" FM_REAP_CASE="$case_dir" FM_REAP_CHANGE="$change" \
          run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
      else
        FM_PROC_ROOT_OVERRIDE="$case_dir/no-proc" \
        FM_HOME="$case_dir" FM_REAP_CASE="$case_dir" FM_REAP_CHANGE="$change" \
          run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
      fi
      assert_present "$case_dir/reap-boundary" "$backend/$change: did not reach the reaper: $(cat "$case_dir/stderr")"
      case "$change" in
        reap-refusal|tracked|untracked|commit)
          expect_code 1 "$rc" "$backend/$change: late work must refuse teardown"
          assert_grep REFUSED "$case_dir/stderr" "$backend/$change: refusal missing"
          if [ "$change" = reap-refusal ]; then
            assert_grep 'lsof failed' "$case_dir/stderr" "$backend/$change: reaper refusal missing"
          fi
          assert_absent "$case_dir/removal.log" "$backend/$change: returned or removed late work"
          [ "$(git -C "$case_dir/wt" symbolic-ref --short HEAD)" = fm/task-x1 ] \
            || fail "$backend/$change: task branch was detached or deleted"
          if [ "$change" = commit ]; then
            [ "$(git -C "$case_dir/wt" rev-parse HEAD)" != "$before" ] \
              || fail "$backend/$change: late commit missing"
            assert_grep 'late commit' "$case_dir/wt/worker.txt" "$backend/$change: late bytes missing"
          elif [ "$change" = tracked ] || [ "$change" = reap-refusal ]; then
            assert_grep 'late edit' "$case_dir/wt/worker.txt" "$backend/$change: late edit missing"
          else
            assert_grep 'late file' "$case_dir/wt/late.txt" "$backend/$change: late file missing"
          fi
          # Startup replay must not consume the retained task through a close
          # marker prepared before the second proof refused.
          replay_rc=0
          FM_HOME="$case_dir" FM_ROOT_OVERRIDE="$ROOT" bash -c '
            . "$1/bin/fm-tasks-axi-lib.sh"
            . "$1/bin/fm-backlog-transition-lib.sh"
            fm_backlog_close_marker_replay "$2/state" "$2/state/task-x1.backlog-close" "$2/data" || {
              printf "replay failed: %s\n" "$FM_BACKLOG_TRANSITION_ERROR" >&2
              exit 1
            }
          ' _ "$ROOT" "$case_dir" || replay_rc=$?
          if [ "$change" = reap-refusal ]; then
            printf '%s: teardown_exit=%s replay_exit=%s metadata_after_replay=%s backlog_after_replay=%s\n' \
              "$backend/$change" "$rc" "$replay_rc" \
              "$(if [ -f "$case_dir/state/task-x1.meta" ]; then printf retained; else printf missing; fi)" \
              "$(backlog_row_state "$case_dir")"
          fi
          expect_code 0 "$replay_rc" "$backend/$change: replay failed"
          assert_present "$case_dir/state/task-x1.meta" "$backend/$change: metadata lost"
          assert_present "$case_dir/state/task-x1.status" "$backend/$change: status lost"
          assert_present "$case_dir/state/task-x1.inbox/001.msg" "$backend/$change: inbox lost"
          [ "$(backlog_row_state "$case_dir")" = in_flight ] \
            || fail "$backend/$change: backlog closed despite retained work"
          ;;
        *)
          expect_code 0 "$rc" "$backend/$change: authorized teardown should complete: $(cat "$case_dir/stderr")"
          assert_present "$case_dir/removal.log" "$backend/$change: removal missing"
          assert_absent "$case_dir/state/task-x1.meta" "$backend/$change: cleanup incomplete"
          ;;
      esac
      ) || failed=$((failed + 1))
    done
  done
  [ "$failed" -eq 0 ] || fail "$failed post-reap boundary cases failed"
  pass "post-reap proof retains late work and retry records on ordinary and Orca paths, preserving clean/force/scout behavior"
}

test_merge_chain_pipe_masked_refusal_does_not_clean_up() {
  local case_dir head rc merge_rc statuses
  case_dir=$(make_pushed_pr_case merge-chain-pipe)
  add_gh_pr_state "$case_dir" OPEN
  head=$(git -C "$case_dir/wt" rev-parse HEAD)

  set +e
  run_pr_merge "$case_dir" 2>&1 | tail -n 5 > "$case_dir/merge.out"
  statuses=("${PIPESTATUS[@]}")
  merge_rc=${statuses[0]}
  rc=${statuses[1]}
  set -e
  [ "$merge_rc" -ne 0 ] || fail "merge-chain-pipe: test setup: the merge was expected to be refused"
  expect_code 0 "$rc" "merge-chain-pipe: the pipe should mask the refused merge, as in the incidents"

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "merge-chain-pipe: cleanup after a masked merge refusal must refuse"
  assert_open_pr_cleanup_refused "$case_dir" merge-chain-pipe "$head"
  pass "a merge refusal masked by a pipe cannot be cleaned up as landed work"
}

test_merge_chain_semicolon_masked_refusal_does_not_clean_up() {
  local case_dir head rc
  case_dir=$(make_pushed_pr_case merge-chain-semicolon)
  add_gh_pr_state "$case_dir" OPEN
  head=$(git -C "$case_dir/wt" rev-parse HEAD)

  set +e
  { run_pr_merge "$case_dir" > "$case_dir/merge.out" 2>&1 ; run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" ; }
  rc=$?
  set -e
  expect_code 1 "$rc" "merge-chain-semicolon: the ';' chain must end in a refused cleanup"
  assert_open_pr_cleanup_refused "$case_dir" merge-chain-semicolon "$head"
  pass "a merge refusal followed by ';' cleanup cannot be cleaned up as landed work"
}

test_closed_unmerged_pr_refuses_and_force_discards() {
  local case_dir head rc
  case_dir=$(make_pushed_pr_case merge-chain-closed)
  add_gh_pr_state "$case_dir" CLOSED
  head=$(git -C "$case_dir/wt" rev-parse HEAD)
  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "merge-chain-closed: a closed-unmerged PR must refuse"
  grep -F 'forge state: CLOSED' "$case_dir/stderr" >/dev/null \
    || fail "merge-chain-closed: refusal did not report the forge state: $(cat "$case_dir/stderr")"
  assert_open_pr_cleanup_refused "$case_dir" merge-chain-closed "$head"

  set +e
  run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 0 "$rc" "merge-chain-closed: explicit discard authority must still clean up: $(cat "$case_dir/stderr")"
  assert_absent "$case_dir/state/task-x1.meta" "merge-chain-closed: --force left the task record"
  pass "a closed-unmerged recorded PR refuses cleanup, and --force still discards"
}

test_unreadable_forge_or_retry_without_worktree_is_not_refused() {
  local case_dir rc
  # No gh answer: the guard cannot read the forge and leaves the call to the
  # landed-work proof, which accepts the pushed branch.
  case_dir=$(make_pushed_pr_case merge-chain-unreadable)
  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 0 "$rc" "merge-chain-unreadable: an unreadable forge must keep the content-landed behaviour: $(cat "$case_dir/stderr")"
  assert_absent "$case_dir/state/task-x1.meta" "merge-chain-unreadable: cleanup left the task record"

  # A retry after an earlier attempt removed the worktree and the merge marker
  # must not be refused, even though the forge still reads the PR as open.
  case_dir=$(make_pushed_pr_case merge-chain-retry)
  add_gh_pr_state "$case_dir" OPEN
  git -C "$case_dir/project" worktree remove --force "$case_dir/wt"
  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  if grep -F "is not verified merged" "$case_dir/stderr" >/dev/null; then
    fail "merge-chain-retry: a retry without its worktree was refused by the merge-chain guard: $(cat "$case_dir/stderr")"
  fi
  pass "an unreadable forge or a retry without its worktree is not refused by the merge-chain guard"
}

test_verified_merge_allows_cleanup_of_pushed_pr_task() {
  local case_dir rc head
  # A confirmed merge recorded by this home needs no forge read.
  case_dir=$(make_pushed_pr_case merge-chain-marker)
  mark_merge_confirmed "$case_dir" "$MERGE_CHAIN_PR"
  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 0 "$rc" "merge-chain-marker: a confirmed merge should clean up: $(cat "$case_dir/stderr")"
  [ "$(backlog_row_state "$case_dir")" = "done" ] \
    || fail "merge-chain-marker: cleanup did not close the task"

  # A confirmed merge of a different PR is no proof for this one.
  case_dir=$(make_pushed_pr_case merge-chain-other-marker)
  add_gh_pr_state "$case_dir" OPEN
  mark_merge_confirmed "$case_dir" https://github.com/example/repo/pull/8
  head=$(git -C "$case_dir/wt" rev-parse HEAD)
  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "merge-chain-other-marker: another PR's merge must not count"
  assert_open_pr_cleanup_refused "$case_dir" merge-chain-other-marker "$head"

  # The captain merged on the forge and the merge poll has not seen it yet.
  case_dir=$(make_pushed_pr_case merge-chain-forge-merged)
  add_gh_pr_state "$case_dir" MERGED
  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 0 "$rc" "merge-chain-forge-merged: a forge-merged PR should clean up: $(cat "$case_dir/stderr")"
  assert_absent "$case_dir/state/task-x1.meta" "merge-chain-forge-merged: cleanup left the task record"
  pass "a recorded PR confirmed merged by this home or by the forge still cleans up"
}

test_teardown_removes_opencode_busy_plugin_on_pool_return
test_merge_chain_pipe_masked_refusal_does_not_clean_up
test_merge_chain_semicolon_masked_refusal_does_not_clean_up
test_closed_unmerged_pr_refuses_and_force_discards
test_unreadable_forge_or_retry_without_worktree_is_not_refused
test_verified_merge_allows_cleanup_of_pushed_pr_task
test_work_written_at_reap_boundary_is_preserved
test_status_archive_opt_in
test_record_hygiene_archive_survives_status_archive_prune
test_record_export_config_absent_never_reads_the_exporter
test_record_export_unopted_symlinked_config_does_not_block_teardown
test_record_export_archives_before_teardown_or_preserves_sources_on_failure
test_record_export_captures_forced_secondmate_sub_state
test_record_export_waits_for_endpoint_quiescence_before_archiving
test_status_archive_nested_secondmate_children
test_status_archive_missing_status_noop
test_status_archive_reuse_and_retention
test_status_archive_unsafe_paths_refuse
test_status_archive_failed_publish_preserves_presentation
test_status_archive_cursor_failure_retries_without_duplicate
test_status_archive_publish_and_cold_log_stay_inert
test_status_archive_pruning_failure_warns_and_completes
test_missing_startup_source_refuses_before_cleanup
test_unreadable_startup_source_refuses_before_cleanup
test_missing_adapter_sibling_refuses_before_cleanup
test_forced_child_missing_adapter_sibling_refuses_before_cleanup
test_forced_secondmate_own_missing_adapter_sibling_refuses_before_child_cleanup
test_retained_sources_still_reach_the_ordinary_refusal
test_teardown_missing_busy_sidecar_completes
test_teardown_retires_polytoken_wiring_on_pool_return
test_teardown_preserves_tracked_polytoken_layer
test_teardown_preserves_ignored_project_polytoken_layer
test_teardown_leaves_polytoken_layer_for_other_harnesses
test_herdr_teardown_clears_escalation_marker
test_herdr_flat_teardown_refuses_orphaning_records_then_retry_completes
test_herdr_flat_teardown_refuses_records_on_unparseable_presence
test_herdr_flat_teardown_preflight_refuses_before_changes
test_herdr_teardown_presentation_lock_namespace_is_per_account
test_forced_secondmate_herdr_child_preflight_refuses_before_changes
test_forced_secondmate_teardown_holds_descendant_lifecycle_locks
test_forced_secondmate_herdr_child_retains_records_when_close_unconfirmed
test_forced_teardown_retains_nested_secondmate_home_when_grandchild_close_unconfirmed
test_herdr_projection_teardown_retires_journal_only_after_confirmed_close
test_herdr_projection_teardown_retains_journal_when_close_unconfirmed
test_herdr_projection_teardown_surfaces_restore_failure_without_blocking_cleanup
test_herdr_projection_teardown_closes_pane_before_returning_its_copy
test_herdr_projection_teardown_refused_close_preserves_task_and_copy
test_teardown_retires_task_watcher_markers_and_orphan_journal
test_teardown_retains_journal_bound_to_another_pane
test_teardown_retires_v1_journal_when_projected_workspace_gone
test_teardown_retains_v1_journal_when_projected_workspace_present
test_teardown_retains_v1_journal_when_workspace_query_ambiguous
