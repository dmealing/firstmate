#!/usr/bin/env bash
# Behavior tests for the supervision host's dialog mirror (bin/fm-host-mirror.sh,
# docs/supervision-host.md "The dialog mirror"): its writers, driven through the
# tracked hook registrations each primary harness runs, and its feed.
#
# Every writer runs as a child of a fake harness (a bash symlink named
# "claude") whose pid is the home's session lock, from a git checkout that
# passes the primary-scope check, exactly as a primary's own hook runs. Hook
# payloads are the shapes measured from the real harnesses
# (docs/supervision-host.md "The dialog mirror").
# shellcheck disable=SC2016 # single-quoted scripts expand inside their own shells
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

MIRROR="$ROOT/bin/fm-host-mirror.sh"
command -v jq >/dev/null 2>&1 || { printf 'skip: jq absent\n'; exit 0; }

TMP_ROOT=$(fm_test_tmproot fm-host-mirror)
FAKEBIN=$(fm_fakebin "$TMP_ROOT/fakebin")
ln -s /bin/bash "$FAKEBIN/claude"
FAKE_CLAUDE="$FAKEBIN/claude"
trap fm_test_cleanup EXIT
unset FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE CLAUDE_PROJECT_DIR CURSOR_PROJECT_DIR

# A primary checkout: git, AGENTS.md, and this repo's bin.
PRIMARY_ROOT="$TMP_ROOT/primary"
mkdir -p "$PRIMARY_ROOT"
git init -q "$PRIMARY_ROOT"
: > "$PRIMARY_ROOT/AGENTS.md"
ln -s "$ROOT/bin" "$PRIMARY_ROOT/bin"

make_home() {  # <name> [1 (empty config/supervision-host) | 0 (none) | off (config/supervision-host-off)]
  local home="$TMP_ROOT/$1"
  mkdir -p "$home/state" "$home/config"
  case "${2:-1}" in
    1) : > "$home/config/supervision-host" ;;
    off) : > "$home/config/supervision-host-off" ;;
  esac
  printf '%s\n' "$home"
}

# Run a shell script as the lock-owning primary session of <home>: the script
# runs under the fake harness whose pid it records as the session lock.
as_session() {  # <home> <script>
  FM_HOME="$1" PRIMARY_ROOT="$PRIMARY_ROOT" MIRROR="$MIRROR" "$FAKE_CLAUDE" -c \
    'printf "%s\n" "$$" > "$FM_HOME/state/.lock"; '"$2"
}

# The command string one tracked registration runs.
claude_cmd() { jq -r --arg e "$1" '.hooks[$e][].hooks[] | select(.command | contains("fm-host-mirror.sh")) | .command' "$ROOT/.claude/settings.json"; }
cursor_cmd() { jq -r --arg e "$1" '.hooks[$e][] | select(.command | contains("fm-host-mirror.sh")) | .command' "$ROOT/.cursor/hooks.json"; }
agy_stop_cmd() { jq -r '.firstmate.Stop[0].command' "$ROOT/.agents/hooks.json"; }

# Inside an as_session script: one Claude prompt-submit (captain) or Stop
# (main) hook payload carrying <text>, through the mirror's hook writer.
SAY='say() {  # <captain|main> <text> [<id>]
  if [ "$1" = captain ]; then
    jq -cn --arg t "$2" --arg id "${3:-}" "{hook_event_name: \"UserPromptSubmit\", prompt_id: \$id, prompt: \$t}"
  else
    jq -cn --arg t "$2" --arg id "${3:-}" "{hook_event_name: \"Stop\", prompt_id: \$id, last_assistant_message: \$t}"
  fi | FM_ROOT_OVERRIDE="$PRIMARY_ROOT" "$MIRROR" hook claude
}
'

mode_of() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }

entries() {  # <home> -> "<tag>|<text>" per entry
  jq -r '"\(.tag)|\(.text)"' "$1/state/.host-mirror.jsonl" 2>/dev/null
}

test_every_harness_registration_writes_the_mirror() {
  local home out
  home=$(make_home harnesses)
  CLAUDE_PROMPT=$(claude_cmd UserPromptSubmit) CLAUDE_STOP=$(claude_cmd Stop) \
  CURSOR_PROMPT=$(cursor_cmd beforeSubmitPrompt) CURSOR_RESPONSE=$(cursor_cmd afterAgentResponse) \
  as_session "$home" '
    run() { printf "%s" "$2" | env CLAUDE_PROJECT_DIR="$PRIMARY_ROOT" CURSOR_PROJECT_DIR="$PRIMARY_ROOT" \
      bash -c "cd \"$PRIMARY_ROOT\" && $1"; }
    run "$CLAUDE_PROMPT" "{\"hook_event_name\":\"UserPromptSubmit\",\"prompt_id\":\"c1\",\"prompt\":\"claude captain\"}"
    run "$CLAUDE_STOP" "{\"hook_event_name\":\"Stop\",\"prompt_id\":\"c1\",\"last_assistant_message\":\"claude main\"}"
    run "$CURSOR_PROMPT" "{\"hook_event_name\":\"beforeSubmitPrompt\",\"generation_id\":\"u1\",\"prompt\":\"cursor captain\",\"cursor_version\":\"x\"}"
    run "$CURSOR_RESPONSE" "{\"hook_event_name\":\"afterAgentResponse\",\"generation_id\":\"u1\",\"text\":\"cursor main\",\"cursor_version\":\"x\"}"
  ' || fail "a tracked mirror hook failed"
  out=$(entries "$home")
  assert_equals "captain|claude captain
main|claude main
captain|cursor captain
main|cursor main" "$out" "every tracked registration must write its captain prompt and main reply, in order"
  pass "mirror: the Claude and Cursor registrations each write the captain's prompt and main's reply"
}

# Non-host invariance: on a home opted out by config/supervision-host-off, every
# tracked mirror registration prints nothing and leaves the home's state
# byte-for-byte as it was, even for the lock-owning primary session in a
# primary checkout.
test_home_that_opted_out_is_untouched() {
  local home before after
  home=$(make_home opted-out off)
  printf 'working: demo\n' > "$home/state/demo.status"
  # The fixture's own session lock is written by as_session, not by a writer.
  snapshot() { (cd "$1/state" && find . -type f ! -name .lock | LC_ALL=C sort | while IFS= read -r f; do printf '%s %s\n' "$f" "$(cksum < "$f")"; done); }
  before=$(snapshot "$home")
  CLAUDE_PROMPT=$(claude_cmd UserPromptSubmit) CLAUDE_STOP=$(claude_cmd Stop) \
  CURSOR_PROMPT=$(cursor_cmd beforeSubmitPrompt) CURSOR_RESPONSE=$(cursor_cmd afterAgentResponse) \
  as_session "$home" '
    run() { printf "%s" "$2" | env CLAUDE_PROJECT_DIR="$PRIMARY_ROOT" CURSOR_PROJECT_DIR="$PRIMARY_ROOT" \
      bash -c "cd \"$PRIMARY_ROOT\" && $1"; }
    run "$CLAUDE_PROMPT" "{\"hook_event_name\":\"UserPromptSubmit\",\"prompt\":\"hello\"}"
    run "$CURSOR_PROMPT" "{\"hook_event_name\":\"beforeSubmitPrompt\",\"prompt\":\"hello\",\"cursor_version\":\"x\"}"
    run "$CLAUDE_STOP" "{\"hook_event_name\":\"Stop\",\"last_assistant_message\":\"hi\"}"
    run "$CURSOR_RESPONSE" "{\"hook_event_name\":\"afterAgentResponse\",\"text\":\"hi\",\"cursor_version\":\"x\"}"
  ' > "$home/writers.out" 2>&1 || fail "a mirror registration failed on a home that opted out: $(cat "$home/writers.out")"
  [ ! -s "$home/writers.out" ] || fail "a mirror registration printed on a home that opted out: $(cat "$home/writers.out")"
  after=$(snapshot "$home")
  assert_equals "$before" "$after" "a mirror writer changed the state of a home that opted out"
  pass "mirror: a home opted out by config/supervision-host-off is untouched by every tracked mirror registration"
}

