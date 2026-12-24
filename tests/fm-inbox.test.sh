#!/usr/bin/env bash
# tests/fm-inbox.test.sh - captain inbox capture, receipts, replies, readiness.
#
# Covers the durable order contract: request-id idempotency, the crash window
# between save and announce, saved-but-unannounced repair, the unknown
# announced state of notes that predate the marker, bounded receipts JSON with
# omission disclosure, the reply cursor's strict order, more than one reply per
# note with --more-coming stubs, the acknowledgement refusal for a captain note
# with no reply (and the machine-note exemption), the bounded re-raise ladder
# for notes that still owe an answer, and the readiness projection's
# model-aware verdict and unknown path. Human note/list/drain behaviour stays
# unchanged when the new flags are omitted.
set -euo pipefail

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-inbox)
INBOX_BIN="$ROOT/bin/fm-inbox.sh"
LOCK_BIN="$ROOT/bin/fm-lock.sh"

make_home() {
  local home="$TMP_ROOT/$1"
  mkdir -p "$home/state" "$home/data" "$home/config"
  printf '%s\n' "$home"
}

run_inbox() {
  local home=$1
  shift
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" "$INBOX_BIN" "$@"
}

run_lock() {
  local home=$1
  shift
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" "$LOCK_BIN" "$@"
}

json_get() {
  python3 -c 'import json,sys
v=json.load(sys.stdin)
for k in sys.argv[1:]:
    if isinstance(v, list) and k.lstrip("-").isdigit():
        v=v[int(k)]
    else:
        v=v[k]
print(v)' "$@"
}

count_notes() {
  find "$1/state/inbox" -maxdepth 1 -name '*.note' 2>/dev/null | wc -l | tr -d ' '
}

count_wakes() {
  if [ -f "$1/state/.wake-queue" ]; then
    grep -c 'inbox:' "$1/state/.wake-queue" || true
  else
    printf '0\n'
  fi
}

# --- human note path is unchanged without the new flags ---------------------

home=$(make_home human)
out=$(run_inbox "$home" note "hello from the terminal") \
  || fail "plain note should succeed"
assert_contains "$out" "queued " "plain note should print queued <id>"
assert_contains "$out" "firstmate will pick this up at its next check." \
  "plain note should keep its human announcement line"
assert_equals "1" "$(count_notes "$home")" "plain note should write one record"
assert_equals "1" "$(count_wakes "$home")" "plain note should append one wake"
list_out=$(run_inbox "$home" list) || fail "list should succeed"
assert_contains "$list_out" "hello from the terminal" "list should show the body"
pass "plain note, list, and wake stay on the historical human path"

# A saved note whose wake fails still exits 1 for callers that omit the new flags.
isolated="$TMP_ROOT/isolated"
mkdir -p "$isolated/bin"
cp "$INBOX_BIN" "$isolated/bin/fm-inbox.sh"
chmod +x "$isolated/bin/fm-inbox.sh"
home=$(make_home human-wake-fail)
set +e
fail_out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
  "$isolated/bin/fm-inbox.sh" note "saved but not announced" 2>&1)
fail_code=$?
set -e
expect_code 1 "$fail_code" "plain note still exits 1 when announcement fails"
assert_equals "1" "$(count_notes "$home")" \
  "plain note is saved even when announcement fails"
assert_contains "$fail_out" "queued " "plain note still prints queued before the failure"
assert_contains "$fail_out" "NOT woken" "plain note still reports the wake failure"
pass "plain note keeps exit 1 for a saved-but-unannounced failure"

# --- duplicate request id returns the original identity ---------------------

home=$(make_home idempotent)
body=$'line one\nline two\n'
first=$(printf '%s' "$body" | run_inbox "$home" note --request-id req-1 --json -) \
  || fail "first request-id note should succeed"
first_id=$(printf '%s' "$first" | json_get id)
assert_equals "created" "$(printf '%s' "$first" | json_get outcome)" \
  "first submission is created"
assert_equals "True" "$(printf '%s' "$first" | json_get saved)" \
  "first submission is saved"
assert_equals "True" "$(printf '%s' "$first" | json_get announced)" \
  "first submission is announced"
assert_equals "req-1" "$(printf '%s' "$first" | json_get request_id)" \
  "receipt carries the request id"

second=$(printf '%s' "$body" | run_inbox "$home" note --request-id req-1 --json -) \
  || fail "replay of the same request id should succeed"
assert_equals "replay" "$(printf '%s' "$second" | json_get outcome)" \
  "repeat request id is a replay, not a second create"
assert_equals "$first_id" "$(printf '%s' "$second" | json_get id)" \
  "replay returns the original note id"
assert_equals "1" "$(count_notes "$home")" \
  "the same request id must not create a second note"
assert_equals "1" "$(count_wakes "$home")" \
  "replay of an already-announced note must not append a second wake"
replay_human=$(run_inbox "$home" note --request-id req-1 "line one") \
  || fail "human replay should succeed"
assert_contains "$replay_human" "replay $first_id" \
  "human replay is distinguishable from queued"
assert_equals "1" "$(count_notes "$home")" "human replay still does not duplicate"
pass "the same request id returns the original note as a distinguishable replay"

# --- crash window: reservation exists, note not yet published ---------------

home=$(make_home crash-reserve)
mkdir -p "$home/state/inbox/.requests"
crash_id="1700000000-crashwin"
printf '%s\n' "$crash_id" > "$home/state/inbox/.requests/crash-rid"
assert_absent "$home/state/inbox/$crash_id.note" \
  "fixture starts with a reservation and no published note"
crash_out=$(run_inbox "$home" note --request-id crash-rid --json "recover me") \
  || fail "retry after a reservation-only crash should complete the original note"
assert_equals "replay" "$(printf '%s' "$crash_out" | json_get outcome)" \
  "completing a reserved request id is a replay of that request"
assert_equals "$crash_id" "$(printf '%s' "$crash_out" | json_get id)" \
  "the reserved note id is reused"
assert_present "$home/state/inbox/$crash_id.note" \
  "the retry publishes the reserved note rather than minting a new id"
assert_equals "1" "$(count_notes "$home")" \
  "crash-window retry leaves exactly one note"
assert_grep "recover me" "$home/state/inbox/$crash_id.note" \
  "the completed note carries the caller's body"
pass "a crash between recording the request id and publishing the note reuses the original id"

# --- saved-but-unannounced, then repair without a second note ---------------

home=$(make_home announce-fail)
set +e
saved_out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
  "$isolated/bin/fm-inbox.sh" note --request-id repair-1 --json "please announce" 2>/dev/null)
saved_code=$?
set -e
expect_code 3 "$saved_code" "request-id note exits 3 when saved but not announced"
assert_equals "created" "$(printf '%s' "$saved_out" | json_get outcome)" \
  "first isolated submit is created"
assert_equals "True" "$(printf '%s' "$saved_out" | json_get saved)" \
  "isolated submit saved the note"
assert_equals "False" "$(printf '%s' "$saved_out" | json_get announced)" \
  "isolated submit could not announce"
saved_id=$(printf '%s' "$saved_out" | json_get id)
assert_equals "1" "$(count_notes "$home")" "isolated submit wrote one note"
assert_equals "0" "$(count_wakes "$home")" "isolated submit wrote no wake"

set +e
replay_fail=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
  "$isolated/bin/fm-inbox.sh" note --request-id repair-1 --json "please announce" 2>/dev/null)
replay_fail_code=$?
set -e
expect_code 3 "$replay_fail_code" "replay while still unannounced also exits 3"
assert_equals "replay" "$(printf '%s' "$replay_fail" | json_get outcome)" \
  "retry with the same request id is a replay"
assert_equals "$saved_id" "$(printf '%s' "$replay_fail" | json_get id)" \
  "unannounced retry keeps the original id"
