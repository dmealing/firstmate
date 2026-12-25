#!/usr/bin/env bash
# Behavioral coverage for bin/fm-validation-admit.sh: the load and available
# memory verdicts from faked host probes, unknown probes stepping aside,
# home-local settings in config/validation-admit, the bounded wait that
# re-judges after jittered sleeps and gives up deferred, the locked
# machine-wide start spacing, usage errors, and a real-host smoke.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

BASE_PATH=${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}
TMP_ROOT=$(fm_test_tmproot fm-validation-admit)
ADMIT="$ROOT/bin/fm-validation-admit.sh"

# make_probes <dir> <load1|file> <mem-free-pct> <cores> [<memsize-bytes>]: fake
# Darwin probes. An empty value makes that probe fail. A load1 naming an
# existing file reads one load per call from it (the last line repeats), so a
# wait can see load fall. The fake sleep records each requested duration and
# returns at once.
make_probes() {
  local fakebin memsize=${5:-}
  fakebin=$(fm_fakebin "$1")
  printf '#!/usr/bin/env bash\necho Darwin\n' > "$fakebin/uname"
  cat > "$fakebin/sysctl" <<SH
#!/usr/bin/env bash
case "\$2" in
  vm.loadavg)
    if [ -f "$2" ]; then
      n=\$(cat "$fakebin/load-calls" 2>/dev/null || echo 0); n=\$((n + 1)); echo "\$n" > "$fakebin/load-calls"
      v=\$(sed -n "\${n}p" "$2"); [ -n "\$v" ] || v=\$(tail -1 "$2")
      echo "{ \$v 1.00 1.00 }"
    elif [ -n "$2" ]; then echo "{ $2 1.00 1.00 }"; fi ;;
  kern.memorystatus_level) [ -n "$3" ] && echo "$3" ;;
  hw.memsize) [ -n "$memsize" ] && echo "$memsize" ;;
  hw.logicalcpu) [ -n "$4" ] && echo "$4" ;;