# Default-on for Claude: with no config/supervision-host, the Claude
# registrations write the mirror, while Cursor's stay file-gated and write
# nothing.
test_home_without_the_file_mirrors_only_claude() {
  local home out
  home=$(make_home without-file 0)
  CLAUDE_PROMPT=$(claude_cmd UserPromptSubmit) CLAUDE_STOP=$(claude_cmd Stop) \
  CURSOR_PROMPT=$(cursor_cmd beforeSubmitPrompt) CURSOR_RESPONSE=$(cursor_cmd afterAgentResponse) \
  as_session "$home" '
    run() { printf "%s" "$2" | env CLAUDE_PROJECT_DIR="$PRIMARY_ROOT" CURSOR_PROJECT_DIR="$PRIMARY_ROOT" \
      bash -c "cd \"$PRIMARY_ROOT\" && $1"; }
    run "$CLAUDE_PROMPT" "{\"hook_event_name\":\"UserPromptSubmit\",\"prompt_id\":\"c1\",\"prompt\":\"claude captain\"}"
    run "$CLAUDE_STOP" "{\"hook_event_name\":\"Stop\",\"prompt_id\":\"c1\",\"last_assistant_message\":\"claude main\"}"
    run "$CURSOR_PROMPT" "{\"hook_event_name\":\"beforeSubmitPrompt\",\"generation_id\":\"u1\",\"prompt\":\"cursor captain\",\"cursor_version\":\"x\"}"
    run "$CURSOR_RESPONSE" "{\"hook_event_name\":\"afterAgentResponse\",\"generation_id\":\"u1\",\"text\":\"cursor main\",\"cursor_version\":\"x\"}"
  ' || fail "a tracked mirror hook failed"
  out=$(entries "$home")
  assert_equals "captain|claude captain
main|claude main" "$out" "only the Claude registrations may write the mirror on a home without the file"
  pass "mirror: without config/supervision-host the Claude registrations write the mirror and Cursor's stay inert"
}

test_writers_are_inert_on_a_home_that_opted_out() {
  local home crew out
  home=$(make_home opted-out-writer off)
  as_session "$home" '
    printf "%s" "{\"hook_event_name\":\"UserPromptSubmit\",\"prompt\":\"hello\"}" | "$MIRROR" hook claude
  ' || fail "an inert writer failed"
  assert_absent "$home/state/.host-mirror.jsonl" "a home opted out by config/supervision-host-off must mirror nothing"
  crew="$TMP_ROOT/crew-worktree"
  mkdir -p "$crew"
  out=$(printf '%s' '{"hook_event_name":"UserPromptSubmit","prompt":"hello"}' | FM_HOME="$crew" "$MIRROR" hook claude 2>&1)
  [ -z "$out" ] || fail "an inert writer printed: $out"
  assert_absent "$crew/state" "an inert writer must create nothing in a home without config/ or state/"
  pass "mirror: writers stay silent and write nothing on a home that opted out or has no state"
}

test_operational_foreign_and_unowned_input_is_dropped() {
  local home other
  home=$(make_home dropped)
  as_session "$home" '
    printf "%s" "{\"hook_event_name\":\"UserPromptSubmit\",\"prompt\":\"\342\201\243FIRSTMATE_OP: v1 watcher: signal: demo.status\"}" \
      | FM_ROOT_OVERRIDE="$PRIMARY_ROOT" "$MIRROR" hook claude
    printf "%s" "{\"hook_event_name\":\"UserPromptSubmit\",\"prompt\":\"from cursor\",\"cursor_version\":\"x\"}" \
      | FM_ROOT_OVERRIDE="$PRIMARY_ROOT" "$MIRROR" hook claude
    printf "%s" "{\"hook_event_name\":\"PreToolUse\",\"prompt\":\"not dialog\"}" \
      | FM_ROOT_OVERRIDE="$PRIMARY_ROOT" "$MIRROR" hook claude
    printf "%s" "{\"hook_event_name\":\"UserPromptSubmit\",\"prompt\":\"\\n\\n<task-notification>\\n<summary>Stop hook feedback</summary>\\n</task-notification>\"}" \
      | FM_ROOT_OVERRIDE="$PRIMARY_ROOT" "$MIRROR" hook claude
    printf "%s" "{\"hook_event_name\":\"UserPromptSubmit\",\"prompt\":\"kept\"}" \
      | FM_ROOT_OVERRIDE="$PRIMARY_ROOT" "$MIRROR" hook claude
  ' || fail "a writer failed"
  assert_equals "captain|kept" "$(entries "$home")" \
    "operational input, a harness-started turn, a Cursor payload on the Claude registration, and a non-dialog event must not be mirrored"

  other=$(make_home unowned)
  sleep 30 &
  printf '%s\n' "$!" > "$other/state/.lock"
  printf '%s' '{"hook_event_name":"UserPromptSubmit","prompt":"not the owner"}' \
    | FM_HOME="$other" FM_ROOT_OVERRIDE="$PRIMARY_ROOT" "$FAKE_CLAUDE" -c '"$0" hook claude' "$MIRROR"
  kill "$(cat "$other/state/.lock")" 2>/dev/null || true
  assert_absent "$other/state/.host-mirror.jsonl" "a session that does not hold the fleet lock must mirror nothing"
  pass "mirror: operational input, a harness-started turn, a foreign host's payload, other events, and a session without the lock are never mirrored"
}

# Dialog is recorded as said: a line ending in spaces, blank lines, and
# indentation inside a message survive, and only the whitespace at the very
# end of the message is trimmed.
test_internal_whitespace_is_recorded_verbatim() {
  local home
  home=$(make_home whitespace)
  as_session "$home" "$SAY"'
    say captain "$(printf "first line  \n\n  second line\t\nthird  \n \n")" p1
    say main "$(printf "reply line \n    indented\n\nlast")"$(printf " \n\t ") p1
  ' || fail "a writer failed"
  assert_equals "$(printf 'first line  \n\n  second line\t\nthird')" \
    "$(jq -r 'select(.tag == "captain") | .text' "$home/state/.host-mirror.jsonl")" \
    "a captain prompt must keep its internal whitespace and lose only its trailing whitespace"
  assert_equals "$(printf 'reply line \n    indented\n\nlast')" \
    "$(jq -r 'select(.tag == "main") | .text' "$home/state/.host-mirror.jsonl")" \
    "a main reply must keep its internal whitespace and lose only its trailing whitespace"
  [ "$(jq -j 'select(.tag == "captain") | .text' "$home/state/.host-mirror.jsonl" | tail -c 1)" = d ] \
    || fail "the trailing whitespace at the end of a message must be trimmed"
  pass "mirror: a captain prompt and a main reply keep their internal whitespace and newlines verbatim"
}

test_entries_are_deduplicated_and_capped() {
  local home long text kept
  home=$(make_home capped)
  long=$(awk 'BEGIN { for (i = 0; i < 5000; i++) printf "x" }')
  LONG=$long as_session "$home" "$SAY"'
    for n in 1 2; do printf "%s" "{\"hook_event_name\":\"UserPromptSubmit\",\"prompt_id\":\"p1\",\"prompt\":\"once\"}" \
      | FM_ROOT_OVERRIDE="$PRIMARY_ROOT" "$MIRROR" hook claude; done
    say main "$LONG" long
  ' || fail "a writer failed"
  [ "$(grep -c '"text":"once"' "$home/state/.host-mirror.jsonl")" -eq 1 ] || fail "an entry whose id is already recorded must not be appended again"
  text=$(jq -r 'select(.id == "long") | .text' "$home/state/.host-mirror.jsonl")
  kept=$(printf '%s' "$text" | tr -cd x | wc -c | tr -d ' ')
  assert_contains "$text" "[mirror truncated: $((5000 - kept)) characters omitted]" "a long entry must be capped with a truncation note naming what it left out"
  [ "${#text}" -eq 4000 ] || fail "a capped entry must hold 4000 characters with its note, got ${#text}"
  pass "mirror: a repeated entry is recorded once, and a long entry keeps its head and tail within the cap"
}

# A turn that continues after a blocked Stop fires Stop again under the same
# prompt id with its real final reply: only an identical repeat is dropped.
test_a_different_reply_under_the_same_id_is_recorded() {
  local home
  home=$(make_home same-id-reply)
  as_session "$home" "$SAY"'
    say captain "the real final answer" p1
    say main "interim reply before the guard blocked" p1
    say main "the real final answer" p1
    say main "the real final answer" p1
    say main "the real final answer" p2
  ' || fail "a writer failed"
  assert_equals "captain|the real final answer
main|interim reply before the guard blocked
main|the real final answer
main|the real final answer" "$(entries "$home")" \
    "deduplication must preserve different text, tags, and ids, while recording an identical repeat only once"
  pass "mirror: reply deduplication preserves different text, tags, and ids, while recording an identical repeat once"
}