assert_equals "1" "$(count_notes "$home")" \
  "unannounced retry must not create a second note"

repair=$(run_inbox "$home" note --request-id repair-1 --json "please announce") \
  || fail "replay with a working announcer should repair the wake"
assert_equals "replay" "$(printf '%s' "$repair" | json_get outcome)" \
  "repair is still a replay"
assert_equals "True" "$(printf '%s' "$repair" | json_get announced)" \
  "repair announces the existing note"
assert_equals "$saved_id" "$(printf '%s' "$repair" | json_get id)" \
  "repair keeps the original id"
assert_equals "1" "$(count_notes "$home")" "repair does not create a second note"
assert_equals "1" "$(count_wakes "$home")" "repair appends exactly one wake"

already=$(run_inbox "$home" announce --json "$saved_id") \
  || fail "announce of an already-announced note should succeed"
assert_equals "replay" "$(printf '%s' "$already" | json_get outcome)" \
  "second announce is already-announced"
assert_equals "1" "$(count_wakes "$home")" \
  "already-announced must not append another wake"
home=$(make_home announce-repair)
set +e
unannounced=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
  "$isolated/bin/fm-inbox.sh" note --request-id repair-2 --json "announce me" 2>/dev/null)
set -e
unannounced_id=$(printf '%s' "$unannounced" | json_get id)
assert_equals "0" "$(count_wakes "$home")" "the isolated submit wrote no wake"
repaired=$(run_inbox "$home" announce "$unannounced_id") \
  || fail "announce should repair a note this version saved but could not announce"
assert_contains "$repaired" "announced $unannounced_id" "the repair reports the announcement"
assert_equals "1" "$(count_wakes "$home")" "repairing appends exactly one wake"
pass "saved-but-unannounced notes are repairable without creating a second note"

# A note firstmate already acknowledged needs no wake, so neither the repair
# path nor a request-id replay appends one.
home=$(make_home announce-acked)
set +e
acked=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
  "$isolated/bin/fm-inbox.sh" note --request-id acked-1 --json "drained before repair" 2>/dev/null)
set -e
acked_id=$(printf '%s' "$acked" | json_get id)
run_inbox "$home" reply "$acked_id" "the answer" >/dev/null || fail "reply before ack failed"
run_inbox "$home" drain --ack "$acked_id" >/dev/null || fail "drain --ack failed"
acked_repair=$(run_inbox "$home" announce --json "$acked_id") \
  || fail "announce of an acknowledged note should succeed without waking"
assert_equals "True" "$(printf '%s' "$acked_repair" | json_get acknowledged)" \
  "announce reports the note as already acknowledged"
assert_equals "False" "$(printf '%s' "$acked_repair" | json_get announced)" \
  "announce does not claim a wake it never appended"
acked_human=$(run_inbox "$home" announce "$acked_id") \
  || fail "human announce of an acknowledged note should succeed"
assert_contains "$acked_human" "already-acknowledged $acked_id" \
  "human announce names the acknowledgement"
acked_replay=$(run_inbox "$home" note --request-id acked-1 --json "drained before repair") \
  || fail "replay of an acknowledged note should exit 0"
assert_equals "replay" "$(printf '%s' "$acked_replay" | json_get outcome)" \
  "retry of an acknowledged note is a replay"
assert_equals "True" "$(printf '%s' "$acked_replay" | json_get acknowledged)" \
  "replay reports the note as already acknowledged"
assert_equals "0" "$(count_wakes "$home")" \
  "an acknowledged note never gets a repair wake"
pass "repair and replay do not wake firstmate for an already-acknowledged note"

# --- bounded receipts JSON, omission disclosure, reply cursor ---------------

json_len() {  # <key>
  python3 -c 'import json,sys; print(len(json.load(sys.stdin)[sys.argv[1]]))' "$1"
}

home=$(make_home receipts)
ids=""
i=0
while [ "$i" -lt 21 ]; do
  ids="$ids $(run_inbox "$home" note --request-id "bulk-$i" "bulk body $i" \
    | sed -n 's/^queued //p')"
  i=$((i + 1))
done

receipts=$(run_inbox "$home" receipts) || fail "receipts should succeed"
assert_equals "fm-inbox-receipts.v1" "$(printf '%s' "$receipts" | json_get schema)" \
  "receipts use the receipts schema"
assert_equals "20" "$(printf '%s' "$receipts" | json_len pending)" \
  "pending list is bounded without a reveal flag"
assert_contains "$receipts" "pending notes omitted by bound: 1" \
  "receipts disclose how many pending notes they omitted"
assert_contains "$receipts" "pass --all-pending" \
  "omission names the flag that reveals pending notes"
assert_contains "$receipts" '"acknowledged":false' "pending notes are not acknowledged"

all_receipts=$(run_inbox "$home" receipts --all-pending) \
  || fail "unbounded receipts should succeed"
assert_equals "21" "$(printf '%s' "$all_receipts" | json_len pending)" \
  "--all-pending reveals every pending note"
assert_equals "[]" "$(printf '%s' "$all_receipts" | python3 -c 'import json,sys; print(json.load(sys.stdin)["omitted"])')" \
  "revealing every row leaves omitted empty"

# shellcheck disable=SC2086 # deliberate word splitting: one id per --ack arg.
# These bulk notes have no reply, so the ack guard needs the explicit way past.
run_inbox "$home" drain --ack --no-answer "bulk test fixture" $ids >/dev/null \
  || fail "drain --ack of the bulk notes failed"
handled_receipts=$(run_inbox "$home" receipts) || fail "receipts after drain should succeed"
assert_equals "20" "$(printf '%s' "$handled_receipts" | json_len handled)" \
  "handled list is bounded without a reveal flag"
assert_contains "$handled_receipts" "handled notes omitted by bound: 1" \
  "receipts disclose how many handled notes they omitted"
assert_contains "$handled_receipts" "pass --all-handled" \
  "omission names the flag that reveals handled notes"
assert_equals "21" "$(run_inbox "$home" receipts --all-handled | json_len handled)" \
  "--all-handled reveals every handled note"
assert_contains "$handled_receipts" '"acknowledged":true' "handled notes are acknowledged"
pass "receipts JSON is bounded by fixed bounds and discloses what it omitted"

# A note written before this home tracked announcement markers already appended
# its own wake, and nothing proves that, so receipts say unknown rather than
# false and the repair path refuses it instead of appending a second wake.
home=$(make_home preexisting)
run_inbox "$home" note "establish the inbox" >/dev/null || fail "seed note failed"
legacy="1700000000-legacy"
printf 'id=%s\nat=2026-01-01T00:00:00Z\nsource=text\n--\nfrom before the marker\n' \
  "$legacy" > "$home/state/inbox/$legacy.note"
