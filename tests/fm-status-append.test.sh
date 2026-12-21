#!/usr/bin/env bash
# Behavior tests for bin/fm-status-append.sh, the worker's one-command status
# append.
#
# The helper replaces the brief's raw `echo "{state} [at=<epoch>]: {note}"`
# append: it stamps the current [at=<epoch>], applies the written status-line
# cap (fm_status_cap_note_var in bin/fm-line-cap-lib.sh) with the full text of
# a cut line kept in a ref= detail file, and keeps the structured fields - the
# state, the [key=] and [wait=] head tags, the stamp, and the trailing `until`
# and `pr=` fields - outside the cut.
#
# Two surfaces are exercised through their executable interfaces:
#
#   * the appended line itself, read back through the real public readers of
#     bin/fm-classify-lib.sh (status_line_at_epoch, status_line_verb,
#     status_is_job_wait, status_paused_until, status_open_decisions), so a
#     helper-written line reads exactly like the raw worker line it replaces;
#
#   * the refusal paths: a malformed structured field, a missing note, a
#     missing status directory, and a failed append each report and exit
#     nonzero without leaving a half-written line.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

APPEND="$ROOT/bin/fm-status-append.sh"
TMP_ROOT=$(fm_test_tmproot fm-status-append)

# Run one public reader from the real classifier library against its arguments.
run_reader() {  # <reader-fn> <arg...>
  bash -c '. "$1"; shift; "$@"' _ "$ROOT/bin/fm-classify-lib.sh" "$@"
}

# Assert a plain appended line: the worker shape with a plain-digit stamp the
# helper wrote between the recorded window bounds, and a quiet stdout.
assert_plain_line() {  # <file> <state> <note> <before-epoch> <after-epoch> <msg>
  local file=$1 state=$2 note=$3 before=$4 after=$5 msg=$6 line rest epoch verb
  line=$(cat "$file")
  case "$line" in
    "$state [at="*"]: $note") ;;
    *) fail "$msg: unexpected status line: $line" ;;
  esac
  rest=${line#"$state [at="}
  epoch=${rest%%]*}
  case "$epoch" in
    ''|*[!0-9]*) fail "$msg: the stamp is not plain digits: $line" ;;
  esac
  { [ "$epoch" -ge "$before" ] && [ "$epoch" -le "$after" ]; } \
    || fail "$msg: the stamp $epoch is outside the recorded window"
  verb=$(run_reader status_line_verb "$line")
  [ "$verb" = "$state" ] || fail "$msg: the reader parsed the verb as '$verb'"
}

test_plain_line_replaces_the_raw_echo_and_reads_back() {
  local home dir file before after out rc=0
  home="$TMP_ROOT/plain"
  mkdir -p "$home/state"
  file="$home/state/t1.status"
  before=$(date +%s)
  out=$(env -i PATH="$PATH" HOME="$home" "$APPEND" "$file" working "setup done" 2>&1) || rc=$?
  after=$(date +%s)
  [ "$rc" = 0 ] || fail "the append failed in a bare shell: $out"
  [ -z "$out" ] || fail "the append was not quiet: $out"
  assert_plain_line "$file" working "setup done" "$before" "$after" "the plain line"
  [ "$(cat "$file" | wc -l | tr -d ' ')" = 1 ] || fail "the append wrote more than one line"
  # No detail directory is created for a line that fits.
  [ ! -e "$home/data/status-refs" ] || fail "a fitting line still created a detail directory"
  # A note that begins with a dash-like word follows a bare --.
  local dashfile="$home/state/t1b.status"
  "$APPEND" "$dashfile" note -- "--looks-like-a-flag prose" || fail "the -- separator append failed"
  assert_plain_line "$dashfile" note "--looks-like-a-flag prose" "$before" "$after" "the -- separator line"
  pass "fm-status-append: a plain line keeps the raw worker shape, stamps its own time, stays quiet, and reads back through the real verb parser"
}