# Presentation can be identical while the uncapped reply changes. Exercise
# both tracked writers, including the transition from records without a raw
# identity, after the first reply has already advanced the feed cursor.
test_equal_capped_replies_keep_their_uncapped_identity() {
  local harness legacy home mirror
  for harness in claude cursor; do
    for legacy in no yes; do
      home=$(make_home "raw-identity-$harness-$legacy")
      mirror="$home/state/.host-mirror.jsonl"
      HARNESS=$harness LEGACY=$legacy \
      RESPONSE_CMD=$(if [ "$harness" = claude ]; then claude_cmd Stop; else cursor_cmd afterAgentResponse; fi) \
      as_session "$home" '
        run() {
          env CLAUDE_PROJECT_DIR="$PRIMARY_ROOT" CURSOR_PROJECT_DIR="$PRIMARY_ROOT" \
            bash -c "$RESPONSE_CMD" < "$FM_HOME/$1.json"
        }
        for middle in A B; do
          jq -cn --arg middle "$middle" --arg harness "$HARNESS" '\''
            ("H" * 2500 + $middle * 1000 + "T" * 2500) as $text
            | if $harness == "claude" then
                {hook_event_name: "Stop", prompt_id: "same-id", last_assistant_message: $text}
              else
                {hook_event_name: "afterAgentResponse", generation_id: "same-id", text: $text, cursor_version: "x"}
              end'\'' > "$FM_HOME/$middle.json"
        done
        run A
        if [ "$LEGACY" = yes ]; then
          jq -c "{seq, epoch, key, id, tag, text}" "$FM_HOME/state/.host-mirror.jsonl" > "$FM_HOME/legacy.jsonl"
          mv "$FM_HOME/legacy.jsonl" "$FM_HOME/state/.host-mirror.jsonl"
        fi
        "$MIRROR" check || exit 1
        "$MIRROR" feed s1 new > "$FM_HOME/feed.first" && "$MIRROR" commit || exit 1
        run B
        "$MIRROR" feed s1 resume > "$FM_HOME/feed.final" && "$MIRROR" commit || exit 1
        # Trailing whitespace is normalized before reply identity is compared.
        jq '\''if .text then .text += " \n\t" else .last_assistant_message += " \n\t" end'\'' \
          "$FM_HOME/B.json" > "$FM_HOME/repeat.json"
        run repeat
        "$MIRROR" check || exit 1
        "$MIRROR" feed s1 resume > "$FM_HOME/feed.repeat"
      ' || fail "$harness writer or feed failed with legacy=$legacy"
      assert_equals "2" "$(jq -s 'length' "$mirror")" \
        "$harness must retain both uncapped replies and suppress an identical final callback with legacy=$legacy"
      jq -se 'all(.tag == "main" and .id == "same-id" and (.text | length) == 4000)
        and (.[0].text == .[1].text)' "$mirror" >/dev/null \
        || fail "$harness replies must have identical capped text with legacy=$legacy"
      [ -s "$home/feed.first" ] || fail "$harness first reply must remain feedable with legacy=$legacy"
      assert_equals "$(cat "$home/feed.first")" "$(cat "$home/feed.final")" \
        "$harness must feed the distinct final event even when its capped text is unchanged with legacy=$legacy"
      assert_contains "$(cat "$home/feed.final")" "[mirror truncated:" "the feed must preserve capping"
      assert_equals "" "$(cat "$home/feed.repeat")" "$harness must not feed the identical final callback twice"
    done
  done
  pass "mirror: Claude and Cursor keep distinct uncapped replies, deduplicate normalized repeats, and conservatively accept legacy records"
}

# A hook id names an entry only within one main session: a later session
# reusing it is new dialog.
test_a_later_session_may_reuse_an_entry_id() {
  local home
  home=$(make_home reused-id)
  as_session "$home" "$SAY"'say captain "the same ask" p1' || fail "the first session failed"
  as_session "$home" "$SAY"'
    say captain "the same ask" p1
    "$MIRROR" feed s1 new > "$FM_HOME/feed.second"
  ' || fail "the second session failed"
  assert_equals "[captain] the same ask" "$(cat "$home/feed.second")" \
    "a later session's entry must be recorded even when an earlier session used its id"
  pass "mirror: an entry id already recorded by an earlier main session does not drop a later session's dialog"
}

# A write that fails partway (here a file-size limit, as a full disk would)
# must leave the mirror as it was, print nothing, and let later dialog land.
test_a_failed_append_leaves_the_mirror_valid() {
  local home
  home=$(make_home failed-append)
  as_session "$home" "$SAY"'
    say captain "asked before the disk filled" p1
    big=$(awk "BEGIN { for (i = 0; i < 3000; i++) printf \"z\" }")
    (ulimit -f 1; trap "" XFSZ; say main "$big" p1) > "$FM_HOME/full.out" 2>&1
    printf "%s\n" "$?" > "$FM_HOME/full.rc"
    say captain "asked once space returned" p2
    "$MIRROR" feed s1 new > "$FM_HOME/feed.after"
  ' || fail "the mirror did not stay valid across a failed append"
  assert_equals "0" "$(cat "$home/full.rc")" "a failed append must still exit 0"
  assert_equals "" "$(cat "$home/full.out")" "a failed append must print nothing"
  assert_equals "[captain] asked before the disk filled
[captain] asked once space returned" "$(cat "$home/feed.after")" \
    "a failed append must record nothing and leave later dialog feedable"
  [ -z "$(find "$home/state" -name '.host-mirror.jsonl.tmp.*')" ] || fail "a failed append left its temporary file"
  pass "mirror: a failed append leaves the mirror valid, prints nothing, and later dialog still lands"
}

test_mirror_is_owner_only_under_an_open_umask() {
  local home mirror
  home=$(make_home private)
  mirror="$home/state/.host-mirror.jsonl"
  (umask 022; as_session "$home" "$SAY"'say captain "keep this between us" p1') || fail "a writer failed"
  [ "$(mode_of "$mirror")" = 600 ] || fail "a new mirror must be owner-only, got $(mode_of "$mirror")"
  chmod 644 "$mirror"
  (umask 022; as_session "$home" "$SAY"'say main "understood" p1') || fail "a writer failed"
  [ "$(mode_of "$mirror")" = 600 ] || fail "an existing readable mirror must be owner-only after an append, got $(mode_of "$mirror")"
  [ "$(entries "$home" | wc -l | tr -d ' ')" -eq 2 ] || fail "both entries must be recorded: $(entries "$home")"
  pass "mirror: the captain's dialog lands only in an owner-only mirror, even when the file already existed readable by others"
}

# A jq on PATH that appends its own argv to $FM_HOME/jq-argv.log, then runs
# the real jq.
JQ_SHIM="$TMP_ROOT/jq-shim"
mkdir -p "$JQ_SHIM"
{
  printf '#!/usr/bin/env bash\nREAL_JQ=%q\n' "$(command -v jq)"
  cat <<'SH'
printf '%s\n' "$@" >> "$FM_HOME/jq-argv.log"
exec "$REAL_JQ" "$@"
SH
} > "$JQ_SHIM/jq"
chmod +x "$JQ_SHIM/jq"

test_dialog_text_never_enters_process_arguments() {
  local home
  home=$(make_home argv)
  PATH="$JQ_SHIM:$PATH" as_session "$home" '
    printf "%s" "{\"hook_event_name\":\"UserPromptSubmit\",\"prompt_id\":\"p1\",\"prompt\":\"captain-secret-7f3a\"}" \
      | FM_ROOT_OVERRIDE="$PRIMARY_ROOT" "$MIRROR" hook claude
    printf "%s" "{\"hook_event_name\":\"Stop\",\"prompt_id\":\"p1\",\"last_assistant_message\":\"main-secret-9c1e\"}" \
      | FM_ROOT_OVERRIDE="$PRIMARY_ROOT" "$MIRROR" hook claude
  ' || fail "a writer failed"
  assert_equals "captain|captain-secret-7f3a
main|main-secret-9c1e" "$(entries "$home")" "both entries must be recorded"
  [ -s "$home/jq-argv.log" ] || fail "the writers must have run through the recording jq"
  ! grep -q 'secret' "$home/jq-argv.log" || fail "dialog text must never appear in a jq argument list"
  pass "mirror: captain prompts and main replies reach the mirror without ever entering a process argument list"
}

