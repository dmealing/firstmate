#!/usr/bin/env bash
# Behavior tests for bin/fm-weekly-choices.sh, the weekly list of what was
# decided without the captain. Test 25 of the plan "documents before work".
set -u

# shellcheck source=tests/lib.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v jq >/dev/null 2>&1 || { printf 'ok - skipped (jq is not installed; the weekly list needs it)\n'; exit 0; }
TMP_ROOT=$(fm_test_tmproot fm-weekly-choices)

# Two homes, and a stand-in work-axi that gives <case>/week.json.
make_case() {  # <name>
  CASE="$TMP_ROOT/$1"
  mkdir -p "$CASE/main/data" "$CASE/estate/data" "$CASE/qd" "$(fm_fakebin "$CASE")"
  printf '{"fleetHomes": ["Main=%s/main", "Estate=%s/estate"]}\n' "$CASE" "$CASE" > "$CASE/qd/config.json"
  printf '#!/usr/bin/env bash\n[ "$*" = "week --since 2026-12-25 --json" ] && cat "%s/week.json"\n' "$CASE" > "$CASE/fakebin/work-axi"
  chmod +x "$CASE/fakebin/work-axi"
  printf '{"fix_groups":[],"not_needed":[]}\n' > "$CASE/week.json"
}

run_week() {
  RC=0
  OUT=$(FM_HOME="$CASE/main" QUARTERDECK_HOME="$CASE/qd" PATH="$CASE/fakebin:$PATH" \
    "$ROOT/bin/fm-weekly-choices.sh" --since 2026-12-25 2>&1) || RC=$?
}

# 25. Both choices of our own, the group of 9 hours, and five of the seven lines.
test_week_lists_each_part() {
  make_case full
  cat > "$CASE/main/data/decisions.md" <<'MD'
| Date | Decision | Decided by | Basis | Record |
|---|---|---|---|---|
| 2026-12-30 | Keep the blue \| grey line | main | cheap to undo | x.md |
| 2026-12-30 | Build the whole thing | captain | "Yes" | y.md |
| 2026-12-20 | An older choice | main | long ago | z.md |
MD
  printf -- '| 2026-12-29 | Keep the old name | estate | nobody sees it | w.md |\n- 2026-12-29 (5:07 PM): a line of a log\n- 2026-12-20 an older line\n' \
    > "$CASE/estate/data/decisions.md"
  jq -n '{fix_groups: [{ref: "FM-5", name: "Fix right away", tasks: 3, hours: 9}],
    not_needed: [range(7) | {ref: "FM-\(20 + .)", name: "Feature", document: "Security review", reason: "reads no input"}]}' \
    > "$CASE/week.json"
  run_week
  expect_code 0 "$RC" "a full week"
  assert_contains "$OUT" '- 2026-12-30, main (this home): Keep the blue | grey line. Why: cheap to undo' "the table choice is missing"
  assert_contains "$OUT" '- 2026-12-29, estate (Estate): Keep the old name. Why: nobody sees it' "the other home's choice is missing"
  assert_contains "$OUT" '- FM-5 Fix right away: 9 hours in 3 fixes' "the group of fixes is missing"
  assert_equals 5 "$(grep -c 'Security review: reads no input' <<<"$OUT")" "five lines are picked"
  assert_equals 5 "$(grep 'Security review' <<<"$OUT" | sort -u | wc -l | tr -d ' ')" "no line is picked twice"
  assert_contains "$OUT" '5 of 7 picked by chance' "the list does not say how many there were"
  assert_not_contains "$OUT" 'Build the whole thing' "a captain's own decision is listed"
  assert_contains "$OUT" "- Estate: 1 more line is not in the table and may hold choices, see $CASE/estate/data/decisions.md" "the line in another form is lost"
  assert_not_contains "$OUT" 'An older choice' "a choice from before the week is listed"
  pass "a week lists the choices of every home, the group of fixes and five lines"
}

test_empty_week_says_none() {
  make_case empty
  run_week
  expect_code 0 "$RC" "an empty week"
  assert_equals 3 "$(grep -cx none <<<"$OUT")" "each of the three parts says none"
  pass "an empty week says none in each part"
}

# A Plan that cannot be read is not a quiet week.
test_unread_plan_is_said() {
  make_case unread
  printf '| 2026-12-30 | Keep it | main | cheap | x.md |\n' > "$CASE/main/data/decisions.md"
  printf 'busy\n' > "$CASE/week.json"
  run_week
  expect_code 1 "$RC" "a Plan that cannot be read"
  assert_contains "$OUT" 'Keep it' "the choices are missing"
  assert_contains "$OUT" 'The Plan could not be read, so these two parts are missing.' "the missing parts are not named"
  assert_not_contains "$OUT" none "a missing part says none"
  pass "a Plan that cannot be read is named, and the choices are still listed"
}

test_week_lists_each_part
test_empty_week_says_none
test_unread_plan_is_said
