#!/usr/bin/env bash
# fm-notes-audit.sh: the report-only notes audit runs every second Sunday, only
# on a local pi model whose server answers, with read-only tools, and writes
# nothing but its dated report.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

AUDIT="$ROOT/bin/fm-notes-audit.sh"
TMP_ROOT=$(fm_test_tmproot fm-notes-audit)
mkdir -p "$TMP_ROOT"

# Anchor 2026-01-04 is a Sunday: 2026-12-13 is 49 weeks on (off week) and
# 2026-12-20 is 50 weeks on (due).
DUE_SUNDAY=2026-12-20
OFF_SUNDAY=2026-12-13
MONDAY=2026-12-21

# A fresh home, a pi agent directory, and a fakebin holding pi and curl mocks.
# pi records its arguments and prints a report; curl prints the HTTP code in
# <case>/curl-code. Echoes the case directory.
make_case() {
  local name=$1 c
  c="$TMP_ROOT/$name"
  mkdir -p "$c/fmhome/data" "$c/fmhome/config" "$c/pi-agent" "$c/fakebin" "$c/claude"
  printf '%s\n' '- learned fact one' > "$c/fmhome/data/learnings.md"
  printf '%s\n' '- captain prefers short replies' > "$c/fmhome/data/captain.md"
  cat > "$c/pi-agent/models.json" <<'JSON'
{
  "providers": {
    "local": { "baseUrl": "http://127.0.0.1:8080/v1", "api": "openai-completions", "models": [{ "id": "qwen" }] },
    "lanbox": { "baseUrl": "http://gpubox:8080/v1", "api": "openai-completions", "models": [{ "id": "qwen" }] },
    "remote": { "baseUrl": "https://api.example.com/v1", "api": "openai-completions", "models": [{ "id": "big" }] },
    "split": { "baseUrl": "https://api.example.com/v1", "models": [{ "id": "near", "baseUrl": "http://192.168.1.5:9000/v1" }] },
    "bare": { "api": "openai-completions", "models": [{ "id": "x" }] }
  }
}
JSON
  printf '%s\n' '{"harness": "pi", "model": "local/qwen"}' > "$c/fmhome/config/notes-audit.json"
  printf '200' > "$c/curl-code"
  cat > "$c/fakebin/curl" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$c/curl.log"
cat "$c/curl-code"
SH
  cat > "$c/fakebin/pi" <<SH
#!/usr/bin/env bash
for a in "\$@"; do printf '%s\n' "\$a"; done > "$c/pi.args"
cat > "$c/pi.stdin"
[ ! -e "$c/pi-fail" ] || exit 7
printf '%s\n' '# Notes audit' '' 'Summary: 0 duplicate, 0 contradiction, 0 likely stale, 0 demotion.' '' 'No flags.'
SH
  chmod +x "$c/fakebin/curl" "$c/fakebin/pi"
  printf '%s\n' "$c"
}

arg_after() {  # <args-file> <flag>: the argument recorded right after <flag>
  awk -v f="$2" 'prev == f { print; exit } { prev = $0 }' "$1"
}

run_audit() {  # <case> <args...>: stdout and stderr together
  local c=$1
  shift
  env FM_HOME="$c/fmhome" PI_CODING_AGENT_DIR="$c/pi-agent" CLAUDE_CONFIG_DIR="$c/claude" \
    PATH="$c/fakebin:$PATH" "$AUDIT" "$@" 2>&1
}