test_feed_resumes_reanchors_and_is_bounded() {
  local home out
  home=$(make_home feed)
  as_session "$home" "$SAY"'
    say captain "first ask"; say main "first answer"
    "$MIRROR" feed s1 new > "$FM_HOME/feed.1" && "$MIRROR" commit
    say captain "second ask"
    "$MIRROR" feed s1 resume > "$FM_HOME/feed.uncommitted"
    "$MIRROR" feed s1 resume > "$FM_HOME/feed.2" && "$MIRROR" commit
    "$MIRROR" feed s1 resume > "$FM_HOME/feed.3" && "$MIRROR" commit
    "$MIRROR" feed s2 resume > "$FM_HOME/feed.4"
  ' || fail "the first session failed"
  assert_equals "[captain] first ask
[main] first answer" "$(cat "$home/feed.1")" "a new conversation must be fed this session's dialog"
  assert_equals "[captain] second ask" "$(cat "$home/feed.uncommitted")" "a resumed conversation must be fed only what is new"
  assert_equals "[captain] second ask" "$(cat "$home/feed.2")" "a feed never committed to the engine must leave its entries for the next feed"
  assert_equals "" "$(cat "$home/feed.3")" "a resumed conversation with nothing new must be fed nothing"
  assert_equals "[captain] first ask
[main] first answer
[captain] second ask" "$(cat "$home/feed.4")" "a conversation the cursor does not belong to must re-anchor"

  as_session "$home" "$SAY"'
    say captain "a later session"
    "$MIRROR" feed s3 new > "$FM_HOME/feed.5"
    big=$(awk "BEGIN { for (i = 0; i < 3000; i++) printf \"y\" }")
    for n in 1 2 3 4 5 6 7; do say main "$n $big"; done
    "$MIRROR" feed s4 new > "$FM_HOME/feed.6"
  ' || fail "the second session failed"
  assert_equals "[captain] a later session" "$(cat "$home/feed.5")" "a new main session must never be fed an earlier session's dialog"
  out=$(cat "$home/feed.6")
  assert_contains "$(head -n 1 "$home/feed.6")" "earlier mirrored entries are not shown)" "a bounded feed must say what it left out"
  assert_contains "$out" "[main] 7 yyy" "a bounded feed must keep the newest entries"
  assert_not_contains "$out" "[captain] a later session" "a bounded feed must drop the oldest entries"
  [ "$(wc -c < "$home/feed.6")" -le 16000 ] || fail "the feed was not bounded: $(wc -c < "$home/feed.6") characters"
  pass "mirror: the feed resumes from its committed cursor, re-anchors on a new conversation or session, and is bounded"
}

# Newest entries that alone fill the bound leave no room for the note naming
# what was left out: the note counts within the bound, so one more entry goes.
test_feed_bound_includes_its_omitted_note() {
  local home out
  home=$(make_home feed-note)
  as_session "$home" "$SAY"'
    say captain "the oldest ask"
    big=$(awk "BEGIN { for (i = 0; i < 3988; i++) printf \"y\" }")
    for n in 1 2 3 4; do say main "$n $big"; done
    "$MIRROR" feed s1 new > "$FM_HOME/feed"
  ' || fail "the session failed"
  out=$(cat "$home/feed")
  [ "$(wc -c < "$home/feed")" -le 16000 ] || fail "the feed and its note must fit 16000 characters, got $(wc -c < "$home/feed")"
  assert_equals "(2 earlier mirrored entries are not shown)" "$(head -n 1 "$home/feed")" "the note must count every entry it left out"
  assert_contains "$out" "[main] 4 yyy" "a bounded feed must keep the newest entry"
  assert_not_contains "$out" "[main] 1 yyy" "a bounded feed must drop the oldest entries to fit its note"
  pass "mirror: the feed's bound includes the note naming how many earlier entries it left out"
}

test_recycled_lock_pid_is_a_new_main_session() {
  local home
  home=$(make_home recycled)
  as_session "$home" "$SAY"'
    fake_proc() {  # <root> <starttime>: this pid with that process start
      mkdir -p "$1/$$"
      printf "%s (claude) S 1 1 1 0 -1 0 0 0 0 0 0 0 0 0 20 0 1 0 %s 0 0\n" "$$" "$2" > "$1/$$/stat"
      printf "claude\0" > "$1/$$/cmdline"
    }
    fake_proc "$FM_HOME/proc.first" 1000
    fake_proc "$FM_HOME/proc.recycled" 2000
    export FM_PROC_ROOT_OVERRIDE="$FM_HOME/proc.first"
    say captain "asked in the first session"
    "$MIRROR" feed s1 new > "$FM_HOME/feed.first" && "$MIRROR" commit
    export FM_PROC_ROOT_OVERRIDE="$FM_HOME/proc.recycled"
    "$MIRROR" feed s2 new > "$FM_HOME/feed.recycled"
    say captain "asked in the recycled session"
    "$MIRROR" feed s3 new > "$FM_HOME/feed.second"
  ' || fail "the session failed"
  assert_equals "[captain] asked in the first session" "$(cat "$home/feed.first")" \
    "one lock holder must keep one key across its writes and feeds"
  assert_equals "" "$(cat "$home/feed.recycled")" \
    "a later lock holder given the same pid must not be fed the earlier holder's dialog"
  assert_equals "[captain] asked in the recycled session" "$(cat "$home/feed.second")" \
    "a later lock holder given the same pid must be fed only its own dialog"
  pass "mirror: a later lock holder with a recycled pid is a new main session"
}

# A mirror whose sequence numbers are not positive integers rising in file
# order, or whose final record is unterminated, cannot vouch for the dialog it
# carries: the feed refuses it and stages nothing.
test_feed_refuses_unfeedable_sequences_and_unterminated_records() {
  local home bad good
  home=$(make_home unfeedable)
  as_session "$home" "$SAY"'say captain "a sound ask"; "$MIRROR" feed s1 new >/dev/null' || fail "the feed refused a sound mirror"
  good=$(cat "$home/state/.host-mirror.jsonl")
  for bad in "$(printf '%s' "$good" | jq -c '.seq = 0')"$'\n' \
    "$(printf '%s' "$good" | jq -c '.seq = 1.5')"$'\n' \
    "$good"$'\n'"$good"$'\n' \
    "$good"; do
    printf '%s' "$bad" > "$home/state/.host-mirror.jsonl"
    as_session "$home" '"$MIRROR" feed s1 new' >/dev/null && fail "the feed accepted an unfeedable mirror:"$'\n'"$bad"
    [ ! -e "$home/state/.host-mirror-cursor.next" ] || fail "the feed staged a cursor for an unfeedable mirror"
  done
  pass "mirror: the feed refuses a mirror with a zero, fractional, or non-rising sequence, or an unterminated final record"
}

test_recreated_mirror_continues_past_both_cursors() {
  local home
  home=$(make_home recreate)
  as_session "$home" "$SAY"'
    for n in 1 2 3 4 5; do say captain "earlier ask $n"; done
    "$MIRROR" feed s1 new > /dev/null && "$MIRROR" commit
    rm "$FM_HOME/state/.host-mirror.jsonl"
    say captain "asked after the mirror was lost"
    "$MIRROR" feed s1 resume > "$FM_HOME/feed.recreated"
    rm "$FM_HOME/state/.host-mirror.jsonl"
    say captain "asked while that turn ran"
    "$MIRROR" commit
    "$MIRROR" feed s1 resume > "$FM_HOME/feed.after-commit"
  ' || fail "the session failed"
  assert_equals "[captain] asked after the mirror was lost" "$(cat "$home/feed.recreated")" \
    "a recreated mirror must not number new dialog at or below the committed cursor"
  assert_equals "[captain] asked while that turn ran" "$(cat "$home/feed.after-commit")" \
    "a mirror recreated during a turn must not let that turn's commit skip new dialog"
  pass "mirror: a recreated mirror continues past the committed and staged cursors, so a resumed conversation still gets new dialog"
}

# The host runs the attended posture only beside a primary whose writers were
# proven to record the session's dialog from its first captain prompt.
test_only_proven_writers_are_verified() {
  local harness
  for harness in claude cursor; do
    "$MIRROR" verified "$harness" || fail "$harness has proven writers but is not verified"
  done
  for harness in codex grok opencode omp pi kimi agy unknown; do
    if "$MIRROR" verified "$harness"; then
      fail "$harness has no proven writer but is verified"
    fi
  done
  expect_code 2 "$("$MIRROR" verified >/dev/null 2>&1; echo $?)" "verified without a harness must be a usage error"
  pass "only Claude and Cursor, the primaries with proven writers, have a verified dialog mirror"
}