legacy_announced=$(run_inbox "$home" receipts --all-pending | python3 -c 'import json,sys
rows={r["id"]: r["announced"] for r in json.load(sys.stdin)["pending"]}
print(json.dumps(rows[sys.argv[1]]))' "$legacy")
assert_equals "null" "$legacy_announced" \
  "a note that predates the marker reports announced as unknown, not false"
fresh_announced=$(run_inbox "$home" receipts --all-pending | python3 -c 'import json,sys
print(json.dumps([r["announced"] for r in json.load(sys.stdin)["pending"] if r["id"] != sys.argv[1]]))' "$legacy")
assert_equals "[true]" "$fresh_announced" \
  "a note this version wrote still reports a definite announced state"
before_wakes=$(count_wakes "$home")
set +e
legacy_out=$(run_inbox "$home" announce "$legacy" 2>&1)
legacy_code=$?
set -e
expect_code 1 "$legacy_code" "announcing a note with an unknown announced state is refused"
assert_contains "$legacy_out" "UNKNOWN" "the refusal says the announced state is unknown"
assert_equals "$before_wakes" "$(count_wakes "$home")" \
  "the refused repair must not append a second wake"
pass "notes that predate the announcement marker are unknown, not re-announced"

# Reply cursor: replies recorded within the same second are both readable, in
# recording order, even when the later note id sorts below the earlier one.
home=$(make_home cursor)
mkdir -p "$home/state/inbox"
later="1700000000-aaaaaa"
earlier="1700000000-zzzzzz"
for nid in "$earlier" "$later"; do
  printf 'id=%s\nat=2026-01-01T00:00:00Z\nsource=text\nannounce_marker=1\n--\norder %s\n' \
    "$nid" "$nid" > "$home/state/inbox/$nid.note"
done
run_inbox "$home" reply "$earlier" "answer one" >/dev/null || fail "first reply failed"
run_inbox "$home" reply "$later" "answer two" >/dev/null || fail "second reply failed"
replies=$(run_inbox "$home" receipts --all-replies) || fail "receipts with replies should succeed"
assert_equals "2" "$(printf '%s' "$replies" | json_len replies)" \
  "both replies appear without a cursor"
order=$(printf '%s' "$replies" | python3 -c 'import json,sys
print(" ".join(r["id"] for r in json.load(sys.stdin)["replies"]))')
assert_equals "$earlier $later" "$order" "replies are ordered by when they were recorded"
first_cursor=$(printf '%s' "$replies" | python3 -c 'import json,sys
print(json.load(sys.stdin)["replies"][0]["cursor"])')
after=$(run_inbox "$home" receipts --all-replies --after "$first_cursor") \
  || fail "receipts --after should succeed"
assert_equals "1" "$(printf '%s' "$after" | json_len replies)" \
  "--after returns only replies recorded later"
after_id=$(printf '%s' "$after" | python3 -c 'import json,sys; print(json.load(sys.stdin)["replies"][0]["id"])')
assert_equals "$later" "$after_id" \
  "a same-second reply recorded after the cursor is still delivered"

pass "the reply channel is durable and its cursor is a strict order"

# A lost sequence counter must not move the cursor backwards: the next reply
# still sorts after every reply a client has already read.
lost_cursor=$(printf '%s' "$replies" | python3 -c 'import json,sys
print(json.load(sys.stdin)["reply_cursor"])')
rm -f "$home/state/inbox/.replies/.seq"
third="1700000000-mmmmmm"
printf 'id=%s\nat=2026-01-01T00:00:00Z\nsource=text\nannounce_marker=1\n--\norder three\n' \
  "$third" > "$home/state/inbox/$third.note"
run_inbox "$home" reply "$third" "answer three" >/dev/null || fail "third reply failed"
after_lost=$(run_inbox "$home" receipts --after "$lost_cursor") \
  || fail "receipts after a lost counter should succeed"
assert_equals "$third" "$(printf '%s' "$after_lost" | json_get replies 0 id)" \
  "a reply recorded after the counter was lost is still after the client cursor"
pass "the reply cursor never goes backwards when the sequence counter is lost"

# A note can receive more than one reply: each is its own record with its own
# sequence, the first at .replies/<id> and the later ones at .r2, .r3, ...
run_inbox "$home" reply "$earlier" "answer one, revisited" >/dev/null \
  || fail "a second reply for the same note should be recorded"
assert_present "$home/state/inbox/.replies/$earlier.r2" \
  "the later reply lives at .r2"
multi=$(run_inbox "$home" receipts --all-replies) || fail "receipts with two replies should succeed"
assert_equals "2" "$(printf '%s' "$multi" | python3 -c 'import json,sys
d=json.load(sys.stdin)
print(sum(1 for r in d["replies"] if r["id"] == sys.argv[1]))' "$earlier")" \
  "both replies of the one note appear in the reply stream"
assert_equals "answer one | answer one, revisited" "$(printf '%s' "$multi" | python3 -c 'import json,sys
print(" | ".join(r["body"] for r in json.load(sys.stdin)["replies"] if r["id"] == sys.argv[1]))' "$earlier")" \
  "the two replies appear in sequence order"
assert_equals "answer one, revisited" "$(printf '%s' "$multi" | python3 -c 'import json,sys
d=json.load(sys.stdin)
print([r for r in d["pending"] if r["id"] == sys.argv[1]][0]["reply"]["body"])' "$earlier")" \
  "the note's reply field is its latest reply"
first_cursor=$(printf '%s' "$multi" | python3 -c 'import json,sys
print([r for r in json.load(sys.stdin)["replies"] if r["id"] == sys.argv[1]][0]["cursor"])' "$earlier")
after_r2=$(run_inbox "$home" receipts --all-replies --after "$first_cursor") \
  || fail "receipts --after should succeed"
assert_contains "$after_r2" "answer one, revisited" \
  "--after returns the later reply of the same note"
run_inbox "$home" reply "$earlier" "answer one, again" >/dev/null \
  || fail "a third reply for the same note should be recorded"
assert_present "$home/state/inbox/.replies/$earlier.r3" \
  "the third reply lives at .r3"
pass "a note receives more than one reply, each its own ordered record"

# --- --more-coming records an owed fuller answer ------------------------------

home=$(make_home more-coming)
queued=$(run_inbox "$home" note "can we ship friday?") || fail "seed note failed"
mc_id=${queued#queued }
mc_id=${mc_id%%$'\n'*}
run_inbox "$home" note "plain unanswered question" >/dev/null || fail "second seed note failed"
run_inbox "$home" reply --more-coming "$mc_id" "routing to the team" >/dev/null \
  || fail "a --more-coming reply should be recorded"
assert_present "$home/state/inbox/.replies/$mc_id.owed" "the owed marker is recorded"
mc_receipts=$(run_inbox "$home" receipts --all-replies) || fail "receipts should succeed"
assert_equals "True" "$(printf '%s' "$mc_receipts" | python3 -c 'import json,sys
d=json.load(sys.stdin)
row=[r for r in d["pending"] if r["id"] == sys.argv[1]][0]
print(row["replies"][-1]["more_coming"])' "$mc_id")" \
  "the stub reply is flagged more_coming"
assert_equals "null" "$(printf '%s' "$mc_receipts" | python3 -c 'import json,sys
d=json.load(sys.stdin)
row=[r for r in d["pending"] if r["id"] == sys.argv[1]][0]
print(json.dumps(row["reply"]))' "$mc_id")" \
  "a stub-only note has no settled reply yet"
assert_equals "1" "$(printf '%s' "$mc_receipts" | python3 -c 'import json,sys
d=json.load(sys.stdin)
row=[r for r in d["pending"] if r["id"] == sys.argv[1]][0]
print(len(row["replies"]))' "$mc_id")" \
  "the stub is one of the note's replies"
list_out=$(run_inbox "$home" list) || fail "list should succeed"
assert_contains "$list_out" "[fuller answer owed]" "list shows the owed kind"
assert_contains "$list_out" "[awaiting a reply]" "list shows the no-reply kind"
status_out=$(run_inbox "$home" status) || fail "status should succeed"
assert_contains "$status_out" "1 awaiting a reply, 1 awaiting a fuller answer" \
  "status names both owed kinds"
run_inbox "$home" reply "$mc_id" "yes, we ship friday" >/dev/null \
  || fail "the settling reply should be recorded"
assert_absent "$home/state/inbox/.replies/$mc_id.owed" "the plain reply settles the owed answer"
settled_receipts=$(run_inbox "$home" receipts --all-replies) || fail "receipts should succeed"
assert_equals "yes, we ship friday" "$(printf '%s' "$settled_receipts" | python3 -c 'import json,sys
d=json.load(sys.stdin)
row=[r for r in d["pending"] if r["id"] == sys.argv[1]][0]
print(row["reply"]["body"])' "$mc_id")" \
  "the note's reply is now the settled answer"
assert_equals "False" "$(printf '%s' "$settled_receipts" | python3 -c 'import json,sys
d=json.load(sys.stdin)
row=[r for r in d["pending"] if r["id"] == sys.argv[1]][0]
print(row["reply"]["more_coming"])' "$mc_id")" \
  "the settled reply is not more_coming"
pass "a --more-coming reply records an owed fuller answer and the next plain reply settles it"

# --- drain --ack refuses a captain note with no reply -------------------------

home=$(make_home ack-guard)
queued=$(run_inbox "$home" note "question with no answer") || fail "seed note failed"
guard_id=${queued#queued }
guard_id=${guard_id%%$'\n'*}
set +e
guard_out=$(run_inbox "$home" drain --ack "$guard_id" 2>&1)
guard_code=$?
set -e
expect_code 1 "$guard_code" "acking a captain note with no reply is refused"
assert_contains "$guard_out" "$guard_id" "the refusal names the note"
assert_contains "$guard_out" "no reply" "the refusal says why"
assert_present "$home/state/inbox/$guard_id.note" "the refused note stays pending"
assert_absent "$home/state/inbox/handled/$guard_id.note" "the refused note is not handled"
run_inbox "$home" drain --ack --no-answer "the captain withdrew it" "$guard_id" >/dev/null \
  || fail "drain --ack --no-answer should settle the note"
assert_present "$home/state/inbox/handled/$guard_id.note" "--no-answer acks the note"
assert_contains "$(cat "$home/state/inbox/.no-answer/$guard_id")" "the captain withdrew it" \
  "the no-answer reason is recorded"
queued=$(run_inbox "$home" note "answered question") || fail "seed note failed"
ans_id=${queued#queued }
ans_id=${ans_id%%$'\n'*}
run_inbox "$home" reply "$ans_id" "the answer" >/dev/null || fail "reply failed"
run_inbox "$home" drain --ack "$ans_id" >/dev/null || fail "an answered note should ack"
assert_present "$home/state/inbox/handled/$ans_id.note" "the answered note is handled"
queued=$(run_inbox "$home" note --machine "machine notice for firstmate") || fail "seed note failed"
mach_id=${queued#queued }
mach_id=${mach_id%%$'\n'*}
assert_contains "$(cat "$home/state/inbox/$mach_id.note")" "machine=1" \
  "the machine field is recorded on a --machine note"
run_inbox "$home" drain --ack "$mach_id" >/dev/null \
  || fail "a machine note should ack without a reply"
assert_present "$home/state/inbox/handled/$mach_id.note" "the machine note is handled"
pass "drain --ack refuses a captain note with no reply and exempts machine notes"

# --- a test note is told apart by its recorded field and wakes nobody --------

home=$(make_home test-note)
run_inbox "$home" test-note expect probe-1 || fail "a test note could not be expected"
run_inbox "$home" note probe-1 >/dev/null || fail "the test note was refused"
assert_equals "0" "$(count_wakes "$home")" "an expected test note wakes nobody"
run_inbox "$home" note probe-2 >/dev/null || fail "seed note failed"
assert_equals "1" "$(count_wakes "$home")" "a note nobody expects still wakes firstmate"
run_inbox "$home" test-note clear probe-1 >/dev/null || fail "the test note that arrived was not cleared"
assert_equals "1" "$(count_notes "$home")" "clearing takes only the test note"
rc=0
run_inbox "$home" test-note clear probe-1 >/dev/null || rc=$?
assert_equals "3" "$rc" "clearing says when no test note arrived"
run_inbox "$home" note probe-1 >/dev/null || fail "seed note failed"
assert_equals "2" "$(count_wakes "$home")" "a cleared token is an ordinary note again"
pass "an expected test note wakes nobody and is cleared by its recorded field"

# --- recheck raises the notes that still owe an answer -------------------------

home=$(make_home recheck)
mkdir -p "$home/state/inbox"
old_at=$(date -u -d "@$(( $(date +%s) - 1000 ))" +%Y-%m-%dT%H:%M:%SZ)
printf 'id=stale-1\nat=%s\nsource=text\nannounce_marker=1\n--\nwhere is the deploy status?\n' \
  "$old_at" > "$home/state/inbox/stale-1.note"
printf 'id=stale-m\nat=%s\nsource=text\nannounce_marker=1\nmachine=1\n--\nmachine notice\n' \
  "$old_at" > "$home/state/inbox/stale-m.note"
run_inbox "$home" note "fresh question" >/dev/null || fail "seed note failed"
raised=$(run_inbox "$home" recheck) || fail "recheck should succeed"
assert_contains "$raised" \
  "check: captain inbox note stale-1 - no answer yet: where is the deploy status?" \
  "the stale unanswered note is raised on the check lane"
assert_contains "$(cat "$home/state/.wake-queue")" "inbox:stale-1" \
  "the raise is queued under the note's own check key"
case "$(cat "$home/state/.wake-queue")" in
  *inbox:stale-m*) fail "a machine note must not be raised" ;;
esac
assert_equals "1" "$(grep -c 'no answer yet' "$home/state/.wake-queue")" \
  "only the stale note is raised, not the fresh one or the machine note"
pass "recheck raises a stale unanswered note on the check lane and spares the rest"

# A raise is not repeated while its row is still queued, and the per-note
# ladder decides every later raise: never on every pass.
before=$(grep -c 'inbox:stale-1' "$home/state/.wake-queue")
last=$(cut -d' ' -f1 "$home/state/inbox/.recheck/stale-1")
printf '%s 1\n' "$((last - 21601))" > "$home/state/inbox/.recheck/stale-1"
run_inbox "$home" recheck >/dev/null || fail "the second recheck should succeed"
assert_equals "$before" "$(grep -c 'inbox:stale-1' "$home/state/.wake-queue")" \
  "a raised note is not raised again while its row is queued"
grep -v 'inbox:stale-1' "$home/state/.wake-queue" > "$home/state/.wake-queue.tmp" \
  && mv "$home/state/.wake-queue.tmp" "$home/state/.wake-queue"
run_inbox "$home" recheck >/dev/null || fail "the recheck after the interval should succeed"
assert_equals "2" "$(cut -d' ' -f2 "$home/state/inbox/.recheck/stale-1")" \
  "the raise count advanced for the ladder"
run_inbox "$home" reply stale-1 "it is green" >/dev/null || fail "reply failed"
last=$(cut -d' ' -f1 "$home/state/inbox/.recheck/stale-1")
printf '%s 2\n' "$((last - 86401))" > "$home/state/inbox/.recheck/stale-1"
grep -v 'inbox:stale-1' "$home/state/.wake-queue" > "$home/state/.wake-queue.tmp" \
  && mv "$home/state/.wake-queue.tmp" "$home/state/.wake-queue"
assert_equals "" "$(run_inbox "$home" recheck)" \
  "a settled note is never raised again"
pass "the re-raise cadence is a bounded ladder, never every pass"

# A handled note whose latest reply still owes a fuller answer is raised too.
mkdir -p "$home/state/inbox/handled"
printf 'id=settled-h\nat=%s\nsource=text\nannounce_marker=1\n--\nquestion on a handled note\n' \
  "$old_at" > "$home/state/inbox/handled/settled-h.note"
run_inbox "$home" reply --more-coming settled-h "routing line" >/dev/null \
  || fail "the stub reply should be recorded"
handled_out=$(run_inbox "$home" recheck) || fail "the recheck should succeed"
assert_contains "$handled_out" \
  "check: captain inbox note settled-h - fuller answer owed: question on a handled note" \
  "a handled note with a stub reply is raised"
pass "recheck raises a handled note whose fuller answer is still owed"

# A reply without a valid sequence is malformed: it gets no invented position
# and receipts say so instead of silently ordering it.
home=$(make_home malformed-reply)
mkdir -p "$home/state/inbox/.replies"
bad="1700000000-badseq"
printf 'id=%s\nat=2026-01-01T00:00:00Z\nsource=text\nannounce_marker=1\n--\norder\n' \
  "$bad" > "$home/state/inbox/$bad.note"
printf 'id=%s\nat=2026-01-01T00:00:00Z\n--\nno sequence here\n' \
  "$bad" >"$home/state/inbox/.replies/$bad"
malformed=$(run_inbox "$home" receipts) || fail "receipts with a malformed reply should succeed"
assert_equals "0" "$(printf '%s' "$malformed" | json_len replies)" \
  "a reply without a sequence is not placed in the reply stream"
assert_contains "$malformed" "malformed replies without a valid sequence: 1 ($bad)" \
  "receipts name the malformed reply"
pass "a reply without a valid sequence is reported as malformed"

# One undecodable note must not fail the whole receipts view.
home=$(make_home non-utf8)
run_inbox "$home" note "readable note" >/dev/null || fail "seed note failed"
printf 'id=1700000000-binary\nat=2026-01-01T00:00:00Z\nsource=text\n--\n\377\376 bytes\n' \
  > "$home/state/inbox/1700000000-binary.note"
binary=$(run_inbox "$home" receipts) || fail "receipts must survive a non-UTF-8 note"
assert_equals "2" "$(printf '%s' "$binary" | json_len pending)" \
  "the undecodable note and the readable note are both listed"
pass "a non-UTF-8 note does not break the receipts view"

# --- readiness projection, including unknown -------------------------------

home=$(make_home ready-free)
ready=$(run_inbox "$home" ready) || fail "ready should succeed with no lock"
assert_equals "fm-primary-ready.v1" "$(printf '%s' "$ready" | json_get schema)" \
  "ready uses the readiness schema"
assert_equals "free" "$(printf '%s' "$ready" | python3 -c 'import json,sys; print(json.load(sys.stdin)["lock"]["state"])')" \
  "no lock file is free, not live"
assert_equals "False" "$(printf '%s' "$ready" | python3 -c 'import json,sys; print(json.load(sys.stdin)["can_receive"])')" \
  "a free lock cannot receive work"
assert_equals "present" "$(printf '%s' "$ready" | python3 -c 'import json,sys; print(json.load(sys.stdin)["posture"]["state"])')" \
  "no away flag is present posture"

# A live non-harness pid in the lock file must not be treated as a live primary.
home=$(make_home ready-unknown)
printf '%s\n' "$$" > "$home/state/.lock"
ready=$(run_inbox "$home" ready) || fail "ready should succeed for an unclassified pid"
lock_state=$(printf '%s' "$ready" | python3 -c 'import json,sys; print(json.load(sys.stdin)["lock"]["state"])')
assert_equals "unknown" "$lock_state" \
  "a live process that is not a verified harness is unknown, not held"
live=$(printf '%s' "$ready" | python3 -c 'import json,sys; print(json.load(sys.stdin)["lock"]["live_harness"])')
assert_equals "False" "$live" "a bash test pid is not a live harness"
can=$(printf '%s' "$ready" | python3 -c 'import json,sys; print(json.load(sys.stdin)["can_receive"])')
[ "$can" = "False" ] || [ "$can" = "unknown" ] \
  || fail "unknown lock must not claim can_receive true (got $can)"

human_lock=$(run_lock "$home" status) || fail "lock status should succeed"
assert_contains "$human_lock" "stale (pid $$ dead or not a harness)" \
  "human lock status keeps its historical stale wording"

# Dead pid is stale, not held.
home=$(make_home ready-stale)
printf '%s\n' "999999" > "$home/state/.lock"
ready=$(run_inbox "$home" ready) || fail "ready should succeed for a dead pid"
assert_equals "stale" "$(printf '%s' "$ready" | python3 -c 'import json,sys; print(json.load(sys.stdin)["lock"]["state"])')" \
  "a dead recorded pid is stale"
assert_equals "False" "$(printf '%s' "$ready" | python3 -c 'import json,sys; print(json.load(sys.stdin)["can_receive"])')" \
  "a stale lock cannot receive work"

# Existence of a pane-like leftover must not become liveness: unreadable lock.
home=$(make_home ready-unreadable)
mkdir -p "$home/state/.lock"
ready=$(run_inbox "$home" ready) || fail "ready should succeed for a directory lock"
assert_equals "unreadable" "$(printf '%s' "$ready" | python3 -c 'import json,sys; print(json.load(sys.stdin)["lock"]["state"])')" \
  "a non-file lock is unreadable rather than held"
# A Claude primary mid-turn runs no watcher process - its watcher is armed at
# turn end - so the model-aware supervision verdict, not the pid-strict watcher
# check, owns whether the wake will be drained.
home=$(make_home ready-midturn)
touch "$home/state/.last-watcher-beat"
midturn=$(FM_SUPERVISION_MODEL=autoarm run_inbox "$home" ready) \
  || fail "ready should succeed for a mid-turn autoarm primary"
assert_equals "healthy" "$(printf '%s' "$midturn" | json_get wake_consumer state)" \
  "a mid-turn autoarm primary with a fresh beacon has a healthy wake consumer"

# A home that never ran a watcher has no observation, so it reports no age
# rather than the missing-path sentinel. With no lock holder the model is
# unknown for this home, which is the honest caller path.
home=$(make_home ready-no-beacon)
nobeat=$(run_inbox "$home" ready) || fail "ready should succeed with no beacon"
assert_equals "supervision-model-unknown-for-home" \
  "$(printf '%s' "$nobeat" | json_get wake_consumer reason)" \
  "no lock holder means the home's supervision model is unknown"
assert_equals "None" "$(printf '%s' "$nobeat" | json_get wake_consumer beacon_age_seconds)" \
  "a beacon that does not exist has no age"

# The intended caller (HTTP backend, ssh host fm-inbox.sh ready) does not set
# FM_SUPERVISION_MODEL. A live non-harness lock pid must not invent a model
# from the caller's own process tree.
home=$(make_home ready-no-override)
printf '%s\n' "$$" > "$home/state/.lock"
touch "$home/state/.last-watcher-beat"
no_override=$(run_inbox "$home" ready) || fail "ready should succeed with no model override"
assert_equals "unknown" "$(printf '%s' "$no_override" | json_get wake_consumer state)" \
  "without a lock-holder harness, wake-consumer is unknown"
assert_equals "supervision-model-unknown-for-home" \
  "$(printf '%s' "$no_override" | json_get wake_consumer reason)" \
  "the unknown reason names that the model could not be determined for this home"
can=$(printf '%s' "$no_override" | json_get can_receive)
assert_equals "unknown" "$can" "unknown lock plus unknown consumer is not can_receive true"

# A live lock holder whose ancestry names a known harness, plus a fresh
# beacon, is the yes path: the inspected home can receive work.
home=$(make_home ready-holder)
# A process whose ps comm is the harness name, so lock inspect and
# fm-harness.sh ancestry both classify it without PATH tricks.
perl -e '$0="claude"; sleep 60' &
holder_pid=$!
# Give ps a moment to report the renamed comm.
sleep 0.2
kill_holder() {
  kill "$holder_pid" 2>/dev/null || true
  wait "$holder_pid" 2>/dev/null || true
}
trap 'kill_holder; fm_test_cleanup' EXIT
printf '%s\n' "$holder_pid" > "$home/state/.lock"
touch "$home/state/.last-watcher-beat"
held=$(run_inbox "$home" ready) || fail "ready should succeed for a lock-holder harness"
assert_equals "held" "$(printf '%s' "$held" | python3 -c 'import json,sys; print(json.load(sys.stdin)["lock"]["state"])')" \
  "a live claude-named holder is a held lock"
assert_equals "healthy" "$(printf '%s' "$held" | json_get wake_consumer state)" \
  "lock-holder ancestry plus a fresh beacon is a healthy wake consumer"
assert_equals "True" "$(printf '%s' "$held" | json_get can_receive)" \
  "a held lock with a healthy wake consumer can receive work"
kill_holder
trap fm_test_cleanup EXIT
pass "readiness says unknown (or not-receivable) instead of inferring liveness from a lock"

# --- invalid input ----------------------------------------------------------

home=$(make_home invalid)
set +e
empty_out=$(run_inbox "$home" note --request-id x --json "   " 2>&1)
empty_code=$?
bad_out=$(run_inbox "$home" note --request-id '../etc/passwd' --json "nope" 2>&1)
bad_code=$?
# An empty request id must be refused, never treated as "no request id given":
# falling through to the non-idempotent path would make a retry a second note.
blank_out=$(run_inbox "$home" note --request-id '' --json "silently duplicated" 2>&1)
blank_code=$?
set -e
expect_code 1 "$empty_code" "empty body is still refused"
expect_code 1 "$bad_code" "path-like request ids are refused"
expect_code 1 "$blank_code" "an empty request id is refused, not ignored"
assert_contains "$empty_out" "empty" "empty-body refusal says the note was empty"
assert_contains "$bad_out" "invalid request id" "unsafe request ids are rejected by name"
assert_contains "$blank_out" "invalid request id" "an empty request id is rejected by name"
assert_equals "0" "$(count_notes "$home")" "refusals must not write a note"
pass "empty bodies and unsafe request ids are refused"

# The voice handover passes a raw transcript as the first argument, so a body
# that opens with a double dash is text, not an option.
home=$(make_home dash-body)
transcript="--- handover: ship the console backend --now"
dash_out=$(run_inbox "$home" note "$transcript") \
  || fail "a note body opening with dashes should be queued"
assert_contains "$dash_out" "queued " "a dash-leading body is queued like any other"
assert_equals "1" "$(count_notes "$home")" "a dash-leading body writes one note"
dash_body=$(run_inbox "$home" receipts --all-pending | python3 -c 'import json,sys
print(json.load(sys.stdin)["pending"][0]["body"])')
assert_equals "$transcript" "$dash_body" "the transcript is stored verbatim"
escaped=$(run_inbox "$home" note -- "--request-id is body text here") \
  || fail "-- should end option parsing"
assert_contains "$escaped" "queued " "-- escapes a body that looks like a flag"
pass "a note body that opens with a double dash is queued as text"

# --- drain still acks by moving the note ------------------------------------

home=$(make_home drain)
queued=$(run_inbox "$home" note "ack me") || fail "note for drain failed"
did=${queued#queued }
did=${did%%$'\n'*}
run_inbox "$home" reply "$did" "the answer" >/dev/null || fail "reply for drain failed"
run_inbox "$home" drain --ack "$did" >/dev/null || fail "drain --ack failed"
assert_absent "$home/state/inbox/$did.note" "acked note leaves pending"
assert_present "$home/state/inbox/handled/$did.note" "acked note is in handled"
pass "drain --ack still moves the note to handled"

# --- reply and note option parsing & help handling -------------------------

home=$(make_home reply-help)
note_out=$(run_inbox "$home" note "note for reply help") || fail "seed note failed"
nid=${note_out#queued }
nid=${nid%%$'\n'*}

# reply -h / --help prints usage and records nothing
help_reply_code=0
help_reply=$(run_inbox "$home" reply --help 2>&1) || help_reply_code=$?
expect_code 1 "$help_reply_code" "reply --help exits 1 with usage"
assert_contains "$help_reply" "usage: fm-inbox.sh reply" "reply --help outputs usage"

help_reply_id_code=0
help_reply_id=$(run_inbox "$home" reply "$nid" --help 2>&1) || help_reply_id_code=$?
expect_code 1 "$help_reply_id_code" "reply <id> --help exits 1 with usage"
assert_contains "$help_reply_id" "usage: fm-inbox.sh reply" "reply <id> --help outputs usage"

# verify no reply was recorded by the help call
assert_absent "$home/state/inbox/.replies/$nid" "reply --help must never record a reply"

# reply <id> --unknown is refused as an unknown option
unknown_reply_code=0
unknown_reply=$(run_inbox "$home" reply "$nid" --verbose "some text" 2>&1) || unknown_reply_code=$?
expect_code 1 "$unknown_reply_code" "reply <id> --unknown is refused"
assert_contains "$unknown_reply" "unknown option for reply" "refusal names unknown option"
assert_absent "$home/state/inbox/.replies/$nid" "unknown option refusal must never record a reply"

# reply <id> -- --help is accepted as raw body text via -- delimiter
run_inbox "$home" reply "$nid" -- "--help is the recorded answer" >/dev/null || fail "reply with -- delimiter failed"
assert_present "$home/state/inbox/.replies/$nid" "reply with -- is recorded"
reply_body=$(run_inbox "$home" receipts --all-replies | python3 -c 'import json,sys
print(json.load(sys.stdin)["replies"][0]["body"])')
assert_equals "--help is the recorded answer" "$reply_body" "reply body with leading dashes is preserved"

for leading_body in --help '--- Answer' -- -; do
  note_leading=$(run_inbox "$home" note "note for leading delimiter") || fail "seed note failed"
  nid_leading=${note_leading#queued }
  nid_leading=${nid_leading%%$'\n'*}
  run_inbox "$home" reply -- "$nid_leading" "$leading_body" </dev/null >/dev/null \
    || fail "reply with leading -- failed for $leading_body"
  recorded_body=$(run_inbox "$home" receipts --all-replies | python3 -c 'import json,sys
print(next(r["body"] for r in json.load(sys.stdin)["replies"] if r["id"] == sys.argv[1]))' "$nid_leading")
  assert_equals "$leading_body" "$recorded_body" "leading -- preserves literal reply text"
done

# stdin reply with leading dashes via -
note_stdin=$(run_inbox "$home" note "note for stdin reply") || fail "second seed note failed"
nid_stdin=${note_stdin#queued }
nid_stdin=${nid_stdin%%$'\n'*}
printf '%s\n' "--help from stdin" | run_inbox "$home" reply "$nid_stdin" - >/dev/null || fail "reply from stdin failed"
reply_stdin_body=$(run_inbox "$home" receipts --all-replies | python3 -c 'import json,sys
print([r for r in json.load(sys.stdin)["replies"] if r["id"] == "'"$nid_stdin"'"][0]["body"])')
assert_equals "--help from stdin" "$reply_stdin_body" "stdin reply with leading dashes is preserved"

pass "reply option parsing refuses unknown flags and handles --help without recording"

# --- optional message headers (about, thread, origin) on note and reply -----

home=$(make_home msg-headers)

# Without header flags, stored files and receipts stay identical to before.
plain_json=$(run_inbox "$home" note --json "plain without headers") \
  || fail "plain note without header flags failed"
plain_id=$(printf '%s' "$plain_json" | json_get id)
plain_file="$home/state/inbox/$plain_id.note"
! grep -qE '^(about|thread|origin)=' "$plain_file" \
  || fail "plain note must not write about/thread/origin headers"
run_inbox "$home" reply "$plain_id" "plain reply body" >/dev/null \
  || fail "plain reply without header flags failed"
! grep -qE '^(about|thread|origin)=' "$home/state/inbox/.replies/$plain_id" \
  || fail "plain reply must not write about/thread/origin headers"

plain_keys=$(run_inbox "$home" receipts --all-pending --all-replies | python3 -c 'import json,sys
data = json.load(sys.stdin)
note = next(n for n in data["pending"] if n["id"] == sys.argv[1])
reply = next(r for r in data["replies"] if r["id"] == sys.argv[1])
bad = [k for k in ("about", "thread", "origin") if k in note or k in note["reply"] or k in reply]
print(",".join(bad))' "$plain_id")
assert_equals "" "$plain_keys" \
  "receipts omit about, thread, and origin when absent on note and reply"
pass "omitting message header flags preserves existing file and receipts shape"

# Each header alone and all three together on note.
about_id=$(run_inbox "$home" note --about harbor-estate --json "about only" | json_get id)
thread_id=$(run_inbox "$home" note --thread "New booking screens" --json "thread only" | json_get id)
origin_id=$(run_inbox "$home" note --origin "1700000000-abc123" --json "origin only" | json_get id)
all_id=$(printf '%s' "all three from stdin" \
  | run_inbox "$home" note --about harbor-estate --thread "task=booking/1" \
      --origin "harbor-estate:1700000000-abc123" --json - | json_get id)

grep -qxF "about=harbor-estate" "$home/state/inbox/$about_id.note" \
  || fail "note --about writes about= header"
! grep -qE '^(thread|origin)=' "$home/state/inbox/$about_id.note" \
  || fail "note --about alone must not write thread or origin"
grep -qxF "thread=New booking screens" "$home/state/inbox/$thread_id.note" \
  || fail "note --thread writes thread= header"
! grep -qE '^(about|origin)=' "$home/state/inbox/$thread_id.note" \
  || fail "note --thread alone must not write about or origin"
grep -qxF "origin=1700000000-abc123" "$home/state/inbox/$origin_id.note" \
  || fail "note --origin writes origin= header"
! grep -qE '^(about|thread)=' "$home/state/inbox/$origin_id.note" \
  || fail "note --origin alone must not write about or thread"
grep -qxF "about=harbor-estate" "$home/state/inbox/$all_id.note" \
  || fail "all-headers note writes about="
grep -qxF "thread=task=booking/1" "$home/state/inbox/$all_id.note" \
  || fail "all-headers note writes thread= with = and /"
grep -qxF "origin=harbor-estate:1700000000-abc123" "$home/state/inbox/$all_id.note" \
  || fail "all-headers note writes origin="

# list prints only note bodies, never header lines.
list_hdr=$(run_inbox "$home" list) || fail "list with headered notes failed"
assert_contains "$list_hdr" "all three from stdin" "list shows body of headered note"
case "$list_hdr" in
  *"about=harbor-estate"*) fail "list must not print header lines" ;;
esac

# -- escapes body text that starts with a header flag name.
esc_id=$(run_inbox "$home" note --json -- "--about literal body" | json_get id)
! grep -q '^about=' "$home/state/inbox/$esc_id.note" \
  || fail "-- must stop header flag parsing on note"

# Reply does NOT inherit headers from the note it answers, and stores each
# header alone or all together only when explicitly given.
run_inbox "$home" reply "$all_id" "no headers on reply" >/dev/null \
  || fail "plain reply to headered note failed"
! grep -qE '^(about|thread|origin)=' "$home/state/inbox/.replies/$all_id" \
  || fail "reply must not inherit headers from its note"

run_inbox "$home" reply --about garden-estate "$about_id" "reply about only" >/dev/null \
  || fail "reply --about failed"
run_inbox "$home" reply --thread "reply-thread" "$thread_id" "reply thread only" >/dev/null \
  || fail "reply --thread failed"
run_inbox "$home" reply --origin "orig-reply-1" "$origin_id" "reply origin only" >/dev/null \
  || fail "reply --origin failed"
printf '%s' "reply with all three" \
  | run_inbox "$home" reply --about garden-estate --thread "review/2" \
      --origin "orig-all" --json "$esc_id" - >/dev/null \
  || fail "reply with all three headers from stdin failed"

# Move all_id to handled/ so receipts checks both pending and handled notes.
run_inbox "$home" drain --ack "$all_id" >/dev/null || fail "drain --ack of headered note failed"

hdr_check=$(run_inbox "$home" receipts --all-pending --all-handled --all-replies | python3 -c '
import json, sys
data = json.load(sys.stdin)
pending = {n["id"]: n for n in data["pending"]}
handled = {n["id"]: n for n in data["handled"]}
replies = {r["id"]: r for r in data["replies"]}
about_id, thread_id, origin_id, all_id, esc_id = sys.argv[1:6]

def hdrs(obj):
    return {k: obj[k] for k in ("about", "thread", "origin") if k in obj}

assert hdrs(pending[about_id]) == {"about": "harbor-estate"}, pending[about_id]
assert hdrs(pending[thread_id]) == {"thread": "New booking screens"}, pending[thread_id]
assert hdrs(pending[origin_id]) == {"origin": "1700000000-abc123"}, pending[origin_id]
assert hdrs(handled[all_id]) == {
    "about": "harbor-estate",
    "thread": "task=booking/1",
    "origin": "harbor-estate:1700000000-abc123",
}, handled[all_id]
assert hdrs(pending[esc_id]) == {}, pending[esc_id]
assert pending[esc_id]["body"] == "--about literal body", pending[esc_id]

assert hdrs(handled[all_id]["reply"]) == {}, handled[all_id]["reply"]
assert hdrs(replies[all_id]) == {}, replies[all_id]

assert hdrs(pending[about_id]["reply"]) == {"about": "garden-estate"}, pending[about_id]["reply"]
assert hdrs(replies[about_id]) == {"about": "garden-estate"}, replies[about_id]

assert hdrs(pending[thread_id]["reply"]) == {"thread": "reply-thread"}, pending[thread_id]["reply"]
assert hdrs(replies[thread_id]) == {"thread": "reply-thread"}, replies[thread_id]

assert hdrs(pending[origin_id]["reply"]) == {"origin": "orig-reply-1"}, pending[origin_id]["reply"]
assert hdrs(replies[origin_id]) == {"origin": "orig-reply-1"}, replies[origin_id]

expected_all_reply = {"about": "garden-estate", "thread": "review/2", "origin": "orig-all"}
assert hdrs(pending[esc_id]["reply"]) == expected_all_reply, pending[esc_id]["reply"]
assert hdrs(replies[esc_id]) == expected_all_reply, replies[esc_id]
print("ok")
' "$about_id" "$thread_id" "$origin_id" "$all_id" "$esc_id")
assert_equals "ok" "$hdr_check" \
  "receipts return exact about/thread/origin fields on pending, handled, and replies without inheritance"
pass "about, thread, and origin work individually and together on note and reply without inheritance"

# Old records without the new headers (both notes and replies) stay readable.
home=$(make_home legacy-headers)
mkdir -p "$home/state/inbox/handled" "$home/state/inbox/.replies"
old_pending="1700000000-oldpend"
old_handled="1700000000-oldhand"
printf 'id=%s\nat=2025-12-01T00:00:00Z\nsource=text\n--\nold pending body\n' \
  "$old_pending" > "$home/state/inbox/$old_pending.note"
printf 'id=%s\nat=2025-12-01T00:00:00Z\nsource=text\n--\nold handled body\n' \
  "$old_handled" > "$home/state/inbox/handled/$old_handled.note"
printf 'id=%s\nat=2025-12-01T00:01:00Z\nseq=1\n--\nold reply body\n' \
  "$old_handled" > "$home/state/inbox/.replies/$old_handled"
old_check=$(run_inbox "$home" receipts --all-pending --all-handled --all-replies | python3 -c '
import json, sys
data = json.load(sys.stdin)
assert len(data["pending"]) == 1 and data["pending"][0]["body"] == "old pending body"
assert len(data["handled"]) == 1 and data["handled"][0]["body"] == "old handled body"
assert len(data["replies"]) == 1 and data["replies"][0]["body"] == "old reply body"
for obj in (data["pending"][0], data["handled"][0], data["handled"][0]["reply"], data["replies"][0]):
    for k in ("about", "thread", "origin"):
        assert k not in obj, (k, obj)
print("ok")
')
assert_equals "ok" "$old_check" "legacy notes and replies without new headers stay readable"
pass "old notes and replies without message headers stay readable"

# Refused header values on note and reply: nothing is written on refusal.
home=$(make_home invalid-headers)
ok_128=$(printf 'a%.0s' $(seq 1 128))
too_long=$(printf 'a%.0s' $(seq 1 129))
valid_bound=$(run_inbox "$home" note --about "$ok_128" --thread "$ok_128" --origin "$ok_128" --json "at bound") \
  || fail "128-byte header values should be accepted"
bound_id=$(printf '%s' "$valid_bound" | json_get id)
assert_equals "1" "$(count_notes "$home")" "boundary test note created"
assert_equals "1" "$(count_wakes "$home")" "boundary test wake created"

for flag in --about --thread --origin; do
  for bad_case in \
    "empty:" \
    "blank:   " \
    "lf:harbor"$'\n'"request_id=forged" \
    "delim:harbor"$'\n'"--"$'\n'"forged body" \
    "cr:harbor"$'\r'"forged" \
    "nel:harbor"$'\xc2\x85'"forged" \
    "ls:harbor"$'\xe2\x80\xa8'"forged" \
    "tab:harbor"$'\t'"forged" \
    "bel:harbor"$'\x07'"forged" \
    "esc:harbor"$'\x1b'"[31m" \
    "del:harbor"$'\x7f'"forged" \
    "c1:harbor"$'\xc2\x9b'"forged" \
    "long:$too_long"
  do
    label=${bad_case%%:*}
    val=${bad_case#*:}

    set +e
    note_err=$(run_inbox "$home" note "$flag" "$val" "should not save" 2>&1)
    note_rc=$?
    reply_err=$(run_inbox "$home" reply "$flag" "$val" "$bound_id" "should not reply" 2>&1)
    reply_rc=$?
    set -e
    expect_code 1 "$note_rc" "note refuses $flag ($label)"
    expect_code 1 "$reply_rc" "reply refuses $flag ($label)"
    assert_contains "$note_err" "invalid $flag value" "note refusal names $flag ($label)"
    assert_contains "$reply_err" "invalid $flag value" "reply refusal names $flag ($label)"
  done

  set +e
  miss_note=$(run_inbox "$home" note "$flag" 2>&1)
  miss_note_rc=$?
  miss_reply=$(run_inbox "$home" reply "$flag" 2>&1)
  miss_reply_rc=$?
  set -e
  expect_code 1 "$miss_note_rc" "note refuses missing value for $flag"
  expect_code 1 "$miss_reply_rc" "reply refuses missing value for $flag"
  assert_contains "$miss_note" "usage: fm-inbox.sh note" "missing $flag on note prints usage"
  assert_contains "$miss_reply" "usage: fm-inbox.sh reply" "missing $flag on reply prints usage"
done

assert_equals "1" "$(count_notes "$home")" "refused header values on note write no extra notes"
assert_equals "1" "$(count_wakes "$home")" "refused header values on note write no extra wakes"
assert_absent "$home/state/inbox/.replies/$bound_id" \
  "refused header values on reply write no reply"
assert_absent "$home/state/inbox/.replies/.seq" \
  "refused header values on reply do not advance or create the reply sequence"
pass "newlines, control characters, empty, and over-long header values are refused before any write"

# Repeated request id with differing or omitted headers keeps the original note.
home=$(make_home replay-headers)
r1_first=$(run_inbox "$home" note --request-id hdr-rid-1 \
  --about harbor-estate --thread booking-screens --origin orig-1 \
  --json "first body") || fail "first request-id note with headers failed"
r1_id=$(printf '%s' "$r1_first" | json_get id)
assert_equals "created" "$(printf '%s' "$r1_first" | json_get outcome)" "first call creates note"

r1_diff=$(run_inbox "$home" note --request-id hdr-rid-1 \
  --about garden-estate --thread other-thread --origin orig-2 \
  --json "first body") || fail "replay with differing headers should succeed"
assert_equals "replay" "$(printf '%s' "$r1_diff" | json_get outcome)" \
  "repeat with differing headers is a replay"
assert_equals "$r1_id" "$(printf '%s' "$r1_diff" | json_get id)" \
  "replay with differing headers returns the original note id"

r1_none=$(run_inbox "$home" note --request-id hdr-rid-1 --json "first body") \
  || fail "replay without headers should succeed"
assert_equals "replay" "$(printf '%s' "$r1_none" | json_get outcome)" \
  "repeat omitting headers is a replay"
assert_equals "$r1_id" "$(printf '%s' "$r1_none" | json_get id)" \
  "replay omitting headers returns the original note id"

# Replay with an invalid header value is still refused before returning replay.
set +e
r1_bad=$(run_inbox "$home" note --request-id hdr-rid-1 --about $'bad\nval' --json "first body" 2>&1)
r1_bad_rc=$?
set -e
expect_code 1 "$r1_bad_rc" "replay with an invalid header value is still refused"
assert_contains "$r1_bad" "invalid --about value" "invalid header on replay is rejected by name"

# Original plain note keeps no headers even when a replay supplies them.
r2_first=$(run_inbox "$home" note --request-id hdr-rid-2 --json "plain first") \
  || fail "plain request-id note failed"
r2_id=$(printf '%s' "$r2_first" | json_get id)
r2_added=$(run_inbox "$home" note --request-id hdr-rid-2 --about harbor-estate --json "plain first") \
  || fail "replay adding headers should succeed"
assert_equals "replay" "$(printf '%s' "$r2_added" | json_get outcome)" \
  "repeat adding headers is a replay"
assert_equals "$r2_id" "$(printf '%s' "$r2_added" | json_get id)" \
  "replay adding headers returns original id"

# Crash-window reservation without a published note writes headers on retry.
mkdir -p "$home/state/inbox/.requests"
crash_hdr_id="1700000000-crashhdr"
printf '%s\n' "$crash_hdr_id" > "$home/state/inbox/.requests/crash-hdr"
crash_hdr_out=$(run_inbox "$home" note --request-id crash-hdr \
  --about harbor-estate --thread crash-thread --origin crash-orig \
  --json "recovered with headers") || fail "crash-window retry with headers failed"
assert_equals "replay" "$(printf '%s' "$crash_hdr_out" | json_get outcome)" \
  "crash-window completion reports replay"
assert_equals "$crash_hdr_id" "$(printf '%s' "$crash_hdr_out" | json_get id)" \
  "crash-window completion reuses reserved id"

replay_check=$(run_inbox "$home" receipts --all-pending | python3 -c '
import json, sys
rows = {n["id"]: n for n in json.load(sys.stdin)["pending"]}
r1_id, r2_id, crash_id = sys.argv[1:4]
def hdrs(obj):
    return {k: obj[k] for k in ("about", "thread", "origin") if k in obj}
assert hdrs(rows[r1_id]) == {
    "about": "harbor-estate",
    "thread": "booking-screens",
    "origin": "orig-1",
}, rows[r1_id]
assert hdrs(rows[r2_id]) == {}, rows[r2_id]
assert hdrs(rows[crash_id]) == {
    "about": "harbor-estate",
    "thread": "crash-thread",
    "origin": "crash-orig",
}, rows[crash_id]
print("ok")
' "$r1_id" "$r2_id" "$crash_hdr_id")
assert_equals "ok" "$replay_check" \
  "replays preserve original headers and crash-window completion stores retry headers"
assert_equals "3" "$(count_notes "$home")" "replays create no duplicate notes"
assert_equals "3" "$(count_wakes "$home")" "replays append no duplicate wakes"
pass "repeated request id preserves original headers on replay and writes headers on crash-window recovery"