test_due_only_on_every_second_sunday_and_once_per_day() {
  local c out rc
  c=$(make_case due)
  rc=0; out=$(run_audit "$c" due --date "$DUE_SUNDAY") || rc=$?
  expect_code 0 "$rc" "the on-week Sunday must be due: $out"
  rc=0; out=$(run_audit "$c" due --date "$OFF_SUNDAY") || rc=$?
  expect_code 1 "$rc" "the off-week Sunday must not be due: $out"
  assert_contains "$out" "off-week" "the off-week refusal must say why"
  rc=0; out=$(run_audit "$c" due --date "$MONDAY") || rc=$?
  expect_code 1 "$rc" "a Monday must not be due: $out"
  mkdir -p "$c/fmhome/data/notes-audit"
  : > "$c/fmhome/data/notes-audit/$DUE_SUNDAY.md"
  rc=0; out=$(run_audit "$c" due --date "$DUE_SUNDAY") || rc=$?
  expect_code 1 "$rc" "a Sunday whose report exists must not be due again: $out"
  printf '%s\n' '{"harness": "pi", "model": "local/qwen", "anchor": "2026-12-13"}' > "$c/fmhome/config/notes-audit.json"
  rm -f "$c/fmhome/data/notes-audit/$DUE_SUNDAY.md"
  rc=0; out=$(run_audit "$c" due --date "$OFF_SUNDAY") || rc=$?
  expect_code 0 "$rc" "a configured anchor must move the fortnight: $out"
  printf '%s\n' '{"harness": "pi", "model": "local/qwen", "anchor": "2026-12-14"}' > "$c/fmhome/config/notes-audit.json"
  rc=0; out=$(run_audit "$c" due --date "$OFF_SUNDAY") || rc=$?
  expect_code 2 "$rc" "an anchor that is not a Sunday is a configuration error: $out"
  pass "the audit is due on every second Sunday from the anchor, once per day"
}

test_check_refuses_without_a_reachable_local_model() {
  local c out rc
  c=$(make_case check)
  rc=0; out=$(run_audit "$c" check) || rc=$?
  expect_code 0 "$rc" "a local provider whose server answers must pass: $out"
  assert_contains "$out" "local/qwen at http://127.0.0.1:8080/v1" "check must name the model and server"
  grep -Fx -- '-sS -o /dev/null -w %{http_code} --max-time 5 http://127.0.0.1:8080/v1/models' "$c/curl.log" >/dev/null \
    || fail "check did not probe the provider's /models endpoint: $(cat "$c/curl.log")"

  printf '000' > "$c/curl-code"
  rc=0; out=$(run_audit "$c" check) || rc=$?
  expect_code 3 "$rc" "an unreachable local server must refuse: $out"
  assert_contains "$out" "is unreachable" "the refusal must say the server is unreachable"
  printf '200' > "$c/curl-code"

  rm -f "$c/fmhome/config/notes-audit.json"
  rc=0; out=$(run_audit "$c" check) || rc=$?
  expect_code 3 "$rc" "no profile must refuse: $out"
  assert_contains "$out" "no local-model profile" "the refusal must name the missing profile"

  for profile in '{"harness": "claude", "model": "local/qwen"}' '{"model": "qwen"}' \
      '{"model": "remote/big"}' '{"model": "bare/x"}' '{"model": "anthropic/claude"}' '{"model": "lanbox/qwen"}'; do
    printf '%s\n' "$profile" > "$c/fmhome/config/notes-audit.json"
    rc=0; out=$(run_audit "$c" check) || rc=$?
    expect_code 3 "$rc" "profile $profile must refuse: $out"
    assert_contains "$out" "REFUSED: notes audit:" "profile $profile must refuse with a clear message"
  done

  printf '%s\n' '{"model": "lanbox/qwen", "local_hosts": ["GPUBOX"]}' > "$c/fmhome/config/notes-audit.json"
  rc=0; out=$(run_audit "$c" check) || rc=$?
  expect_code 0 "$rc" "a declared local hostname must pass: $out"
  printf '%s\n' '{"model": "split/near"}' > "$c/fmhome/config/notes-audit.json"
  rc=0; out=$(run_audit "$c" check) || rc=$?
  expect_code 0 "$rc" "a model-level local baseUrl must win over the provider's: $out"
  assert_contains "$out" "http://192.168.1.5:9000/v1" "check must use the model-level baseUrl"
  pass "check refuses unless the profile is a pi model on a local server that answers"
}