# Create a linked git worktree carrying a valid .fm-secondmate-home marker, the
# real production topology for a secondmate home.
make_secondmate_worktree() {  # <name> <estate-id> [off|1|0]
  local base="$TMP_ROOT/$1-base" wt="$TMP_ROOT/$1-wt" estate=$2 mode=${3:-off}
  mkdir -p "$base"
  git init -q "$base"
  git -C "$base" -c user.email=fmtest@example.invalid -c user.name=fmtest \
    commit -q --allow-empty -m init
  git -C "$base" worktree add -q --detach "$wt"
  : > "$wt/AGENTS.md"
  ln -s "$ROOT/bin" "$wt/bin"
  mkdir -p "$wt/state" "$wt/config"
  printf '%s\n' "$estate" > "$wt/.fm-secondmate-home"
  case "$mode" in
    1) : > "$wt/config/supervision-host" ;;
    off) : > "$wt/config/supervision-host-off" ;;
  esac
  printf '%s\n' "$wt"
}

as_secondmate_session() {  # <wt> <script>
  FM_HOME="$1" SM_ROOT="$1" MIRROR="$1/bin/fm-host-mirror.sh" "$FAKE_CLAUDE" -c \
    'printf "%s\n" "$$" > "$FM_HOME/state/.lock"; '"$2"
}

test_secondmate_records_turn_end_replies_without_supervision_host() {
  local wt main_home mirror
  wt=$(make_secondmate_worktree sm-host-off harbor-estate off)
  mirror="$wt/state/.host-mirror.jsonl"
  CLAUDE_PROMPT=$(claude_cmd UserPromptSubmit) CLAUDE_STOP=$(claude_cmd Stop) \
  CURSOR_PROMPT=$(cursor_cmd beforeSubmitPrompt) CURSOR_RESPONSE=$(cursor_cmd afterAgentResponse) \
  as_secondmate_session "$wt" '
    run() { printf "%s" "$2" | env CLAUDE_PROJECT_DIR="$SM_ROOT" CURSOR_PROJECT_DIR="$SM_ROOT" \
      bash -c "cd \"$SM_ROOT\" && $1"; }
    # Captain prompts stay host-gated when supervision-host-off is set.
    run "$CLAUDE_PROMPT" "{\"hook_event_name\":\"UserPromptSubmit\",\"prompt_id\":\"p1\",\"prompt\":\"ignored prompt\"}"
    run "$CURSOR_PROMPT" "{\"hook_event_name\":\"beforeSubmitPrompt\",\"generation_id\":\"g1\",\"prompt\":\"ignored cursor prompt\",\"cursor_version\":\"x\"}"
    # Turn-end replies are recorded once per turn even with supervision-host-off.
    for _ in 1 2; do
      run "$CLAUDE_STOP" "{\"hook_event_name\":\"Stop\",\"prompt_id\":\"p1\",\"last_assistant_message\":\"claude estate reply\"}"
      run "$CURSOR_RESPONSE" "{\"hook_event_name\":\"afterAgentResponse\",\"generation_id\":\"g1\",\"text\":\"cursor estate reply\",\"cursor_version\":\"x\"}"
      printf "%s" "{\"hook_event_name\":\"agent_settled\",\"id\":\"pi-s1:e1\",\"last_assistant_message\":\"pi estate reply\"}" \
        | "$MIRROR" hook pi
    done
    "$MIRROR" check || exit 1
  ' || fail "secondmate turn-end mirror recording failed"
  assert_equals "main|harbor-estate|claude estate reply
main|harbor-estate|cursor estate reply
main|harbor-estate|pi estate reply" \
    "$(jq -r '"\(.tag)|\(.about // "")|\(.text)"' "$mirror")" \
    "secondmate must record each Claude, Cursor, and Pi turn-end reply once with about=<estate> even with supervision-host-off"
  jq -se 'all(.[]; (has("thread") | not) and (has("origin") | not))' "$mirror" >/dev/null \
    || fail "thread and origin must be omitted when not supplied"

  # Pi's turn-end hook stays a silent no-op in a main home, even with
  # config/supervision-host present.
  main_home=$(make_home main-pi-noop 1)
  as_session "$main_home" '
    printf "%s" "{\"hook_event_name\":\"agent_settled\",\"id\":\"pi-s1:e1\",\"last_assistant_message\":\"main pi reply\"}" \
      | FM_ROOT_OVERRIDE="$PRIMARY_ROOT" "$MIRROR" hook pi
  ' || fail "main-home pi hook failed"
  assert_absent "$main_home/state/.host-mirror.jsonl" "pi hook must write nothing in a main home"
  pass "mirror: secondmate homes record Claude, Cursor, and Pi turn-end replies once with about=<estate> even with supervision-host-off; main stays unchanged"
}

test_secondmate_with_host_enabled_records_about_and_feeds() {
  local wt mirror
  wt=$(make_secondmate_worktree sm-host-on garden-estate 1)
  mirror="$wt/state/.host-mirror.jsonl"
  as_secondmate_session "$wt" '
    printf "%s" "{\"hook_event_name\":\"UserPromptSubmit\",\"prompt_id\":\"p1\",\"prompt\":\"status check\"}" | "$MIRROR" hook claude
    printf "%s" "{\"hook_event_name\":\"Stop\",\"prompt_id\":\"p1\",\"last_assistant_message\":\"all green\"}" | "$MIRROR" hook claude
    "$MIRROR" check || exit 1
    "$MIRROR" feed s1 new > "$FM_HOME/feed.out" && "$MIRROR" commit || exit 1
  ' || fail "secondmate host-enabled mirror or feed failed"
  assert_equals "captain|garden-estate|status check
main|garden-estate|all green" "$(jq -r '"\(.tag)|\(.about)|\(.text)"' "$mirror")" \
    "secondmate with host enabled must record both captain and main entries with about=<estate>"
  assert_equals "[captain] status check
[main] all green" "$(cat "$wt/feed.out")" "feed must stay unchanged for entries carrying about"
  pass "mirror: secondmate with supervision host enabled keeps captain+main mirroring, feed, and check with about=<estate>"
}

test_secondmate_optional_thread_and_origin_fields() {
  local wt main_home mirror good bad
  wt=$(make_secondmate_worktree sm-fields harbor-estate off)
  mirror="$wt/state/.host-mirror.jsonl"
  as_secondmate_session "$wt" '
    # Wording mentioning thread/origin must never populate those fields.
    printf "%s" "{\"hook_event_name\":\"Stop\",\"prompt_id\":\"p1\",\"last_assistant_message\":\"thread: guessed-from-prose\\norigin: guessed-origin\"}" \
      | "$MIRROR" hook claude
    # Record-supplied thread and origin are kept trimmed.
    printf "%s" "{\"hook_event_name\":\"Stop\",\"prompt_id\":\"p2\",\"thread\":\" booking-screens \",\"origin\":\" msg-42 \",\"last_assistant_message\":\"reply with record metadata\"}" \
      | "$MIRROR" hook claude
    # Empty, whitespace, multiline, or non-string metadata is omitted cleanly.
    printf "%s" "{\"hook_event_name\":\"Stop\",\"prompt_id\":\"p3\",\"thread\":\"bad\\nline\",\"origin\":123,\"last_assistant_message\":\"reply with ignored metadata\"}" \
      | "$MIRROR" hook claude
    "$MIRROR" check || exit 1
  ' || fail "secondmate metadata recording failed"
  assert_equals "harbor-estate|NONE|NONE
harbor-estate|booking-screens|msg-42
harbor-estate|NONE|NONE" \
    "$(jq -r '"\(.about)|\(.thread // "NONE")|\(.origin // "NONE")"' "$mirror")" \
    "thread and origin must be written only when supplied as valid single-line strings, never guessed from prose"

  # Main home entries never include about, thread, or origin.
  main_home=$(make_home main-no-meta 1)
  as_session "$main_home" '
    printf "%s" "{\"hook_event_name\":\"Stop\",\"prompt_id\":\"m1\",\"thread\":\"t1\",\"origin\":\"o1\",\"last_assistant_message\":\"main reply\"}" \
      | FM_ROOT_OVERRIDE="$PRIMARY_ROOT" "$MIRROR" hook claude
  ' || fail "main reply failed"
  jq -se 'all(.[]; (has("about") | not) and (has("thread") | not) and (has("origin") | not))' "$main_home/state/.host-mirror.jsonl" >/dev/null \
    || fail "main home entries must never carry about, thread, or origin"

  # check rejects non-string about/thread/origin.
  good=$(head -n 1 "$mirror")
  for bad in "$(printf '%s' "$good" | jq -c '.about = 123')"$'\n' \
    "$(printf '%s' "$good" | jq -c '.thread = ["x"]')"$'\n' \
    "$(printf '%s' "$good" | jq -c '.origin = true')"$'\n'; do
    printf '%s' "$bad" > "$mirror"
    as_secondmate_session "$wt" '"$MIRROR" check' >/dev/null 2>&1 \
      && fail "check accepted invalid optional metadata: $bad"
  done
  pass "mirror: about, thread, and origin are recorded only when supplied by a record and validated by check"
}