test_keyed_decision_opens_and_closes_through_the_fold() {
  local home file open
  home="$TMP_ROOT/keyed"
  mkdir -p "$home/state"
  file="$home/state/t2.status"
  "$APPEND" "$file" needs-decision --key api-shape "pick a design" || fail "the keyed append failed"
  open=$(run_reader status_open_decisions "$file")
  [ "$open" = $'api-shape\tneeds-decision\tpick a design' ] \
    || fail "the keyed decision did not open through the fold: '$open'"
  "$APPEND" "$file" resolved --key api-shape "answered: use REST" || fail "the resolved append failed"
  open=$(run_reader status_open_decisions "$file")
  [ -z "$open" ] || fail "the keyed decision did not close through the fold: '$open'"
  pass "fm-status-append: a --key line opens and closes the decision through the real fold readers"
}

test_job_wait_and_until_survive_the_declared_wait_readers() {
  local home file until expected
  home="$TMP_ROOT/wait"
  mkdir -p "$home/state"
  file="$home/state/t3.status"
  "$APPEND" "$file" paused --wait job --until 2026-01-02T03:04Z "waiting on CI checks" || fail "the paused append failed"
  local line
  line=$(cat "$file")
  case "$line" in
    "paused [at="*"]: waiting on CI checks until 2026-01-02T03:04Z") ;;
    *) fail "the paused line lost its shape: $line" ;;
  esac
  run_reader status_is_job_wait "$line" || fail "the reader did not see the [wait=job] tag"
  until=$(run_reader status_paused_until "$line") || fail "the reader found no declared until time"
  expected=$(run_reader fm_utc_iso_to_epoch 2026-01-02T03:04Z) || fail "the ISO fixture is unreadable"
  [ "$until" = "$expected" ] || fail "the until time read back as $until, expected $expected"
  pass "fm-status-append: --wait job and --until read back through the declared-wait readers"
}

test_pr_suffix_stays_whole_after_the_note() {
  local home file line
  home="$TMP_ROOT/pr"
  mkdir -p "$home/state"
  file="$home/state/t4.status"
  "$APPEND" "$file" "done" --pr https://github.com/acme/sample/pull/9 "checks green" || fail "the done append failed"
  line=$(cat "$file")
  case "$line" in
    "done [at="*"]: checks green pr=https://github.com/acme/sample/pull/9") ;;
    *) fail "the done line lost its PR suffix: $line" ;;
  esac
  pass "fm-status-append: --pr stays whole after the note as a structured trailing field"
}