esac
SH
  printf '#!/usr/bin/env bash\nexit 1\n' > "$fakebin/getconf"
  # shellcheck disable=SC2016  # $1 belongs to the generated stub, not this shell
  printf '#!/usr/bin/env bash\necho "$1" >> "%s/slept"\n' "$fakebin" > "$fakebin/sleep"
  chmod +x "$fakebin"/*
  printf '%s\n' "$fakebin"
}

# make_linux_probes <dir> <load1> <cores> <mem-total-kb> <mem-free-kb> <mem-avail-kb>:
# fake Linux probes using FM_PROC_ROOT_OVERRIDE so /proc/meminfo MemAvailable vs
# MemFree is exercised directly. Empty values omit that line/file.
make_linux_probes() {
  local dir=$1 load=$2 cores=$3 total_kb=$4 free_kb=$5 avail_kb=$6 fakebin proc_dir
  fakebin=$(fm_fakebin "$dir/bin")
  proc_dir="$dir/proc"
  mkdir -p "$proc_dir"
  printf '#!/usr/bin/env bash\necho Linux\n' > "$fakebin/uname"
  if [ -n "$cores" ]; then
    printf '#!/usr/bin/env bash\necho "%s"\n' "$cores" > "$fakebin/getconf"
  else
    printf '#!/usr/bin/env bash\nexit 1\n' > "$fakebin/getconf"
  fi
  printf '#!/usr/bin/env bash\nexit 1\n' > "$fakebin/sysctl"
  # shellcheck disable=SC2016  # $1 belongs to the generated stub, not this shell
  printf '#!/usr/bin/env bash\necho "$1" >> "%s/slept"\n' "$fakebin" > "$fakebin/sleep"
  chmod +x "$fakebin"/*
  [ -z "$load" ] || printf '%s 1.00 1.00 1/100 1\n' "$load" > "$proc_dir/loadavg"
  if [ -n "$total_kb" ] || [ -n "$free_kb" ] || [ -n "$avail_kb" ]; then
    {
      [ -z "$total_kb" ] || printf 'MemTotal:       %s kB\n' "$total_kb"
      [ -z "$free_kb" ] || printf 'MemFree:        %s kB\n' "$free_kb"
      [ -z "$avail_kb" ] || printf 'MemAvailable:   %s kB\n' "$avail_kb"
    } > "$proc_dir/meminfo"
  fi
  printf '%s\n' "$fakebin"
}

make_home() {  # <name>
  local home="$TMP_ROOT/$1"
  mkdir -p "$home"
  printf '%s\n' "$home"
}

run_admit() {  # <home> <fakebin> [args...]
  local home=$1 fakebin=$2
  shift 2
  METAFORGE_DENYLIST="${FM_TEST_METAFORGE_DENYLIST:-}" PATH="$fakebin:$BASE_PATH" \
    FM_VALIDATION_START_FILE="${FM_VALIDATION_START_FILE:-$home/start-slot}" \
    FM_HOME="$home" FM_CONFIG_OVERRIDE="${FM_CONFIG_OVERRIDE:-$home/config}" "$ADMIT" "$@" 2>&1
}

test_load_verdicts() {
  local home fakebin out rc mem32=$((32 * 1073741824))
  home=$(make_home load)
  fakebin=$(make_probes "$TMP_ROOT/p-under" 19.99 50 8 "$mem32")
  out=$(run_admit "$home" "$fakebin"); rc=$?
  expect_code 0 "$rc" "load just under 2.5x cores"
  assert_equals 'validation-admit: admit reason=ok load1=19.99 cores=8 max_load1=20.00 avail_gb=16.00 min_avail_gb=8.00 waited_s=0' "$out" \
    "load just under 2.5x cores with ample memory must admit"
  fakebin=$(make_probes "$TMP_ROOT/p-exact" 20.00 50 8 "$mem32")
  out=$(run_admit "$home" "$fakebin"); rc=$?
  expect_code 0 "$rc" "load equal to 2.5x cores"
  assert_contains "$out" 'validation-admit: admit reason=ok load1=20.00 cores=8 max_load1=20.00' \
    "load equal to the limit is not over it and must admit"
  fakebin=$(make_probes "$TMP_ROOT/p-over" 20.01 50 8 "$mem32")
  out=$(run_admit "$home" "$fakebin"); rc=$?
  expect_code 75 "$rc" "load just over 2.5x cores"
  assert_contains "$out" 'validation-admit: defer reason=load load1=20.01 cores=8 max_load1=20.00 avail_gb=16.00 min_avail_gb=8.00' \
    "load just over 2.5x cores must defer with reason=load"
  [ ! -e "$fakebin/slept" ] || fail "a single judgement must not sleep"
  fakebin=$(make_probes "$TMP_ROOT/p-32-under" 80.00 50 32 "$mem32")
  out=$(run_admit "$home" "$fakebin"); rc=$?
  expect_code 0 "$rc" "load at 80 on 32 cores"
  assert_contains "$out" 'max_load1=80.00' "32 cores defaults to 80.00"
  fakebin=$(make_probes "$TMP_ROOT/p-32-over" 80.01 50 32 "$mem32")
  out=$(run_admit "$home" "$fakebin"); rc=$?
  expect_code 75 "$rc" "load over 80 on 32 cores"
  assert_contains "$out" 'validation-admit: defer reason=load load1=80.01 cores=32 max_load1=80.00' \
    "load over 80 on 32 cores must defer"
  pass "load over 2.5x logical cores defers; at or under it admits"
}

test_memory_verdicts() {
  local home fakebin out rc
  home=$(make_home memory)
  # MemFree is 1 GB (under 8 GB) while MemAvailable is 10 GB (over 8 GB): must admit.
  fakebin=$(make_linux_probes "$TMP_ROOT/p-mem-ok" 5.00 8 33554432 1048576 10485760)
  out=$(FM_PROC_ROOT_OVERRIDE="$TMP_ROOT/p-mem-ok/proc" run_admit "$home" "$fakebin"); rc=$?
  expect_code 0 "$rc" "MemAvailable over 8 GB even when MemFree is low"
  assert_equals 'validation-admit: admit reason=ok load1=5.00 cores=8 max_load1=20.00 avail_gb=10.00 min_avail_gb=8.00 waited_s=0' "$out" \
    "MemAvailable over 8 GB must admit even when MemFree is under 8 GB"
  # MemAvailable exactly 8 GB: not under, must admit.
  fakebin=$(make_linux_probes "$TMP_ROOT/p-mem-exact" 5.00 8 33554432 1048576 8388608)
  out=$(FM_PROC_ROOT_OVERRIDE="$TMP_ROOT/p-mem-exact/proc" run_admit "$home" "$fakebin"); rc=$?
  expect_code 0 "$rc" "MemAvailable equal to 8 GB"
  assert_contains "$out" 'validation-admit: admit reason=ok load1=5.00 cores=8 max_load1=20.00 avail_gb=8.00 min_avail_gb=8.00' \
    "MemAvailable equal to 8 GB must admit"
  # MemFree is 10 GB while MemAvailable is 7 GB (under 8 GB): must defer with reason=memory.
  fakebin=$(make_linux_probes "$TMP_ROOT/p-mem-low" 5.00 8 33554432 10485760 7340032)
  out=$(FM_PROC_ROOT_OVERRIDE="$TMP_ROOT/p-mem-low/proc" run_admit "$home" "$fakebin"); rc=$?
  expect_code 75 "$rc" "MemAvailable under 8 GB"
  assert_equals 'validation-admit: defer reason=memory load1=5.00 cores=8 max_load1=20.00 avail_gb=7.00 min_avail_gb=8.00 waited_s=0' "$out" \
    "MemAvailable under 8 GB must defer with reason=memory"
  # Both load over limit and MemAvailable under limit: reason=load,memory.
  fakebin=$(make_linux_probes "$TMP_ROOT/p-both" 25.00 8 33554432 10485760 7340032)
  out=$(FM_PROC_ROOT_OVERRIDE="$TMP_ROOT/p-both/proc" run_admit "$home" "$fakebin"); rc=$?
  expect_code 75 "$rc" "both load over and memory under"
  assert_contains "$out" 'validation-admit: defer reason=load,memory load1=25.00 cores=8 max_load1=20.00 avail_gb=7.00 min_avail_gb=8.00' \
    "both constraints must report reason=load,memory"
  pass "available memory under 8 GB defers with reason=memory; MemAvailable is judged, not MemFree"
}

test_unknown_probes_step_aside() {
  local home fakebin out rc
  home=$(make_home unknown)
  fakebin=$(make_probes "$TMP_ROOT/p-unknown" '' '' '' '')
  out=$(run_admit "$home" "$fakebin"); rc=$?
  expect_code 0 "$rc" "no Darwin probes"
  assert_equals 'validation-admit: admit reason=ok load1=unknown cores=unknown max_load1=unknown avail_gb=unknown min_avail_gb=8.00 waited_s=0' "$out" \
    "an unprobeable host must admit rather than strand a start"
  # Linux /proc missing loadavg and MemAvailable (only MemFree present): both unreadable, must admit.
  fakebin=$(make_linux_probes "$TMP_ROOT/p-linux-unknown" '' '' 33554432 1048576 '')
  out=$(FM_PROC_ROOT_OVERRIDE="$TMP_ROOT/p-linux-unknown/proc" run_admit "$home" "$fakebin"); rc=$?
  expect_code 0 "$rc" "unreadable Linux load and MemAvailable"
  assert_equals 'validation-admit: admit reason=ok load1=unknown cores=unknown max_load1=unknown avail_gb=unknown min_avail_gb=8.00 waited_s=0' "$out" \
    "missing loadavg and MemAvailable must admit"
  pass "unreadable load and memory probes are not judged, so an unprobeable host admits"
}

test_home_settings() {
  local home fakebin out rc
  home=$(make_home settings)
  mkdir -p "$home/config"
  cat > "$home/config/validation-admit" <<'CFG'
# override both limits for this home
max-load1=12.5
min-avail-gb=12
CFG
  # Load 12.50 with 16 GB available admits; 12.60 defers on load (even though 2.5*8=20).
  fakebin=$(make_linux_probes "$TMP_ROOT/p-cfg-load-ok" 12.50 8 33554432 1048576 16777216)
  out=$(FM_PROC_ROOT_OVERRIDE="$TMP_ROOT/p-cfg-load-ok/proc" run_admit "$home" "$fakebin"); rc=$?
  expect_code 0 "$rc" "load at configured max-load1"
  assert_equals 'validation-admit: admit reason=ok load1=12.50 cores=8 max_load1=12.50 avail_gb=16.00 min_avail_gb=12.00 waited_s=0' "$out" \
    "configured max-load1 and min-avail-gb must appear and admit at the boundary"
  fakebin=$(make_linux_probes "$TMP_ROOT/p-cfg-load-over" 12.60 8 33554432 1048576 16777216)
  out=$(FM_PROC_ROOT_OVERRIDE="$TMP_ROOT/p-cfg-load-over/proc" run_admit "$home" "$fakebin"); rc=$?
  expect_code 75 "$rc" "load over configured max-load1"
  assert_contains "$out" 'validation-admit: defer reason=load load1=12.60 cores=8 max_load1=12.50' \
    "load over configured max-load1 must defer"
  # Available 10 GB would pass default 8 GB, but defers under configured 12 GB.
  fakebin=$(make_linux_probes "$TMP_ROOT/p-cfg-mem-low" 5.00 8 33554432 1048576 10485760)
  out=$(FM_PROC_ROOT_OVERRIDE="$TMP_ROOT/p-cfg-mem-low/proc" run_admit "$home" "$fakebin"); rc=$?
  expect_code 75 "$rc" "memory under configured min-avail-gb"
  assert_contains "$out" 'validation-admit: defer reason=memory load1=5.00 cores=8 max_load1=12.50 avail_gb=10.00 min_avail_gb=12.00' \
    "memory under configured min-avail-gb must defer"
  # Explicit max-load1 still works even when core count is unreadable.
  fakebin=$(make_linux_probes "$TMP_ROOT/p-cfg-nocores" 13.00 '' 33554432 1048576 16777216)
  out=$(FM_PROC_ROOT_OVERRIDE="$TMP_ROOT/p-cfg-nocores/proc" run_admit "$home" "$fakebin"); rc=$?
  expect_code 75 "$rc" "explicit max-load1 with unknown cores"
  assert_contains "$out" 'validation-admit: defer reason=load load1=13.00 cores=unknown max_load1=12.50' \
    "explicit max-load1 must still judge load when cores is unknown"
  # Malformed values fall back to defaults and never error.
  cat > "$home/config/validation-admit" <<'CFG'
max-load1=bogus
min-avail-gb=-3
unknown-key=1
CFG
  fakebin=$(make_linux_probes "$TMP_ROOT/p-cfg-bad" 15.00 8 33554432 1048576 10485760)
  out=$(FM_PROC_ROOT_OVERRIDE="$TMP_ROOT/p-cfg-bad/proc" run_admit "$home" "$fakebin"); rc=$?
  expect_code 0 "$rc" "malformed config falls back to defaults"
  assert_equals 'validation-admit: admit reason=ok load1=15.00 cores=8 max_load1=20.00 avail_gb=10.00 min_avail_gb=8.00 waited_s=0' "$out" \
    "unusable setting values must keep defaults"
  pass "config/validation-admit overrides load and memory limits, and unusable values keep defaults"
}

test_wait_rejudges_until_admitted() {
  local home fakebin out rc loads="$TMP_ROOT/loads-falling" calls
  home=$(make_home wait)
  printf '%s\n' 22.00 21.50 15.00 > "$loads"
  fakebin=$(make_probes "$TMP_ROOT/p-wait" "$loads" 50 8)
  out=$(run_admit "$home" "$fakebin" --wait 600 --interval 10); rc=$?
  expect_code 0 "$rc" "load falls during the wait"
  assert_contains "$out" 'validation-admit: admit reason=ok load1=15.00 cores=8' "the wait must admit once load falls"
  calls=$(cat "$fakebin/load-calls")
  assert_equals 3 "$calls" "the wait must judge until the first admitting sample and then stop"
  # Spec, interval 10: an initial 0..5 s jitter nap (skipped when it draws 0),
  # then one 10..15 s nap per deferral; two deferrals precede the admission.
  awk '$1 < 0 || $1 > 15 || ($1 > 5 && $1 < 10) {bad=1} $1 >= 10 {long++} END {exit bad || long != 2 || NR > 3}' "$fakebin/slept" ||
    fail "naps must be at most one 0..interval/2 jitter and exactly two interval plus 0..interval/2: $(tr '\n' ' ' < "$fakebin/slept")"
  pass "--wait re-judges after jittered naps and admits as soon as load falls"
}

test_wait_gives_up_deferred() {
  local home fakebin out rc total
  home=$(make_home wait-out)
  fakebin=$(make_probes "$TMP_ROOT/p-wait-out" 25.00 50 8)
  out=$(run_admit "$home" "$fakebin" --wait 25 --interval 0); rc=$?
  expect_code 75 "$rc" "load never falls"
  assert_contains "$out" 'validation-admit: defer reason=load load1=25.00' "a wait that runs out must report the deferral"
  assert_contains "$out" 'waited_s=25' "the summed wait must stop exactly at the bound"
  total=$(awk '{s += $1} END {print s}' "$fakebin/slept")
  assert_equals 25 "$total" "the naps must sum to the bound and never exceed it"
  pass "--wait gives up deferred once its summed naps reach the bound, even at interval 0"
}

# admit_spaced <start-file> <home> <fakebin> <wait>: one admission with a 40 s
# start window and no jitter; prints the whole-second spacing nap it recorded
# (0 for none). Sub-second sleeps are the lock helper's contention polls.
admit_spaced() {
  local out rc nap
  rm -f "$3/slept"
  out=$(FM_VALIDATION_START_FILE="$1" FM_VALIDATION_START_SPACING=40 run_admit "$2" "$3" --wait "$4" --interval 0); rc=$?
  expect_code 0 "$rc" "spaced admission"
  nap=$(grep -m1 -x '[0-9][0-9]*' "$3/slept" 2>/dev/null)
  nap=${nap:-0}
  assert_contains "$out" "waited_s=$nap" "the spacing wait must count in waited_s"
  printf '%s\n' "$nap"
}

# in_window <got> <want> <what>: the clock may tick up to 2 s between runs.
in_window() {
  [ "$1" -le "$2" ] && [ "$1" -ge $(($2 - 2)) ] || fail "$3 must wait about $2 s, slept $1"
}

test_start_spacing() {
  local home fakebin start="$TMP_ROOT/start-slot" nap
  home=$(make_home spacing)
  fakebin=$(make_probes "$TMP_ROOT/p-spacing" 1.00 50 8)
  nap=$(admit_spaced "$start" "$home" "$fakebin" 600)
  assert_equals 0 "$nap" "the first admission must not wait"
  nap=$(admit_spaced "$start" "$home" "$fakebin" 600); in_window "$nap" 40 "the second admission"
  nap=$(admit_spaced "$start" "$home" "$fakebin" 600); in_window "$nap" 80 "the third admission"
  nap=$(admit_spaced "$start" "$home" "$fakebin" 600); in_window "$nap" 120 "the fourth admission"
  nap=$(admit_spaced "$start" "$home" "$fakebin" 130)
  assert_equals 130 "$nap" "a reservation past the remaining wait must clamp to the wait, never reset"
  nap=$(admit_spaced "$start" "$home" "$fakebin" 10)
  assert_equals 0 "$nap" "a record past a shorter wait must not block that run"
  [ ! -e "$start.lock" ] || fail "the start lock must be released after each reservation"
  pass "--wait spaces back-to-back admissions one window apart, chained and bounded by --wait"
}

test_start_spacing_skips_a_held_lock() {
  local home fakebin start="$TMP_ROOT/start-locked" holder nap
  home=$(make_home spacing-locked)
  fakebin=$(make_probes "$TMP_ROOT/p-spacing-locked" 1.00 50 8)
  printf '%s\n' $(( $(date +%s) + 30 )) > "$start"
  sleep 600 & holder=$!
  mkdir "$start.lock"
  printf '%s\n' "$holder" > "$start.lock/pid"
  nap=$(admit_spaced "$start" "$home" "$fakebin" 600)
  kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null
  assert_equals 0 "$nap" "a start lock held past its wait must skip spacing, not read the record unlocked"
  pass "a start lock that cannot be taken skips spacing and admits"
}

test_start_spacing_never_blocks_on_an_unreadable_record() {
  local home fakebin out rc start="$TMP_ROOT/start-bad" future
  home=$(make_home spacing-bad)
  fakebin=$(make_probes "$TMP_ROOT/p-spacing-bad" 1.00 50 8)
  mkdir -p "$start"
  out=$(FM_VALIDATION_START_FILE="$start" FM_VALIDATION_START_SPACING=40 run_admit "$home" "$fakebin" --wait 600 --interval 0); rc=$?
  expect_code 0 "$rc" "start record is a directory"
  [ ! -e "$fakebin/slept" ] || fail "an unreadable start record must not wait"
  start="$TMP_ROOT/start-garbage"
  printf 'not a time\n' > "$start"
  out=$(FM_VALIDATION_START_FILE="$start" FM_VALIDATION_START_SPACING=40 run_admit "$home" "$fakebin" --wait 600 --interval 0); rc=$?
  expect_code 0 "$rc" "start record is garbage"
  [ ! -e "$fakebin/slept" ] || fail "a malformed start record must not wait"
  future=$(( $(date +%s) + 100000 ))
  printf '%s\n' "$future" > "$start"
  out=$(FM_VALIDATION_START_FILE="$start" FM_VALIDATION_START_SPACING=40 run_admit "$home" "$fakebin" --wait 600 --interval 0); rc=$?
  expect_code 0 "$rc" "start record is far in the future"
  [ ! -e "$fakebin/slept" ] || fail "a future-dated start record must not wait"
  assert_contains "$out" 'validation-admit: admit' "an unusable start record must admit"
  pass "a missing, unreadable, malformed, or future-dated start record never blocks a run"
}

test_usage_errors() {
  local fakebin arg rc
  fakebin=$(make_probes "$TMP_ROOT/p-usage" 1.00 50 8)
  for arg in '--wait' '--wait x' '--interval -1' '--bogus'; do
    # shellcheck disable=SC2086
    run_admit "$TMP_ROOT/usage-home" "$fakebin" $arg >/dev/null; rc=$?
    expect_code 2 "$rc" "usage: $arg"
  done
  run_admit "$TMP_ROOT/usage-home" "$fakebin" --help | grep -q 'validation-admit' || fail "--help must print the header"
  pass "bad flags are usage errors and --help prints the contract"
}

test_real_host_smoke() {
  local out rc
  out=$(METAFORGE_DENYLIST='' FM_HOME="$TMP_ROOT/real-home" FM_CONFIG_OVERRIDE="$TMP_ROOT/real-home/config" "$ADMIT"); rc=$?
  case "$rc" in 0|75) ;; *) fail "the real host must admit or defer, got exit $rc: $out" ;; esac
  printf '%s\n' "$out" | grep -Eq '^validation-admit: (admit|defer) reason=[a-z,]+ load1=([0-9.]+|unknown) cores=([0-9]+|unknown) max_load1=([0-9.]+|unknown) avail_gb=([0-9.]+|unknown) min_avail_gb=[0-9.]+ waited_s=[0-9]+$' ||
    fail "the real host report must be well formed: $out"
  pass "real host probes produce a well-formed verdict"
}

test_private_names_refusal() {
  local home fakebin repo="$TMP_ROOT/pn-repo" list="$TMP_ROOT/pn-list.txt" out rc
  home=$(make_home private-names)
  fakebin=$(make_probes "$TMP_ROOT/p-pn" 1.00 50 8)
  mkdir -p "$repo" "$home/config"
  git -C "$repo" init -q -b main
  git -C "$repo" config user.email test@example.test
  git -C "$repo" config user.name Test
  printf 'clean\n' > "$repo/a.txt"
  git -C "$repo" add a.txt && git -C "$repo" commit -qm init
  git -C "$repo" update-ref refs/remotes/origin/main HEAD
  git -C "$repo" checkout -qb fm/work
  printf 'zircon-vault\n' > "$list"
  printf '%s\n' "$list" > "$home/config/private-names-list"

  # Clean branch admits normally.
  printf 'safe\n' >> "$repo/a.txt"
  git -C "$repo" add a.txt && git -C "$repo" commit -qm safe
  out=$(run_admit "$home" "$fakebin" --repo "$repo"); rc=$?
  expect_code 0 "$rc" "clean branch with list configured must admit"

  # Added private name refuses with exit 1, prints file:line only, never prints the name, never sleeps.
  printf 'contains ZIRCON-VAULT here\n' >> "$repo/a.txt"
  git -C "$repo" add a.txt && git -C "$repo" commit -qm add-hit
  out=$(run_admit "$home" "$fakebin" --wait 60 --repo "$repo"); rc=$?
  expect_code 1 "$rc" "branch with private name must refuse"
  assert_contains "$out" 'validation-admit: refuse reason=private-names' "must print refusal verdict"
  assert_contains "$out" 'a.txt:3' "must print file:line"
  assert_not_contains "$out" 'ZIRCON-VAULT' "must never print the private name"
  [ ! -e "$fakebin/slept" ] || fail "private-names refusal must stop before waiting"

  # Configured list unreadable -> refuse.
  printf '%s\n' "$TMP_ROOT/missing-list.txt" > "$home/config/private-names-list"
  out=$(run_admit "$home" "$fakebin" --repo "$repo"); rc=$?
  expect_code 1 "$rc" "unreadable list must refuse"
  assert_contains "$out" 'validation-admit: refuse reason=private-names' "unreadable list prints refusal verdict"
  pass "fm-validation-admit refuses private-names matches and unreadable lists before waiting"
}

test_load_verdicts
test_memory_verdicts
test_unknown_probes_step_aside
test_home_settings
test_wait_rejudges_until_admitted
test_wait_gives_up_deferred
test_start_spacing
test_start_spacing_skips_a_held_lock
test_start_spacing_never_blocks_on_an_unreadable_record
test_usage_errors
test_real_host_smoke
test_private_names_refusal

echo '# all fm-validation-admit tests passed'