test_inventory_covers_every_registered_home_and_memory() {
  local c out sm slug
  c=$(make_case inventory)
  sm="$c/sm-home"
  mkdir -p "$sm/data" "$c/extra-memory"
  printf '%s\n' '- a secondmate fact' > "$sm/data/learnings.md"
  printf '%s\n' '- shared preference' > "$c/fmhome/data/captain-shared.md"
  {
    echo "- docs - Keeps the docs. (home: $sm; scope: documentation; projects: site; added 2026-11-01)"
    echo "- far - Runs elsewhere. (host: farbox; root: /srv/fm; home: /srv/fm-home; scope: far work; projects: x; added 2026-11-02)"
  } > "$c/fmhome/data/secondmates.md"
  slug=$(printf '%s' "$c/fmhome" | sed 's/[^A-Za-z0-9]/-/g')
  mkdir -p "$c/claude/projects/$slug/memory"
  printf '%s\n' '- [Index](note.md)' > "$c/claude/projects/$slug/memory/MEMORY.md"
  printf '%s\n' 'note' > "$c/extra-memory/extra.md"
  printf '{"model": "local/qwen", "memory_dirs": ["%s"]}\n' "$c/extra-memory" > "$c/fmhome/config/notes-audit.json"

  out=$(run_audit "$c" inventory) || fail "inventory failed: $out"
  assert_contains "$out" "primary	$c/fmhome/data/learnings.md" "the primary learnings file is missing"
  assert_contains "$out" "primary	$c/fmhome/data/captain.md" "the primary captain file is missing"
  assert_contains "$out" "primary	$c/fmhome/data/captain-shared.md" "the shared captain file is missing"
  assert_contains "$out" "secondmate:docs	$sm/data/learnings.md" "the secondmate's notes are missing"
  assert_contains "$out" "skipped-remote	far" "a remote secondmate must be reported as skipped"
  assert_contains "$out" "memory	$c/claude/projects/$slug/memory/MEMORY.md" "the harness memory index is missing"
  assert_contains "$out" "memory	$c/extra-memory/extra.md" "a configured memory directory is missing"
  pass "inventory lists every registered local home's notes and the memory index and notes"
}

test_run_writes_only_the_report_with_read_only_tools() {
  local c out rc report before after
  c=$(make_case run)
  report="$c/fmhome/data/notes-audit/$DUE_SUNDAY.md"
  before=$(cat "$c/fmhome/data/learnings.md" "$c/fmhome/data/captain.md")
  rc=0; out=$(run_audit "$c" run --date "$DUE_SUNDAY") || rc=$?
  expect_code 0 "$rc" "a due run on a local model must succeed: $out"
  assert_present "$report" "the run did not write its report"
  grep -F 'No flags.' "$report" >/dev/null || fail "the report does not hold the model's answer"
  grep -F "model local/qwen at http://127.0.0.1:8080/v1" "$report" >/dev/null || fail "the report does not name its model"
  [ "$(arg_after "$c/pi.args" --tools)" = read,grep,find,ls ] \
    || fail "pi was not limited to read-only tools: $(cat "$c/pi.args")"
  [ "$(arg_after "$c/pi.args" --model)" = local/qwen ] \
    || fail "pi was not pinned to the local model: $(cat "$c/pi.args")"
  for flag in --no-extensions --no-mcp --no-context-files --no-session; do
    grep -Fx -- "$flag" "$c/pi.args" >/dev/null || fail "pi launched without $flag"
  done
  grep -F "$c/fmhome/data/learnings.md" "$c/pi.stdin" >/dev/null || fail "the prompt did not list the inventory"
  after=$(cat "$c/fmhome/data/learnings.md" "$c/fmhome/data/captain.md")
  [ "$before" = "$after" ] || fail "the audit changed a note"
  [ "$(find "$c/fmhome/data/notes-audit" -type f | wc -l | tr -d ' ')" = 1 ] \
    || fail "the run left more than its report behind"

  rc=0; out=$(run_audit "$c" run --date "$DUE_SUNDAY") || rc=$?
  expect_code 1 "$rc" "a second run for the same date must not overwrite the report: $out"
  pass "a run launches pi on the local model with read-only tools and writes only its report"
}