test_long_note_is_cut_and_refs_its_full_line() {
  local home file line note refs first second i
  home="$TMP_ROOT/cut"
  mkdir -p "$home/state"
  file="$home/state/t5.status"
  note=$(printf 'x%.0s' $(seq 1 400))
  "$APPEND" "$file" note "$note" || fail "the long-note append failed"
  line=$(cat "$file")
  [ "${#line}" -le 300 ] || fail "the cut line is ${#line} characters, over the cap"
  case "$line" in
    "note [at="*" [truncated] ref="*) ;;
    *) fail "the cut line carries no truncation marker and ref=: $line" ;;
  esac
  refs=("$home"/data/status-refs/*.txt)
  [ -f "${refs[0]}" ] || fail "no detail file was written for the cut line"
  [ "${#refs[@]}" = 1 ] || fail "the detail directory holds ${#refs[@]} files, want one"
  first=$(cat "${refs[0]}")
  # The detail file keeps the full pre-stamp line: head, whole note, suffix.
  [ "$first" = "note: $note" ] || fail "the detail file does not hold the full line: $first"
  # A retried write of the same line names the same detail file, so retry
  # deduplication keeps working.
  "$APPEND" "$file" note "$note" || fail "the retry append failed"
  second=$(tail -n 1 "$file")
  [ "$second" = "$line" ] || fail "the retry wrote a different line: $second"
  i=$(find "$home/data/status-refs" -name '*.txt' | wc -l | tr -d ' ')
  [ "$i" = 1 ] || fail "the retry added a detail file ($i found), want the same one"
  pass "fm-status-append: a long note is cut under the cap, its full line kept in one digest-named detail file, and a retry names the same file"
}

test_structured_fields_survive_the_cut() {
  local home file line note
  home="$TMP_ROOT/fields"
  mkdir -p "$home/state"
  file="$home/state/t6.status"
  note=$(printf 'y%.0s' $(seq 1 400))
  "$APPEND" "$file" needs-decision --key nm-triage-stop --pr https://github.com/acme/sample/pull/1 \
    --until 2026-01-02T03:04:05Z "$note" || fail "the structured append failed"
  line=$(cat "$file")
  [ "${#line}" -le 300 ] || fail "the cut line is ${#line} characters, over the cap"
  case "$line" in
    "needs-decision [at="*" [key=nm-triage-stop]: "*" [truncated] ref="*" until 2026-01-02T03:04:05Z pr=https://github.com/acme/sample/pull/1") ;;
    *) fail "a structured field was cut or moved: $line" ;;
  esac
  run_reader status_line_at_epoch "$line" >/dev/null || fail "the cut line lost its stamp"
  pass "fm-status-append: the stamp, key tag, until, and pr= fields stay byte-exact while only the note is cut"
}

test_detail_dir_follows_the_status_path_layout() {
  local dir file refs
  dir="$TMP_ROOT/flat"
  mkdir -p "$dir"
  file="$dir/t7.status"
  "$APPEND" "$file" note "$(printf 'z%.0s' $(seq 1 400))" || fail "the cut append failed"
  refs=("$dir"/status-refs/*.txt)
  [ -f "${refs[0]}" ] \
    || fail "a status file outside the <home>/state/ layout keeps its detail files beside it"
  pass "fm-status-append: a status file outside the <home>/state/ layout keeps its detail files beside it"
}

test_malformed_inputs_refuse_without_writing() {
  local home file rc=0 out
  home="$TMP_ROOT/refuse"
  mkdir -p "$home/state"
  file="$home/state/t8.status"
  "$APPEND" "$file" working --wait jobs "note" 2>/dev/null && rc=0 || rc=$?
  [ "$rc" = 1 ] || fail "--wait jobs was accepted or failed wrongly (rc=$rc)"
  "$APPEND" "$file" working --until "2026-13-99T00:00Z" "note" 2>/dev/null && rc=0 || rc=$?
  [ "$rc" = 1 ] || fail "a malformed --until was accepted or failed wrongly (rc=$rc)"
  "$APPEND" "$file" working --key "bad key!" "note" 2>/dev/null && rc=0 || rc=$?
  [ "$rc" = 1 ] || fail "a malformed --key was accepted or failed wrongly (rc=$rc)"
  "$APPEND" "$file" working --pr "https://example.com/a b" "note" 2>/dev/null && rc=0 || rc=$?
  [ "$rc" = 1 ] || fail "a whitespace --pr was accepted or failed wrongly (rc=$rc)"
  "$APPEND" "$file" working --bogus "note" 2>/dev/null && rc=0 || rc=$?
  [ "$rc" = 1 ] || fail "an unknown option was accepted or failed wrongly (rc=$rc)"
  "$APPEND" "$file" working 2>/dev/null && rc=0 || rc=$?
  [ "$rc" = 2 ] || fail "a missing note was accepted or failed wrongly (rc=$rc)"
  "$APPEND" "$file" working "$(printf 'a\nb')" 2>/dev/null && rc=0 || rc=$?
  [ "$rc" = 1 ] || fail "a multiline note was accepted or failed wrongly (rc=$rc)"
  "$APPEND" "$home/nonexistent/missing.status" working "note" 2>/dev/null && rc=0 || rc=$?
  [ "$rc" = 1 ] || fail "a missing status directory was accepted or failed wrongly (rc=$rc)"
  "$APPEND" "$file" "work ing" "note" 2>/dev/null && rc=0 || rc=$?
  [ "$rc" = 1 ] || fail "a state with a space was accepted or failed wrongly (rc=$rc)"
  [ ! -e "$file" ] || fail "a refused append still created the status file"
  mkdir -p "$home/state/t8-dir.status"
  rc=0
  out=$("$APPEND" "$home/state/t8-dir.status" working "note" 2>&1) || rc=$?
  [ "$rc" = 1 ] || fail "an unwritable status target succeeded (rc=$rc)"
  case "$out" in
    *"cannot append"*) ;;
    *) fail "the failed append did not report why: $out" ;;
  esac
  pass "fm-status-append: every malformed input refuses loudly with no line written, and a failed append reports its cause"
}

test_plain_line_replaces_the_raw_echo_and_reads_back
test_keyed_decision_opens_and_closes_through_the_fold
test_job_wait_and_until_survive_the_declared_wait_readers
test_pr_suffix_stays_whole_after_the_note
test_long_note_is_cut_and_refs_its_full_line
test_structured_fields_survive_the_cut
test_detail_dir_follows_the_status_path_layout
test_malformed_inputs_refuse_without_writing