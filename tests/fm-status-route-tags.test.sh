#!/usr/bin/env bash
# Behavioral coverage for the [for=] and [class=] routing tags that firstmate's
# status writers add beside [at=]: the verb table, tags a writer already set,
# idempotent restamping, and that every status reader reads through them.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-classify-lib.sh"

REPORT="$ROOT/bin/fm-secondmate-report.sh"
TMP_ROOT=$(fm_test_tmproot fm-status-route-tags)
trap fm_test_cleanup EXIT

tags_of() {  # <stamped-line> -> "for=x class=y"
  local head=${1%%:*} f='' c=''
  [[ $head =~ \[for=([a-z]+)\] ]] && f=${BASH_REMATCH[1]}
  [[ $head =~ \[class=([a-z]+)\] ]] && c=${BASH_REMATCH[1]}
  printf 'for=%s class=%s' "$f" "$c"
}

test_verb_table() {
  local line want stamped
  while IFS='|' read -r line want; do
    stamped=$(status_stamp_line "$line") || fail "could not stamp '$line'"
    assert_equals "$want" "$(tags_of "$stamped")" "tags for '$line'"
  done <<'TABLE'
needs-decision [key=k]: merge?|for=firstmate class=question
blocked [key=b]: credential|for=firstmate class=question
done: PR ready|for=firstmate class=outcome
failed: broke|for=firstmate class=outcome
resolved [key=k]: answered|for=none class=receipt
captain-held [key=k]: parked|for=none class=receipt
working: started|for=none class=progress
paused [wait=job]: tests|for=none class=progress
TABLE
  pass "the stamper tags each status verb with its audience and class"
}

test_writer_tags_win_and_restamp_is_stable() {
  local stamped
  stamped=$(status_stamp_line 'needs-decision [for=firstmate] [key=k]: which base?')
  assert_equals 'for=firstmate class=question' "$(tags_of "$stamped")" "a writer's own audience is kept"
  [ "$(grep -o '\[for=' <<< "$stamped" | wc -l)" -eq 1 ] || fail "audience tag was duplicated: $stamped"
  stamped=$(status_stamp_line 'done [class=progress]: interim')
  assert_equals 'for=firstmate class=progress' "$(tags_of "$stamped")" "a writer's own class is kept"
  assert_equals "$stamped" "$(status_stamp_line "$stamped")" "restamping changes nothing"
  assert_equals 'done [at=1700000000]: old' "$(status_stamp_line 'done [at=1700000000]: old')" \
    "an already-timed line is left alone"
  pass "tags a writer already set win, and restamping is stable"
}

test_readers_read_through_tags() {
  local stamped
  stamped=$(status_stamp_line 'needs-decision [key=api]: choose: A or B')
  assert_equals needs-decision "$(status_line_verb "$stamped")" "verb"
  assert_equals api "$(_fm_decision_key "$stamped")" "key"
  assert_equals 'choose: A or B' "$(status_line_note "$stamped")" "note"
  status_line_at_epoch "$stamped" >/dev/null || fail "time lost behind tags: $stamped"
  pass "status readers read verb, key, note, and time through the tags"
}

test_real_writer_tags_its_line() {
  local parent=$TMP_ROOT/parent mate=$TMP_ROOT/parent/mate line
  mkdir -p "$parent/state" "$mate/state"
  printf 'pinned\n' > "$mate/.fm-secondmate-home"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$parent" > "$mate/.fm-secondmate-parent"
  FM_HOME="$mate" "$REPORT" needs-decision 0123456789abcdef "pick a base" || fail "report helper failed"
  line=$(tail -1 "$parent/state/pinned.status")
  assert_equals 'for=firstmate class=question' "$(tags_of "$line")" "the report helper's line is tagged"
  assert_equals needs-decision "$(status_line_verb "$line")" "the report helper's verb survives"
  pass "a real firstmate status writer tags the line it appends"
}

fm_test_run test_verb_table
fm_test_run test_writer_tags_win_and_restamp_is_stable
fm_test_run test_readers_read_through_tags
fm_test_run test_real_writer_tags_its_line