test_secondmate_excludes_workers_scouts_and_invalid_markers() {
  local wt worker_wt bad_wt
  wt=$(make_secondmate_worktree sm-exclude harbor-estate off)
  CLAUDE_STOP=$(claude_cmd Stop) CURSOR_RESPONSE=$(cursor_cmd afterAgentResponse) \
  as_secondmate_session "$wt" '
    run() { printf "%s" "$2" | env FM_TASK_ID="task-worker-1" CLAUDE_PROJECT_DIR="$SM_ROOT" CURSOR_PROJECT_DIR="$SM_ROOT" \
      bash -c "cd \"$SM_ROOT\" && $1"; }
    run "$CLAUDE_STOP" "{\"hook_event_name\":\"Stop\",\"prompt_id\":\"p1\",\"last_assistant_message\":\"worker reply\"}"
    run "$CURSOR_RESPONSE" "{\"hook_event_name\":\"afterAgentResponse\",\"generation_id\":\"g1\",\"text\":\"worker reply\",\"cursor_version\":\"x\"}"
    printf "%s" "{\"hook_event_name\":\"agent_settled\",\"id\":\"e1\",\"last_assistant_message\":\"worker reply\"}" \
      | FM_TASK_ID="scout-1" "$MIRROR" hook pi
    printf "%s" "{\"hook_event_name\":\"Stop\",\"prompt_id\":\"p2\",\"last_assistant_message\":\"direct worker reply\"}" \
      | FM_TASK_ID="task-worker-2" "$MIRROR" hook claude
  ' || fail "worker-excluded hook failed"
  assert_absent "$wt/state/.host-mirror.jsonl" "FM_TASK_ID workers and scouts must never be recorded"

  # A linked task worktree without .fm-secondmate-home stays inert even when
  # FM_TASK_ID is unset and FM_HOME points at a secondmate home.
  worker_wt="$TMP_ROOT/sm-exclude-task-wt"
  git -C "$TMP_ROOT/sm-exclude-base" worktree add -q --detach "$worker_wt"
  : > "$worker_wt/AGENTS.md"
  ln -s "$ROOT/bin" "$worker_wt/bin"
  as_secondmate_session "$wt" "
    printf '%s' '{\"hook_event_name\":\"Stop\",\"prompt_id\":\"p3\",\"last_assistant_message\":\"leaked worker reply\"}' \
      | FM_ROOT_OVERRIDE='$worker_wt' \"\$MIRROR\" hook claude
  " || fail "linked worker worktree probe failed"
  assert_absent "$wt/state/.host-mirror.jsonl" "a linked worktree without .fm-secondmate-home must never record into a secondmate mirror"

  # Invalid and symlink markers are never treated as secondmate homes.
  bad_wt=$(make_secondmate_worktree sm-bad-marker valid-id off)
  printf 'bad/id\n' > "$bad_wt/.fm-secondmate-home"
  as_secondmate_session "$bad_wt" '
    printf "%s" "{\"hook_event_name\":\"Stop\",\"prompt_id\":\"p4\",\"last_assistant_message\":\"bad marker reply\"}" | "$MIRROR" hook claude
  ' || fail "bad marker probe failed"
  assert_absent "$bad_wt/state/.host-mirror.jsonl" "an invalid .fm-secondmate-home must not bypass the host gate"

  rm -f "$bad_wt/.fm-secondmate-home"
  printf 'sym-estate\n' > "$TMP_ROOT/sym-target"
  ln -s "$TMP_ROOT/sym-target" "$bad_wt/.fm-secondmate-home"
  as_secondmate_session "$bad_wt" '
    printf "%s" "{\"hook_event_name\":\"Stop\",\"prompt_id\":\"p5\",\"last_assistant_message\":\"symlink marker reply\"}" | "$MIRROR" hook claude
  ' || fail "symlink marker probe failed"
  assert_absent "$bad_wt/state/.host-mirror.jsonl" "a symlink .fm-secondmate-home must not be accepted"
  pass "mirror: task workers, scouts, unmarked linked worktrees, and invalid or symlink markers are never recorded"
}