test_run_if_due_and_failures_write_no_report() {
  local c out rc
  c=$(make_case run-skip)
  rc=0; out=$(run_audit "$c" run --if-due --date "$OFF_SUNDAY") || rc=$?
  expect_code 0 "$rc" "an off-week run with --if-due must exit cleanly: $out"
  assert_absent "$c/pi.args" "an off-week run must not launch pi"
  assert_absent "$c/fmhome/data/notes-audit/$OFF_SUNDAY.md" "an off-week run must not write a report"

  printf '000' > "$c/curl-code"
  rc=0; out=$(run_audit "$c" run --if-due --date "$DUE_SUNDAY") || rc=$?
  expect_code 3 "$rc" "a due run with no reachable local model must refuse: $out"
  assert_absent "$c/pi.args" "a refused run must not launch pi"
  printf '200' > "$c/curl-code"

  : > "$c/pi-fail"
  rc=0; out=$(run_audit "$c" run --date "$DUE_SUNDAY") || rc=$?
  expect_code 1 "$rc" "a failed pi run must fail: $out"
  assert_absent "$c/fmhome/data/notes-audit/$DUE_SUNDAY.md" "a failed pi run must not write a report"
  [ -z "$(find "$c/fmhome/data/notes-audit" -type f 2>/dev/null)" ] || fail "a failed run left a partial file"
  pass "an off-week, refused, or failed run writes no report"
}

test_run_handles_prompt_above_128kb() {
  local c out rc report bytes pad i num
  c=$(make_case run-large-prompt)
  mkdir -p "$c/big-mem"
  pad='aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'
  i=0
  while [ "$i" -lt 1600 ]; do
    printf -v num '%04d' "$i"
    : > "$c/big-mem/note_${num}_${pad}.md"
    i=$((i + 1))
  done
  printf '{"harness": "pi", "model": "local/qwen", "memory_dirs": ["%s"]}\n' "$c/big-mem" \
    > "$c/fmhome/config/notes-audit.json"
  report="$c/fmhome/data/notes-audit/$DUE_SUNDAY.md"
  rc=0; out=$(run_audit "$c" run --date "$DUE_SUNDAY") || rc=$?
  expect_code 0 "$rc" "a run with a prompt above 128 KB must succeed: $out"
  assert_present "$report" "the large-prompt run did not write its report"
  grep -F 'No flags.' "$report" >/dev/null || fail "the large-prompt report does not hold the model's answer"
  bytes=$(wc -c < "$c/pi.stdin" | tr -d ' ')
  [ "$bytes" -gt 131072 ] || fail "the prompt on stdin must exceed 128 KB, got $bytes bytes"
  grep -F "$c/big-mem/note_0000_${pad}.md" "$c/pi.stdin" >/dev/null || fail "first memory note missing from prompt"
  grep -F "$c/big-mem/note_1599_${pad}.md" "$c/pi.stdin" >/dev/null || fail "last memory note missing from prompt"
  [ "$(find "$c/fmhome/data/notes-audit" -type f | wc -l | tr -d ' ')" = 1 ] \
    || fail "the large-prompt run left more than its report behind"
  pass "a run with a prompt above 128 KB finishes and writes its report"
}

fm_test_run test_due_only_on_every_second_sunday_and_once_per_day \
  test_check_refuses_without_a_reachable_local_model \
  test_inventory_covers_every_registered_home_and_memory \
  test_run_writes_only_the_report_with_read_only_tools \
  test_run_if_due_and_failures_write_no_report \
  test_run_handles_prompt_above_128kb