test_contested_lock_returns_promptly_without_blocking() {
  local wt holder out rc start elapsed
  wt=$(make_secondmate_worktree sm-lock harbor-estate off)
  sleep 30 &
  holder=$!
  mkdir -p "$wt/state/.host-mirror.lock"
  printf '%s\n' "$holder" > "$wt/state/.host-mirror.lock/pid"
  start=$(date +%s)
  out=$(as_secondmate_session "$wt" '
    printf "%s" "{\"hook_event_name\":\"Stop\",\"prompt_id\":\"p1\",\"last_assistant_message\":\"contested reply\"}" \
      | "$MIRROR" hook claude
  ' 2>&1)
  rc=$?
  elapsed=$(( $(date +%s) - start ))
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  assert_equals "0" "$rc" "a contested lock must still exit 0"
  assert_equals "" "$out" "a contested lock must print nothing"
  [ "$elapsed" -le 5 ] || fail "a contested lock delayed turn end by ${elapsed}s"
  assert_absent "$wt/state/.host-mirror.jsonl" "a contested lock must not corrupt or write the mirror"
  pass "mirror: a contested lock exits 0 silently within its bound without blocking turn end"
}

# Build an agy Stop payload matching the observed agy 1.6.4 hook shape.
agy_stop_payload() {  # <cid> <transcript> [<terminationReason>] [<thread>] [<origin>]
  jq -cn --arg cid "$1" --arg tp "$2" --arg reason "${3:-NO_TOOL_CALL}" \
    --arg thread "${4:-}" --arg origin "${5:-}" '
    {
      hookEventName: "Stop",
      conversationId: $cid,
      executionNum: 0,
      continuationActive: false,
      fullyIdle: true,
      error: "",
      terminationReason: $reason,
      transcriptPath: $tp
    }
    + (if $thread != "" then {thread: $thread} else {} end)
    + (if $origin != "" then {origin: $origin} else {} end)'
}

test_agy_records_main_and_secondmate_turn_end_replies() {
  local main_home wt tx_main tx_sm stop_cmd out
  stop_cmd=$(agy_stop_cmd)
  [ -n "$stop_cmd" ] || fail "tracked .agents/hooks.json Stop command missing"

  tx_main="$TMP_ROOT/agy-main-transcript.jsonl"
  cat > "$tx_main" <<'JSONL'
{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","content":"<USER_REQUEST>\nstatus?\n</USER_REQUEST>"}
{"step_index":1,"source":"SYSTEM_SDK","type":"SYSTEM_MESSAGE","status":"DONE","content":"Session start digest."}
{"step_index":2,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","response_id":"resp-tool-1","content":"Checking fleet.","tool_calls":[{"name":"run_command","args":{"CommandLine":"true"}}]}
{"step_index":3,"source":"MODEL","type":"GENERIC","status":"DONE","exit_code":0,"content":"Command exited with code 0."}
{"step_index":4,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","response_id":"resp-main-1","content":"Fleet is clear.  \n  Next check ready. \n\t"}
JSONL

  # Main home without config/supervision-host and main home with
  # config/supervision-host-off both record agy turn-end replies without
  # about/thread/origin, through the tracked .agents/hooks.json Stop hook.
  for main_home in "$(make_home agy-main-default 0)" "$(make_home agy-main-off off)"; do
    out=$(AGY_STOP="$stop_cmd" PAYLOAD=$(agy_stop_payload "conv-main-1" "$tx_main" NO_TOOL_CALL "ignored-thread" "ignored-origin") \
      PATH="$JQ_SHIM:$PATH" as_session "$main_home" '
        printf "%s" "$PAYLOAD" | (cd "$PRIMARY_ROOT" && eval "$AGY_STOP")
      ' 2>&1) || fail "agy Stop hook failed in main home $main_home: $out"
    assert_equals "{}" "$out" "agy Stop hook must still allow normal stop with {}"
    assert_equals "$(printf 'main|conv-main-1:4:resp-main-1|Fleet is clear.  \n  Next check ready.')" \
      "$(jq -r '"\(.tag)|\(.id)|\(.text)"' "$main_home/state/.host-mirror.jsonl")" \
      "agy main home must record the final PLANNER_RESPONSE verbatim minus trailing whitespace"
    jq -se 'all(.[]; (has("about") | not) and (has("thread") | not) and (has("origin") | not))' \
      "$main_home/state/.host-mirror.jsonl" >/dev/null \
      || fail "agy main-home entries must never carry about, thread, or origin"
    as_session "$main_home" '"$MIRROR" check' || fail "agy main-home mirror failed check"
    [ -s "$main_home/jq-argv.log" ] || fail "agy writer must have run through recording jq"
    ! grep -q 'Fleet is clear' "$main_home/jq-argv.log" \
      || fail "agy reply text must never enter a jq argument list"
  done

  # Second-mate home with config/supervision-host-off records with about=<estate>
  # and optional record-supplied thread/origin.
  wt=$(make_secondmate_worktree sm-agy harbor-estate off)
  tx_sm="$TMP_ROOT/agy-sm-transcript.jsonl"
  cat > "$tx_sm" <<'JSONL'
{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","content":"<USER_REQUEST>\nupdate?\n</USER_REQUEST>"}
{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","response_id":"resp-sm-1","content":"Second mate reply."}
JSONL
  out=$(AGY_STOP="$stop_cmd" PAYLOAD=$(agy_stop_payload "conv-sm-1" "$tx_sm" NO_TOOL_CALL " estate-thread " " msg-9 ") \
    as_secondmate_session "$wt" '
      printf "%s" "$PAYLOAD" | (cd "$SM_ROOT" && eval "$AGY_STOP")
    ' 2>&1) || fail "agy Stop hook failed in secondmate home: $out"
  assert_equals "{}" "$out" "agy Stop hook in secondmate home must return {}"
  assert_equals "main|harbor-estate|estate-thread|msg-9|conv-sm-1:1:resp-sm-1|Second mate reply." \
    "$(jq -r '"\(.tag)|\(.about)|\(.thread // "NONE")|\(.origin // "NONE")|\(.id)|\(.text)"' "$wt/state/.host-mirror.jsonl")" \
    "agy secondmate home must record final reply with about=<estate> and record-supplied metadata"
  as_secondmate_session "$wt" '"$MIRROR" check' || fail "agy secondmate mirror failed check"
  pass "mirror: agy Stop hook records final replies in both main homes and secondmate homes with proper field scoping"
}

test_agy_deduplicates_repeated_turn_and_blocks_stale_replies() {
  local home tx
  home=$(make_home agy-stale 0)
  tx="$TMP_ROOT/agy-turns.jsonl"
  cat > "$tx" <<'JSONL'
{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","content":"<USER_REQUEST>\nturn 1\n</USER_REQUEST>"}
{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","response_id":"resp-1","content":"Done."}
JSONL

  TX="$tx" as_session "$home" '
    run() {
      jq -cn --arg tp "$TX" --arg reason "${1:-NO_TOOL_CALL}" \
        "{hookEventName:\"Stop\",conversationId:\"conv-1\",terminationReason:\$reason,transcriptPath:\$tp}" \
        | FM_ROOT_OVERRIDE="$PRIMARY_ROOT" "$MIRROR" hook agy
    }
    # Repeated Stop on the same turn records only once.
    run NO_TOOL_CALL
    run NO_TOOL_CALL
    # Abnormal termination must never record even when transcript ends on a PLANNER_RESPONSE.
    run ERROR
    run USER_CANCELED
    run TERMINAL_CUSTOM_HOOK
    run MAX_INVOCATIONS
  ' || fail "agy repeated/abnormal Stop probe failed"
  assert_equals "main|conv-1:1:resp-1|Done." \
    "$(jq -r '"\(.tag)|\(.id)|\(.text)"' "$home/state/.host-mirror.jsonl")" \
    "repeated Stop for the same turn must record once"

  # Turn 2 begins and stops after a tool call with no final PLANNER_RESPONSE:
  # neither Turn 1 nor the intermediate narration may be recorded.
  cat >> "$tx" <<'JSONL'
{"step_index":2,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","content":"<USER_REQUEST>\nturn 2\n</USER_REQUEST>"}
{"step_index":3,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","response_id":"resp-2a","content":"Interim narration.","tool_calls":[{"name":"run_command","args":{"CommandLine":"false"}}]}
{"step_index":4,"source":"MODEL","type":"GENERIC","status":"DONE","exit_code":1,"content":"Command exited with code 1."}
JSONL
  TX="$tx" as_session "$home" '
    jq -cn --arg tp "$TX" \
      "{hookEventName:\"Stop\",conversationId:\"conv-1\",terminationReason:\"NO_TOOL_CALL\",transcriptPath:\$tp}" \
      | FM_ROOT_OVERRIDE="$PRIMARY_ROOT" "$MIRROR" hook agy
  ' || fail "agy stale-turn probe failed"

  # An incomplete (RUNNING) or empty PLANNER_RESPONSE must also record nothing.
  printf '%s\n' '{"step_index":5,"source":"MODEL","type":"PLANNER_RESPONSE","status":"RUNNING","response_id":"resp-2b","content":"Partial."}' >> "$tx"
  TX="$tx" as_session "$home" '
    jq -cn --arg tp "$TX" \
      "{hookEventName:\"Stop\",conversationId:\"conv-1\",terminationReason:\"NO_TOOL_CALL\",transcriptPath:\$tp}" \
      | FM_ROOT_OVERRIDE="$PRIMARY_ROOT" "$MIRROR" hook agy
  ' || fail "agy incomplete-step probe failed"
  printf '%s\n' '{"step_index":6,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","response_id":"resp-2c","content":"   \n"}' >> "$tx"
  TX="$tx" as_session "$home" '
    jq -cn --arg tp "$TX" \
      "{hookEventName:\"Stop\",conversationId:\"conv-1\",terminationReason:\"NO_TOOL_CALL\",transcriptPath:\$tp}" \
      | FM_ROOT_OVERRIDE="$PRIMARY_ROOT" "$MIRROR" hook agy
  ' || fail "agy empty-reply probe failed"

  assert_equals "main|conv-1:1:resp-1|Done." \
    "$(jq -r '"\(.tag)|\(.id)|\(.text)"' "$home/state/.host-mirror.jsonl")" \
    "incomplete turns must never record a stale reply or interim narration"

  # Turn 3 finishes with the exact same reply text under a new step_index and
  # response_id: it must be recorded as a distinct turn.
  cat >> "$tx" <<'JSONL'
{"step_index":7,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","content":"<USER_REQUEST>\nturn 3\n</USER_REQUEST>"}
{"step_index":8,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","response_id":"resp-3","content":"Done."}
JSONL
  TX="$tx" as_session "$home" '
    jq -cn --arg tp "$TX" \
      "{hookEventName:\"Stop\",conversationId:\"conv-1\",terminationReason:\"NO_TOOL_CALL\",transcriptPath:\$tp}" \
      | FM_ROOT_OVERRIDE="$PRIMARY_ROOT" "$MIRROR" hook agy
  ' || fail "agy new-turn same-text probe failed"
  assert_equals "main|conv-1:1:resp-1|Done.
main|conv-1:8:resp-3|Done." \
    "$(jq -r '"\(.tag)|\(.id)|\(.text)"' "$home/state/.host-mirror.jsonl")" \
    "a later turn with identical reply text must be recorded under its new step and response id"
  pass "mirror: agy deduplicates repeated turns, ignores stale/incomplete/abnormal turns, and records later turns with identical text"
}

test_agy_excludes_workers_scouts_and_foreign_sessions() {
  local main_home wt worker_wt other tx stop_cmd out
  stop_cmd=$(agy_stop_cmd)
  tx="$TMP_ROOT/agy-worker-transcript.jsonl"
  printf '%s\n' '{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","response_id":"r-w","content":"Worker reply."}' > "$tx"

  main_home=$(make_home agy-worker-main 0)
  wt=$(make_secondmate_worktree sm-agy-exclude harbor-estate off)

  out=$(AGY_STOP="$stop_cmd" PAYLOAD=$(agy_stop_payload "conv-w1" "$tx") \
    as_session "$main_home" '
      printf "%s" "$PAYLOAD" | env FM_TASK_ID="task-worker-1" bash -c "cd \"$PRIMARY_ROOT\" && eval \"\$AGY_STOP\""
      printf "%s" "$PAYLOAD" | FM_TASK_ID="scout-1" FM_ROOT_OVERRIDE="$PRIMARY_ROOT" "$MIRROR" hook agy
    ' 2>&1) || fail "agy worker probe in main home failed"
  assert_equals "{}" "$out" "agy Stop hook must still return {} for a task worker"
  assert_absent "$main_home/state/.host-mirror.jsonl" "agy task workers and scouts must never be recorded in a main home"

  out=$(AGY_STOP="$stop_cmd" PAYLOAD=$(agy_stop_payload "conv-w2" "$tx") \
    as_secondmate_session "$wt" '
      printf "%s" "$PAYLOAD" | env FM_TASK_ID="task-worker-2" bash -c "cd \"$SM_ROOT\" && eval \"\$AGY_STOP\""
      printf "%s" "$PAYLOAD" | FM_TASK_ID="scout-2" "$MIRROR" hook agy
    ' 2>&1) || fail "agy worker probe in secondmate home failed"
  assert_equals "{}" "$out" "agy Stop hook must still return {} for a secondmate task worker"
  assert_absent "$wt/state/.host-mirror.jsonl" "agy task workers and scouts must never be recorded in a secondmate home"

  # Linked task worktree without .fm-secondmate-home stays inert even without FM_TASK_ID.
  worker_wt="$TMP_ROOT/sm-agy-exclude-task-wt"
  git -C "$TMP_ROOT/sm-agy-exclude-base" worktree add -q --detach "$worker_wt"
  : > "$worker_wt/AGENTS.md"
  ln -s "$ROOT/bin" "$worker_wt/bin"
  PAYLOAD=$(agy_stop_payload "conv-w3" "$tx") \
    as_secondmate_session "$wt" "
      printf '%s' \"\$PAYLOAD\" | FM_ROOT_OVERRIDE='$worker_wt' \"\$MIRROR\" hook agy
    " || fail "agy unmarked linked worktree probe failed"
  assert_absent "$wt/state/.host-mirror.jsonl" "an unmarked linked worktree must never record an agy reply"

  # Foreign session that does not own state/.lock records nothing.
  other=$(make_home agy-foreign 0)
  sleep 30 &
  printf '%s\n' "$!" > "$other/state/.lock"
  agy_stop_payload "conv-f1" "$tx" \
    | FM_HOME="$other" FM_ROOT_OVERRIDE="$PRIMARY_ROOT" "$FAKE_CLAUDE" -c '"$0" hook agy' "$MIRROR"
  kill "$(cat "$other/state/.lock")" 2>/dev/null || true
  assert_absent "$other/state/.host-mirror.jsonl" "a foreign agy session without the lock must record nothing"
  pass "mirror: agy excludes task workers, scouts, unmarked linked worktrees, and foreign sessions"
}

test_agy_missing_or_unreadable_transcript_is_silent_and_nonblocking() {
  local home stop_cmd empty_tx corrupt_tx fifo_tx unreadable_tx out start elapsed
  home=$(make_home agy-missing 0)
  stop_cmd=$(agy_stop_cmd)

  empty_tx="$TMP_ROOT/agy-empty.jsonl"
  : > "$empty_tx"

  corrupt_tx="$TMP_ROOT/agy-corrupt.jsonl"
  cat > "$corrupt_tx" <<'JSONL'
{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","response_id":"r-old","content":"Old reply."}
{"step_index":2,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","content":"truncated
JSONL

  fifo_tx="$TMP_ROOT/agy-fifo.jsonl"
  mkfifo "$fifo_tx"

  unreadable_tx="$TMP_ROOT/agy-unreadable.jsonl"
  printf '%s\n' '{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","response_id":"r-u","content":"Hidden."}' > "$unreadable_tx"
  chmod 000 "$unreadable_tx"

  start=$(date +%s)
  out=$(AGY_STOP="$stop_cmd" EMPTY_TX="$empty_tx" CORRUPT_TX="$corrupt_tx" \
    FIFO_TX="$fifo_tx" UNREADABLE_TX="$unreadable_tx" MISSING_TX="$TMP_ROOT/no-such-transcript.jsonl" \
    DIR_TX="$TMP_ROOT" \
    as_session "$home" '
      run_hook() { printf "%s" "$1" | (cd "$PRIMARY_ROOT" && eval "$AGY_STOP"); }
      # Missing transcriptPath
      run_hook "{\"hookEventName\":\"Stop\",\"conversationId\":\"c1\",\"terminationReason\":\"NO_TOOL_CALL\"}"
      # Non-existent file
      run_hook "{\"hookEventName\":\"Stop\",\"conversationId\":\"c1\",\"terminationReason\":\"NO_TOOL_CALL\",\"transcriptPath\":\"$MISSING_TX\"}"
      # Directory path
      run_hook "{\"hookEventName\":\"Stop\",\"conversationId\":\"c1\",\"terminationReason\":\"NO_TOOL_CALL\",\"transcriptPath\":\"$DIR_TX\"}"
      # Empty transcript
      run_hook "{\"hookEventName\":\"Stop\",\"conversationId\":\"c1\",\"terminationReason\":\"NO_TOOL_CALL\",\"transcriptPath\":\"$EMPTY_TX\"}"
      # Corrupt/truncated final line (must not fall back to earlier reply)
      run_hook "{\"hookEventName\":\"Stop\",\"conversationId\":\"c1\",\"terminationReason\":\"NO_TOOL_CALL\",\"transcriptPath\":\"$CORRUPT_TX\"}"
      # FIFO (must not block)
      run_hook "{\"hookEventName\":\"Stop\",\"conversationId\":\"c1\",\"terminationReason\":\"NO_TOOL_CALL\",\"transcriptPath\":\"$FIFO_TX\"}"
      # Unreadable file (when not running as root)
      if [ "$(id -u)" -ne 0 ]; then
        run_hook "{\"hookEventName\":\"Stop\",\"conversationId\":\"c1\",\"terminationReason\":\"NO_TOOL_CALL\",\"transcriptPath\":\"$UNREADABLE_TX\"}"
      fi
    ' 2>&1) || fail "agy missing/unreadable transcript probe failed: $out"
  elapsed=$(( $(date +%s) - start ))
  chmod 600 "$unreadable_tx" 2>/dev/null || true

  [ "$elapsed" -le 5 ] || fail "agy missing/unreadable transcript delayed turn end by ${elapsed}s"
  if [ "$(id -u)" -ne 0 ]; then
    assert_equals "$(printf '{}\n{}\n{}\n{}\n{}\n{}\n{}')" "$out" "every missing/unreadable case must still return {} cleanly"
  else
    assert_equals "$(printf '{}\n{}\n{}\n{}\n{}\n{}')" "$out" "every missing/unreadable case must still return {} cleanly"
  fi
  assert_absent "$home/state/.host-mirror.jsonl" "missing, unreadable, empty, corrupt, or non-regular transcripts must record nothing"
  pass "mirror: agy missing, unreadable, empty, corrupt, and non-regular transcripts fail silently without delaying the turn"
}

test_every_harness_registration_writes_the_mirror
test_writers_are_inert_on_a_home_that_opted_out
test_only_proven_writers_are_verified
test_home_that_opted_out_is_untouched
test_home_without_the_file_mirrors_only_claude
test_operational_foreign_and_unowned_input_is_dropped
test_internal_whitespace_is_recorded_verbatim
test_entries_are_deduplicated_and_capped
test_a_different_reply_under_the_same_id_is_recorded
test_equal_capped_replies_keep_their_uncapped_identity
test_a_later_session_may_reuse_an_entry_id
test_a_failed_append_leaves_the_mirror_valid
test_mirror_is_owner_only_under_an_open_umask
test_dialog_text_never_enters_process_arguments
test_feed_resumes_reanchors_and_is_bounded
test_feed_bound_includes_its_omitted_note
test_recycled_lock_pid_is_a_new_main_session
test_feed_refuses_unfeedable_sequences_and_unterminated_records
test_recreated_mirror_continues_past_both_cursors
test_secondmate_records_turn_end_replies_without_supervision_host
test_secondmate_with_host_enabled_records_about_and_feeds
test_secondmate_optional_thread_and_origin_fields
test_secondmate_excludes_workers_scouts_and_invalid_markers
test_contested_lock_returns_promptly_without_blocking
test_agy_records_main_and_secondmate_turn_end_replies
test_agy_deduplicates_repeated_turn_and_blocks_stale_replies
test_agy_excludes_workers_scouts_and_foreign_sessions
test_agy_missing_or_unreadable_transcript_is_silent_and_nonblocking
